---
name: zig-gui-animations
description: >-
  Implementation recipes for Peng's zero-allocation SoA AnimationState,
  critically-damped springs, easing guards, proportional interruption scaling,
  UI alpha modulation, dual-quad image crossfade dissolves, and smooth
  PanController/ZoomController motion. Use when implementing or tuning
  animations, transitions, or continuous motion. Don't use for static UI
  layout, GPU shader pipelines, image probing/caching, or CLI/IPC work.
---

# Zig GUI & GPU Animation Recipes

For `AnimationState`, `PanController`, and `ZoomController` APIs and file
layouts, see [`src/state/README.md`](../../../src/state/README.md) and
[`src/input/README.md`](../../../src/input/README.md).

## 1. SoA Channels & Live Timing Constants (`src/state/animation_state.zig`)

- `AnimationState` packs `CHANNEL_COUNT` (6) channels into flat static arrays
  (guarded by `comptime { std.debug.assert(CHANNEL_COUNT <= 32); }`), using
  `active_mask` / `spring_mask` bitmasks (`@ctz`) for $O(1)$ busy checks in
  `AppState.computeFrameWaitStrategy` alongside `pan_controller.isBusy()` and
  `zoom_controller.isBusy()`.
- **Durations**: `duration_thumb_crossfade_ms` (`120.0`),
  `duration_image_dissolve_ms` (`200.0`),
  `min_slideshow_dissolve_interval_s` (`0.5`).
- **Spring Frequencies (`omega`, rad/s)**: `spring_omega_palette` (`28.0`),
  `spring_omega_edit_panel` (`24.0`), `spring_omega_title_overlay` (`26.0`),
  `spring_omega_snackbar` (`26.0`).

______________________________________________________________________

## 2. Critically-Damped Springs, Easing Guards & Proportional Interruption

- **Analytical Critically-Damped Spring (`startSpring`)**: Interactive UI
  chrome (`palette_reveal`, `edit_panel`, `title_overlay`, `snackbar`) uses
  velocity-preserving springs so mid-flight reversals stay $C^1$-continuous:
  $$c_2 = v_0 + \\omega x_0, \\quad
  x\_{\\text{next}} = (x_0 + c_2 \\Delta t) e^{-\\omega \\Delta t}, \\quad
  v\_{\\text{next}} = (c_2 - \\omega (x_0 + c_2 \\Delta t)) e^{-\\omega \\Delta t}$$
  Settle when $|x\_{\\text{next}}| < 0.002$ and $|v\_{\\text{next}}| < 0.01$.
- **NaN & Clamp Guard**: For timed easing channels (`start`), guard normalized
  $t = \\text{elapsed} / \\text{duration}$ with
  `if (std.math.isNan(t)) return 0.0;` and `std.math.clamp(t, 0.0, 1.0)`.
- **Proportional Reversal**: When reversing a non-spring timed scalar channel
  mid-open, scale close duration by current progress `p` with a `30ms` floor
  (`@max(base_close_ms * progress, 30.0)`).

______________________________________________________________________

## 3. UI Opacity, Glyph Modulation & Modal Dismissal

- **Immediate-Mode Alpha**: Scale colors explicitly via
  `theme.withAlpha(color, progress)` (`progress == 1.0` is an exact identity for
  golden screenshot parity).
- **Atlas & Modal References**: For `R8_UNORM` coverage atlas modulation and
  `isAcceptingInput()` modal close decoupling, follow
  [`04_ui_rendering_and_performance.md`](../../rules/04_ui_rendering_and_performance.md)
  §1 & §3 and
  [`sdl3-gpu-rendering.md`](../zig-gui-practices/references/sdl3-gpu-rendering.md) §1.

______________________________________________________________________

## 4. Dual-Quad Image Crossfade Dissolves

Proportional retargeting is an anti-pattern for image dissolves (causing 3-quad
mud or luminance pops). Use **snap-and-cut** when `< 200ms`
(`ScrollCadence.shouldBypassCrossfade`) or interrupting an active dissolve, and
require outgoing `.loaded_gpu` residency.

- **Outgoing quad (back layer, $z = 0$)**: $A\_{\\text{prev}} = 1.0 - p^2$
  (quadratic falloff preserves perceived luminance), sized from unrotated source
  dims $\\times Z\_{\\text{prev}}$ (`dst_w = sw * prev_zoom`,
  `dst_h = sh * prev_zoom`) anchored at viewport center + `prev_pan`.
- **Incoming quad (front layer, $z = 1$)**: $A\_{\\text{cur}} = p$, seeded on
  navigation via `updateCurrentRotation()` -> `ZoomFactor.init(getBaseScale())`
  for Frame-1 aspect stability.
- **Settled ($p \\ge 0.999$)**: `image_transition = .none`, single quad at
  $A = 1.0$. Never run `thumb_crossfade` while `image_transition != .none`.

______________________________________________________________________

## 5. Smooth Motion Controllers (`PanController`, `ZoomController`)

Ticked via `src/input/key_mapping.zig` for OS-repeat-independent motion:

- **Packed Bitfields**: `DirectionFlags` (`packed struct(u4)`) indexes the
  16-entry compile-time `direction_unit_lut` (`src/input/key_mapping.zig`) via
  `@backingInt` ($\\frac{1}{\\sqrt{2}}$ diagonals + opposite-key cancellation);
  `ZoomFlags` (`packed struct(u2)`) cancels simultaneous `in` + `out`.
- **`PanController`**: Defaults `glide_speed = 800.0` px/s,
  `tap_distance = 30.0` px (`tap_epsilon_px = 0.001`), scaled dynamically by
  `PanMetrics.fromViewport` ($\\sqrt{w}\\sqrt{h}$ + smoothstep over
  `overflow_ratio` $\\in [1.0, 3.0]$).
- **`ZoomController`**: `glide_rate = 1.5`
  ($\\text{zoom} \\cdot e^{\\pm 1.5 dt}$), `tap_step_ratio = 1.25`
  (`tap_log_distance = 0.22314355`), `ZoomDirection` (`.in`, `.out`),
  `ZoomPhase` (`.idle` | `.tap: ActiveZoomTap`).
- Call `suppress(held)` on modal open or UI chrome clicks until keys release.
