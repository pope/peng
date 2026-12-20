# VRAM Budgeting, EXIF/RAW Parsing & Navigation Throttling

For module APIs and state machines, see
[`src/cache/README.md`](../../../../src/cache/README.md),
[`src/probe/README.md`](../../../../src/probe/README.md),
[`src/thumbcache/README.md`](../../../../src/thumbcache/README.md),
[`src/thumbencode/README.md`](../../../../src/thumbencode/README.md),
[`src/preview/README.md`](../../../../src/preview/README.md),
[`src/state/README.md`](../../../../src/state/README.md), and
[`src/app/README.md`](../../../../src/app/README.md).

## 1. VRAM Budgeting, Staging Decay & `malloc_trim` Contention Guards

- **VRAM Mipmap Accounting**: Count primary textures as
  $\\frac{4}{3} \\times W \\times H \\times 4\\text{ bytes}$ (base RGBA32 including
  GPU-unpacked RGB24/BGR24 plus $+33%$ mipmap pyramid overhead; thumbnails
  excluded). `sysUpdateCache` dynamically shrinks the prefetch radius
  ($2 \\to 1 \\to 0$) when visible neighbors exceed `max_vram_bytes`
  (`default_max_vram_bytes = 1 GiB`) while always protecting `current` and
  `getTransitionPrevIndex()`.
- **Cross-Thread C Decoder Arena Trimming (`sdl.reclaimProcessHeap`)**:
  Destroying worker-decoded `SDL_Surface`s on the main thread returns pixel
  buffers to worker threads' glibc `ptmalloc2` arenas (retaining 100 MiB+ of
  dirty anonymous pages once `M_MMAP_THRESHOLD` rises). Because
  `malloc_trim(0)` locks every glibc arena process-wide, **NEVER** call
  `sdl.reclaimProcessHeap()` on `.thumb_decoded` during rapid scrolling or
  while `workers.active_decode_threads.load(.acquire) > 0`. Call it ONLY when:
  1. `active_decode_threads == 0` after destroying a full-image `SDL_Surface`
     (`drainWorkerEvents`, `prepareCacheTextures`),
  2. A background worker exits after cancellation (`decodeWorker`) or completes
     a thumbnail/precache batch (`thumbWriterWorker`, `precacheDirectoryWorker`),
     or
  3. The window transitions to `.hidden` in `--server` mode (alongside
     `RenderResources.releaseTransientResources` and `Device.reclaimMemory()`).
- **Staging Buffer Warm Cap & Idle Decay (`src/gpu/upload.zig`)**:
  `UploadStagingBuffer` retains buffers up to
  `warm_staging_cap_bytes = 96 * 1024 * 1024` (96 MiB) and releases oversized
  buffers after `idle_decay_ms = 30_000` (30 s) of upload/decode idle time.
  `AppState.getWaitTimeoutMs` incorporates `upload_staging.decayTimeoutMs(now)`
  and (when `stats_panel.visible`) `frame_metrics.present.settleTimeoutMs(now)`
  before dropping to `.wait_indefinite`.

______________________________________________________________________

## 2. EXIF/TIFF Rules, Camera RAW Quirks & 4-Tier RAW+JPEG Pipeline

- **Two-Stage Header-First Read & `DecodeMode`**: `DecodePayload.openStagedFile`
  reads Stage 1 (`@min(file_size, 256 * 1024)` bytes) via `readRangePositional`
  and extracts orientation/dimensions/thumbnails before Stage 2
  `readRemaining()`. In `.active_fast_scroll`, if no thumbnail exists (e.g.
  uncached PNG/WebP), Stage 1 falls straight through to Stage 2 in the **same
  open-file pass**; `.speculative_thumb` caps reads at `256 KiB` and sets
  `thumbnail = .not_available` on miss to prevent re-probing.
- **Same-Batch Thumbnail Skip (`hasSubsequentImageDecoded`)**: When
  `.thumb_decoded` and `.image_decoded` arrive in the same `drainWorkerEvents`
  batch, skip staging `ThumbnailState.staged_cpu` so fast decodes never upload
  an unused thumbnail or trigger a 120 ms blurry crossfade.
- **Freedesktop Thumbnail Writer**: Idle-gated `thumbWriterWorker`
  (`WorkerManager.max_queued_thumb_writes = 8`, yielding while
  `active_decode_threads > 0`) scales to `ThumbTier.fromDpiScale` (`<= 1.0` ->
  `.normal` 128, `<= 2.0` -> `.large` 256, `> 2.0` -> `.x_large` 512) and
  splices `tEXt` chunks after the 33-byte `IHDR` (see
  [`src/thumbcache/README.md`](../../../../src/thumbcache/README.md)).
- **Loading Grace Period (`loading_grace_period_ms = 35`)**: Delay
  `"Loading image..."` text until `elapsed > 35ms` (~2 frames at 60 Hz) when
  `asset == .none` with active `InFlightState` and no thumbnail.
- **EXIF APP1 & Segmented TIFF Rules**:
  - Skip `APP1` (`0xFF, 0xE1`) when scanning JPEG markers for `SOF0`/`SOF2` so
    embedded thumbnail dimensions do not shadow main dimensions.
  - Tolerate truncated APP1 payloads (`data[idx + 2 .. idx + @min(seg_len, data.len - idx)]`) when parsing `"Exif\0\0"` / IFD0.
  - Only call `file.length(io)` and read the 16 KiB stack `tail_buf` when
    `ifd0_off >= header_len` (Ricoh/Pentax tail IFD0 at 30 MB+); keep
    `TiffSource.getSlice`, `init`, and `initWithTail` `inline`.
  - Clamp `SubIfdList` to `@min(count, 8)` and track `visited: [8]u32` to break
    cyclic IFD pointers.

### Camera RAW Format Quirks & Disqualification Table

Never read camera RAW files (`.arw`, `.raf`, `.cr2`, `.nef`, `.dng`, `.orf`,
`.rw2`, `.pef`) into memory in full; extract embedded preview JPEGs via
positional reads (`file.readPositional`).

| Format / Camera                            | Header Window        | Preview & Thumbnail Layout                                                                                                                                                     | Parser Constraints & Disqualifications                                                                                                                                                                                                                                                          |
| :----------------------------------------- | :------------------- | :----------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | :---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Adobe DNG / Ricoh GR III / Pentax**      | `256 * 1024` (256KB) | ~161KB `DNGPrivateData` (`0xC634`) pushes `SubIFD[0..1]` to ~162KB; Ricoh embeds a 720x480 JPEG thumb inside `0xC634` at ~97KB (len ~55KB); IFD0 may sit at file tail (30MB+). | Require single-strip JPEG (`Compression == 6` or `7`, `val_count == 1`) with `PhotometricInterpretation` in `{1, 2, 6}` (or `null`) and `PlanarConfiguration == 1` (or `null`). Exclude CFA (`32803`) and LinearRaw (`34892`). Fall back to `parseImageDimensions` if SubIFDs lack sensor dims. |
| **Canon CR2** (`"CR\x02\x00"` at offset 8) | `256 * 1024` (256KB) | IFD0 holds full-res JPEG preview (e.g. 2496x1664) but **omits** `PhotometricInterpretation` (`0x0106`). IFD1 holds thumbnail.                                                  | Explicitly disqualify **IFD2** (uncompressed 24-bit RGB tagged as `Compression == 6` lacking `\xFF\xD8` SOI) and **IFD3** (Lossless JPEG `SOF3` / `0xC3` raw Bayer sensor stream). Walk first 1024 bytes of candidate strips to verify `\xFF\xD8` and reject `SOF3` (`0xC3`).                   |
| **Fujifilm RAF**                           | `256 * 1024` (256KB) | Embedded JPEG preview capped at ~12MP (4240x2832 or 4000x3000); IFD1 thumbnail at offset ~4,192 fits inside 256KB header.                                                      | Never infer full sensor resolution or aspect ratio from the 12MP preview SOF header; always read `PixelXDimension` (`0xA002`) / `PixelYDimension` (`0xA003`) from EXIF metadata.                                                                                                                |
| **Sony ARW / Nikon NEF / TIFF-EP**         | `256 * 1024` (256KB) | IFD0 acts simultaneously as SubIFD container (`0x014A`), preview provider (`0x0201`/`0x0202`), and EXIF directory (`0x8769`).                                                  | Filter out raw Bayer sensor streams (`32803` CFA / `34892` LinearRaw / `NewSubfileType == 0` raw SubIFDs) whose optical-black margins (e.g. 6656x4608 vs 6240x4160) would corrupt aspect ratio fitting.                                                                                         |

### Progressive 4-Tier RAW+JPEG Pipeline & Dimension Invariants

1. **Tier 1 (Small Thumbnail, $\\le 512\\text{KB}$)**: Decoded (~0.17 ms) from
   the resident 256 KB header slice during `.active_fast_scroll` /
   `.speculative_thumb`.
2. **Tier 2 (Medium Preview, $\\le 2\\text{MB}$, e.g. 1616x1080)**: Instant
   placeholder during settled `.full` viewing (skipped if `preview == thumbnail`; sliced zero-copy if within `header_slice`).
3. **Tier 3 (Full-Resolution RAW Preview, e.g. 6240x4160)**: Positional read
   in background, crossfaded over Tier 2.
4. **Tier 4 (Companion Full-Resolution JPEG)**: Deferred until physical pixel
   demand exceeds the loaded embedded preview:
   $$M\_{\\text{tex}} = Z \\times \\max\\left(\\frac{W\_{\\text{auth}}}{W\_{\\text{loaded}}}, \\frac{H\_{\\text{auth}}}{H\_{\\text{loaded}}}\\right) > 1.05$$
   (or $M\_{\\text{tex}} > 1.15$ after `ScrollCadence.settled_promote_ms` =
   `250ms` settled in Fit mode), or when the user toggles `.toggle_pair_stream`.
5. **Progressive Purity Invariants**:
   - **No Thumbnail Fallback for `full_dims`**: Workers set `full_dims = null`
     when true full dimensions are unknown; never substitute thumbnail dims.
   - **Monotonic Area Updates**: `updateFullDims` / `applyProbedMetadata` only
     replace `metadata.full_dims` when `cand_area > cur_area`.
   - **Pair Promotion Guards**: `args.shouldTryThumb()` skips EXIF thumbnails
     when `pair_target != .adaptive`; `events.zig` ignores `.thumb_decoded`
     once `entry.resident.asset.isLoaded()`; `asset_upload.zig` gates
     `checkLoadedGpuCrossfade` on `!was_loaded_gpu` so promotion never flashes
     a blurry thumbnail over a sharp preview.
   - **Small-Image Fitting Guard**: Only promote `.shrink` to `.full` during
     background decode when `full_dims == null`, `getSensorDims() == null`, and
     `thumbnail != .none`.

______________________________________________________________________

## 3. Navigation Throttling (`ScrollCadence`) & Settled Preloading

- **Cadence Windows (`src/state/types.zig`)**:
  - `ScrollCadence.fast_scroll_ms = 35` (`.single_step`),
    `ScrollCadence.crossfade_bypass_ms = 200` (`.brisk_scroll` & crossfade
    snap-and-cut), `ScrollCadence.settled_promote_ms = 250` (Fit-mode Tier-4
    companion JPEG promotion).
  - While `isFastScrolling(now)` is true, `cur_id` runs `.active_fast_scroll`
    (unless `thumbnail == .not_available` -> `.full`), recognizing `.staged_cpu`
    alongside `.loaded` to prevent duplicate spawns. Once the active thumbnail
    is ready, `sysUpdateCache` speculatively probes one neighbor along
    `NavDirection` with `.speculative_thumb`.
  - `AppState.getWaitTimeoutMs` schedules `cadence.settleTimeoutMs(now)`
    (`35ms`, `200ms`, `251ms`) so settle boundaries wake the loop reliably.
- **Demand-First Preload & Telemetry**: Once settled AND the active slot is
  `.loaded_gpu` / `.promoting_gpu` (or `.loaded_cpu` headless / `.failed`),
  `sysUpdateCache` dispatches $\\pm 1, \\pm 2$ neighbors with `.background`
  priority, trickling uploads 1 texture/frame (active first). `PresentTracker`
  (`present_idle_gap_ms = 1000`, 100 ms bootstrap, 500 ms latch, 150 ms
  contiguous gap guard) measures swapchain submit cadence without waking idle
  viewers when `stats_panel.visible == false`.

______________________________________________________________________

## 4. Dynamic Core Scaling & Tiered `DecodePriority` (`WorkerManager`)

Base concurrency leaves 1 core for the render thread and caps at 8:

```zig
return @max(1, @min(8, cpus -| 1));
```

`WorkerManager.canSpawnDecode(priority: DecodePriority)` enforces three tiers:

- `.background`: `if (base > 1) base - 1 else 1` (neighbor prefetches, keeping
  1 base slot free when `base > 1`).
- `.promotion`: `base` (Fit-mode / zoom pair promotions).
- `.foreground`: `@min(WorkerManager.max_foreground_decodes, base + WorkerManager.foreground_burst_slots)` (`max_foreground_decodes = 12 <= cache.max_decode_jobs`, `foreground_burst_slots = 2`) so the active slide
  spawns immediately even while canceled background workers drain.

______________________________________________________________________

## 5. Cooperative Worker Pruning Pattern

Calling `std.Io.Group.cancel(io)` blocks (`futexWait`) on in-flight workers.
Cancel cooperatively via three tiers (`workers.exiting`, `cache.generation`,
and per-job `cache.job_epochs[job_id]` allocated via `cache.allocJob()`):

```zig
// src/app/workers/decode_payload.zig
pub const DecodeArgs = struct {
    workers: *WorkerManager,
    allocator: std.mem.Allocator,
    io: std.Io,
    key: ImageCacheKey,
    job_epoch: u32 = 0,
    current_job_epoch: ?*const std.atomic.Value(u32) = null,
    entry: MediaEntry,
    has_gpu_device: bool,
    pixel_format: u32,
    mode: DecodeMode = .full,
    pair_target: PairStreamTarget = .adaptive,
    current_generation: *const std.atomic.Value(usize),

    pub inline fn cancelToken(
        self: *const DecodeArgs,
    ) context.CancellationToken {
        return .{
            .exiting = &self.workers.exiting,
            .generation = self.key.generation,
            .current_generation = self.current_generation,
            .job_epoch = self.job_epoch,
            .current_job_epoch = self.current_job_epoch,
        };
    }
};
```

Check `cancel.isCanceled()` at task entry, between archive/directory steps,
before `Surface.loadConstMemOpt`, and before pixel format conversion so local
resources unwind via `defer`.

______________________________________________________________________

## 6. Content-Adaptive 8px DCT Thumbnail Crop & Smooth Downscaling

- **Camera Hardware DCT Variance**: Fujifilm RAF and Ricoh GR IIIx pad
  letterbox/pillarbox thumbnail margins to 8px DCT blocks; Sony ARW and
  standard JPEGs use continuous fractional padding.
- **Boundary & Step-Transition Verification (`detectThumbnailDctPadding`)**:
  - Compute `raw_pad_px` from `ar_full` and
    `nearest_block_px = @round(raw_pad_px / 8.0) * 8.0`.
  - Guard: `nearest_block_px > 0.0 and nearest_block_px * 2.0 < thumb_dim and @abs(raw_pad_px - nearest_block_px) <= 2.0`.
  - Verify padding rows/cols (`test_bound - 1` and `dim - test_bound`) are
    black ($\\le 16$) AND active content begins at `test_bound` or
    `dim - test_bound - 1` so dark scenes are never falsely cropped.
  - Scan horizontal rows with `@Vector(16, u8)` + `@reduce(.Or, ...)`; scan
    strided columns with early exit using endian-agnostic
    `Rmask | Gmask | Bmask`.
- **Smooth Resampling & TurboJPEG DCT Scaling**: Use
  `Surface.scaleRgba32Smooth` (single-pass `i64` 16.16 fixed-point box-grid
  area averaging directly to RGBA32) instead of `SDL_ScaleSurface(..., SDL_SCALEMODE_LINEAR)` (which falls back to nearest-neighbor on 24-bit
  `RGB24` and aliases on $> 2\\times$ reductions). On non-Windows builds,
  `Surface.loadConstMemScaledWithDimsOpt` (`libturbojpeg`) decodes JPEGs at the
  smallest DCT scale factor `>= target_dim` before final resampling.
