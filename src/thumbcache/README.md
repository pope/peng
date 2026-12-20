# thumbcache

Pure Freedesktop Shared Thumbnail Cache (`$XDG_CACHE_HOME/thumbnails/`) implementation for Peng. This module handles RFC 3986 URI hashing, PNG `tEXt` metadata splicing and validation, atomic cache I/O, and parallel precaching without graphics library dependencies.

## Purpose and non-goals

`thumbcache` implements the Freedesktop Thumbnail Managing Standard so Peng shares cached thumbnails cleanly with desktop file managers such as KDE Dolphin, GNOME Files, and Yazi.

What this module owns:

- Thumbnail tier definitions (`normal`, `large`, `x-large`, `xx-large`), DPI scale mapping, and aspect-preserving bounding-box math.
- Cache write policies (`ThumbWritePolicy`), CLI cache modes (`ThumbCacheMode`), and XDG/HOME cache directory resolution.
- Canonical `file:///` URI percent-encoding, MD5 key generation, and exclusion rules for `/tmp/` and the cache directory itself.
- PNG `tEXt` chunk parsing and pre-`IDAT` chunk splicing with CRC-32 generation.
- Atomic thumbnail file writes (`0o700` dirs, `0o600` files), stack-buffered mtime checks, and multi-tier cache reads.
- Recursive image collection and parallel batch precaching decoupled from image codecs via `EncodeThumbPngFn`.

What this module excludes:

- Pixel decoding, resizing, rotation, and PNG compression (callers supply an encoder callback via `EncodeThumbPngFn`).
- In-memory texture caching and GPU uploads.
- CLI flag parsing orchestration and command dispatch.

## Dependencies and boundaries

`build.zig` declares three internal dependencies (`geom`, `probe`, `vfs`) and zero external or C libraries. The module has no SDL, GPU, or graphics-library imports.

All filesystem operations take an explicit `std.Io`. `precachePathsParallel` executes concurrently via `std.Io.Group` using atomic work claiming, cooperative `PrecacheCancel` checks, per-worker scratch arenas, and atomic file replacement.

## Main public API

| Symbol                                                                                      | Role and ownership                                                                                                                                                                                        |
| :------------------------------------------------------------------------------------------ | :-------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `ThumbTier`                                                                                 | Enum for `normal` (128), `large` (256), `x_large` (512), and `xx_large` (1024). Provides `read_probe_order`, `dirName`, `maxDim`, `fromDpiScale`, `parse`, `computeScaledDims`, and `thumb_tiers_string`. |
| `ThumbWritePolicy`, `ThumbCacheMode`                                                        | Controls cache reads and writes (`shouldWrite`, `toWritePolicy`, `parse`, `thumb_cache_modes_string`).                                                                                                    |
| `ThumbCacheConfig`, `EnabledThumbCacheConfig`                                               | Platform config union (`.disabled` or `.enabled`). `initFromEnviron` enables caching on Linux and FreeBSD; `initWithDir` sets an explicit path. Caller must call `deinit(allocator)`.                     |
| `ThumbDigest`, `ThumbCacheKey`                                                              | Stack-allocated 32-byte MD5 digest and full canonical `file:///` URI buffer (`fromCanonicalPath`, `fromFilePath`, `initFromCanonicalPath`, `initFromFilePath`).                                           |
| `PngThumbMetadata`, `WriteThumbMetadata`                                                    | Metadata structs for `IHDR` dimensions and Freedesktop `Thumb::*` `tEXt` fields.                                                                                                                          |
| `parsePngThumbnailMetadata`, `splicePngTextChunks`                                          | Parses PNG header chunks or splices new `tEXt` chunks before `IDAT`. Caller frees the slice returned by `splicePngTextChunks`.                                                                            |
| `hasValidTargetTierThumbnail`, `readCachedThumbnailBytes`, `writeCachedThumbnailBytes`      | Zero-allocation mtime probe, multi-tier validated reader (`CachedThumbBytes.deinit(allocator)`), and atomic writer.                                                                                       |
| `EncodeThumbPngFn`, `EncodedThumbPng`, `PrecacheCancel`, `PrecacheOutcome`, `PrecacheStats` | Codec callback contract, cancellation handle, and batch statistics for precaching.                                                                                                                        |
| `precacheFileThumbnail`, `precachePathsParallel`, `collectPrecacheFiles`                    | Single-file precache, parallel worker-group precache, and sorted flat/recursive file discovery.                                                                                                           |

## Key internals

The entire module lives in `src/thumbcache/root.zig`.

URI canonicalization prefixes resolved paths with `file://` and applies RFC 3986 percent-encoding. Bytes outside `A-Z`, `a-z`, `0-9`, `-`, `.`, `_`, `~`, and `/` encode as uppercase `%XX`. `ThumbDigest.fromCanonicalPath` streams encoded chunks through a 256-byte stack buffer into MD5 without allocating a full URI buffer. `resolveAllowedCanonicalPath` canonicalizes paths with `realPathFile` and rejects files inside `/tmp` or inside `cache_dir` itself.

`splicePngTextChunks` checks the 8-byte PNG signature and 25-byte `IHDR` (33 bytes total) before splicing new chunks. It inserts `Software`, `Thumb::URI`, `Thumb::MTime`, `Thumb::Size`, and optional `Thumb::Mimetype`, `Thumb::Image::Width`, and `Thumb::Image::Height` before `IDAT`. Placing `tEXt` before `IDAT` ensures compatibility with `libpng`, KDE Dolphin, GNOME/GLib, and Yazi.

`hasValidTargetTierThumbnail` reads at most 2 KiB into a stack buffer to check `Thumb::MTime` without heap allocation. `readCachedThumbnailBytes` probes tiers in ascending `read_probe_order` filtered by `min_dim` and rejects cached files larger than 2 MiB. `writeCachedThumbnailBytes` creates tier directories with mode `0o700` and writes thumbnails through `createFileAtomic` with mode `0o600` on POSIX targets.

`precacheFileThumbnail` checks mtime validity first, reads up to `probe.header_probe_limit` bytes, and branches on `ImageFormat.isRaw()`. RAW files try embedded previews in `(medium, preview, thumbnail)` order and store sensor dimensions in `Thumb::Image::Width/Height`. Standard images stream up to 256 MiB via `probe.readFileBytesWithHeader`.

`precachePathsParallel` bounds each worker's scratch arena to 4 MiB between files. `collectPrecacheFiles` skips hidden directories, follows symlinks via `vfs.resolveEntryKind`, filters with `vfs.isImageFile`, and sorts paths case-insensitively.

## Testing

Run isolated unit and property tests with:

```sh
zig build test-thumbcache
```

Unit tests check RFC 3986 percent-encoding and MD5 digests, including non-ASCII and >256-byte paths. They also test XDG and `HOME` config resolution, DPI scale mapping, CLI mode aliases, `computeScaledDims`, and flat vs recursive file collection. Additional tests cover `tEXt`-before-`IDAT` chunk layout with CRC-32 checks, atomic disk round-trips, and parallel precaching with a mock encoder and synthetic ARW files.

A deterministic property test checks `parsePngThumbnailMetadata` across every prefix truncation, 128 randomized byte mutations, and `maxInt(u32)` chunk lengths. One fuzz target is registered in `build.zig` under `zig build fuzz --fuzz=10K`:

- `fuzz thumbcache parsePngThumbnailMetadata`
