# deflate

`deflate` wraps the native C `libdeflate` library for fast zlib compression and hardware-accelerated IEEE CRC-32 checksums on non-Windows targets.

## Purpose and non-goals

`deflate` speeds up zlib compression and PNG chunk checksums for callers that encode PNG data on platforms with `libdeflate`. It wraps `<libdeflate.h>` behind a small Zig API. Callers check the compile-time `available` flag to choose a pure-Zig fallback when `libdeflate` is absent.

`deflate` does not provide decompression, raw RFC 1951 deflate framing, gzip framing, pure-Zig fallback encoders, or streaming state machines.

## Dependencies and boundaries

In `build.zig`, `deflate` receives a `deflate_options` build option (`has_libdeflate = !is_windows`). On non-Windows targets, `build.zig` links `libc`, runs `addTranslateC` on `#include <libdeflate.h>` as private module `deflate_c`, and links the system `libdeflate` library (statically when `-Dstatic_sdl=true`, dynamically otherwise). On Windows, `deflate` links neither `libc` nor `libdeflate`.

`deflate` has zero internal Peng module dependencies and never exposes `deflate_c` types to callers. All functions are stateless and safe to call concurrently from worker threads.

## Main public API

All public symbols live in `src/deflate/root.zig`:

| Symbol                                       | Contract                                                                                                                                                                                                                       |
| :------------------------------------------- | :----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `available`                                  | Comptime `bool` mirroring `deflate_options.has_libdeflate` (`true` on Linux/macOS, `false` on Windows). Callers must check this at comptime before referencing the functions below.                                            |
| `zlibCompressAlloc(allocator, input, level)` | Compresses `input` into a freshly allocated zlib-framed `[]u8` slice at `level` clamped to `[1, 12]`. Returns `error.OutOfMemory` or `error.CompressFailed`. Caller owns the returned slice and must free it with `allocator`. |
| `crc32Chunk(chunk_type, data)`               | Computes an IEEE CRC-32 over a 4-byte PNG `chunk_type` followed by `data` via `libdeflate_crc32`. Zero allocations.                                                                                                            |

Calling `zlibCompressAlloc` or `crc32Chunk` when `!available` raises a compile error instead of silently returning wrong output.

## Key internals

`src/deflate/root.zig` contains the entire implementation:

- Per-call compressor lifecycle: `zlibCompressAlloc` allocates a `libdeflate_compressor` at the clamped compression level and frees it via `defer` before returning.
- Output sizing: it queries `libdeflate_zlib_compress_bound` to allocate the worst-case buffer. When `input.len == 0`, it passes `null` as the source pointer to avoid C undefined behavior on empty slices. After compression, it shrinks the buffer with `allocator.realloc`, falling back to `allocator.dupe` plus `free`.
- Empty payload CRC safety: `crc32Chunk` always hashes the 4-byte `chunk_type` first and skips the second `libdeflate_crc32` call when `data.len == 0`.

## Testing

Run the isolated module suite with:

```bash
zig build test-deflate
```

On non-Windows targets, the tests check that `zlibCompressAlloc` shrinks a repeating payload and round-trips through `std.compress.flate.Decompress` in `.zlib` mode. They also check that `crc32Chunk` matches `std.hash.Crc32` over `"IDAT"` plus payload bytes. On targets where `!available`, both tests return `error.SkipZigTest`.
