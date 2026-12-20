# state

Pure application domain state, viewport math, SoA animations, interaction hit-testing, snackbar formatting, and frame telemetry for Peng. This module holds viewer data structures without GPU handles, SDL imports, or direct clock reads.

## Purpose and non-goals

`state` models the live viewer session for windowed, terminal, and headless callers that update session state and read frame snapshots.

What this module owns:

- Top-level session state in `ViewerState` and `UiState`, plus startup defaults in `ViewerDefaults`.
- Playlist indexing, triage delegation, slideshow state, and scroll cadence in `NavigationState`.
- Viewport zoom, pan, rotation, photographic edits (`ImageEdits`), and keyboard motion controllers (`PanController`, `ZoomController`).
- View fit, zoom-step, and thumbnail UV crop math in `view_transform`.
- Zero-allocation SoA animations (`AnimationState`) and easing curves (`EasingType`).
- Frame input snapshots (`FrameInput`), floating/docked overlay bounds (`InteractionState`), declarative snackbar formatting (`SnackbarState`), and rolling telemetry (`FrameMetrics`, `PresentTracker`, `ViewerStats`).

What this module excludes:

- SDL windowing, GPU devices, textures, surfaces, and shader execution.
- Image decoding, worker threads, disk I/O, and IPC sockets.
- UI drawing, text layout, and terminal presentation.
- Direct OS clock calls; callers pass explicit `now_ms`, `delta_ms`, or `std.Io.Timestamp` values.

## Dependencies and boundaries

`build.zig` declares five internal dependencies (`geom`, `intents`, `palette`, `triage`, `vfs`) and zero external or C libraries. It imports no SDL, graphics, or windowing libraries.

All `state` structs run on the main thread except `NavigationState.active_file_scans`, an atomic counter shared with directory scanner workers.

## Main public API

`src/state/root.zig` exports all 12 submodules listed under Key internals and re-exports their primary types and constants at the top level.

| Symbol                                                                                                                                          | Role and ownership                                                                                                                                                                                                         |
| :---------------------------------------------------------------------------------------------------------------------------------------------- | :------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `ViewerState`, `ViewerDefaults`, `AnimationMode`                                                                                                | Root session container holding defaults, viewport, navigation, UI state, animations, `rotation_map`, transitions, and controllers. Caller owns heap allocations via `initHeadless(allocator)` and `deinit(allocator)`.     |
| `UiState`                                                                                                                                       | Groups `PaletteState`, `OverlayState`, `SnackbarState`, and `InteractionState`. Initialized and freed with caller's allocator.                                                                                             |
| `NavigationState`, `MediaItem`, `MediaItemSlice`                                                                                                | Owns the SoA `MultiArrayList(MediaItem)` playlist, `TriageMap`, `last_scanned_dir`, and `directory_arena`. Provides `appendEntry`, `posOfId`, `nextIndex`, `prevIndex`, `goToIndex`, triage mutators, and JSON/TSV export. |
| `ViewportParams`, `ZoomFactor`, `ImageEdits`                                                                                                    | Tracks zoom mode, fit preset, scale filter, sanitized zoom (`0.001..100.0`), pan, rotation, and 13 clamped edit parameters. Pure value types.                                                                              |
| `PanController`, `PanMetrics`, `ZoomController`                                                                                                 | Tracks discrete tap animations, held-key glide, and direction suppression for keyboard pan and zoom. Pure value types.                                                                                                     |
| `view_transform` (`computeDrawDims`, `computePresetZoom`, `computeZoomStepTarget`, `computeThumbnailUvCrop`, `isAngle90or270`)                  | Pure geometry helpers mapping physical image dimensions, DPI scale, rotation, and presets into draw bounds, zoom targets, and UV crops.                                                                                    |
| `AnimationState`, `AnimationChannel`, `EasingType`                                                                                              | Fixed-capacity SoA animator supporting timed eased transitions (`start`, `startFrom`) and critically-damped springs (`startSpring`) across 6 channels. Zero heap allocation.                                               |
| `InteractionState`, `FloatingPanelKind`, `EditPanelHit`, `PaletteClickHit`                                                                      | Stores per-frame hit rectangles written by UI layout and queried during input hit-testing and scroll syncing. Zero heap allocation.                                                                                        |
| `SnackbarState`, `findRule`                                                                                                                     | Fixed 64-byte notification buffer, auto-hide phase, and declarative rule lookup mapping `AppIntent` values to formatted text. Zero heap allocation.                                                                        |
| `FrameMetrics`, `PresentTracker`, `RenderStats`, `ViewerStats`                                                                                  | Rolling 60-frame phase timing stats, latched swapchain FPS tracker, and per-frame telemetry snapshot structs. Zero heap allocation.                                                                                        |
| `draw_list` (`UiDrawList`, `UiCommand`, `CommandPayload`, `hasBlurredSurface`)                                                                  | Backend-agnostic immediate-mode draw command buffer with infallible `popScissor()` capacity reservation. Zero heap ownership beyond the caller's `frame_allocator`.                                                        |
| `FrameInput`, `SlideshowMode`, `ScrollCadence`, `ImageTransition`, `DragState`, `OverlayState`, `TextureUploadId`, `TextureHandle`, `FrameHash` | Core frame-loop value types, opaque texture handle, frame hash, and tagged state machines (`types.zig`).                                                                                                                   |

## Key internals

File layout in `src/state/`:

- `root.zig`: module entry point and top-level re-exports.
- `viewer_state.zig` and `ui_state.zig`: composite session containers and `resetToDefaults` / `settleSuspendedMotion` resets.
- `navigation.zig`: playlist storage, `MediaId` indexing, triage wrapper, and directory arena management.
- `viewport.zig`, `view_transform.zig`, and `zoom.zig`: viewport transforms, pan clamping, `PanMetrics`, UV crop math, and leaf zoom types (`ZoomFactor`, `ZoomDirection`).
- `animation_state.zig` and `easing.zig`: static SoA channel arrays and curve evaluators.
- `draw_list.zig`: backend-agnostic `UiDrawList` command buffer and `hasBlurredSurface`.
- `interaction.zig`, `snackbar.zig`, `telemetry.zig`, and `types.zig`: hit-testing, notifications, metrics, and shared value types.

`AnimationState` stores 6 channels (`palette_reveal`, `thumb_crossfade`, `title_overlay`, `snackbar`, `image_crossfade`, `edit_panel`) in parallel fixed arrays indexed by `@backingInt(channel)`. Two `u32` bitmasks (`active_mask` and `spring_mask`) let `tick(delta_ms)` skip idle channels with `@ctz`. Springs integrate an analytical critically-damped solution that keeps velocity across mid-flight reversals and settles once position delta falls below `0.002` and velocity below `0.01`.

`NavigationState.posOfId` avoids O(N) scans for normal sequential playlists. First, it checks `out_of_order_slot` (used when a single-file launch retains `MediaId(1)` mid-directory). Next, it probes `id - first_seq_id` and `delta + 1` in O(1), falling back to an 8-lane `@Vector(8, u32)` SIMD scan on a miss.

`NavigationState.resetDirectoryArena` caps retained arena memory at 256 KiB. `trimExcessCapacity` shrinks `items` whenever capacity exceeds `max(64, len * 2)`.

`ViewportParams.clampPan` matches `isOverflowing` using a 1 px tolerance so fitted images lock to `+0.0` (avoiding `-0.0` sign bits). `PanMetrics.fromViewport` computes tap distance and glide speed from viewport area (`sqrt(w) * sqrt(h)`) and DPI scale. It also applies a smoothstep ramp over `overflowRatio` in `[1.0, 3.0]`.

`ScrollCadence` tracks three states: `.idle`, `.single_step` (35 ms fast-scroll window), and `.brisk_scroll` (200 ms window for rapid repeats). Pair promotion settles after 250 ms. `PresentTracker` skips the first cold-wake interval, bootstraps after 100 ms, and latches FPS over 500 ms windows. It ignores pauses over 150 ms so key-repeat delays do not dilute readings, and settles to `.idle` after 1000 ms.

## Testing

Run the isolated unit and property suite with:

```sh
zig build test-state
```

The test suite covers these areas:

- Easing boundaries, SoA animation channels, and critically-damped spring settling.
- `ViewerState` default resets, suspended-motion settling, and OOM-safe `putRotation`.
- `NavigationState` SIMD ID lookups, u32 wraparound, triage persistence, and arena or capacity trimming.
- `InteractionState` modal capture, hit-testing, and scroll clamping.
- `SnackbarState` formatting, intent rules, `SlideshowMode`, `ScrollCadence`, and `PresentTracker` cadence latching.
- `UiDrawList` command accumulation, infallible `popScissor()`, and blur surface detection (`draw_list.zig`).
- `ViewportParams` pan clamping, zoom anchoring, `PanMetrics`, and `view_transform` geometry.

Two deterministic PRNG property tests run inside `test-state`, and two fuzz targets are registered in `build.zig` under `zig build fuzz --fuzz=10K`:

- `fuzz state view_transform invariants`
- `fuzz state viewport zoomAtPoint and clampPan`
