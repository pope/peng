# cache

Associative image cache, residency state machines, zero-allocation decode job cancellation, VRAM eviction, and worker surface preparation for Peng. This module owns cached CPU surfaces and GPU textures for active and prefetched images.

## Purpose and non-goals

`cache` tracks per-image metadata, in-flight decode or upload jobs, resident thumbnails, and primary GPU textures across directory navigation.

What this module owns:

- Slot residency models (`CacheEntry`, `CacheResident`, `ResidentAsset`, `ThumbnailState`, `InFlightState`, and `CacheMetadata`).
- Structure-of-Arrays associative storage (`ImageCache`) keyed by `(MediaId, generation)`.
- Fixed 16-slot atomic job epoch table (`job_epochs`, `job_alloc_mask`, `JobTicket`) for lock-free decode cancellation.
- Visible-neighbor VRAM budgeting (`enforceVramBudget`) and adaptive prefetch radius capping (`VramPrefetchCap`).
- Worker-side surface helpers: 8 px DCT padding detection (`detectThumbnailDctPadding`) and pixel-format/size preparation (`convertAndScaleSurface`).

What this module excludes:

- Background thread pools, file decoding, and worker queue dispatch.
- GPU texture creation, transfer buffers, and shader passes.
- Directory scanning and playlist ordering (handled by downward dependencies
  `vfs` and `state`).

## Dependencies and boundaries

`build.zig` declares six internal dependencies (`geom`, `probe`, `sdl`, `state`,
`triage`, `vfs`) and zero external packages (C libraries enter through `sdl`).
The module stays below the graphics pipeline, presentation, and application
runtime layers.

Callers must run `ImageCache` mutations on the main thread. Background workers
only read pinned atomic pointers into `generation` and `job_epochs[job_id]` for
cancellation checks, and call the pure surface helpers
(`detectThumbnailDctPadding`, `convertAndScaleSurface`).

## Main public API

| Symbol                                                                                | Role and ownership                                                                                                                                                                                                      |
| :------------------------------------------------------------------------------------ | :---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `ImageCache`                                                                          | SoA cache (`MultiArrayList(CacheSlot)`) owning resident `sdl.Surface` and `sdl.gpu.Texture` handles. Caller calls `clear(dev)` or `deinit(allocator, dev)` to release all GPU and CPU resources and cancel active jobs. |
| `ImageCacheKey`, `CacheSlot`                                                          | Lookup key pairing `MediaId` with cache `generation`. `activeKey(id)` builds a key at the current generation.                                                                                                           |
| `ImageCache.allocJob`, `releaseJob`, `cancelJob`, `cancelAllJobs`, `validateJobEpoch` | Manages the 16-slot `JobTicket` table and atomic epoch counters (`u32`) to reject stale worker completions.                                                                                                             |
| `ImageCache.nextUploadId`                                                             | Main-thread monotonic counter returning non-`.none` `TextureUploadId` stamps to prevent GPU pointer-reuse ABA collisions.                                                                                               |
| `ImageCache.enforceVramBudget`, `getTotalVramBytes`, `getMaxPrefetchDist`             | Tracks primary GPU texture VRAM bytes (default cap 1 GiB) and evicts distant slots first while protecting the current image and `protected_prev_index`.                                                                 |
| `ImageCache.hasUnreadyPrefetchSlots`, `hasPendingCpuUploads`                          | Reports whether the active visible window still needs decodes or CPU-to-GPU uploads.                                                                                                                                    |
| `CacheEntry`, `CacheMetadata`, `CacheResident`                                        | Combines Tier-0 probed metadata, resident assets, and in-flight state. Provides `updateFullDims`, `applyProbedMetadata`, `getAuthoritativeDims`, `isThumbnailOnlyLoading`, and `computeThumbnailUvRect`.                |
| `ResidentAsset`, `CpuAsset`, `GpuTextureComponent`, `PromotingGpuComponent`           | 5-variant primary asset state machine (`.none`, `.loaded_cpu`, `.loaded_gpu`, `.promoting_gpu`, `.failed`). `displayView()` collapses `.loaded_gpu` and `.promoting_gpu` into `.gpu`.                                   |
| `ThumbnailState`, `PendingThumbSurface`                                               | 6-variant thumbnail state machine (`.none`, `.pending`, `.staged_cpu`, `.not_available`, `.unloaded`, `.loaded`) with explicit transition mutators that destroy superseded CPU surfaces.                                |
| `InFlightState`, `QueuedDecode`, `ActiveDecode`, `ActiveUpload`                       | Mutually exclusive job lifecycle (`.idle`, `.queued_decode`, `.decoding`, `.uploading`).                                                                                                                                |
| `detectThumbnailDctPadding`                                                           | Inspects thumbnail edge rows or columns to detect 8 px DCT-snapped letterbox or pillarbox bars while avoiding false positives on dark scenes.                                                                           |
| `convertAndScaleSurface`, `ConvertResult`, `max_surface_dim`                          | Prepares decoded surfaces on workers: preserves RGB24/BGR24 for GPU compute unpack, converts exotic formats to RGBA32, and caps dimensions at 16384 px.                                                                 |

## Key internals

The entire module lives in `src/cache/root.zig`.

`ImageCache` stores slots in a `std.MultiArrayList(CacheSlot)` and resolves keys by linear scan in `getIndex`. Because the active window stays small (typically 5 to 16 entries), scanning contiguous keys stays fast without hash table overhead. Removing a slot via `removeAndDeinit` cancels any active `.decoding` job ticket, swap-removes the entry, and destroys its CPU surfaces and GPU textures.

Two nested epoch mechanisms guard against stale asynchronous work:

- `generation` is an atomic `usize` bumped by `advanceGeneration()` on directory or playlist reloads, invalidating all older keys and canceling all active jobs.
- `job_epochs` is a fixed 16-element array of atomic `u32` values indexed by a `u4` `job_id` allocated from `job_alloc_mask`. Releasing or canceling a job atomically increments its epoch so recycled slots never collide with late worker completions (preventing ABA races).

`ResidentAsset.promoting_gpu` keeps an active GPU texture visible on screen while a higher-resolution CPU surface waits for upload (such as RAW+JPEG promotion). Replacing it via `replaceGpuTexture` or `setResidentAsset` destroys both the old texture and the staged surface.

`CacheEntry.updateFullDims` and `applyProbedMetadata` update `full_dims` monotonically by pixel area so smaller embedded previews never overwrite known sensor or full dimensions. `getAuthoritativeDims` picks the highest-priority dimensions: `raw_metadata` sensor dimensions or `full_dims` (largest area wins), then resident primary asset dimensions, then thumbnail dimensions. For a pre-oriented Freedesktop thumbnail with a 90 or 270 degree orientation, it swaps thumbnail axes. `computeThumbnailUvRect` also compensates rotation angle and aspect crop for pre-oriented thumbnails.

`enforceVramBudget` sums `ingest.memory_size_bytes` across `.loaded_gpu` and `.promoting_gpu` entries (thumbnails are excluded). When total bytes exceed `max_bytes`, it first evicts entries outside `VisibleNeighbors` furthest by `calcCyclicDistance`. If still over budget, it evicts visible neighbors furthest by step distance and shrinks `vram_cap.max_prefetch_dist` to stop re-decode thrashing, while never evicting `neighbors.current` or `protected_prev_index`.

## Testing

Run isolated unit tests with:

```sh
zig build test-cache
```

`build.zig` sets the repository root as working directory (`needs_cwd = true`). GPU-backed tests initialize a local offscreen SDL3 GPU device (`TestGpu`) and return `error.SkipZigTest` if no headless GPU driver is available.

The suite covers these areas:

- VRAM budget eviction, visible-neighbor preference, and protected slide retention.
- Prefetch readiness, pending CPU upload checks, and `nextUploadId` wraparound.
- Job ticket allocation, epoch cancellation, and generation invalidation.
- Monotonic metadata updates, authoritative dimension priority, and pre-oriented thumbnail UV compensation.
- `ResidentAsset` and `ThumbnailState` transitions, DCT letterbox/pillarbox detection, and `convertAndScaleSurface` format handling and 16384 px capping.
