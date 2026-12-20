# sdl

`sdl` is Peng's C-ABI boundary module wrapping SDL3, SDL3_ttf, SDL3_image, optional `libturbojpeg`, and Linux Wayland `wl_shm` cold-start presentation behind typed Zig handles.

## Purpose and non-goals

This module isolates all direct C imports for windowing, OS events, input state, CPU pixel surfaces, TrueType font rendering, and SDL3 GPU command recording. It also owns CPU-side SIMD pixel conversion, resampling, rotation, JPEG/PNG encoding, POSIX signal interception for graceful shutdown, and zero-3D cold-start presentation (`SoftwarePresenter`).

`sdl` does not own application state, UI layout, shader bytecode, render-graph policies, or cache eviction. Callers build those policies on top of the typed handles and surface helpers exported here.

## Dependencies and boundaries

In `build.zig`, `sdl` has zero internal Peng module dependencies. It receives `sdl_options` (`has_turbojpeg = !is_windows`) and a translated C module `sdl_c` built from `<SDL3/SDL.h>`, `<SDL3/SDL_gpu.h>`, `<SDL3_ttf/SDL_ttf.h>`, `<SDL3_image/SDL_image.h>`, and `<turbojpeg.h>` (non-Windows).

Platform linkage rules in `build.zig`:

- Linux and macOS link `sdl3`, `sdl3-ttf`, `sdl3-image`, and `libturbojpeg` dynamically by default. Passing `-Dstatic_sdl=true` links them statically and adds `libcpp` (plus `objc` and Apple frameworks on macOS).
- Windows uses lazy development packages (`sdl3_devel`, `sdl3_ttf_devel`, `sdl3_image_devel`), installs runtime DLLs to `zig-out/bin`, and disables `libturbojpeg`.
- `src/sdl/c.zig` is the sole file importing `sdl_c`; it is not re-exported by `root.zig`.

Threading contract: window, event, and GPU device lifecycle calls follow SDL3 main-thread rules. `Surface` decode, encode, resample, and `reclaimProcessHeap` run safely on background worker threads.

## Main public API

`src/sdl/root.zig` exports six submodules (`events`, `font`, `gpu`, `keys`, `surface`, `window`), flat aliases for common handles and lifecycle functions, and `reclaimProcessHeap()`.

| Area                 | Key symbols                                                                                                                                                                                                                                                                    | Ownership and lifetime                                                                                                                                                       |
| :------------------- | :----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | :--------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Lifecycle and events | `init`, `quit`, `wasInit`, `getError`, `hint`, `mouse`, `Event`, `events.pollEvent`, `events.waitEvent`, `events.waitEventTimeout`, `events.pushUserEvent`, `events.consumeTerminateSignal`                                                                                    | `init` pairs with `quit`. `Event` is a native Zig tagged union; string payloads borrow until the next poll. `hint.get` stays valid until the hint changes or `quit()`.       |
| Window and cursor    | `Window`, `Cursor`, `SystemCursor`, `window_flags`, `SoftwarePresenter`, `enableScreenSaver`, `disableScreenSaver`, `getPrimaryDisplayContentScale`                                                                                                                            | Destroy with `Window.destroy()`, `Cursor.destroy()`, and `SoftwarePresenter.deinit(window)` before GPU claim. `Window` is `extern struct` for the C ABI hot-reload boundary. |
| CPU surfaces         | `Surface`, `PixelFormat`, `surface.ScaleMode`, `surface.DecodedSurface`, `surface.convertRgb24ToRgba32Simd`, `surface.convertBgr24ToRgba32Simd`                                                                                                                                | Free surfaces with `Surface.destroy()`. `encodePngAlloc`, `encodeJpegAlloc`, and `encodePreviewImageAlloc` return allocator-owned byte slices.                               |
| Fonts                | `initTtf`, `quitTtf`, `Font`, `font.Color`                                                                                                                                                                                                                                     | `Font.addFallback` transfers fallback ownership to the parent `Font`; `Font.close()` frees both.                                                                             |
| Input constants      | `keys.Keycode`, `keys.mod`, `keys.scancode`, `keys.getModState`, `keys.getKeyboardState`                                                                                                                                                                                       | Non-owning constants and SDL-owned `[]const bool` keyboard state slices.                                                                                                     |
| GPU wrappers         | `gpu.Device`, `gpu.CommandBuffer`, `gpu.RenderPass`, `gpu.CopyPass`, `gpu.ComputePass`, `gpu.Texture`, `gpu.Buffer`, `gpu.Sampler`, `gpu.Shader`, `gpu.Pipeline`, `gpu.ComputePipeline`, `gpu.TransferBuffer`, `gpu.Fence`, `gpu.RetainedBuffer`, `gpu.RetainedTransferBuffer` | Create and release every GPU handle through its owning `gpu.Device`. Handle wrappers expose `id()` and `eql()` for hashing and equality.                                     |
| Heap maintenance     | `reclaimProcessHeap()`                                                                                                                                                                                                                                                         | Calls glibc `malloc_trim(0)` on Linux GNU targets to return freed C decode arena pages to the OS; no-op elsewhere.                                                           |

## Key internals

File layout under `src/sdl/`:

- `root.zig`: public facade, flat re-exports, and `reclaimProcessHeap`.
- `c.zig`: private wrapper importing `sdl_c`.
- `events.zig`: SDL init/quit, hints, mouse state, event queue calls, and POSIX `SIGINT`/`SIGTERM` wrapper.
- `window.zig` and `wayland_shm.zig`: `Window`, `Cursor`, and `SoftwarePresenter` (`wl_shm` double-buffered `memfd` presenter on Wayland, `SDL_WindowSurface` elsewhere).
- `surface.zig` and `resample.zig`: `Surface`, uninitialized aligned and hugepage pixel buffers, and `libturbojpeg` codecs. These files also hold SIMD RGB24/BGR24 expansion, box/bilinear resamplers, 4x4 tiled SIMD rotation, and black-bar/alpha detectors.
- `gpu.zig`: typed enums, create-info descriptors, stack-buffered C conversions, and `Device.reclaimMemory()`.
- `font.zig` and `keys.zig`: `SDL_ttf` font wrapper and keycode/scancode bindings.

Notable invariants and behaviors:

- POSIX signal chaining: `events.init` saves original `SIGINT`/`SIGTERM` dispositions and lets `SDL_Init` install its handlers. It then wraps them to set an atomic termination flag while preserving `errno`. Worker-thread signals forward to the main `pthread`, a second signal restores default termination, and `events.quit` unwinds both layers.
- Zero-3D Wayland startup: `wayland_shm.zig` resolves `libwayland-client.so.0` dynamically via `dlsym`/`dlopen(..., RTLD_NOLOAD)` without extra link dependencies. It presents `XRGB8888` frames while Vulkan initializes on a background thread.
- Large surface allocation and TurboJPEG scaling: on Linux, `Surface.createUninitialized` allocates 2 MiB-aligned `mmap` buffers with `MADV_HUGEPAGE` for buffers `>= 4 MiB`. Smaller or non-Linux buffers use SIMD-aligned `SDL_aligned_alloc`, and a cleanup callback on the SDL property frees either backing during `destroy()`. `loadJpegTurbo` limits DCT downscaling to power-of-two SIMD ratios (`1/1`, `1/2`, `1/4`, `1/8`) and falls back to `SDL_image` for non-JPEG, CMYK, or fatal-error inputs.
- Handle identity: `Window`, `Cursor`, `Surface`, `Font`, and GPU resource handles (`Texture`, `Buffer`, `Sampler`, `Shader`, `Pipeline`, `ComputePipeline`, `TransferBuffer`) provide `id() usize` and `eql()` so callers avoid touching raw `.ptr` fields.
- Fixed stack arrays in `gpu.zig`: pass and pipeline builders copy slice descriptors into stack arrays sized to hardware limits. They reserve 16 slots for vertex, color, and sampler bindings and 4 slots for compute storage bindings, avoiding per-draw heap allocation.

## Testing

Run the isolated module suite with:

```bash
zig build test-sdl
```

The test suite runs without requiring a visible window or GPU device, using synthetic surfaces and committed fixtures (`testfiles/images/000_0_1024x682.jpg`, `testfiles/golden-screenshots/init.png`). The tests cover POSIX signal capture and restoration, hint priority overrides, and Wayland SHM layout overflow guards. Pixel-path tests check SIMD RGB24/BGR24 conversion, box and bilinear resampling against scalar oracles, and 4x4 tiled orthogonal rotation. They also cover transparency and black-row/column detection, Linux 2 MiB THP alignment, TurboJPEG SIMD scale selection, and JPEG/PNG round-trips.
