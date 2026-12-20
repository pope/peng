# input

SDL3 event ingestion, wait-strategy selection, shortcut resolution, and continuous keyboard pan/zoom motion controllers. It bridges SDL window and peripheral events into Peng's pure `state.FrameInput` snapshot and maps normalized keys to `intents.AppIntent`.

## Purpose and non-goals

The `input` module sits at the front of the GUI frame loop and handles both SDL polling and keyboard motion kinematics. It owns:

- Pumping or waiting on SDL3 events (`pollFrameInput`, `processSdlEvent`, `selectEventWaitStrategy`). It translates keys, modifiers, scroll wheels, file drops, text input, and touch gestures into `state.FrameInput`.
- Sampling held directional and zoom scancodes directly from SDL keyboard state (`sampleHeldDirections`, `sampleHeldZoom`).
- Translating normalized `intents.Key` and `KeyModifiers` into `intents.AppIntent` using `intents.actions.flat_shortcuts` (`mapKeyToAction`).
- Computing frame-rate-independent smooth pan and log-space zoom deltas from held keys and single-frame taps (`updateDirectionalPan`, `updateZoomMotion`).

It intentionally excludes terminal input, pointer hit-testing, UI drag gestures, and intent execution.

## Dependencies and boundaries

In `build.zig`, `input` depends on three internal modules and transitively pulls SDL3 through `sdl`:

- Internal dependencies: `intents` (`AppIntent`, `Key`, `KeyModifiers`, `actions.flat_shortcuts`), `sdl` (`Event`, `Window`, `events`, `keys`, `mouse`), and `state` (`FrameInput`, `PanController`, `ZoomController`, `TouchTracker`, and timing/flag types).
- External dependencies: SDL3 via `sdl` (used only in `polling.zig`; `key_mapping.zig` has zero SDL imports).

`pollFrameInput` must run on the main thread that owns the SDL event pump. All functions in `key_mapping.zig` and `selectEventWaitStrategy` are pure and thread-safe.

## Main public API

`src/input/root.zig` exports `key_mapping` and `polling` and re-exports selected symbols at the package root:

| Symbol                                                                                                | Role and lifetime contract                                                                                                                                                                                                            |
| :---------------------------------------------------------------------------------------------------- | :------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `pollFrameInput`                                                                                      | Pumps or waits on SDL events, samples held scancodes and pointer buttons, and returns a `state.FrameInput`. `keys_pressed`, `text_input`, and `dropped_path` are allocated from `frame_allocator` (intended to be a per-frame arena). |
| `EventWaitStrategy`, `selectEventWaitStrategy`                                                        | Chooses `.poll` (non-blocking), `.wait_timeout_ms` (`8 ms` while busy, or `@max(timeout, 1)`), or `.wait_indefinite` when idle.                                                                                                       |
| `processSdlEvent`, `FrameInputState`                                                                  | Accumulates one `sdl.Event` into per-frame input state; concatenates multiple `text_input` events in the same frame using `frame_allocator`.                                                                                          |
| `mapKeyFromSdl`, `mapModFromSdl`, `sampleHeldDirections`, `sampleHeldZoom`, `computeClampedDeltaTime` | SDL key/modifier translation, scancode polling for arrow/Vim pan and `i`/`o`/`=`/`-` zoom keys, and delta-time clamping (`<= 33.333 ms`).                                                                                             |
| `KeyContext`, `mapKeyToAction`                                                                        | Context-aware shortcut lookup returning `?intents.AppIntent` (maps arrows and `h`/`j`/`k`/`l` to `.pan_by` in `.viewer_zoomed`, then scans `flat_shortcuts`).                                                                         |
| `key_mapping.updateDirectionalPan`, `PanDelta`                                                        | Steps `state.PanController` using a precomputed 16-entry normalized `direction_unit_lut`, returning per-frame pixel deltas (`?PanDelta`).                                                                                             |
| `key_mapping.updateZoomMotion`, `ZoomDelta`                                                           | Steps `state.ZoomController` in log space (`ln Z`), clamping via `state.clampZoomFactor` and returning multiplicative ratios (`?ZoomDelta`).                                                                                          |
| `key_mapping.isDirectionalKey`, `key_mapping.isZoomKey`                                               | Classifies keys handled by the continuous pan and zoom controllers so callers can skip duplicate discrete shortcut dispatch.                                                                                                          |

## Key internals

The module is organized into two implementation files under `src/input/`:

- `polling.zig`: owns all SDL event draining, scancode sampling, touch pinch math, wait timing, and `FrameInput` construction.
- `key_mapping.zig`: owns pure shortcut lookup, the 16-entry `direction_unit_lut` (with `1 / sqrt(2)` diagonal normalization verified at `comptime`), and the smooth pan/zoom state machines.

Concrete invariants in the implementation:

- Quit priority never downgrades: `window_close_requested` sets `.window_close` only from `.none`, while `SDL_EVENT_QUIT` or `sdl.events.consumeTerminateSignal()` sets `.terminate` unconditionally.
- `pollFrameInput` measures blocking wait sleep via `std.Io.Clock.awake` and subtracts it using `state.activeDurationMs` so `poll_cpu_ms` reflects active polling cost, not idle sleep.
- `computeClampedDeltaTime` caps frame delta time at `33.333 ms` (and guards against clock rollback) so waking from indefinite idle sleep never causes simulation jumps.
- Mouse wheel scrolling scales deltas by `mouse_wheel_scroll_multiplier` (`6.0`) and flips axis signs between traditional scroll wheels and `SDL_MOUSEWHEEL_FLIPPED` trackpads.
- Multi-finger touch pinch tracks up to 8 fingers in `state.TouchTracker` and accumulates relative distance changes across `finger_motion` events. Dropping below 2 fingers resets `last_dist`.
- `updateDirectionalPan` and `updateZoomMotion` reject non-finite or non-positive `dt_ms` and clamp `dt_ms` to `50 ms`. Both honor `suppressed_held` masks, cancel opposing keys, and clear stale taps on non-overlapping reversals.

## Testing

`input` runs as part of `zig build test-unit` (there is no standalone `test-input` step in `build.zig`). Filter its tests by name:

```bash
zig build test-unit -Dtest-filter=mapKey -Dtest-filter=updateDirectionalPan -Dtest-filter=updateZoomMotion -Dtest-filter=processSdlEvent -Dtest-filter=sampleHeld -Dtest-filter=selectEventWaitStrategy -Dtest-filter=computeClampedDeltaTime -Dtest-filter=direction_unit_lut
```

The unit tests run headlessly without creating an SDL window and cover:

- `mapKeyToAction` alignment with palette shortcuts and zoomed arrow/Vim panning.
- `direction_unit_lut` cardinal, diagonal, and opposing-key cancellation vectors.
- `updateDirectionalPan` and `updateZoomMotion` constant-speed holds, smooth tap completion after release, orthogonal transitions, direction reversals, `suppressed_held` masking, zoom bound clamping, and `NaN`/`Inf` `dt_ms` guards.
- `processSdlEvent` quit priority escalation, normal vs flipped wheel axes, multi-event `text_input` concatenation, minimize/occlusion transitions, `drop_file`, and multi-finger pinch gestures.
- `mapKeyFromSdl`, `mapModFromSdl`, `sampleHeldDirections`, `sampleHeldZoom`, `computeClampedDeltaTime`, and `selectEventWaitStrategy`.
