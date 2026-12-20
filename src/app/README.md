# app

The `app` module implements Peng's runtime engine: top-level application state,
background worker management, event draining, and per-frame update systems.
Windowed, terminal, and headless frontends can drive `app` through the same
unidirectional frame pipeline.

## Purpose and non-goals

`app` coordinates domain state, asynchronous I/O, image decoding, cache
management, IPC command execution, and GPU texture uploads. It bridges pure
data models (`state`, `intents`, `vfs`, `ipc`) with engine and hardware
wrappers (`cache`, `decode`, `gpu`, `input`, `preview`, `thumbencode`, `window`).

`app` intentionally excludes frontend presentation and CLI parsing:

- No GUI layout, draw list generation, or UI view-model assembly.
- No terminal rendering, offscreen readback planning, or terminal UI bindings.
- No command-line argument parsing; callers pass resolved startup options into
  `AppState.InitOptions`.

## Dependencies and boundaries

`build.zig` wires 15 internal modules into `app`:

| Layer               | Modules                                                                             |
| :------------------ | :---------------------------------------------------------------------------------- |
| Pure domain         | `geom`, `intents`, `ipc`, `keymap`, `probe`, `state`, `thumbcache`, `triage`, `vfs` |
| Engine and hardware | `cache`, `decode`, `gpu`, `input`, `preview`, `thumbencode`, `window`               |

`app` never imports GUI layout, terminal frontend, or CLI configuration
packages. Any host loop drives `app` by initializing `AppState`, draining
worker events via `app.drainWorkerEvents`, and stepping
`app.systems.runUpdatePhase` each frame.

Two structural rules keep concurrency and frame ordering predictable:

1. `ViewerState` lives strictly on the main thread with zero mutexes. Workers
   receive plain value copies (paths, `MediaEntry` clones, atomic epoch
   pointers) and push `BackgroundEvent` values into `WorkerManager.event_queue`.
   Only `drainWorkerEvents` mutates `AppState` from worker results.
2. Production systems in `src/app/systems/` run sequentially from
   `runUpdatePhase` and do not invoke one another directly. Each system reads
   `FrameContext`, mutates `AppState`, or appends `AppIntent` values for
   `sysExecuteIntents`.

## Main public API

`src/app/root.zig` exports four sub-namespaces (`events`, `state`, `systems`,
`workers`) plus the top-level `drainWorkerEvents` alias. `test_gpu.zig` is
internal to `app` unit tests and is not re-exported.

| Symbol                                                                      | Role                                                                                                                                                                                 |
| :-------------------------------------------------------------------------- | :----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `app.state.AppState`                                                        | Root engine container owning `ViewerState`, `DisplayState`, `GpuState`, `ImageCache`, `WorkerManager`, `UploadStagingBuffer`, `ServerLifecycle`, `ScreenshotMode`, and frame queues. |
| `AppState.initInPlace` / `initHeadless`                                     | Pins `AppState` at its final address before spawning workers, or builds a CPU-only instance for unit tests.                                                                          |
| `AppState.openInitialTarget` / `openPath` / `openPathTarget` / `reloadPath` | Loads a file, CBZ archive, directory, or piped stdin; reuses the warm cache when jumping within the active directory.                                                                |
| `AppState.computeFrameWaitStrategy`                                         | Chooses `.poll`, `.wait_timeout_ms`, or `.wait_indefinite` from motion, cadence, staging decay, slideshow, and server idle timers.                                                   |
| `AppState.hideWindow` / `showAndRaiseWindow`                                | Resets cache, playlist, and UI state when hiding in resident server mode while keeping the GPU device and triage selections warm.                                                    |
| `AppState.snapshotStats` / `snapshotActiveGpuQuad` / `cachedSlotCount`      | Copies live worker atomics, cache usage, active image telemetry, or the active GPU quad into read-only snapshots.                                                                    |
| `app.drainWorkerEvents`                                                     | Drains `workers.event_queue`, validates `SlotBound` and `Generational` envelopes, stages CPU surfaces and metadata, and drops stale events.                                          |
| `app.systems.runUpdatePhase`                                                | Executes Phase 2a and Phase 2b systems in fixed order with `UpdateOptions`, returning `UpdatePhaseTimings` (`intents_ms`, `sync_ms`).                                                |
| `app.systems.FrameContext`                                                  | Per-frame bundle of `*AppState`, `frame_allocator`, optional `FrameInput`, `delta_time_ms`, and `now_ms`.                                                                            |
| `app.workers.WorkerManager`                                                 | Owns `std.Io.Group`, `MpscQueue(BackgroundEvent)`, `EventWaker`, decode concurrency limits, thumbnail write queue, and atomic shutdown flag.                                         |
| `app.workers.spawn*`                                                        | Task entrypoints: `spawnDecode`, `spawnPathScan`, `startAsyncPathScan`, `spawnStdin`, `readPipedStdin`, `spawnPaletteScan`, `spawnPreview`, and `spawnIpcServer`.                    |

## Key internals

### Update pipeline (`src/app/systems/`)

`runUpdatePhase` divides each frame into two timed phases:

Phase 2a (intent ingestion and reduction) runs in this order:

1. `sysSyncWindowVisibility` applies minimize and occlude transitions and
   settles suspended motion.
2. `sysUpdateAnimations` ticks active animation channels and expires transient
   title, snackbar, palette close, and crossfade states.
3. `sysExecuteIpcCommands` parses queued socket commands, replies directly to
   queries (`selections`, `wait_load`, `preview`), and pushes intents.
4. `sysProcessPaletteInput` handles text input, filtering, and item activation
   in the command palette when visible.
5. `sysProcessInput` maps keyboard shortcuts, touch/mouse gestures, and file
   drops into intents.
6. `sysProcessUiInteractions` handles edit-panel sliders and overlay buttons.
7. `sysUpdateViewport` updates pointer drag and cursor-centered scroll zoom.
8. `sysUpdateSlideshow` advances the active slideshow timer.
9. `sysExecuteIntents` reduces every queued `AppIntent` against `AppState`. If
   animations are disabled, `runUpdatePhase` immediately settles transitions
   and discrete pan or zoom taps before Phase 2b.

Phase 2b (hardware and worker sync) runs next:

1. `sysSyncWindow` updates the OS window title and slideshow screensaver
   inhibition.
2. `sysProcessAssetUploads` finalizes completed async GPU copies, uploads the
   active thumbnail, starts the next CPU-to-GPU upload, and decays idle
   oversized staging buffers.
3. `sysUpdateCache` enforces the VRAM budget, evicts unneeded slots, and spawns
   decode workers for the prefetch window. It also triggers RAW+JPEG zoom
   promotion and flushes satisfied `wait_load` IPC barriers.
4. Final settle steps handle suspended windows or test mode, synchronize the
   slideshow clock, and clamp viewport pan to authoritative image bounds.

### Background workers (`src/app/workers/`)

`WorkerManager` spawns decode, directory scan, palette scan, stdin, preview,
thumbnail writer, and directory precache tasks onto `std.Io.Group`. All tasks
increment atomic counters and signal the main loop via `EventWaker` (`.sdl`,
`.callback`, or `.none`).

`spawnIpcServer` runs `ipcServerWorkerTask` on a standalone `std.Thread` rather
than `WorkerManager.group`. Because the accept loop blocks indefinitely, keeping
it outside `active_threads` lets `WorkerManager.isBusy()` return `false` while
idle.

Workers enforce three-tier cooperative cancellation via `CancellationToken`:

1. Process exit (`workers.exiting`).
2. Directory or job generation (`cache.generation`,
   `palette.dir_scan_generation`, `workers.precache_generation`, or
   `workers.preview_generation`), validated on arrival by `Generational(T)`.
3. Per-slot decode epoch (`cache.job_epochs[job_id]`), validated on arrival by
   `SlotBound(T)` so superseded or canceled decodes never overwrite a slot.

Image decode jobs accept two scheduling controls:

- `DecodeMode`: `.full` runs optional Stage-1 thumbnail extraction followed by
  Stage-2 full decode. `.active_fast_scroll` extracts the thumbnail for rapid
  scrubbing. `.speculative_thumb` probes metadata and thumbnails for neighbors.
- `DecodePriority`: `WorkerManager.canSpawnDecode` enforces core-scaled limits
  for `.background`, `.promotion`, and `.foreground` (which adds two burst
  slots up to 12 concurrent decodes).

### Two-phase async GPU staging

`asset_upload.zig` avoids stalling the render thread on large pixel conversions:

1. Main thread calls `gpu.beginAsyncUpload` to map a transfer buffer from
   `AppState.upload_staging`.
2. When the current slide already has a visible texture or an active dissolve,
   or when uploading a neighbor, `AppState.upload_group` runs `stageCopyWorker`
   asynchronously. The worker copies and converts pixels into the mapped buffer,
   sets `upload_stage_done`, and wakes the main loop.
3. On a later frame, `sysProcessAssetUploads` joins `upload_group` and calls
   `gpu.finishAsyncUpload`. It then swaps the GPU texture into `ImageCache`,
   enforces the VRAM budget, and queues an optional Freedesktop thumbnail write.
4. When the active slide has no visible texture and no dissolve is running,
   `finishSyncStagedUpload` completes the copy synchronously to minimize
   time-to-first-pixel.

### File layout

| Path                                                                                                                           | Responsibility                                                                                                                     |
| :----------------------------------------------------------------------------------------------------------------------------- | :--------------------------------------------------------------------------------------------------------------------------------- |
| `src/app/root.zig`                                                                                                             | Module facade re-exporting `events`, `state`, `systems`, `workers`, and `drainWorkerEvents`.                                       |
| `src/app/state.zig`                                                                                                            | `AppState`, `GpuState`, `ServerLifecycle`, `ScreenshotMode`, `AsyncGpuUploadSlot`, wait strategy, and path loading.                |
| `src/app/events.zig`                                                                                                           | `drainWorkerEvents` dispatcher for all `BackgroundEvent` variants.                                                                 |
| `src/app/systems/asset_upload.zig`                                                                                             | GPU asset upload and async staging pipeline using `gpu.Device` and `gpu.ComputePipeline`.                                          |
| `src/app/systems/root.zig`                                                                                                     | `runUpdatePhase` orchestrator and `UpdatePhaseTimings`.                                                                            |
| `src/app/systems/context.zig`                                                                                                  | `FrameContext` value struct passed to every system.                                                                                |
| `src/app/systems/{animation,asset_upload,cache,input,intents,ipc,palette_input,slideshow,ui_interactions,viewport,window}.zig` | The 11 domain update systems executed during Phase 2a and Phase 2b.                                                                |
| `src/app/workers/root.zig`                                                                                                     | Worker module exports and spawn helpers (`spawnPathScan`, `spawnStdin`, `spawnIpcServer`, `readPipedStdin`, `startAsyncPathScan`). |
| `src/app/workers/manager.zig`                                                                                                  | `WorkerManager`, `DecodePriority`, `ThumbWriteJob`, background thumbnail writer, and directory precache worker.                    |
| `src/app/workers/context.zig`                                                                                                  | `CancellationToken`, `EventWaker`, `WakeCallback`, and `header_probe_limit`.                                                       |
| `src/app/workers/events.zig`                                                                                                   | `BackgroundEvent`, `Generational(T)`, `SlotBound(T)`, and event payloads.                                                          |
| `src/app/workers/{decode,decode_payload,decode_raw}.zig`                                                                       | Multi-stage filesystem, CBZ archive, and RAW/RAW+JPEG pair decode pipeline.                                                        |
| `src/app/workers/{ipc_server,palette_scan,path_scan,preview,stdin}.zig`                                                        | Background socket listener, palette navigator scanner, path/archive scanner, IPC preview worker, and stdin reader.                 |

## Testing

Run the module unit suite, optionally narrowed with `-Dtest-filter`:

```bash
zig build test-app
zig build test-app -Dtest-filter=drainWorkerEvents
```

`app` includes Tier 2 integration unit tests across `events.zig`, `state.zig`,
`systems/`, and `workers/`:

- Event draining, `Generational` and `SlotBound` epoch rejection, and
  `DirectoryScanResultPayload` arena handoff.
- `AppState` wait-strategy scheduling, warm-directory reuse in `openPath`,
  rotation sync, `wait_load` readiness, and `hideWindow` cleanup.
- Per-system coverage for intents, IPC commands, input shortcuts, palette
  filtering, animations, slideshow, viewport drag, window sync, cache eviction,
  and two-phase GPU uploads.
- Worker cancellation, decode modes, RAW+JPEG fallback, palette folder counts,
  preview generation cancellation, and IPC listener shutdown.
- Headless GPU tests via `test_gpu.zig`, which automatically return
  `error.SkipZigTest` when no GPU backend is available.
