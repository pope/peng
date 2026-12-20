# tui

`tui` implements the pure-Zig terminal UI subsystem for a terminal image viewer. It supplies `libvaxis` input translation, viewport crop math, status bar and modal rendering, off-thread frame encoding, and synchronized presentation without SDL or GPU dependencies.

## Purpose and non-goals

`tui` owns the terminal-facing components that run and test headlessly without a GPU or display server:

- Terminal viewer CLI flag parsing and usage text (`cli.zig`).
- Keyboard and mouse event translation from `vaxis` into `state.FrameInput` (`input.zig`).
- Terminal cell layout, visible-rect cropping, readback sub-rect math, and half-block cell blitting (`canvas.zig`).
- 3-section status bar rendering (`infobar.zig`) and centered modal overlays for the palette, image details, and runtime stats (`overlays.zig`).
- Off-thread 1-deep latest-wins frame encoding (`encoder.zig`), `CSI 6 n` backpressure fencing (`fence.zig`), adaptive quality control (`quality.zig`), and synchronized presentation state (`present.zig`).

`tui` does not own the OS TTY handle, POSIX signal handling, offscreen GPU rendering, or the main event loop. Callers manage those externally and pass terminal events and rendered pixel buffers into `tui`.

## Dependencies and boundaries

In `build.zig`, `tui` imports eleven modules: `flagparse`, `geom`, `intents`, `keymap`, `palette`, `state`, `termgfx`, `thumbcache`, `triage`, `vaxis`, and `vfs`.

Boundary invariants:

- `tui` imports no SDL, GPU, or C libraries directly.
- All terminal framing, cell layout, and encoding run through `vaxis`, `termgfx`, and `std.Io`, keeping the module testable without a GPU or TTY.
- Optional C-accelerated codecs (`libdeflate` and `libturbojpeg`) enter `encoder.zig` only as caller-injected `termgfx.NativeCodecs` callbacks.

## Main public API

`src/tui/root.zig` re-exports eleven submodules as public namespaces (`canvas`, `cli`, `encoder`, `fence`, `infobar`, `input`, `overlays`, `present`, `quality`, `readback_plan`, `render_key`):

| Submodule       | Key exports                                                                                                                                                                | Ownership and lifetime                                                                                                                                  |
| :-------------- | :------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | :------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `cli`           | `TuiCliArgs`, `parseArgs`, `printHelp`                                                                                                                                     | `parseArgs` duplicates `path` and `log_file` with `allocator`; caller frees via `TuiCliArgs.deinit`.                                                    |
| `input`         | `InputAccumulator`, `TuiLocalActions`, `mapKey`                                                                                                                            | `toFrameInput` borrows `keys_pressed` and `text_input` from the accumulator until `InputAccumulator.deinit`.                                            |
| `canvas`        | `InfobarPosition`, `ViewportLayout`, `ImageCellCrop`, `ImageCellCrop.ReadbackSubRect`, `blitHalfblocksToCells`                                                             | Pure value types. `blitHalfblocksToCells` writes into a caller-provided `[]vaxis.Cell` slice.                                                           |
| `infobar`       | `InfobarModel`, `render`, `sanitizeUtf8`                                                                                                                                   | `render` allocates formatted strings from `frame_allocator`, which must outlive the subsequent `vaxis.render` call.                                     |
| `overlays`      | `DetailsModel`, `StatsModel`, `renderPalette`, `renderDetails`, `renderStats`                                                                                              | Modal renderers allocate formatted labels from `frame_allocator`, which must outlive `vaxis.render`.                                                    |
| `encoder`       | `FrameEncoder(Key)`, `EncodeJob(Key)`, `EncodedFrame(Key)`, `EncodedPayload`, `PostRenderDelivery`, `ReadbackPayloadFormat`, `KittyPixelOffset`, `NotifyFn`                | `FrameEncoder` owns its worker thread, two-slot staging and output pools, and pending/completed jobs; release with `deinit` or `recycleCompletedFrame`. |
| `present`       | `PresentationState(Key, UiKey)`, `UiImageState`, `kitty_below_text_z_index`, `commitEncodedFrame`, `writePostRenderSync`, `writeKittyReuseSync`, `emitKittyDeleteFallback` | `PresentationState` owns active `vaxis` Kitty IDs, half-block cell grids, and post-render payloads; release via `deinit` or `clearImage`.               |
| `fence`         | `PresentFence`, `PresentFence.BusyStatus`, `PresentFence.WaitAction`                                                                                                       | Pure state machine with no heap allocations.                                                                                                            |
| `quality`       | `Quality`, `QualityStats`, `AdaptiveQuality`                                                                                                                               | Pure state machine with no heap allocations.                                                                                                            |
| `readback_plan` | `ReadbackRegion`, `QuadBounds`, `ReadbackPlan`, `planGpuReadback`, `alignWidthDown4U32`, `wantsGpuRgb24Pack`, `wantsGpuPngFilter`                                          | Pure value types and functions; zero heap allocations.                                                                                                  |
| `render_key`    | `ActiveOverlayTag`, `OverlayKeyInput`, `UiRenderKey`                                                                                                                       | Pure value digest; borrows `OverlayKeyInput` slices and `*const PaletteState` during `init`.                                                            |

## Key internals

File layout in `src/tui/`:

| File                | Responsibility                                                                               |
| :------------------ | :------------------------------------------------------------------------------------------- |
| `root.zig`          | Public namespace re-exports and unit test discovery for all eleven submodules.               |
| `cli.zig`           | Terminal viewer CLI flag parsing, validation, and usage formatting.                          |
| `input.zig`         | `vaxis.Key`/`vaxis.Mouse` translation, CSI-u normalization, and directional hold tracking.   |
| `canvas.zig`        | `ViewportLayout`, `ImageCellCrop`, `ReadbackSubRect` trimming, and half-block cell blitting. |
| `infobar.zig`       | 3-section status bar renderer and SIMD-accelerated `sanitizeUtf8`.                           |
| `overlays.zig`      | Centered modal renderers for the palette, prompts, image details, and telemetry stats.       |
| `encoder.zig`       | Dedicated 1-deep latest-wins `FrameEncoder` worker and two-slot buffer recycling pools.      |
| `present.zig`       | `PresentationState` lifecycle, `commitEncodedFrame`, and DEC 2026 sync framing helpers.      |
| `fence.zig`         | `CSI 6 n` Cursor Position Report backpressure state machine with timeout auto-disable.       |
| `quality.zig`       | EMA frame-time hysteresis controller switching between `.full` and `.interactive` tiers.     |
| `readback_plan.zig` | Sub-rect GPU readback planning, 4-byte RGB24 width alignment, and compute offload selection. |
| `render_key.zig`    | Deterministic `UiRenderKey` hashing across infobar, image, overlay, and palette states.      |

`input.zig` unifies legacy VT shifted characters (`'E'`, `':'`, `'?'`, `'<'`, `'>'`, `'+'`) with Kitty CSI-u reports and `base_layout_codepoint` fallbacks. In viewer mode it intercepts `f` (file search), `V` (infobar cycle), and `Ctrl+C` (`.terminate`). When Kitty key-release reporting is active, it tracks simultaneous directional holds in `DirectionFlags`.

`canvas.zig` maps `vaxis.Winsize` and `InfobarPosition` to `ViewportLayout`. It falls back to `termgfx.default_cell_px` when pixel metrics are missing and hides the infobar on 1-row terminals. `blitHalfblocksToCells` never puts `.default` on the foreground of a block glyph.

`ImageCellCrop` computes cell-snapped crops (`cropForRect`), rotated AABBs (`rotatedAabb`), and exact sub-cell readbacks (`visiblePixelSubRect`). `ReadbackSubRect.alignWidthDown4` trims widths down symmetrically by 0 to 3 pixels so RGB24 rows stay 4-byte aligned.

`infobar.zig` and `overlays.zig` sanitize filenames and paths with `sanitizeUtf8`. It uses a 16-byte SIMD printable-ASCII scan to borrow clean strings without copying. Control bytes and invalid UTF-8 bytes become `?`.

`encoder.zig` runs one background worker on `std.Io` with 1-deep latest-wins coalescing (`pending`) and generation-tagged invalidation. It resets a per-job arena up to 8 MiB and reuses two-slot staging and output pools (`recycle_bufs`, `recycle_out_bufs`) to cut steady-state allocation churn. Jobs accept raw RGBA32, GPU-packed RGB24, GPU-filtered PNG scanlines, or GPU-quantized Sixel keys.

`present.zig` manages four presentation backends (`kitty_vaxis`, `kitty_reuse`, `halfblocks`, `post_render`):

- `kitty_vaxis` defers `vx.freeImage` for replaced IDs until after `vx.render` places the new image (`flushPendingKittyFree`), preventing black flashes.
- `kitty_reuse` targets reserved ID `0x7fff_fffe` (`p=1`, `z=-1073741825`). `writeKittyReuseSync` fuses `vaxis` UI diffs with `a=T` or `a=p` inside one DEC 2026 Synchronized Output (`BSU`..`ESU`) block.
- `post_render` wraps pre-UI cells, DECSC/DECRC cursor-positioned Sixel/iTerm2/Kitty-fallback bytes, and optional modal overlay cells in one `BSU`..`ESU` block via `writePostRenderSync`. One-shot SHM/temp-file transfers (`PostRenderDelivery.one_shot_pending`) clean up on discard and switch to `.one_shot_consumed` on `markDelivered`.

`fence.zig` gates presentation on at most one in-flight `CSI 6 n` Cursor Position Report (250 ms local timeout, 900 ms SSH timeout). It auto-disables after 3 consecutive unanswered initial fences. Local Sixel starts disabled because PTY buffer backpressure already throttles writes.

`quality.zig` tracks an EMA (alpha 0.35) of `.full` frame turnaround times. It enters `.interactive` above 18 ms and exits at or below 14 ms. Motion snaps back to `.full` after 140 ms of idle time or immediately on image switch.

`cli.zig` parses terminal viewer flags (`--protocol`, `--compress`, `--infobar`, `-s/--scale`, `--filter`, `--slideshow`, `--[no-]stack-raw-jpeg`, `--[no-]thumb-cache`, `--log-file`, `-h/--help`) using `flagparse.FlagToken`, supporting `--` and `--flag=value` forms.

## Testing

Run the isolated module unit suite with:

```bash
zig build test-tui
```

`tui` has no registered fuzz targets in `build.zig`. Its headless unit suite tests all nine submodules:

- `cli.zig`: all CLI flags, `--` separators, `--flag=value` syntax, error rejection, and allocation-failure safety.
- `input.zig`: Kitty CSI-u, legacy VT, mouse wheel/drag/release, and directional key-hold tracking.
- `canvas.zig`: layout clamping, rotated AABBs, sub-rect pixel trimming, 4-pixel width alignment, and half-block cell blitting.
- `infobar.zig` and `overlays.zig`: 3-section clipping, CJK width handling, UTF-8 sanitization, and palette/details/stats modal rendering.
- `encoder.zig` and `present.zig`: off-thread encoding, coalescing, pool recycling, DEC 2026 sync framing, and one-shot transfer ownership.
- `fence.zig` and `quality.zig`: `CSI 6 n` timeout/disable transitions and adaptive quality hysteresis.
