---
trigger: glob
globs: '**/src/app/**, **/src/cache/**, **/src/intents/**, **/src/input/**, **/src/ipc/**, **/src/state/**, **/src/viewer.zig, **/src/main.zig, **/src/tui_main.zig, **/src/tui/input.zig, **/src/tui/encoder.zig'
description: >-
  State/view-model isolation, 3-phase frame pipeline invariants, awake clock
  rules, AppIntent dispatch, worker cancellation, and demand-first cache/upload
  gating. Use when editing AppState, update systems, workers, event polling, or
  intent/cache scheduling. Don't use for shaders, UI styling, or CLI parsing.
---

# Concurrency & Application Architecture Rules

*Schemas, system ordering & worker layouts:* [`app`](../../src/app/README.md),
[`state`](../../src/state/README.md), [`cache`](../../src/cache/README.md),
[`input`](../../src/input/README.md), [`intents`](../../src/intents/README.md).

## 1. State & View Model Isolation

- **`ViewerState` Purity**: `ViewerState` (`src/state/viewer_state.zig`) is
  100% main-thread and MUST hold **ZERO** GPU handles, worker pools, `std.Io`,
  mutexes/queues, or stored `std.mem.Allocator` fields (`rotation_map` is
  unmanaged, `PaletteState` takes explicit `allocator` params for non-arena
  collections, and only `navigation` and `palette` own bounded CPU arenas).
- **Read-Only Phase 3 Boundary**: `src/viewer.zig` builds an immutable
  `UiViewModel` via `buildUiViewModel(*const AppState, *const RenderResources, now_ms)`
  between Phase 2 and Phase 3. Phase 3 (`buildFrame` -> `buildRenderPacket` ->
  `executeFrame`) MUST NEVER mutate app state, window state, or intents.

## 2. 3-Phase Frame Pipeline, Clock & Intent Registry

- **Phase 1 — Ingestion (`src/viewer.zig`, `src/app/events.zig`,
  `src/input/polling.zig`)**:
  - Run `drainWorkerEvents(app_state, now_ms)` before
    `computeFrameWaitStrategy`/`pollFrameInput` (forcing `.poll` if events were
    drained) and again after `pollFrameInput` (using `input.now_ms`).
  - `pollFrameInput` samples `std.Io.Clock.awake.now(io)` once for
    `FrameInput.now_ms` and records active CPU time in `FrameInput.poll_cpu_ms`
    via `state.activeDurationMs`, subtracting ONLY blocking OS event-wait sleep
    (`waitEventTimeout`/`waitEvent` when `!pre_wait_terminated`).
  - Drain via O(1) `MpscQueue.drain(io, &event_batch)` and stage CPU surfaces
    onto `ThumbnailState.staged_cpu` / `ResidentAsset.loaded_cpu` /
    `.promoting_gpu` with **zero GPU calls** (disown transferred pointers
    before `defer evt.deinit()`).
- **Phase 2 — Sequential Systems (`src/app/systems/root.zig`)**:
  - Systems accept `ctx: FrameContext` and **MUST NOT** call other systems
    directly (communicate solely via `AppState` or `pending_intents`).
  - `sysExecuteIntents` must `defer self.clearIntents()` right after its empty
    check and `defer self.flushPendingSelectionStreams()`; `sysUpdateCache`
    must `defer state.flushPendingWaitLoadStreams()`.
  - When `ViewerDefaults.animations == .disabled` (e.g. `peng-tui`), settle
    spring/pan/zoom animations in-place at the end of Phase 2a instead of
    branching on `parsed_test_mode`.
  - Complete visible frames in `updateFrame` call
    `app_state.frame_metrics.present.settle(input.now_ms)` before
    `buildUiViewModel` and record phase timings + `swapchain_present_ts`
    (`reset` on `hideWindow`/`.hidden`). Keep `ui.layout.buildFrame`
    clock-free, and exclude `swapchain_wait_ms` from `FrameSample.totalMs()`.
- **Unified `std.Io.Clock.awake` Rule**: Every clock read uses
  `std.Io.Clock.awake.now(io)` (`sdl` wraps zero C timers). Thread logical
  `now_ms: u64` from `updateFrame` through `FrameContext`, `drainWorkerEvents`,
  `buildUiViewModel`, and `openPath`/`reloadPath`; keep `src/state/` and
  `src/ui/` 100% clock-free (`RenderResources.io` supplies `src/gpu/pass.zig`).
- **Intentional Pipeline Trade-Offs (Preserve)**:
  1. *Pre-Render Sync*: `sysProcessAssetUploads` and `sysUpdateCache` run right
     *before* `buildFrame` and `executeFrame` for 0-frame GPU promotion lag.
  2. *Data-Plane vs Control-Plane*: Only `ipc_command` pushes `AppIntent`s;
     decoded `sdl.Surface` and scan payloads stage onto CPU state in
     `drainWorkerEvents` so `AppIntent` stays pure value data.
  3. *Startup & Discrete Scan Overlap*: Continuous decodes dispatch via
     `sysUpdateCache`, while `openPathInternal`, `loadPaletteDirectory`, and
     IPC `preview`/`precache` launch one-shot workers on transition to hide
     cold-start latency.
- **Intents & Input Isolation**: Enqueue UI, keyboard, and IPC actions as
  `intents.AppIntent` via `pushIntent` rather than mutating state inline;
  declare user capabilities centrally in `src/intents/actions.zig`. Keep
  `src/input/` free of `AppState`, guard shortcuts by context, and strip
  control chars (`< 32`, `127`) from text events.

## 3. Workers, Cancellation & Demand-First Gating

- **Main-Thread GPU Exclusivity & 2-Phase Staging**: Run all SDL GPU calls
  exclusively on the main thread (`sysProcessAssetUploads` and Phase 3).
  Offload only transfer-buffer `memcpy` and `sdl.Surface` teardown to
  `stageCopyWorker` (`upload_group`). Unlock `std.Io.Mutex` via `defer` and
  never re-enter on the same stack.
- **`std.Io.Group` & Daemon Separation**: Spawn cancellable batch jobs via
  `workers.group.async(io, ...)` (never discard futures); run long-lived
  listeners (IPC server) on dedicated `std.Thread.spawn` threads excluded from
  `active_threads`. Call `workers.drainAndQuiesce(io)` **ONLY** in
  `AppState.deinit`. In worker `defer` blocks, `fetchSub` `active_threads`
  *before* `workers.wakeMainThread()`. Check
  `err == error.Canceled or cancel.isCanceled()` before `catch` fallbacks,
  before intermediate events, and after C decoders.
- **Worker Isolation & 3-Tier Epoch Cancellation**: Workers MUST NOT import or
  accept `*AppState` or `*ViewerState`. Wrap results in `SlotBound(T)` or
  `Generational(T)` and check `args.cancelToken()` across `exiting`,
  `cache.generation`, and per-slot `job_epochs`. Spawn all slot decodes via
  `AppState.spawnSlotDecode` (`cache.allocJob()`,
  `has_gpu_device = self.gpu_state.isEnabled()`).
- **Stage-1 Probing, Priority Gating & Upload Pacing**:
  - Keep 100% of header/dimension/EXIF orientation probing off the render
    thread (`reset_rotation` reads `entry.metadata.orientation`; `decodeWorker`
    reads a 256 KiB Stage-1 slice via `openStagedFile` before `readRemaining()`).
  - Treat `.staged_cpu` alongside `.loaded` in `is_active_thumb_ready` and
    `skip_active` to prevent duplicate fast-scroll spawns; gate
    `sysUpdateCache` neighbor prefetches until `cur_id` is ready and dispatch
    via `WorkerManager.canSpawnDecode(priority)`.
  - In `prepareCacheTextures` (`src/app/systems/asset_upload.zig`), finalize
    `pending_gpu_upload`, upload active `ThumbnailState.staged_cpu` first, pace
    full-image uploads at **1 texture/frame** (active first, then closest
    neighbor), transfer `surface` zero-copy to `enqueueDecodedThumbWrite`
    (`max_queued_thumb_writes = 8`, yielding while decodes run), and run
    `upload_staging.maybeShrinkIdle`.
  - Gate 2-stage `paletteScanWorker` results by `dir_scan_generation` and track
    `active_dir_scans` for `isWaitLoadReady`.

*(Deep recipes: [systems-architecture.md](../skills/zig-gui-practices/references/systems-architecture.md),
[vram-preloading.md](../skills/zig-gui-practices/references/vram-preloading.md))*
