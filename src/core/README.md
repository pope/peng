# core

Shared preview rendering and SDL adapters for Freedesktop thumbnails. This module supplies reusable building blocks for worker threads and standalone headless tools.

## Purpose and non-goals

`core` groups media helpers that require SDL and do not belong in pure data packages.

What this module owns:

- End-to-end headless preview decoding, scaling, EXIF rotation, and Kitty/file output (`preview.zig`).
- SDL surface adapters for reading, scaling, rotating, and encoding Freedesktop cached PNG thumbnails (`thumbcache.zig`).

What this module excludes:

- Application state, frame update pipelines, worker thread pools, and UI layouts.
- GPU command buffers, render passes, and shaders.
- Pure Freedesktop URI hashing, PNG `tEXt` chunk parsing, and precache traversal (handled by downward dependency `thumbcache`).
- Terminal protocol escape-sequence encoding and cell geometry (handled by downward dependency `termgfx`).

## Dependencies and boundaries

`build.zig` declares six internal dependencies (`geom`, `probe`, `sdl`, `termgfx`, `thumbcache`, `vfs`) and zero direct external packages (C libraries link through `sdl` and `termgfx`). The module stays below the GPU pipeline, application state, and presentation layers.

Internal dependency footprint varies by submodule:

- `thumbcache.zig` uses `geom`, `probe`, `sdl`, `std`, and `thumbcache`.
- `preview.zig` uses `geom`, `probe`, `sdl`, `std`, `termgfx`, `thumbcache`, `vfs`, and `thumbcache.zig`.

Both `preview.zig` and `thumbcache.zig` run safely on background worker threads.

## Main public API

`src/core/root.zig` exports two submodules (`preview`, `thumbcache`).

| Symbol                                                                                                        | Role and ownership                                                                                                                                                                               |
| :------------------------------------------------------------------------------------------------------------ | :----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `preview.PreviewSurface`, `NoCancel`                                                                          | Owns a scaled, EXIF-oriented RGBA32 `sdl.Surface` (`deinit()` destroys it) and exposes `rgbaView()` for terminal encoders. `NoCancel` is a zero-cost cancel token for CLI runs.                  |
| `preview.renderPreviewSurface`                                                                                | Decodes raster files, RAW embedded previews, `.cbz` first entries, or cached thumbnails within `max_dims` and returns an owned `PreviewSurface`.                                                 |
| `preview.renderPreviewEncodedFile`, `renderPreviewRgbaFile`, `renderPreviewToOutputFile`, `writeSurfaceKitty` | Writes rendered previews as JPEG/PNG temp files, atomic output files, or raw RGBA32 Kitty local transfer objects (POSIX SHM or temp files). Caller owns returned paths or `KittyTransferResult`. |
| `thumbcache.loadCachedThumbnail`, `CachedThumbResult`                                                         | Reads and validates a Freedesktop cached PNG via `thumbcache`, returning a decoded owned `sdl.Surface`, matched `ThumbTier`, and optional `source_dims`.                                         |
| `thumbcache.writeThumbnailPng`, `encodeBytesToThumbnailPng`                                                   | Scales, applies orthogonal EXIF rotation, and encodes PNG thumbnails using DCT-scaled JPEG decode when available.                                                                                |
| `thumbcache.scaleAndOrientSurface`, `TransformedSurface`                                                      | Applies optional smooth downscaling, orthogonal rotation, and RGBA32 conversion, tracking ownership so identity calls borrow without copying.                                                    |

## Key internals

`preview.decodePreviewSourceSurface` follows a tiered decode path with cooperative `cancel.isCanceled()` checks before I/O and decoding:

1. `.cbz` archives scan entries and decompress the first image entry.
2. Requests up to 1024 px probe the Freedesktop thumbnail cache first when enabled.
3. Camera RAW files probe headers and walk `raw_probe.selectPreviewCandidates(max_dims)`, keeping an undersized medium candidate as a fallback while trying a larger embedded preview.
4. Standard images up to 200x200 px attempt an embedded EXIF thumbnail before reading the full file (capped at `vfs.max_cbz_entry_bytes`).

Pre-rotation decode caps (`preRotationMaxDims`) swap width and height for 90 and 270 degree EXIF orientations and clamp each axis to 4096 px. Afterward, `scaleAndOrientSurface` performs smooth scaling and orthogonal rotation.

## Testing

Run isolated unit tests with:

```sh
zig build test-core
```

`build.zig` runs `test-core` from the repository root (`needs_cwd = true`) so preview and precache tests can read committed fixtures under `testfiles/images/`.

The suite covers these areas:

- `renderPreviewRgbaFile` and `writeSurfaceKitty` across strided surfaces, temp files, and Linux `/dev/shm`.
- `writeThumbnailPng` and `loadCachedThumbnail` rotation roundtrips with mtime invalidation.
- Parallel precaching via `encodeBytesToThumbnailPng` and `scaleAndOrientSurface` borrow vs owned paths.
