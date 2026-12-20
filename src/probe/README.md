# probe

Pure image container probing, EXIF/TIFF metadata parsing, and positional byte extraction for Peng. This module inspects image headers and camera RAW containers in microseconds without decoding pixels.

## Purpose and non-goals

`probe` owns fast header inspection and embedded preview discovery across standard and camera RAW formats.

What this module owns:

- Format detection from magic bytes with file extension fallback (`ImageFormat`, `detectMimeType`).
- Header-only dimension parsing for PNG, JPEG, GIF, WebP, BMP, TIFF, and supported camera RAW formats.
- EXIF orientation extraction collapsed into four orthogonal rotation states.
- Camera RAW preview, medium preview, and thumbnail offset discovery for Fujifilm RAF and TIFF-based containers (ARW, CR2, NEF, DNG, ORF, RW2, PEF).
- Zero-copy header slicing and cooperatively cancellable positional file reads (`io_bytes.zig`).

What this module excludes:

- Full pixel decoding, color management, and image scaling.
- Directory scanning, archive indexing, and RAW+JPEG pairing.
- Thumbnail disk caching and GPU texture uploads.

## Dependencies and boundaries

`build.zig` declares one internal dependency (`geom` for `PhysicalDims` and `PositiveDimsU32`) and zero external or C libraries. The module is pure Zig with zero SDL, GPU, or C dependencies.

All probing functions are stateless and safe to call concurrently from worker threads. File-backed functions accept caller-provided `std.Io` and `std.Io.File` handles plus any cancellation token exposing `isCanceled() bool`.

## Main public API

| Symbol                                                                | Role and ownership                                                                                                                                                                                                        |
| :-------------------------------------------------------------------- | :------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `ImageFormat`                                                         | 16-variant format enum (`png`, `jpeg`, `gif`, `bmp`, `webp`, `tga`, `tiff`, 8 RAW containers, `unknown`). Provides `detect`, `fromMimeType`, `fromExtension`, `mimeType`, `isRaw`, `isTiffBased`, and `rawContainerName`. |
| `Orientation`                                                         | 4-state `enum(u2)` (`normal`, `rotate_90`, `rotate_180`, `rotate_270`) mapping EXIF tags 1..8 via `fromTiff`, `toDegrees`, and `isDimensionSwapped`.                                                                      |
| `RawMetadata`                                                         | Tagged union (`.none` or `.raw: PhysicalDims`) enforcing strictly positive finite dimensions through `init` and `fromDims`.                                                                                               |
| `RawHeaderProbe`                                                      | Probe output containing optional `preview`, `medium`, and `thumbnail` `ThumbnailLocation`s, `sensor_dims`, and `orientation`. Provides `selectPlaceholder` and `selectPreviewCandidates`.                                 |
| `ThumbnailLocation`                                                   | Byte range (`file_offset: u64`, `length: u32`) with overflow-safe `sliceInBounds` and `isValid` checks.                                                                                                                   |
| `LocationBytes`                                                       | Extracted byte view backed by either a borrowed header slice or an owned heap buffer, with `read_time_ms`. Caller must call `deinit(allocator)`.                                                                          |
| `NoCancel`                                                            | Zero-sized cancellation token whose `isCanceled` always returns `false`.                                                                                                                                                  |
| `header_probe_limit`                                                  | Default initial prefix read limit (`256 * 1024` bytes) for header inspection before positional fallback reads.                                                                                                            |
| `parseImageDimensions`                                                | Parses image dimensions directly from a header slice without decompression.                                                                                                                                               |
| `parseExifOrientation`                                                | Extracts TIFF orientation tag `0x0112` from a JPEG APP1 or TIFF buffer.                                                                                                                                                   |
| `extractValidJpegThumbnailLocation`                                   | Locates an IFD1 embedded JPEG thumbnail and validates bounds against `file_size` and optional `max_bytes`.                                                                                                                |
| `probeRawBuffer`, `probeRawFileHeader`                                | Probes RAF or TIFF-based RAW containers from memory or a file with positional tail reads.                                                                                                                                 |
| `readRangePositional`, `readFileBytesWithHeader`, `readLocationBytes` | Cancellable positional file readers that reuse `header_slice` when possible and allocate only when reading past it.                                                                                                       |
| `buildSynthetic*Alloc`                                                | Synthetic ARW and RAF container builders for tests (`SubIfdArw`, `3TierArw`, `FujiRaf`). Caller frees the returned slice.                                                                                                 |

## Key internals

The module splits work across four files:

- `root.zig` defines `ImageFormat`, `RawMetadata`, format dimension parsing, top-level RAW dispatch, and public re-exports.
- `tiff.zig` implements TIFF/EXIF parsing, JPEG marker scanning, `TiffSource`, and `RawHeaderProbe`.
- `fujifilm.zig` parses Fujifilm RAF container headers, big-endian CFA metadata tables, and embedded preview headers.
- `io_bytes.zig` implements `ThumbnailLocation`, `LocationBytes`, and cancellable positional reads.

`tiff.zig` uses `TiffSource` to combine the header slice with an optional 16 KiB tail buffer when IFD0 sits near EOF. `probeTiffSource` walks up to 8 chained IFDs with cycle detection (`visited: [8]u32`), `ExifIFD` (dimensions only), and up to 8 `SubIFD`s in one pass. It rejects Bayer CFA streams, LinearRaw streams, and Canon CR2 IFD2/IFD3 raw slices (matched by `"CR\x02\x00"` at bytes 8..12). It also rejects non-SOI uncompressed strips and Lossless JPEG (`SOF3` / `0xC3`) bitstreams, while extracting Ricoh and Pentax MakerNote thumbnails from tag `0xC634` (`DNGPrivateData`).

When ranking preview tiers, `probeTiffSource` assigns the largest valid JPEG candidate to `preview`. It assigns the smallest candidate up to 512 KiB to `thumbnail`, and the largest intermediate candidate up to 2 MiB to `medium`. `readJpegDimensions` skips `APP1` segments during SOF scanning so embedded thumbnails do not shadow primary dimensions.

`fujifilm.zig` reads big-endian preview offsets at bytes 84..92 and metadata offsets at bytes 92..100. For sensor dimensions, it prefers tag `0x0111` (cropped size) over `0x0121` (image size) and `0x0100` (full size), falling back to preview JPEG dimensions. When blocks lie past `header_slice`, `probeFileHeader` reads up to 64 KiB of metadata and 8 KiB of preview headers positionally.

## Testing

Run isolated unit and property tests with:

```sh
zig build test-probe
```

The test suite uses in-memory headers, synthetic container builders, and temporary directories (`std.testing.tmpDir`). Tests cover PNG, GIF, WebP (`VP8X`, `VP8L`, `VP8 `), BMP, JPEG, TIFF, DNG, CR2, ARW, Ricoh MakerNote, and RAF parsing. They also test truncated APP1 segments, tail IFD0 streaming, circular IFD cycle termination, lossless JPEG rejection, and cooperative cancellation.

Two seeded PRNG property tests (128 iterations each) verify synthetic ARW and RAF round-trips under truncation and random byte flips. Three fuzz targets are registered in `build.zig` under `zig build fuzz --fuzz=10K`:

- `fuzz fujifilm RAF probing`
- `fuzz tiff and EXIF/JPEG header probing`
- `fuzz probe.parseImageDimensions and probeRawBuffer`
