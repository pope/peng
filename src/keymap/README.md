# keymap

`keymap` provides pure, zero-SDL shortcut lookup, scroll cadence constants, and smooth pan and zoom motion kinematics shared by input adapters.

## Purpose and non-goals

This module maps normalized keys and modifiers to `intents.AppIntent` values and steps `state.PanController` and `state.ZoomController` at frame-rate-independent speeds. It also exports `wheel_scroll_step` so windowed and terminal input adapters share one scroll cadence.

`keymap` does not poll OS events, translate platform scancodes, allocate heap memory, or mutate application state outside the passed controller pointers.

## Dependencies and boundaries

`build.zig` wires two pure internal modules into `keymap`:

- `intents` (`AppIntent`, `Key`, `KeyModifiers`, `actions.flat_shortcuts`)
- `state` (`DirectionFlags`, `PanController`, `PanMetrics`, `ZoomController`, `ZoomFlags`, `clampZoomFactor`)

`keymap` has zero SDL, C, I/O, or clock dependencies. All functions are pure or mutate only the explicit controller pointer passed by the caller.

## Main public API

| Symbol                             | Role and contract                                                                                                                 |
| :--------------------------------- | :-------------------------------------------------------------------------------------------------------------------------------- |
| `wheel_scroll_step`                | Shared logical scroll step per wheel tick (`6.0`).                                                                                |
| `KeyContext`, `mapKeyToAction`     | Context-aware lookup returning `?intents.AppIntent` (maps arrows and `h`/`j`/`k`/`l` to `.pan_by` when zoomed, then scans table). |
| `updateDirectionalPan`, `PanDelta` | Steps `state.PanController` using a 16-entry `direction_unit_lut`, returning per-frame pixel deltas (`?PanDelta`).                |
| `updateZoomMotion`, `ZoomDelta`    | Steps `state.ZoomController` in log space (`ln Z`), clamping via `state.clampZoomFactor` and returning ratios (`?ZoomDelta`).     |
| `isDirectionalKey`, `isZoomKey`    | Classifies keys handled by the continuous pan and zoom controllers to avoid duplicate discrete shortcut dispatch.                 |

## Key internals

`src/keymap/root.zig` contains the full module and its unit tests.

- `direction_unit_lut` stores precomputed 16-entry directional vectors indexed by `DirectionFlags`. Diagonal vectors normalize by `1 / sqrt(2)`, and opposing keys cancel out.
- `updateDirectionalPan` and `updateZoomMotion` reject non-finite or non-positive `dt_ms` and clamp `dt_ms` to `50 ms`. Both honor `suppressed_held` masks and clear stale taps on non-overlapping reversals.
- `mapKeyToAction` checks zoomed directional panning first, then scans `intents.actions.flat_shortcuts` as the single source of truth.

## Testing

Run the isolated module suite with:

```bash
zig build test-keymap
```

Unit tests cover `mapKeyToAction` alignment with palette shortcuts and `direction_unit_lut` vectors. They also test smooth pan and zoom holds, tap completion, orthogonal transitions, direction reversals, suppression masks, zoom bounds, and invalid `dt_ms` guards.
