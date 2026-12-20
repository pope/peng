# Source architecture

Peng organizes its source code into an acyclic graph of 26 Zig modules wired in `build.zig`, plus 7 top-level composition roots in `src/`.
Each module directory contains its own `README.md` covering purpose, boundaries, public API, internals, and test commands.

## Layer overview

Dependencies form a strict downward DAG from composition roots to leaf modules.
Pure foundation and domain packages remain importable from any higher layer without proxy re-exports.
FFI capability wrappers (`sdl`, `deflate`) are fenced strictly behind Layer 2 adapters.

```text
Layer 4: Composition roots (src/*.zig)
  peng (main.zig + viewer.zig), peng-tui, peng-msg, peng-preview,
  peng-precache, peng-test-runner  (zero direct sdl, deflate, or cache)
        │
        ▼
Layer 3: Presentation and orchestration
  app (zero sdl)          ui (zero sdl/gpu/cache)     tui (zero sdl/gpu/app)
        │                        │                           │
        ▼                        ▼                           ▼
Layer 2: Hardware, codec, and OS adapters (ONLY layer importing sdl or deflate)
  decode   codecs   thumbencode   window   input   gpu   cache   preview
        │                                                │
        ▼                                                ▼
Layer 1: Pure domain packages                     Layer 0b: FFI wrappers
  state   config   ipc   palette   termgfx          sdl (sdl_c)
  thumbcache   intents   triage   probe   keymap    deflate (deflate_c)
        │
        ▼
Layer 0a: Pure foundation (importable anywhere)
  flagparse   geom   vfs
```

## Module boundary rules

- Every cross-module import uses a named package from `build.zig` (`@import("geom")`), never a relative file path.
- Only Layer 2 adapters (`codecs`, `decode`, `gpu`, `input`, `preview`, `thumbencode`, `window`) may import `sdl` or `deflate`. No Layer 3 module or Layer 4 composition root imports `sdl` or `deflate`.
- No Layer 4 composition root or `viewer_lib` imports `cache` directly.
- Pure packages in Layers 0a and 1 never import `sdl`. (`termgfx` links libc on non-Windows only for POSIX shared memory.)
- No module imports `app`. `app` never imports `ui`, `tui`, or `config`.
- `ui` never imports `sdl`, `gpu`, or `cache` (zero C libraries, zero shaders). `tui` never imports `sdl`, `gpu`, or `app`.
- C translation units stay private inside their wrapper packages: `sdl_c` inside `src/sdl/`, and `deflate_c` inside `src/deflate/`.
- Modules avoid cross-module proxy re-exports and type aliases.

`tools/lint_agent_artifacts.py` audits `build.zig` automatically to enforce the Layer 2 FFI fencing and Layer 4 `cache` boundary rules.

## Module index

### Layer 0a: Pure foundation

| Module                           | Direct dependencies | Role                                                   | Test command               |
| :------------------------------- | :------------------ | :----------------------------------------------------- | :------------------------- |
| [flagparse](flagparse/README.md) | None                | `--flag=value` splitting and flag classification       | `zig build test-flagparse` |
| [geom](geom/README.md)           | None                | 2D geometry, DPI wrappers, `FRect` `RectCut`, `UvRect` | `zig build test-geom`      |
| [vfs](vfs/README.md)             | None                | Directory scanning, CBZ ZIP seeking, RAW+JPEG pairing  | `zig build test-vfs`       |

### Layer 0b: FFI capability wrappers (Layer 2 only)

| Module                       | Direct dependencies       | Role                                                     | Test command             |
| :--------------------------- | :------------------------ | :------------------------------------------------------- | :----------------------- |
| [deflate](deflate/README.md) | `deflate_c` (non-Windows) | Optional `libdeflate` zlib compression and CRC32 wrapper | `zig build test-deflate` |
| [sdl](sdl/README.md)         | `sdl_c`                   | SDL3, SDL3_ttf, SDL3_image, and `libturbojpeg` C wrapper | `zig build test-sdl`     |

### Layer 1: Pure domain packages

| Module                             | Direct dependencies                                     | Role                                                                                                                    | Test command                |
| :--------------------------------- | :------------------------------------------------------ | :---------------------------------------------------------------------------------------------------------------------- | :-------------------------- |
| [probe](probe/README.md)           | `geom`                                                  | MIME detection, header dimensions, EXIF, RAW preview probing                                                            | `zig build test-probe`      |
| [triage](triage/README.md)         | `vfs`                                                   | Pick/reject flags, 256-bit SIMD view filtering, JSON/TSV export                                                         | `zig build test-triage`     |
| [intents](intents/README.md)       | `geom`, `triage`                                        | `AppIntent` schema, edit specs, key types, unified action registry                                                      | `zig build test-intents`    |
| [thumbcache](thumbcache/README.md) | `geom`, `probe`, `vfs`                                  | Freedesktop MD5/PNG `tEXt` thumbnail cache and precache scheduler                                                       | `zig build test-thumbcache` |
| [termgfx](termgfx/README.md)       | `geom`                                                  | Kitty, iTerm2, Sixel, and Halfblocks encoders, detection, shm transport                                                 | `zig build test-termgfx`    |
| [palette](palette/README.md)       | `fuzzig`, `intents`, `vfs`                              | Unmanaged command palette, fuzzy scoring, directory browser state                                                       | `zig build test-palette`    |
| [ipc](ipc/README.md)               | `flagparse`, `geom`, `intents`, `triage`                | UNIX socket lifecycle, text command parser, JSON response codec                                                         | `zig build test-ipc`        |
| [config](config/README.md)         | `flagparse`, `geom`, `intents`, `termgfx`, `thumbcache` | CLI parsers and help generators for all five binaries (`peng`, `peng-tui`, `peng-msg`, `peng-preview`, `peng-precache`) | `zig build test-config`     |
| [state](state/README.md)           | `geom`, `intents`, `palette`, `triage`, `vfs`           | Clock-free `ViewerState`, `UiState`, animations, viewport, metrics                                                      | `zig build test-state`      |
| [keymap](keymap/README.md)         | `intents`, `state`                                      | Pure shortcut lookup, shared scroll cadence, smooth pan and zoom motion                                                 | `zig build test-keymap`     |

### Layer 2: Engine and hardware adapters

| Module                               | Direct dependencies                                                   | Role                                                                               | Test command                 |
| :----------------------------------- | :-------------------------------------------------------------------- | :--------------------------------------------------------------------------------- | :--------------------------- |
| [input](input/README.md)             | `intents`, `keymap`, `sdl`, `state`, `window`                         | SDL3 event polling, scancode sampling, and wait strategies                         | `zig build test-input`       |
| [cache](cache/README.md)             | `decode`, `geom`, `gpu`, `probe`, `state`, `triage`, `vfs`            | Generational SoA `ImageCache`, residency state machines, VRAM eviction             | `zig build test-cache`       |
| [thumbencode](thumbencode/README.md) | `decode`, `geom`, `probe`, `sdl`, `thumbcache`                        | SDL surface scaling, EXIF rotation, and PNG encoding for Freedesktop thumbnails    | `zig build test-thumbencode` |
| [preview](preview/README.md)         | `geom`, `probe`, `sdl`, `termgfx`, `thumbcache`, `thumbencode`, `vfs` | One-shot terminal and file preview decoding, scaling, and transfer output          | `zig build test-preview`     |
| [codecs](codecs/README.md)           | `deflate`, `sdl`, `termgfx`                                           | Optional `libdeflate` PNG backend and SDL-backed RGBA-to-JPEG codec adapter        | `zig build test-codecs`      |
| [decode](decode/README.md)           | `sdl`                                                                 | `CpuSurface`, format conversion, 16K cap, DCT pad detection, heap arena trim       | `zig build test-decode`      |
| [window](window/README.md)           | `decode`, `geom`, `intents`, `sdl`, `state`                           | `Window`, `DisplayState`, cursor, screensaver, software blitter, wake/signals      | `zig build test-window`      |
| [gpu](gpu/README.md)                 | `decode`, `geom`, `sdl`, `state`, `window`                            | SDL3 GPU pipelines, GLSL shaders, Dual Kawase blur, glyph atlas, uploads, readback | `zig build test-gpu`         |

### Layer 3: Presentation and orchestration

| Module               | Direct dependencies                                                                                                                                        | Role                                                                             | Test command         |
| :------------------- | :--------------------------------------------------------------------------------------------------------------------------------------------------------- | :------------------------------------------------------------------------------- | :------------------- |
| [ui](ui/README.md)   | `geom`, `intents`, `palette`, `probe`, `state`, `triage`, `vfs`                                                                                            | Pure-Zig `RectCut` layouts, `UiViewModel`, `TextMeasurer`, draw-list hashing     | `zig build test-ui`  |
| [tui](tui/README.md) | `geom`, `intents`, `keymap`, `palette`, `state`, `termgfx`, `thumbcache`, `triage`, `vaxis`, `vfs`                                                         | `libvaxis` input adapter, cell layout, infobar, overlays, async frame encoder    | `zig build test-tui` |
| [app](app/README.md) | `cache`, `decode`, `geom`, `gpu`, `input`, `intents`, `ipc`, `keymap`, `preview`, `probe`, `state`, `thumbcache`, `thumbencode`, `triage`, `vfs`, `window` | `AppState`, 3-phase frame update systems, `std.Io.Group` decode and scan workers | `zig build test-app` |

## Composition roots

Top-level files in `src/` wire modules into installable binaries and the optional hot-reload viewer library.
Only `main` (or `viewerUpdate` in `viewer.zig`) is exported from these roots.

| File                       | Artifact           | Direct imports                                                                                    | Role                                                                                                          |
| :------------------------- | :----------------- | :------------------------------------------------------------------------------------------------ | :------------------------------------------------------------------------------------------------------------ |
| `src/viewer.zig`           | `libviewer`        | `app`, `decode`, `geom`, `gpu`, `input`, `state`, `ui`, `window`                                  | GUI frame loop (`updateFrame`, C-ABI `viewerUpdate`); only file joining `app` and `ui` via `buildUiViewModel` |
| `src/main.zig`             | `peng`             | `app`, `config`, `gpu`, `ipc`, `state`, `thumbcache`, `thumbencode`, `window`, (`viewer`)         | GUI host entrypoint, single-instance IPC socket, async software-to-GPU startup, hot-reload loader             |
| `src/tui_main.zig`         | `peng-tui`         | `app`, `codecs`, `config`, `geom`, `gpu`, `intents`, `state`, `termgfx`, `tui`, `vaxis`, `window` | Terminal viewer entrypoint wiring `libvaxis`, headless SDL3 GPU offscreen readback, and `AppState`            |
| `src/msg_main.zig`         | `peng-msg`         | `config`, `flagparse`, `geom`, `ipc`, `termgfx`                                                   | Zero-SDL IPC client CLI, `--spawn` server launch, preview flag rewriting, terminal preview output             |
| `src/preview_main.zig`     | `peng-preview`     | `codecs`, `config`, `preview`, `termgfx`, `thumbcache`                                            | One-shot standalone terminal image preview CLI with no GPU device or IPC server                               |
| `src/precache_main.zig`    | `peng-precache`    | `config`, `thumbcache`, `thumbencode`                                                             | Parallel Freedesktop thumbnail cache pre-warmer with display DPI tier selection                               |
| `src/test_runner_main.zig` | `peng-test-runner` | `decode`, `flagparse`, `ipc`                                                                      | Headless integration harness for IPC scenarios, golden screenshot diffs, CLI tools, and PTY TUI tests         |

## Frame pipeline

Both `peng` and `peng-tui` drive `AppState` through the same unidirectional frame loop:

1. Ingest OS input (`input.pollFrameInput` or `tui.input.InputAccumulator`) and drain events from background workers (`app.drainWorkerEvents`) onto CPU cache state with zero GPU calls.
2. Reduce intents (`app.systems.runUpdatePhase` Phase 2a) and sync window state, GPU uploads, and cache workers (Phase 2b).
3. Render a read-only frame snapshot: `viewer.zig` builds `UiViewModel` for `ui.layout.buildFrame` and submits the resulting `state.draw_list.UiDrawList` through `gpu.pass.executeFrame` (`gpu.ui_packet.buildRenderPacket`), while `tui_main.zig` runs `gpu.pass.executeOffscreenTermReadback` and presents cells through `tui` and `vaxis`.

For deep details on each phase, see [app/README.md](app/README.md), [ui/README.md](ui/README.md), [gpu/README.md](gpu/README.md), and [tui/README.md](tui/README.md).
