# termgfx

`termgfx` provides encoders for terminal graphics without SDL, environment-based protocol detection, and local Kitty OS transfer helpers. It turns CPU pixel buffers, GPU-prepared payloads, or encoded image bytes into escape sequences for Kitty, Sixel, iTerm2, and Unicode half-blocks.

## Purpose and non-goals

`termgfx` owns four areas:

- Environment-based terminal protocol detection (`ProtocolMode.resolve`), `TIOCGWINSZ` cell pixel queries, and `--size`/`--cells` sizing (`PreviewSize`).
- Escape-sequence encoders for Kitty (`t=s`, `t=t`, `t=d`, `U=1` placeholders), VT340 Sixel, iTerm2 (OSC 1337), and 24-bit ANSI Unicode half-blocks.
- Local Kitty pixel transfers backed by POSIX shared memory (`shm_open`) or exclusive temp files (`transfer.zig`).
- Parallel SIMD codecs and helpers for RFC 4648 base64 (`base64.zig`), fast PNG encoding and RGBA32-to-RGB24 packing (`fast_png.zig`), and `std.Io.Group` range partitioning (`parallel.zig`).

`termgfx` does not decode image files from disk, open windows, or manage terminal alternate-screen state. It has no dependency on SDL3, `libvaxis`, or GPU APIs. Callers inject C-accelerated PNG zlib/CRC32 and JPEG hooks through `NativeCodecs` and `PngZlibBackend`.

## Dependencies and boundaries

In `build.zig`, `termgfx` imports only `geom` (alongside `std` and `builtin`). On non-Windows targets, `build.zig` sets `termgfx_module.link_libc = true` so `transfer.zig` can call `shm_open`, `shm_unlink`, `write`, `writev`, `ftruncate`, and `close` in unit tests and executables. On Windows, `transfer.zig` queries `kernel32.GetTempPathW` for temp files and disables POSIX shared memory at compile time.

Parallel encoders (`writeSixelPreview`, `writeSixelPreviewFromKeys`, `encodePngParallelAlloc`, `encodeFastPngParallelAlloc`, `encodeFilteredPngParallelAlloc`) fan work across CPU cores using `std.Io.Group`. Callers must pass a thread-safe `std.mem.Allocator` to these functions.

## Main public API

`src/termgfx/root.zig` re-exports types and functions from its submodules alongside top-level preview dispatchers:

| Symbol group         | Key exports                                                                                                                                                                                                                                                          | Ownership and lifetime                                                                                                                     |
| :------------------- | :------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | :----------------------------------------------------------------------------------------------------------------------------------------- |
| Detection and sizing | `Protocol`, `ProtocolMode`, `ResolvedTarget`, `ResolvedProtocol`, `KittyConfig`, `TransportMode`, `CompressionMode`, `PreviewSize`, `CellDims`, `CellPixelSize`, `queryCellPixelSize`, `resolveKittyTransfer`, `protocolDisplayLabel`, `protocolModesString`         | Pure value types. `protocolModesString` and `protocolDisplayLabel` return static slices.                                                   |
| Unified emission     | `PreviewPayload`, `PreviewOptions`, `KittyPayload`, `SixelPixelsPayload`, `SixelSource`, `PreQuantizedSixel`, `Iterm2Payload`, `HalfblocksPixelsPayload`, `writePreview`, `writePreviewToStdout`                                                                     | Borrows all input slices and streams directly to `*std.Io.Writer` or `stdout`.                                                             |
| Kitty control        | `KittyMedium`, `KittyDeleteTarget`, `KittyTransmitPlacement`, `validateKittyTransfer`, `writeKittyTransmit`, `writeKittyPlace`, `writeKittyDelete`                                                                                                                   | Zero heap allocation; formats into stack buffers and writes to `*std.Io.Writer`.                                                           |
| Local OS transfer    | `KittyLocalMethod`, `KittyTransferFormat`, `KittyTransferKind`, `KittyTransferResult`, `TempPreviewFile`, `PreviewRenderResult`, `writePixelsKitty`, `createTempPreviewFile`, `max_kitty_path_len`                                                                   | Caller owns the OS object until terminal handoff. Call `KittyTransferResult.cleanup(io)` on send failure so SHM or temp files do not leak. |
| Fast PNG and codecs  | `NativeCodecs`, `PngZlibBackend`, `JpegEncodeFn`, `PngSource`, `PreFilteredScanlines`, `RgbaView`, `FastPngMode`, `PngFilter`, `encodePngParallelAlloc`, `encodeFastPngParallelAlloc`, `encodeFilteredPngParallelAlloc`, `isRgbaOpaque`, `packRgbaToRgb24`, `base64` | `*Alloc` functions return caller-owned slices. `packRgbaToRgb24` and `base64.encode*` write into caller-provided buffers.                  |
| Half-blocks          | `HalfblockColor`, `HalfblockRgb`, `sampleHalfblockBox`                                                                                                                                                                                                               | Pure value types and zero-allocation box sampler over caller-validated buffers.                                                            |

## Key internals

File layout in `src/termgfx/`:

| File                           | Responsibility                                                                                                                            |
| :----------------------------- | :---------------------------------------------------------------------------------------------------------------------------------------- |
| `root.zig`                     | Re-exports, `PreviewPayload` dispatch, `TmuxPassthroughWriter`, and `writePreview`/`writePreviewToStdout`.                                |
| `detect.zig`                   | Environment heuristics, SSH and `tmux` detection, `TIOCGWINSZ` ioctl, `PreviewSize`, and `KittyConfig.in_place_reuse` policy.             |
| `kitty.zig`                    | Kitty `a=T`, `a=p`, `a=d`, 3072-byte raw chunking (`t=d`), and `tmux` `U=1` Unicode placeholders (`U+10EEEE` + diacritics).               |
| `transfer.zig`                 | POSIX `shm_open` (`write`/`writev` on Linux, `ftruncate`+`mmap` on macOS/BSD), exclusive `0o600` temp files, and `validateStridedPixels`. |
| `sixel.zig`, `sixel_quant.zig` | RGB555 histogram, 256-color median cut, 8-wide SIMD 4x4 Bayer dithering, sparse column counting sort, and overdraw RLE.                   |
| `iterm2.zig`                   | Zero-allocation streaming OSC 1337 base64 encoder in 3 KiB raw chunks.                                                                    |
| `halfblocks.zig`               | 8-wide SIMD alpha-weighted box filter (`sampleBox`) and SGR state-tracked `▀`/`▄`/space emitter.                                          |
| `fast_png.zig`                 | SIMD `Sub`/`Paeth` row filters, parallel `std.compress.flate` strips stitched with `adler32Combine`, and optional `PngZlibBackend`.       |
| `base64.zig`, `parallel.zig`   | 12-to-16 byte SIMD base64 (`encodeParallel` fans out at 48 KiB) and `std.Io.Group` range partitioning (capped at 8 workers).              |

Key internal invariants:

- Pre-DCS validation: `writeTmuxPassthrough` validates `payload` before emitting `\x1bPtmux;`. Invalid inputs write zero bytes to the terminal.
- Kitty `in_place_reuse`: `ProtocolMode.resolve` enables in-place ID reuse only for local direct transports on non-Kitty terminals like Ghostty and `fterm`. Keeping one ID alive on Kitty triggers disk cache write churn.
- POSIX SHM naming and I/O: `transfer.zig` caps SHM names to 30 characters to satisfy `PSHMNAMLEN` on macOS. On Linux, it writes directly to the tmpfs file descriptor via `write`/`writev` to avoid `mmap` minor faults and TLB shootdowns.
- Sixel dual-source path: `SixelSource` accepts raw CPU RGBA32 pixels or GPU pre-quantized 15-bit RGB555 keys with an optional 131,072-byte (`sixel_hist_byte_len`) GPU histogram. Workers share a lock-free monotonic `u16` LUT populated from deterministic RGB555 cell centers.
- Parallel PNG stitching: `encodeFilteredPngParallelAlloc` splits scanlines into 64 KiB strips and compresses each strip as raw deflate with byte-aligned flushes. It combines Adler-32 checksums via `adler32Combine` and falls back to `backend.compress_zlib` in `.level_1` mode when worker count is at most 2.
- Half-block sampling: `sampleBox` accumulates row sums in 32-bit SIMD lanes without overflow up to width 4096. `writeHalfblocksPreview` tracks current foreground and background SGR state to skip redundant escape codes.

## Testing

Run the isolated module unit suite with:

```bash
zig build test-termgfx
```

Unit tests cover every submodule:

- `detect.zig`: protocol, SSH, `tmux`, `PreviewSize`, `CompressionMode`, and `in_place_reuse` rules.
- `kitty.zig` and `root.zig`: `t=s`/`t=t`/`t=d`/`U=1`/`a=p`/`a=d` formatting, `tmux` passthrough escaping, and pre-DCS validation errors.
- `transfer.zig`: real POSIX SHM and temp-file strided writes, multi-batch `writev`, and cleanup.
- `sixel.zig` and `sixel_quant.zig`: lossless RLE decode checks, alpha premultiplication, GPU key/histogram input, and single-worker vs multi-worker parity.
- `iterm2.zig`, `halfblocks.zig`, `base64.zig`, `fast_png.zig`, and `parallel.zig`: multi-chunk OSC 1337 streaming, SIMD box sampling, base64 oracle parity, and parallel `Sub`/`Paeth` PNG round-trips.

`build.zig` also registers three `std.testing.fuzz` targets in `termgfx` (run via `zig build fuzz -Dtest-filter=termgfx --fuzz=10K`):

- `fuzz termgfx base64 SIMD vs std oracle` (`base64.zig`)
- `fuzz termgfx sixel_quant SIMD nearest vs scalar oracle` (`sixel_quant.zig`)
- `fuzz termgfx fast_png SIMD RGBA helpers vs scalar oracle` (`fast_png.zig`)
