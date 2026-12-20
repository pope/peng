# input

`input` translates SDL3 OS events into Peng's platform-agnostic `state.FrameInput` snapshot and chooses event-loop wait strategies.

## Purpose and non-goals

This module owns the SDL3 input boundary:

- Polling pending OS events, cursor position, and modifier/scancode states into `state.FrameInput` (`pollFrameInput`, `processSdlEvent`).
- Translating SDL3 keycodes and modifier bitmasks into `intents.Key` and `KeyModifiers` (`mapKeyFromSdl`, `mapModFromSdl`).
- Selecting blocking vs polling wait strategies based on active motion and async timeouts (`selectEventWaitStrategy`).

`input` does not perform shortcut lookup, smooth pan/zoom kinematics, UI layout, or state mutation. It reads the shared scroll step from `keymap`.

## Dependencies and boundaries

`build.zig` wires five internal modules into `input`:

- Internal dependencies: `intents` (`Key`, `KeyModifiers`), `keymap` (`wheel_scroll_step`), `sdl` (`Event`, `keys`, `mouse`, `events`), `state` (`DirectionFlags`, `FrameInput`, `QuitRequest`, `TouchTracker`, `ZoomFlags`, `activeDurationMs`, `timestampToMs`), and `window` (`Window`).
- External dependencies: SDL3 via `sdl`.

`pollFrameInput` must run on the main thread that owns the SDL event pump. `selectEventWaitStrategy` is pure and thread-safe.

## Main public API

`src/input/root.zig` exports `polling` and re-exports key symbols at the package root:

| Symbol                               | Role and contract                                                                                                                     |
| :----------------------------------- | :------------------------------------------------------------------------------------------------------------------------------------ |
| `pollFrameInput`                     | Waits or polls SDL events, samples held scancodes and mouse state, and returns `state.FrameInput`. Allocates per-frame data on arena. |
| `processSdlEvent`, `FrameInputState` | Accumulates one `sdl.Event` into per-frame input state; concatenates multiple `text_input` events using `frame_allocator`.            |
| `EventWaitStrategy`                  | Tagged union (`.poll`, `.wait_timeout_ms`, `.wait_indefinite`) returned by `selectEventWaitStrategy`.                                 |
| `mapKeyFromSdl`, `mapModFromSdl`     | Pure SDL3 keycode and modifier mapping to `intents.Key` and `intents.KeyModifiers`.                                                   |

## Key internals

`src/input/polling.zig` owns SDL event translation, scancode sampling, mouse wheel scaling, and touch pinch tracking.

- `pollFrameInput` measures blocking wait sleep via `std.Io.Clock.awake` and subtracts it using `state.activeDurationMs` so `poll_cpu_ms` reflects active polling cost, not idle sleep.
- `computeClampedDeltaTime` caps frame delta time at `33.333 ms` (and guards against clock rollback) so waking from indefinite idle sleep never causes simulation jumps.
- Mouse wheel scrolling scales deltas by `keymap.wheel_scroll_step` (`6.0`) and flips axis signs between traditional scroll wheels and flipped trackpads.
- Multi-finger touch pinch tracks up to 8 fingers in `state.TouchTracker` and accumulates relative distance changes across `finger_motion` events. Dropping below 2 fingers resets `last_dist`.

## Testing

Run the module unit suite, optionally narrowed with `-Dtest-filter`:

```bash
zig build test-input
```

The unit tests run headlessly without creating an SDL window and cover:

- `processSdlEvent` quit priority escalation, normal vs flipped wheel axes, multi-event `text_input` concatenation, minimize/occlusion transitions, `drop_file`, and multi-finger pinch gestures.
- `mapKeyFromSdl`, `mapModFromSdl`, `sampleHeldDirections`, `sampleHeldZoom`, `computeClampedDeltaTime`, and `selectEventWaitStrategy`.
