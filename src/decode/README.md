# decode

`decode` provides the Layer 2 adapter for CPU image surface decoding, pixel format conversion, oversized-dimension capping, DCT padding detection, and C heap arena reclamation.

## Purpose and non-goals

`decode` isolates `sdl.Surface` decoding/preparation and glibc `malloc_trim(0)` heap reclamation from `app`, `cache`, and Layer 4 binaries. It does not manage worker queues, GPU textures, or windowing.

## Dependencies and boundaries

Internal dependencies in `build.zig`: `sdl`.

Boundary invariants:

- Contains zero `app`, `ui`, `tui`, `gpu`, or `cache` imports.
- `CpuSurface` owns its underlying `sdl.Surface`; callers must call `destroy()` or transfer ownership.
- `reclaimProcessHeap()` calls glibc `malloc_trim(0)` on Linux GNU targets and is a no-op elsewhere.

## Main public API

All public symbols live in `src/decode/root.zig`:

| Export                                                       | Role and lifetime                                                                                                          |
| :----------------------------------------------------------- | :------------------------------------------------------------------------------------------------------------------------- |
| `reclaimProcessHeap`                                         | Returns freed C decode arena pages to the OS on Linux GNU targets.                                                         |
| `lastError`                                                  | Returns the current thread's last SDL/decode error message.                                                                |
| `Session`                                                    | Scoped minimal SDL/decode session guard (`init`, `deinit`) for standalone tools.                                           |
| `RgbaImage`, `loadRgbaFileAlloc`, `saveRgbaPng`              | Loads an image file into an owned tightly packed RGBA32 buffer and saves an RGBA32 buffer as a PNG.                        |
| `PixelFormat`                                                | Opaque pixel format enum (`unknown`, `rgba32`, `_`) with `raw()` and `fromRaw()`.                                          |
| `CpuSurface`                                                 | Opaque wrapper around `sdl.Surface` with `loadFromMemory`, `loadFromMemoryCapped`, `loadFile`, and `destroy()`.            |
| `detectThumbnailDctPadding`                                  | Detects 8 px DCT-snapped letterbox or pillarbox bars on `CpuSurface` thumbnails while avoiding dark-scene false positives. |
| `convertAndScaleSurface`, `ConvertResult`, `max_surface_dim` | Converts exotic `CpuSurface` formats to RGBA32 (preserving RGB24/BGR24 for GPU unpack) and caps surfaces at `16384` px.    |

## Testing

Run the isolated module unit suite with:

```bash
zig build test-decode
```

Tests verify `detectThumbnailDctPadding` across matching aspect ratios, invalid dimensions, 8 px letterbox/pillarbox snapping, and dark scenes, as well as `convertAndScaleSurface` format conversion and `16384` px dimension capping.
