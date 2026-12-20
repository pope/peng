# preview

`preview` decodes raster images, Camera RAW embedded previews, `.cbz` first entries, and cached thumbnails into scaled, EXIF-oriented surfaces for headless terminal or file output.

## Purpose and non-goals

This module owns end-to-end one-shot preview rendering with cooperative cancellation. It writes previews as encoded temp files, atomic output files, or raw RGBA32 Kitty transfer objects.

`preview` does not own terminal UI layout, GPU shaders, background worker pools, or CLI argument parsing.

## Dependencies and boundaries

`build.zig` wires seven internal modules into `preview`:

- `geom` (`PositiveDimsU32`)
- `probe` (`Orientation`, `ThumbnailLocation`, header and positional readers)
- `sdl` (`Surface`)
- `termgfx` (`KittyTransferKind`, `KittyTransferResult`, `PreviewRenderResult`, `createTempPreviewFile`)
- `thumbcache` (`ThumbCacheConfig`, `ThumbDigest`)
- `thumbencode` (`loadCachedThumbnail`, `scaleAndOrientSurface`)
- `vfs` (`MediaEntry`, `decompressCbzMediaEntry`, `max_cbz_entry_bytes`, `scanCbzImageEntries`)

All entry points run safely on background worker threads and accept a cooperative cancellation token.

## Main public API

All public symbols live in `src/preview/root.zig`:

| Symbol                                              | Role and ownership                                                                                                            |
| :-------------------------------------------------- | :---------------------------------------------------------------------------------------------------------------------------- |
| `PreviewSurface`, `NoCancel`                        | Owns a scaled, oriented RGBA32 `sdl.Surface` (`deinit()` destroys it) and exposes `rgbaView()`. `NoCancel` never cancels.     |
| `renderPreviewSurface`                              | Decodes a file, RAW preview, `.cbz` first entry, or cached thumbnail within `max_dims` and returns an owned `PreviewSurface`. |
| `renderPreviewEncodedFile`, `renderPreviewRgbaFile` | Writes rendered previews to temp JPEG/PNG or raw RGBA32 transfer files. Caller owns returned path or transfer object.         |
| `renderPreviewToOutputFile`, `writeSurfaceKitty`    | Writes encoded previews atomically to an output path or emits Kitty local transfer objects (`shm` or temp file).              |

## Key internals

`decodePreviewSourceSurface` checks `cancel.isCanceled()` before I/O and decoding:

1. `.cbz` archives scan entries and decompress the first image entry.
2. Requests up to 1024 px probe the Freedesktop thumbnail cache first when enabled.
3. Camera RAW files walk `raw_probe.selectPreviewCandidates(max_dims)`, keeping an undersized medium candidate as a fallback while trying a larger preview.
4. Standard images up to 200x200 px try an embedded EXIF thumbnail before reading the full file (capped at `vfs.max_cbz_entry_bytes`).

Limits applied before rotation swap width and height for 90 and 270 degree orientations and clamp each axis to 4096 px.

## Testing

Run the isolated module suite with:

```bash
zig build test-preview
```

`build.zig` runs `test-preview` from the repository root (`needs_cwd = true`) to read committed fixtures under `testfiles/images/`. Tests cover strided surfaces, temp files, Linux `/dev/shm` transfer objects, and cancellation.
