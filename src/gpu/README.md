# gpu

The `gpu` module owns Peng's SDL3 GPU device setup, shader pipelines, texture uploads, glyph atlas rasterization, render pass execution, and offscreen readback.

## Purpose and non-goals

This module manages every GPU resource and command buffer in Peng. It starts SDL3 video and TTF subsystems and compiles graphics and compute pipelines. It uploads decoded CPU surfaces into mipmapped textures and packs UI font glyphs. It also runs Dual Kawase backdrop blur passes and downloads rendered offscreen frames to CPU memory.

This module excludes UI layout trees and draw-list construction. It also excludes image probing, pixel decoding, VRAM cache eviction, application state reduction, and terminal protocol encoding.

## Dependencies and boundaries

Internal dependencies in `build.zig`: `decode`, `geom`, `sdl`, `state`, and `window`.

Embedded compile-time assets: `src/gpu/resources/Roboto-Regular.ttf`, `src/gpu/resources/unifont_jp.otf`, and compiled `.spv` and `.msl` shader binaries in `src/gpu/shaders/`.

Boundary and threading invariants:

- `src/gpu/` imports only `decode`, `geom`, `sdl`, `state`, and `window`, with no layout, decoding, caching, or application-layer dependencies.
- Every SDL3 GPU device, command buffer, and pipeline call runs on the main thread.
- In 2-phase async uploads, `StagedTransferJob` holds only CPU `decode.CpuSurface` handles and a mapped `[]u8` slice. It carries zero GPU handles so worker threads can copy pixels safely off the main thread.

## Main public API

| Export                                                                                                                     | Location                                  | Role and ownership                                                                                                                                                                                                                                      |
| :------------------------------------------------------------------------------------------------------------------------- | :---------------------------------------- | :------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `buildRenderPacket`                                                                                                        | `ui_packet.zig`                           | Pass 1 translator converting pure-Zig `state.draw_list.UiCommand` slices into `RenderPacket` vertices, SDF instances, glyph uploads, and batches.                                                                                                       |
| `RenderResources`                                                                                                          | `graphics.zig`                            | Owns pipelines, sampler, white texture, fonts, `TextCache`, `BlurResources`, `OffscreenTarget`, and double-buffered vertex and transfer buffers. Call `deinit(allocator)` on teardown or `releaseTransientResources(allocator)` when hiding the window. |
| `Device`, `Texture`, `ComputePipeline`, `DeviceOptions`                                                                    | `graphics.zig` (root re-exports)          | Opaque GPU handle wrappers insulating callers from `sdl.gpu.*` types, with `fromSdl`/`toSdl` helpers for Layer 2 internals.                                                                                                                             |
| `testing.TestGpu`                                                                                                          | `test_gpu.zig` (root re-export)           | Headless SDL3 + GPU test fixture (`builtin.is_test`-gated) allocating real `gpu.Texture` handles for unit tests.                                                                                                                                        |
| `initSdlCore`, `quitSdlCore`, `createWindowOnly`, `createGpuDevice`, `createGpuDeviceWithOptions`, `initGpuResources`      | `graphics.zig`                            | Initialize and tear down SDL3, TTF, windows, GPU devices (`gpu.Device`), and `RenderResources` for `.window` or `.headless` targets.                                                                                                                    |
| `executeFrame`                                                                                                             | `pass.zig`                                | Runs one swapchain or headless frame with cache skipping (`FrameCachePolicy`), glyph uploads, optional blur, and optional PNG capture. Returns `FramePassResult`.                                                                                       |
| `executeOffscreenTermReadback`                                                                                             | `pass.zig`                                | Renders a headless frame and downloads pixels via `.rgba`, `.pack_rgb24`, `.png_filter`, or `.sixel_keys`. Caller owns `TermReadbackPayload` and must call `deinit()` before the next readback.                                                         |
| `RenderPacket`, `PacketBuildContext`, `addBatch`, `intersectScissor`, `isScissorInvisible`                                 | `pass.zig`                                | Geometry and batch transport between packet builders and pass execution. Caller frees `RenderPacket` with `deinit`.                                                                                                                                     |
| `UploadStagingBuffer`, `uploadSurfaceToGpu`, `GpuUploadResult`                                                             | `upload.zig` (root re-exports)            | Synchronous surface-to-texture upload with mipmaps and retained staging buffers. Call `reset(dev)` on teardown.                                                                                                                                         |
| `beginAsyncUpload`, `finishAsyncUpload`, `cancelAsyncUpload`, `PreparedGpuUpload`, `StagedTransferJob`, `SurfaceOwnership` | `upload.zig` (root re-exports)            | 2-phase async upload API. Pair every `PreparedGpuUpload` with `finishAsyncUpload` or `cancelAsyncUpload` on the main thread after the worker joins.                                                                                                     |
| `TextureRef`, `BatchItem`, `MaterialType`, `ImageUniforms`, `appendImageCommand`                                           | `render_image.zig` (`TextureRef` at root) | Pairs a non-null `sdl.gpu.Texture` with a monotonic `state.TextureUploadId` and emits transformed image quads.                                                                                                                                          |
| `TextCache`, `FontMeasurer`, `ShelfPacker`, `GlyphCacheKey`, `GlyphCacheValue`                                             | `text_cache.zig`                          | Unified `1024x1024` `R8_UNORM` glyph atlas metadata, ASCII pages, and HiDPI-aware text measurement.                                                                                                                                                     |
| `ensureUiAtlasTexture`, `ensureFontSizePage`, `getOrRasterizeGlyph`                                                        | `glyph_upload.zig`                        | Lazy atlas creation, line height lookup, and tight-cropped glyph uploads into the open frame `CopyPass`.                                                                                                                                                |
| `Vertex`, `UiQuadInstance`, `UiSdfVertUniforms`, `packRgba255`                                                             | `geometry.zig`                            | Vertex and 64-byte instanced SDF quad layouts with compile-time size and offset assertions.                                                                                                                                                             |
| `MappedReadback`, `Rgb24Readback`, `FilteredPngReadback`, `SixelKeysReadback`, `ReadbackRegion`, `PngFilterType`           | `readback.zig`                            | Mapped views borrowing `RenderResources.download_buffer`. Call `deinit()` to unmap before reusing the buffer.                                                                                                                                           |

## Key internals

File layout:

- `root.zig`: Module facade and root re-exports for upload APIs and `TextureRef`.
- `ui_packet.zig`: Pass 1 command-to-`RenderPacket` translator and glyph run emission.
- `graphics.zig`: SDL and GPU startup, `RenderResources`, `BlurResources`, `LazyPipeline`, `OffscreenTarget`, `PresentedFrameCache`, and frame buffer growth.
- `pass.zig`: Command buffer lifecycle, geometry uploads, Dual Kawase blur split, batch execution, and offscreen readback dispatch.
- `upload.zig`: Sync and 2-phase async texture uploads, CPU fallback downscaling, mipmap generation, and staging buffer decay.
- `readback.zig`: Raw texture download, PNG saving, and compute post-processing (`pack_rgb24`, `png_filter`, `sixel_quant`).
- `render_image.zig`: `TextureRef`, 64-byte `ImageUniforms`, and rotated or zoomed image quad emission.
- `text_cache.zig` and `glyph_upload.zig`: Shelf bin-packer, ASCII fast tables, fallback font loading, and R8 glyph rasterization.
- `geometry.zig`: `Vertex`, `UiQuadInstance`, RGBA packing, and NDC conversion.

### Shaders

Twelve GLSL sources live in `src/gpu/shaders/`. Running `zig build shaders` compiles them with `glslangValidator` and `spirv-cross` into `.spv` (Vulkan) and `.msl` (Metal). The stages are `vert`, `image.frag`, `blit.frag`, `glyph.frag`, `sdf.vert`, `sdf.frag`, `blur_down.frag`, `blur_up.frag`, `unpack_rgb.comp`, `pack_rgb24.comp`, `png_filter.comp`, and `sixel_quant.comp`.

The four compute shaders compile twice. SDL3 GPU binds Metal compute uniforms at `[[buffer(0)]]` before storage buffers at `[[buffer(1)]]`, opposite of SPIR-V descriptor sets. Passing `-DTARGET_MSL` and `--msl-decoration-binding` resolves this difference. Heavy graphics and compute pipelines compile lazily through `LazyPipeline` and latch `.failed` on error to prevent retry loops.

### 2-phase staging and upload

`beginAsyncUpload` creates the GPU texture on the main thread. If creation fails, it retries downscaled sizes from 8192 down to 2048. It then maps a `UploadStagingBuffer` slice and returns a pure-CPU `StagedTransferJob`.

On a background thread, the worker copies raw RGB24 or BGR24 bytes for compute unpack. Otherwise, it converts pixels to RGBA32 (using SIMD for RGB24 and BGR24 fallback). `finishAsyncUpload` unmaps the buffer, runs optional `unpack_rgb.comp`, and generates mipmaps.

`UploadStagingBuffer` starts at 4 MiB and grows geometrically. Buffers up to 96 MiB stay warm, while oversized buffers decay after 30 s of idle time (`maybeShrinkIdle`).

### Frame execution and Dual Kawase blur

`executeFrame` checks `FrameCachePolicy` against `PresentedFrameCache` (`FrameHash`) before acquiring a swapchain texture. Unchanged window frames return `.skipped` with zero GPU work. On render, `executeFrame` opens one `CopyPass` for glyph uploads and double-buffered vertex and instance uploads (`Vertex` followed by 64-byte-aligned `UiQuadInstance`).

When `.blurred_surface` batches exist and `BlurResources` is ready, `findBlurSplit` splits batches before the first `.overlay_shadow` or `.blurred_surface` batch. Pass 1 draws base batches into `scene`, and Passes 2a and 2b downsample to half and quarter resolution (`blur_down`). Pass 3 upsamples back to half resolution (`blur_up`), and Pass 4 composites `scene` and foreground batches onto the target. For opaque clears, `BlurResources.Textures.cached_base_hash` (`BaseSceneHash`) caches Passes 1 through 3 post-submit to skip them when only overlays change.

### Unified glyph atlas

A `1024x1024` `R8_UNORM` texture reserves a `4x4` opaque white block at `(0, 0)`. `ShelfPacker` packs tight ink-cropped glyphs below it with a 1 px zero gutter.

Up to 12 `(font_id, font_size)` `FontSizePage` tables serve ASCII lookups in O(1). Non-ASCII codepoints use a hash map and attach embedded `unifont_jp.otf` on first demand. Full atlas resets clear entries and increment `atlas_revision` and `reset_epoch`.

### Offscreen readback

`executeOffscreenTermReadback` clears with transparent alpha (`a = 0.0`) and selects blend-disabled replace pipelines (`image_pipeline_replace`, `blit_pipeline_replace`) so semi-transparent pixels keep straight alpha. Speculative `.pack_rgb24` and `.png_filter` passes check opacity on the GPU and retry in RGBA32 when any pixel has `alpha < 255`. `.sixel_keys` writes 15-bit RGB555 Bayer-dithered keys and a 32,768-bin histogram (`128 KiB`) in one dispatch.

## Testing

Run the unit suite and shader build with:

```bash
zig build test-gpu
zig build shaders
```

`test-gpu` depends on `shaders` and runs from the repository root.

Pure tests cover:

- RGBA packing and NDC math (`geometry.zig`)
- scissor clipping, blur splits, pass timing subtraction, and shoulder-knee tone math (`pass.zig`)
- fallback scale dimensions, VRAM sizing, and staging cooldown math (`upload.zig`)
- shelf packing, `TextCache` pages and resets, and `FontMeasurer` HiDPI and UTF-8 suffix handling (`text_cache.zig`)

Headless GPU tests skip cleanly when no GPU device is available. They cover `BlurResources` transitions, `RenderResources` metrics and transient release, glyph staging cycling, and `UploadStagingBuffer` growth and idle decay. They also check RGB24 and BGR24 compute unpack, `appendImageCommand`, `buildRenderPacket` (`ui_packet.zig`), `OffscreenTarget` readback, and all four `executeOffscreenTermReadback` modes.
