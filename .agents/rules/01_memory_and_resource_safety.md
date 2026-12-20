---
trigger: glob
globs: '**/src/**/*.zig'
description: >-
  Memory arenas, errdefer teardown, --server reclamation, tagged unions, weak
  cache keys, binary bounds, and error handling. Use when editing allocation,
  resource lifetimes, cache/worker ownership, or binary/surface parsing. Don't
  use for UI styling, shader math, or docs-only edits.
---

# Memory & Resource Safety Rules

*Module layouts & ownership tables:* [`gpu`](../../src/gpu/README.md),
[`cache`](../../src/cache/README.md), [`state`](../../src/state/README.md),
[`probe`](../../src/probe/README.md).

## 1. Allocators, Arenas & Ownership Lifecycles

- **Per-Frame Arena & LIFO Rewind**: Reset per-frame arenas via
  `arena.reset(.retain_capacity)` and never store arena slices in persistent
  state. Pair scratch `frame_allocator` allocations with
  `defer frame_allocator.free` or `defer list.deinit(frame_allocator)` so
  `ArenaAllocator` rewinds between sequential systems in the same frame.
- **Bounded Session Arenas & Trimming**: Never call unbounded
  `.reset(.retain_capacity)` on session arenas. Use `resetDirectoryArena()`
  (`<= 256 KiB`), `TriageMap.resetArena()` (`<= 64 KiB`), and
  `PaletteState.clearDirItems()` (`dir_items = .empty`, `dir_arena <= 64 KiB`;
  `.free_all` in `shrinkToWarmCapacity()`; O(1) arena transfer in
  `applyLoadedDirectory`). Call `NavigationState.trimExcessCapacity` after
  playlist replacements when `capacity > 2 * len` and `> 64`.
- **Autonomous Worker Arenas**: Allocate `DirectoryScanResultPayload` and
  `PaletteDirLoadedPayload` strings/slices from their embedded `ArenaAllocator`
  for O(1) handoffs and cancellation unwinds (`scanDirectoryThreadSafe` also
  uses a scratch arena).
- **Stack vs. Arena Sizing**: Never put unbounded collections on fixed stack
  arrays `[N]T`; use `std.ArrayList(T)` on `frame_allocator` (keep fixed arrays
  only for hardware/spec bounds like 16 GPU vertex slots or 8 EXIF IFD levels).
  Allocate `>= 4 KiB` path buffers (`max_path_bytes`) on `frame_allocator` in
  per-frame passes; stack buffers are allowed only in discrete non-recursive
  transitions (`beginDirectoryLoad` / `openPathInternal`). Copy shared byte
  slices via `@memcpy` before cross-thread mutation; prefer caller buffers or
  explicit allocators over unowned heap returns.
- **Co-located `errdefer` + `try`**: Pair every fallible heap allocation and
  transient atomic counter increment with an `errdefer` on the next line;
  propagate via `try` instead of manual `catch` free blocks. Free owned
  `String*HashMapUnmanaged` keys via `keyIterator()` before clearing/deinit,
  and `close(io)` every `std.Io.net.Stream`.
- **Pinned Startup, Reverse `deinit` & `--server` Reclamation**:
  - Every resource-owning struct provides `deinit`. `AppGraphicsAndState.init`
    (`src/main.zig`) calls `initSdlCore` first, constructs `self.state`
    in-place at its pinned stack address (never copy `AppState` after spawning
    workers holding interior pointers), and keeps `gpu_state = .deferred` /
    `display = .headless` until all pipelines succeed. `deinit` runs in reverse
    order (CLI args -> `exiting = true` -> IPC server -> workers & `AppState`
    -> `RenderResources` -> GPU/window -> `quitSdlCore`).
  - On `--server` `hideWindow`, release transient textures/buffers/arenas,
    flush Vulkan destroy queues via `sdl.gpu.Device.reclaimMemory()`, and call
    `sdl.reclaimProcessHeap()` (`malloc_trim(0)`, gated on
    `active_decode_threads == 0` or `.hidden`).
  - `UploadStagingBuffer` (`src/gpu/upload.zig`) retains buffers `<= 96 MiB`
    (`warm_staging_cap_bytes`) and decays oversized buffers after `30000 ms`
    (`idle_decay_ms`) via `maybeShrinkIdle` + `decayTimeoutMs`.

## 2. Tagged Unions, Weak Keys & Domain Modeling

- **Safe Tagged Unions (`switch`)**: Access `union(enum)` payloads strictly
  inside `switch` (direct `u.variant` bypasses ReleaseFast checks). Model
  mutually exclusive states via `union(enum)` and validation constructors
  (`PhysicalDims.initPositive`) rather than loose booleans, `0`/`0.0` dimension
  sentinels, interdependent optionals, or optional-surface event multiplexing
  (`dimensions_probed` vs `thumb_decoded`). Keep multi-role containers (e.g.
  TIFF IFD0) as structs, use top-level named payload structs across module
  boundaries, use `packed struct` bitfields (`DirectionFlags`, `ZoomFlags`) for
  orthogonal flags, keep domain enums strongly typed, and use `?T` only for
  genuine absence.
- **Weak Generational Cache Keys**: `ImageCache` uses `swapRemove`,
  invalidating slot addresses. Never pass `*CacheEntry` or slot slices across
  functions, eviction/append calls, or to workers. Pass `ImageCacheKey` by
  value, cancel workers via pinned `job_epochs: [max_decode_jobs]std.atomic.Value(u32)`,
  validate completions via `SlotBound(T).resolve(&state.cache)`, read by value
  with `getEntry(key)`, and scope mutable `get(key)` borrows strictly to
  non-mutating leaf blocks.

## 3. Binary Parsing & Surface Format Safety

- **Zero Full-File RAW/Archive Reads**: Never read large RAW or archive files
  fully into RAM; use `readPositional` and `<count> * <unit>` buffer sizes
  (`[256 * 1024]u8`).
- **64-Bit Saturating Offset Bounds**: Check `offset +| length <= limit` in
  `u64` arithmetic *before* `@intCast`ing to `usize` (never unchecked
  `offset + length` or unsigned `size -| length`, which is `0 <= 0` when
  `offset == 0`).
- **Explicit Surface Pixel Formats**: Never assume non-32-bit `sdl.Surface`
  data is 3-byte RGB24 (indexed, grayscale, and 16-bit formats differ in
  stride). Match `cur_fmt` explicitly: direct copy for `rgba32`/`bgra32`/
  `xrgb8888`, GPU `unpack_rgb.comp.glsl` (or CPU SIMD in headless mode) for
  `rgb24`/`bgr24`, and `convert(rgba32)` fallback.

## 4. Error Handling & Worker Fail-Fast

- Never silence errors with empty `catch {}` / `else |_| {}` or discard SDL
  C-ABI boolean/error returns; log context + `sdl.getError()` via
  `std.log.err`/`warn`.
- Pass strongly typed `*Args` structs to workers (never `?*anyopaque`). On
  uncanceled worker I/O or decode failure: log error, push `.decode_failed` to
  `workers.event_queue`, call `workers.wakeMainThread()`, and `return`
  immediately.
