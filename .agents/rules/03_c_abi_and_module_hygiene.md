---
trigger: glob
globs: '**/src/**/*.zig, **/build.zig'
description: >-
  SDL3 and libdeflate C-ABI encapsulation, hot-reload extern boundaries, IPC
  JSON serialization, public visibility limits, and 3-tier tests. Use when
  adding C bindings, changing module public APIs or build.zig wiring, or
  writing tests. Don't use for pure internal logic or docs-only edits.
---

# C-ABI, Visibility & Test Hygiene Rules

*Boundaries & public surfaces:* [`src`](../../src/README.md),
[`sdl`](../../src/sdl/README.md), [`deflate`](../../src/deflate/README.md),
[`ipc`](../../src/ipc/README.md), [`ui`](../../src/ui/README.md).

## 1. C-ABI Encapsulation & Hot-Reload Boundaries

- **Private C Translation Units & Layer 2 FFI Fencing**: Keep `sdl_c` private
  to `src/sdl/` (via private `src/sdl/c.zig`) and `deflate_c` private to
  `src/deflate/root.zig`. Never import `sdl_c` or `deflate_c` outside their
  wrapper packages. Only Layer 2 adapters (`codecs`, `decode`, `gpu`, `input`,
  `preview`, `thumbencode`, `window`) may import `sdl` or `deflate`; Layer 3
  modules and Layer 4 composition roots must not import `sdl`, `deflate`, or
  `cache` directly (enforced by `tools/lint_agent_artifacts.py`).
- **Native Zig Types**: Wrap C handles and structs in native Zig types
  (`src/geom/` converted at the `src/sdl/` boundary; `pub const FRect = c.SDL_FRect;`
  is forbidden).
- **`extern struct`, Hot-Reload Typing & C Strings**: Declare any handle
  wrapper passed by value across `callconv(.c)` as `extern struct` (e.g.
  `Window`). Retain concrete single-item pointers (`*AppState`, `Window`,
  `?*RenderResources`, `?*SoftwarePresenter`, `*MeasureTextUserData`) across
  `viewerUpdate` (`src/viewer.zig`) instead of erasing to `*anyopaque`. Map
  wrapper enums via `inline for (std.meta.tags(Enum))` helpers, and pass C
  strings as `[:0]const u8` (never `[*c]const u8`, except `(ptr, len)` APIs
  like `TTF_GetStringSize`).

## 2. IPC Serialization & Visibility Discipline

- **Structured JSON IPC (`src/ipc/root.zig`)**: Serialize all IPC responses
  with `std.json.Stringify` and parse client replies via `ipc.parseResponse`,
  never raw string interpolation or prefix matching.
- **Strict Public Surface**:
  - In `src/app/systems/`, only `sysXxx` entry points and `runUpdatePhase` are
    `pub fn`.
  - In `src/ui/`, keep `pub fn` limited to the documented surface in
    [`src/ui/README.md`](../../src/ui/README.md) (top-level renderers,
    `buildRenderPacket`, `hasBlurredSurface`, `edit_panel.renderSlider`,
    `widgets`, `hash.computeDrawListHash`, and `text_utils`/`theme` APIs).
  - In executable roots (`src/*main.zig`), only `pub fn main` is public. Never
    mark declarations `pub` solely for same-file `test` blocks.

## 3. 3-Tier Zig 0.17 Test Architecture

- **No `refAllDecls` in Executable/Hot-Reload Roots**: Never call `refAllDecls`
  or `refAllDeclsRecursive` in `src/main.zig`, `src/tui_main.zig`,
  `src/msg_main.zig`, `src/preview_main.zig`, `src/precache_main.zig`,
  `src/test_runner_main.zig`, or `src/viewer.zig`; wire submodule tests from
  each package's own `root.zig`.
- **No Fake Opaque Pointers**: Never forge non-null C/GPU handle pointers via
  `@ptrFromInt(0x1000)` in tests; use real handles (`sdl.Surface.create`,
  `sdl.gpu.Device.create`) or pure union variants.
- **3-Tier Coverage**:
  1. **Tier 1 (Pure Parsers & Math)**: Self-contained synthetic byte arrays in
     inline `test` blocks (`src/probe/`, `src/vfs/`, `src/geom/`) — never gated
     solely on external files with `catch return`.
  2. **Tier 2 (Subsystem & State Transitions)**: Drive state machines and
     `sysExecuteIntents`/`sysUpdateCache` via public inputs and assert domain
     states.
  3. **Tier 3 (Headless Integration)**: End-to-end workflows, `--server` IPC,
     and golden screenshot parity via `peng-test-runner`.
