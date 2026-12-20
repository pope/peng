# SDL3 GPU Rendering & SIMD Vector Reference

For `RenderResources`, `TextCache`, `UploadStagingBuffer`, `BlurResources`, and
`OffscreenTarget` APIs and file layouts, see
[`src/gpu/README.md`](../../../../src/gpu/README.md) and
[`src/sdl/README.md`](../../../../src/sdl/README.md).

## 1. `R8_UNORM` Glyph Atlas Gutters & `SDL3_ttf` Fallback Teardown

- **Atlas Layout (`src/gpu/text_cache.zig`, `src/gpu/glyph_upload.zig`)**:
  - `1024x1024` `R8_UNORM` atlas reserves a `4x4` opaque (`255`) block at
    `(0, 0)` for coverage-modulated draws (`glyph.frag.glsl`).
  - Pad every rasterized glyph upload with a **1px `0` coverage gutter** on all
    four sides (`alloc_w = ink_w + 2`, `alloc_h = ink_h + 2`) inside
    `ShelfPacker` to prevent bilinear edge bleed or uninitialized VRAM sampling.
  - Cache zero-ink/whitespace glyphs (`metrics.maxx <= metrics.minx or metrics.maxy <= metrics.miny`) with `.bitmap = null` and their horizontal
    `advance` without consuming atlas space or emitting vertices.
  - `executeFrame` opens the shared `CopyPass` and calls
    `text_cache.beginFrameGlyphUploads()` *before* `buildRenderPacket` so
    `getOrRasterizeGlyph` streams directly into that open pass.
- **`SDL3_ttf` Fallback Gotcha (`src/sdl/font.zig`)**:
  `unifont_jp.otf` is attached lazily on the first non-ASCII codepoint
  (`>= 0x80`). Because `TTF_SetFontSize` and `TTF_CloseFont` do NOT resize or
  free attached fallback handles automatically, `sdl.Font.setFontSize` and
  `sdl.Font.close` MUST propagate updates and teardown to `fallback_ptr`.

______________________________________________________________________

## 2. RGB24/BGR24 Compute Unpack (`unpack_rgb.comp.glsl`)

See [`src/gpu/README.md`](../../../../src/gpu/README.md) for the 2-phase async
staging lifecycle (`beginAsyncUpload` -> `stageCopyWorker` ->
`finishAsyncUpload`).

- When `has_gpu_device` is true, workers keep 24-bit `rgb24`/`bgr24` surfaces
  packed at 3 bytes/pixel instead of expanding on the CPU.
- `finishAsyncUpload` uploads packed bytes to the shared storage buffer
  (`cycle = true`) and dispatches `unpack_rgb.comp.glsl` at
  `local_size_x = 16, local_size_y = 16` (`params.is_bgr == 1u` swaps R/B),
  writing `vec4(r, g, b, 1.0)` into the `rgba8` storage texture, then calls
  `cmd_buf.generateMipmapsForTexture(tex)`.
- Compute shaders compile twice (`-DTARGET_MSL` + `--msl-decoration-binding`)
  because SDL3 Metal binds compute uniforms at `[[buffer(0)]]` before storage
  buffers at `[[buffer(1)]]`, opposite of SPIR-V descriptor sets.

______________________________________________________________________

## 3. 3-Pass 2-Level Dual Kawase Backdrop Blur (`src/gpu/pass.zig`)

When `enable_blur` is true and `findBlurSplit` locates `.blurred_surface`
batches with `BlurResources` in `.initialized` (lazily compiled on demand,
transitioning `.initialized` -> `.pipelines_ready` on `releaseTextures` when
hiding in `--server` mode):

1. **Scene Offscreen Render**: Draw `batches[0..split_idx]` into `tex.scene`
   (`w x h`).
2. **Kawase Downsample 1 (`blur_down.frag.glsl`)**: `tex.scene` (`w x h`) ->
   `tex.blur` (`half_dims`, `w/2 x h/2`) via 5-tap half-pixel diagonal offsets.
3. **Kawase Downsample 2 (`blur_down.frag.glsl`)**: `tex.blur` (`w/2 x h/2`)
   -> `tex.blur_down` (`down_dims`, `w/4 x h/4`).
4. **Kawase Upsample (`blur_up.frag.glsl`)**: `tex.blur_down` (`w/4 x h/4`) ->
   `tex.blur` (`half_dims`, `w/2 x h/2`) via 8-tap tent-weighted offsets.
5. **Backdrop Composite**: Blit `tex.scene` to swapchain, then draw
   `batches[split_idx..]` sampling `tex.blur` behind semi-transparent SDF cards.

- **Post-Submit `BaseSceneHash` Caching**: On opaque targets
  (`clear_color.a == 1.0`), a matching `cached_base_hash` skips steps 1–4.
  `executeRenderPass` returns `?PendingBlurCommit` so `cached_base_hash` is
  committed **only after** `cmd_buf.submit()`, fence wait, or readback
  succeeds; resize, format change, `releaseTextures()`, or submit failure
  clears it automatically.

______________________________________________________________________

## 4. Vulkan `Device.reclaimMemory()` 3-Step Flush (`src/sdl/gpu.zig`)

- Model retained GPU buffers via `sdl.gpu.RetainedResource(Handle)`
  (`.unallocated` | `.allocated: .{ .handle, .capacity }`) instead of parallel
  `?Handle` + `usize` fields.
- **Why `SDL_WaitForGPUIdle` Alone Leaks Vulkan Slabs**: In SDL3's Vulkan
  backend (`SDL_gpu_vulkan.c`), `SDL_ReleaseGPU*` queues deferred destroys;
  `SDL_WaitForGPUIdle` destroys `VkImage`/`VkBuffer` objects and sets
  `hasEmptyAllocations = true`, **but does NOT call `vkFreeMemory`**. SDL3 only
  runs `VULKAN_INTERNAL_DeallocateMemory` inside `SDL_SubmitGPUCommandBuffer`.
- Therefore, `Device.reclaimMemory()` (called on `.hidden` in `--server` mode
  after `RenderResources.releaseTransientResources`) MUST execute:
  1. `SDL_WaitForGPUIdle` — performs pending destroys and marks empty slabs.
  2. `acquireCommandBuffer()` -> `submit()` — triggers `vkFreeMemory` on empty
     device-local VRAM and host-visible GTT slabs.
  3. `SDL_WaitForGPUIdle` — retires the empty command buffer so no fences
     remain pending while hidden.

______________________________________________________________________

## 5. SIMD Vector Alignment

Verify slice bounds before `@ptrCast` loads into `@Vector(4, u8)`:

```zig
pub inline fn loadVector4(slice: []const u8, offset: usize) ?@Vector(4, u8) {
    if (offset + 4 > slice.len) return null;
    const ptr: *const [4]u8 = @ptrCast(&slice[offset]);
    return ptr.*;
}
```
