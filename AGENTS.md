# Peng Agent Guidelines (`AGENTS.md`)

**Peng** is a GPU-accelerated image viewer and photo triage tool written in
**Zig 0.17.0** with **SDL3 GPU** (Vulkan/Metal), licensed under **GNU GPLv3**.

______________________________________________________________________

## 1. Build, Test & Formatting Commands

- `zig build` — Build `peng`, `peng-tui`, `peng-msg`, `peng-preview`, and
  `peng-precache`.
- `zig build test-unit` — Fast unit suite across all 26 modules (`flagparse`,
  `geom`, `probe`, `vfs`, `triage`, `palette`, `sdl`, `deflate`, `codecs`,
  `decode`, `window`, `gpu`, `state`, `cache`, `thumbencode`, `preview`, `app`,
  `ui`, `tui`, `intents`, `config`, `keymap`, `input`, `ipc`, `thumbcache`,
  `termgfx`). Supports `-Dtest-filter=<substr>` (repeatable).
- `zig build test-<mod>` — Isolated module tests (all 26 modules: `flagparse`,
  `geom`, `probe`, `vfs`, `triage`, `palette`, `thumbcache`, `sdl`, `deflate`,
  `codecs`, `decode`, `window`, `termgfx`, `tui`, `cache`, `thumbencode`,
  `preview`, `state`, `gpu`, `ui`, `ipc`, `app`, `intents`, `config`, `keymap`,
  `input`).
  Supports `-Dtest-filter=<substr>`.
- `zig build fuzz --fuzz[=10K]` — Run all registered `std.testing.fuzz`
  (`std.testing.Smith`) targets with LLVM coverage enabled automatically
  (supports `-Dtest-filter=<substr>` to subset targets; use a bounded limit
  like `--fuzz=10K` to run headless without the web UI; single-module
  `zig build test-<mod> -Dllvm=true -Dtest-filter=<substr> --fuzz[=10K]` also
  works). For everyday `test-unit` property coverage, pair fuzz tests with
  deterministic seeded PRNG loops.
- `zig build test-integration` — Headless integration & golden screenshot suite.
- `zig build test` — Full unit + headless integration suite.
- `zig build -Dhot_reload=true` — Verify shared-library (`libviewer`) build
  (and `zig build test-hot-reload -Dhot_reload=true`).
- `zig build shaders` — Compile `src/gpu/shaders/*.glsl` to `.spv` and `.msl`.
- `nix fmt` — Run `treefmt` across the repo (`zig fmt`, `ziglint`,
  `clang-format`, `mdformat`, `nixfmt`, `statix`, `deadnix`, `ruff`); **always
  run after edits** to catch formatting and linting issues.
- `zig fmt --check src/ build.zig` — Verify canonical Zig formatting (read-only).

______________________________________________________________________

## 2. Git Workflow & Repository Hygiene

- **User-Only Staging (Strictly NO `git add`)**:
  - **NEVER** run `git add`, `git rm`, `git restore --staged`, `git reset`,
    `git rebase`, `git push`, `git checkout .`, or `git restore .`.
  - Leave all edits unstaged in the working tree; never unstage or disturb files
    already staged by the user in the index.
- **Explicit Commit Sign-Off**:
  - **NEVER** run `git commit` autonomously, even when all tests pass.
  - Once verified, present a concise conventional commit message, wait for the
    user to stage desired changes and give explicit sign-off, and commit only
    what is staged (`git status`, `git diff`, and `git log` checks encouraged).
- **Test Fixture & Scratch Isolation**:
  - Tests **MUST ONLY** use committed `testfiles/` fixtures (or self-cleaning
    temporary directories / `testfiles/current-run/`). **NEVER** scan `"."` or
    reference personal/untracked paths (`Capture/`, `ThumbTest/`).
  - Never commit scratch or audit scripts into VCS; run inline checks or store
    temporary scripts in `<appDataDir>/brain/<id>/scratch/`.

______________________________________________________________________

## 3. Frame Pipeline & Acyclic Package Boundaries (`src/`)

- **Module Map & Per-Module Docs**:
  - Read [`src/README.md`](src/README.md) for the 26-module layer DAG, direct
    `build.zig` dependencies, and 7 composition roots (`src/*.zig`).
  - Read the relevant `src/<mod>/README.md` before changing a module's public
    API or boundaries, and update it when public APIs, dependencies, or
    invariants change.
- **North-Star Game-Engine Frame Loop (`src/viewer.zig`, `src/app/systems/root.zig`)**:
  - Each frame executes unidirectionally: **1. Ingest** (`pollFrameInput` + O(1)
    `drainWorkerEvents` staging onto CPU state, zero GPU/VRAM calls) $\\to$
    **2a. Reduce Intents** (input/IPC/UI/motion systems push `AppIntent`s reduced
    by `sysExecuteIntents`, zero render-thread disk I/O) $\\to$ **2b. Sync
    Hardware & Workers** (`sysSyncWindow` $\\to$ `sysProcessAssetUploads` $\\to$
    `sysUpdateCache`) $\\to$ **3. Render Snapshot**
    (`buildUiViewModel(*const AppState, *const RenderResources, now_ms)` $\\to$
    `ui.layout.buildFrame` $\\to$ `gpu.pass.executeFrame`, recording next-frame
    hit rects on explicit `*InteractionState`).
  - **Intentional Pipeline Trade-Offs**: Pre-render sync (0-frame lag),
    data-plane CPU staging vs. pure-value `AppIntent`s, and overlapped
    cold-start/discrete scans are detailed in
    [`02_concurrency_and_architecture.md`](.agents/rules/02_concurrency_and_architecture.md).
- **Hard Boundary Rules**:
  - Pure packages (`flagparse`, `geom`, `vfs`, `probe`, `triage`, `intents`,
    `thumbcache`, `termgfx`, `palette`, `ipc`, `config`, `state`, `keymap`) MUST
    NOT import `sdl`.
  - Only Layer 2 adapters (`codecs`, `decode`, `gpu`, `input`, `preview`,
    `thumbencode`, `window`) may import `sdl` or `deflate`. No Layer 3 module or
    Layer 4 composition root may import `sdl`, `deflate`, or `cache` (enforced
    by `tools/lint_agent_artifacts.py`).
  - `ui` MUST NOT import `sdl`, `gpu`, or `cache`; `tui` MUST NOT import `sdl`,
    `gpu`, or `app`; `app` MUST NOT import `ui`, `tui`, or `config`.
  - Pure and engine packages MUST NOT import `app`. Only `src/viewer.zig`
    bridges `app` and `ui`.
  - Keep `sdl_c` private to `src/sdl/` and `deflate_c` private to
    `src/deflate/`.
  - Never import across modules by relative file path (use `@import("<mod>")`),
    and never add cross-module `pub const` proxy re-exports or
    `OldName = NewName` aliases.

______________________________________________________________________

## 4. Zig 0.17 Style, Formatting & Documentation

- **Two-Block Top-of-File Imports**:
  1. Alphabetical `const x = @import("...");` (once per target, never inline
     `.Symbol` destructuring, never mid-file).
  2. Blank line, then alphabetical symbol aliases (`const Foo = x.Foo;`).
- **Zig 0.17 Idioms**:
  - Entrypoints use `pub fn main(init: std.process.Init) !void` threading
    `init.io`, `init.gpa`, `init.minimal.args`, and `init.environ_map` (never
    `std.c.getenv`).
  - Standard streams (`stdout`/`stderr`) **MUST** use `.writerStreaming(io, &b)`
    (never positional `.writer(io, &b)`, which `ESPIPE`s/overwrites offset `0`).
  - Use leading-dot `.empty` / `.init(...)` decl literals, unmanaged containers
    (`std.ArrayList`, `std.MultiArrayList`, `*HashMapUnmanaged`), `@backingInt` /
    `@fromBackingInt` (never `@intFromEnum`/`@enumFromInt` or packed `@bitCast`),
    `@divCeil`, `@splat`, `std.mem.print` / `allocator.print` (never
    `std.fmt.bufPrint`/`allocPrint`), `std.mem.find` / `findScalar` (never
    `std.mem.indexOf*`), and `std.Io.Clock.awake.now(io)` in workers.
- **Exhaustive Pattern Matching & Minimal Visibility**:
  - `switch` on domain enums and tagged unions (`ActivePaletteMode`,
    `PaletteLifecycle`, `PaletteMode`, `PromptKind`, `EditParam`, `AppIntent`,
    `AdjustIntent`, `IpcCommand`, `ZoomPreset`, `TextureScaleMode`,
    `AnimationMode`, `DecodeMode`, `DecodePriority`, `ScrollCadence`,
    `PresentCadence`, `SlideshowMode`, `SlideshowClock`, `PanTap`, `ZoomPhase`,
    `ZoomDirection`, `ResidentAsset`, `InFlightState`, `ThumbnailState`,
    `AsyncGpuUploadSlot`, `ThumbTier`, `DisplayState`, `DragState`,
    `MediaEntry`, `BackgroundEvent`, `InfobarPosition`, `Protocol`,
    `ProtocolMode`, `TransportMode`, `CompressionMode`, `PreviewSize`)
    **MUST** list every variant without `else =>` wildcards or `if (x == .a)` chains. Use `intents.getSpec`
    for `EditParam` metadata.
  - Default declarations to private; delete dead/write-only zombie symbols and
    trivial getter tests.
- **Mandatory `///` Docs & Strict `<= 80`-Column Ceiling**:
  - Place an adjacent `///` doc comment immediately above every `pub const <Name> = struct`
    and `pub fn <name>` (documenting purpose, units/spaces, and ownership).
  - Keep all Zig, GLSL, and C lines `<= 80` columns (except unbreakable comment
    URLs) and indentation `<= ~6` levels. Put trailing commas inside
    nested/multi-field struct and union literals so `zig fmt` expands each
    level onto its own lines and closing braces never stack (`} } },` is
    forbidden):
    ```bash
    git diff | awk '/^\+[^+]/ { if (length($0) > 81) print length($0)-1, $0 }'
    ```

______________________________________________________________________

## 5. Scoped Rules, Skills & Subagents (`.agents/`)

- **Glob-Triggered Rules (`.agents/rules/`)**:
  - [`01_memory_and_resource_safety.md`](.agents/rules/01_memory_and_resource_safety.md)
  - [`02_concurrency_and_architecture.md`](.agents/rules/02_concurrency_and_architecture.md)
  - [`03_c_abi_and_module_hygiene.md`](.agents/rules/03_c_abi_and_module_hygiene.md)
  - [`04_ui_rendering_and_performance.md`](.agents/rules/04_ui_rendering_and_performance.md)
  - [`05_cli_and_ipc_parsing.md`](.agents/rules/05_cli_and_ipc_parsing.md)
  - [`06_module_documentation.md`](.agents/rules/06_module_documentation.md)
- **Procedural Skills (`.agents/skills/`)**:
  - [`zig-gui-practices`](.agents/skills/zig-gui-practices/SKILL.md) &
    [`zig-gui-animations`](.agents/skills/zig-gui-animations/SKILL.md)
- **Custom Subagents (`.agents/agents/`)**:
  - [`zig-reviewer`](.agents/agents/zig-reviewer.md),
    [`task-executor`](.agents/agents/task-executor.md),
    [`agent-artifacts-reviewer`](.agents/agents/agent-artifacts-reviewer.md)
