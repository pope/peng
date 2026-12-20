# thumbencode

`thumbencode` provides SDL-backed surface scaling, orthogonal EXIF rotation, DCT-scaled decoding, and PNG encoding adapters for the Freedesktop Shared Thumbnail Cache.

## Purpose and non-goals

This module bridges pure cache protocols in `thumbcache` with `sdl.Surface` decoding, resizing, and PNG encoding. It also resolves the default thumbnail write tier from display DPI scale.

`thumbencode` does not own URI hashing, PNG `tEXt` metadata splicing, atomic file replacement, or directory walking (those stay in `thumbcache`). It does not implement terminal escape-sequence output.

## Dependencies and boundaries

`build.zig` wires five internal modules into `thumbencode`:

- `decode` (`CpuSurface`)
- `geom` (`PositiveDimsU32`)
- `probe` (`Orientation`)
- `sdl` (`PixelFormat`, `Surface`, `getPrimaryDisplayContentScale`)
- `thumbcache` (`ThumbCacheConfig`, `ThumbTier`, `readCachedThumbnailBytes`, `writeCachedThumbnailBytes`)

Decode, scale, rotate, and PNG encoding helpers run safely on background worker threads. `resolveThumbWriteTier` queries SDL display content scale when no override or headless flag is set.

## Main public API

All public symbols live in `src/thumbencode/root.zig`:

| Symbol                                        | Role and ownership                                                                                                               |
| :-------------------------------------------- | :------------------------------------------------------------------------------------------------------------------------------- |
| `loadCachedThumbnail`, `CachedThumbResult`    | Reads and validates a cached PNG via `thumbcache`, returning an owned `decode.CpuSurface`, `ThumbTier`, and optional dimensions. |
| `writeThumbnailPng`                           | Scales a `decode.CpuSurface`, applies EXIF orientation, and atomically writes a PNG thumbnail.                                   |
| `encodeBytesToThumbnailPng`                   | Decodes image bytes (using DCT-scaled JPEG decode when possible), scales, orients, and returns an owned PNG slice.               |
| `scaleAndOrientSurface`, `TransformedSurface` | Applies optional downscaling, orthogonal rotation, and RGBA32 conversion; borrows unchanged surfaces without copying.            |
| `resolveThumbWriteTier`                       | Picks the thumbnail write tier from an explicit override, headless flag, or primary display DPI scale.                           |
| `VideoSession`                                | Scoped guard initializing and shutting down SDL video support for standalone DPI queries.                                        |

## Key internals

`scaleAndOrientSurface` tracks ownership inside `TransformedSurface` so identity calls avoid copying pixel buffers. `encodeBytesToThumbnailPng` uses `libturbojpeg` DCT downscaling when available and falls back to `SDL_image` for other formats.

## Testing

Run the isolated module suite with:

```bash
zig build test-thumbencode
```

`build.zig` runs `test-thumbencode` from the repository root (`needs_cwd = true`) to read committed fixtures under `testfiles/images/`. Tests cover rotation round-trips, mtime invalidation, parallel precaching, and borrowed vs owned surface paths.
