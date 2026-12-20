---
name: zig-gui-practices
description: >-
  Procedural recipes and mathematical references for Peng's immediate-mode
  RectCut UI, HiDPI/zoom math, SDL3 GPU rendering (glyph atlas, RGB24 compute
  unpack, Dual Kawase blur), EXIF/RAW progressive streaming, VRAM/staging
  budgets, and GLSL shaders. Use when modifying UI layout, viewport transforms,
  image probing/caching, or GPU pipelines/shaders. Don't use for animation
  timing or spring curves (use zig-gui-animations), pure CLI/IPC parsing, or
  terminal protocol encoding.
---

# Zig GUI & Graphics Reference Index

For module architecture, dependency boundaries, file layouts, and public APIs,
see [`src/README.md`](../../../src/README.md) and each `src/<mod>/README.md`.
Read only the specific recipe file needed for your current task:

- **[Systems Architecture & Execution Patterns](references/systems-architecture.md)**:
  Frame arena LIFO rewinding & `UiDrawList` string lifetimes, `SlotBound`
  `swapRemove` safety, Phase 3 timing subtraction, branchless `Orientation`
  `enum(u2)` math, SIMD backward underflow guards, advance-aware snackbar rules,
  nested intent/palette patterns, and software-first overlapped boot.
- **[Layout, DPI Scaling & Centering Math](references/dpi-layout-math.md)**:
  `LogicalDims`/`PhysicalDims`/`DpiScale` conversions, analytic SDF UI quads &
  optical pill centering, zoom-to-cursor anchor math (`zoomAtPoint`),
  Wayland/touchscreen pinch math, `InteractionState` `FRect` hit-testing,
  right-cut badge truncation, and normalized color alpha invariants.
- **[SDL3 GPU Rendering Workflows](references/sdl3-gpu-rendering.md)**:
  `R8_UNORM` glyph atlas gutter & `SDL3_ttf` fallback teardown rules,
  `unpack_rgb.comp.glsl` dispatch & Metal bindings, 3-pass 2-level Dual Kawase
  blur & `BaseSceneHash` post-submit caching, Vulkan `Device.reclaimMemory()`
  3-step flush sequence, and SIMD vector alignment.
- **[VRAM Budgeting, EXIF/RAW Parsing & Throttling](references/vram-preloading.md)**:
  VRAM mipmap budgeting, `malloc_trim(0)` contention guards, staging decay
  thresholds, EXIF/TIFF & camera RAW format quirks table, 4-tier RAW+JPEG
  promotion math, `ScrollCadence` & `DecodePriority` core scaling, cooperative
  `CancellationToken` worker pruning, and 8px DCT thumbnail crop detection.
- **[GPU Shader Optimization Recipes](references/shader-optimization.md)**:
  Horner's method, branchless vs dynamically uniform GLSL branching,
  negative-lobe resampling invariants, 7-filter resampling suite (Nearest,
  Bilinear, AA-Nearest, Mitchell, Lanczos3, FSR 1.0, Tiny CNN), and the
  13-parameter linear photographic color & bilateral presence pipeline.
