---
trigger: glob
globs: '**/src/ui/**, **/src/tui/**, **/src/gpu/**, **/src/state/**, **/src/geom/**, **/src/viewer.zig, **/src/main.zig, **/src/tui_main.zig'
description: >-
  RenderPacket and Dual Kawase blur invariants, glyph atlas rules, HiDPI/zoom
  math, frame-wait sleeping, crossfade and progressive aspect stability, and
  shader/test determinism. Use when modifying UI layout, GPU passes, shaders,
  viewport math, or wait logic. Don't use for CLI, VFS, or IPC work.
---

# UI Rendering & Performance Rules

*Pipeline, blur, atlas & coordinate layouts:* [`ui`](../../src/ui/README.md),
[`gpu`](../../src/gpu/README.md), [`geom`](../../src/geom/README.md).

## 1. `RenderPacket`, Glyph Atlas & Scissor Safety

- **2-Pass `RenderPacket` & Blur Cache Invariants**:
  - Open the shared `CopyPass` and call `text_cache.beginFrameGlyphUploads()`
    *before* `buildRenderPacket` so glyph misses upload into the open pass.
  - Pass non-null `gpu.TextureRef` paired with required `state.TextureUploadId`
    across `src/ui/` -> `src/gpu/` without `*anyopaque` erasure or
    `@import("sdl")` in `src/ui/`; `addBatch` must check `texture_upload_id`
    before merging batches.
  - Invalidate `PresentedFrameCache` (`FrameHash`) on
    `releaseTransientResources`, hot-reload, or submit failure; skip swapchain
    acquisition and `frame_metrics.record` on `.skipped`; pass
    `.force_and_record` on `window_needs_present` / `was_hidden`; commit
    `BlurResources.Textures.cached_base_hash` strictly post-submit.
  - Offscreen readbacks (`clear_color.a == 0.0`) must select blend-disabled
    replace pipelines (`image_pipeline_replace` / `blit_pipeline_replace`) so
    semi-transparent pixels preserve straight alpha.
- **Unified `R8_UNORM` Glyph Atlas (`src/gpu/text_cache.zig`)**: Reserve the
  top-left `4x4` opaque coverage (`255`) block at `uv = (0, 0)`
  (`glyph.frag.glsl`); draw rounded/shadowed UI chrome via instanced SDF quads
  (`sdf.frag.glsl`). Key glyphs by `GlyphCacheKey` (scaled by
  `FontMeasurer.dpi_scale`), rasterize to tight ink bounds with a 1px `0`
  gutter, and modulate RGBA via `Vertex.color` (`packRgba255`).
- **Scissor & SIMD Bounds**: Clip scissors to physical bounds, skip draws with
  `scissor.w <= 0` or `scissor.h <= 0`, and check `offset + 4 <= slice.len`
  before SIMD `@ptrCast`.

## 2. HiDPI Coordinates, Universal Zoom & Panning

- **Logical Points vs. Physical Pixels**: Keep UI `RectCut` (`FRect`) and
  overlay drags in logical points (`LogicalDims`, `LogicalPoint`), and
  framebuffers, `ViewportParams.pan_x/y`, `getBaseScale`, and
  `isImageOverflowing` in physical pixels (`PhysicalDims`, `PhysicalPoint`,
  `PositiveDimsU32`). Pass typed wrappers over raw scalars, and scale docked UI
  deductions by `DpiScale` before subtracting from physical dimensions.
- **Zoom Sizing & Overflow Routing**: Never multiply `.fit`/`.fill`
  `computeDrawDims` bounds by `Z_base` a second time; compute manual/outgoing
  transition quads from unrotated source dims `* ZoomFactor` guarded by
  `isFinite(z) and z > 0`. Call `updateCurrentRotation()` *before*
  `ZoomFactor.init(getBaseScale())`. Switch `h/j/k/l`/arrows between navigation
  and panning strictly on `isImageOverflowing()`.

## 3. Event Loop Sleeping, Modal Dismissal & Crossfades

- **Frame Wait Strategy (`AppState.computeFrameWaitStrategy`)**: Return
  `.wait_indefinite` (0% CPU) when `.hidden` or settled idle; `.poll` when
  events were drained or during active `hasVisualMotion` on a visible GPU
  window; `8ms` tick when `hasPendingAsyncWork()` (including
  `pending_gpu_upload.isActive()`) or headless motion is active; and
  `getWaitTimeoutMs` for transient overlays, unpaused
  `SlideshowMode.remainingTimeoutMs`, `ScrollCadence.settleTimeoutMs`,
  `upload_staging.decayTimeoutMs`, and `PresentTracker.settleTimeoutMs`
  (`1000ms` `present_idle_gap_ms`, gated on `stats_panel.visible` so
  `.active` -> `.idle` wakes once without an infinite redraw loop).
- **Modal Input Decoupling & Scroll Containers**: Gate modal input on
  `isAcceptingInput()` (`PaletteLifecycle.open`), render `visibleMode()` with
  `captures_pointer = false` while `.closing`, and call `suppress` on
  `pan_controller`/`zoom_controller` when opening modals or clicking UI chrome.
  Drive scroll containers strictly from wheel deltas (never pointer drag), and
  zero `scroll_delta` during active slider drags.
- **Image Crossfade Invariants**: Snap-and-cut
  (`setImmediate(.image_crossfade, 1.0)`, `image_transition = .none`) when
  `< 200ms` (`shouldBypassCrossfade`) or interrupting an active dissolve.
  Require outgoing `.loaded_gpu` and non-failed target; never run
  `thumb_crossfade` alongside `image_transition` or pair promotion; protect
  `getTransitionPrevIndex()` in `enforceVramBudget`.

## 4. Progressive Aspect Stability & Shader/Test Determinism

- **Dimension Stability**: Exclude raw Bayer CFA/LinearRaw streams from RAW
  probes; keep `full_dims = null` when unknown (never substitute thumbnail
  dims); enforce monotonic area updates (`cand_area > cur_area`); guard
  `.shrink -> .full` with `thumb_only_loading`; sort lists via
  `std.ascii.lessThanIgnoreCase`.
- **Shader & `--test-mode` Invariants (`src/gpu/shaders/image.frag.glsl`)**:
  Bypass sRGB \<-> linear math via `if (ubo.has_adjustments != 0)` when
  `ImageEdits.hasEdits()` is false; clamp `max(..., 0.0)` before `pow(c, 2.4)`;
  use even-symmetric 2nd-order sharpening, explicit LOD/gradients for
  nearest/AA-nearest, and bilinear `Y_ref` for bilateral taps; apply `0.18`
  middle-gray contrast *before* `exp2(brightness * 2.0)`. `--test-mode`
  disables `auto_title`, `snackbar`, and `crossfade`; test blurred overlays via
  `SnackbarTrigger.testing` without mutating viewport zoom.

*(Deep recipes: [sdl3-gpu-rendering.md](../skills/zig-gui-practices/references/sdl3-gpu-rendering.md),
[dpi-layout-math.md](../skills/zig-gui-practices/references/dpi-layout-math.md),
[shader-optimization.md](../skills/zig-gui-practices/references/shader-optimization.md))*
