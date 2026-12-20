# codecs

`codecs` provides the Layer 2 adapter wrapping optional `libdeflate` PNG compression and SDL-backed RGBA-to-JPEG encoding for `termgfx` callback interfaces.

## Purpose and non-goals

`codecs` isolates native compression and JPEG encoding dependencies so higher layers and binaries do not import `deflate` or construct `sdl.Surface` wrappers for JPEG output. It does not decode image files, manage terminal transport, or own GPU resources.

## Dependencies and boundaries

Internal dependencies in `build.zig`: `deflate`, `sdl`, and `termgfx`.

Boundary invariants:

- Contains zero `app`, `ui`, `tui`, or `gpu` imports.
- `pngZlibBackend()` returns `null` cleanly when `deflate.available` is `false`.
- `encodeRgbaJpegAlloc` borrows the caller's `termgfx.RgbaView` pixels for the duration of the call and destroys its temporary `sdl.Surface` before returning.

## Main public API

All public symbols live in `src/codecs/root.zig`:

| Export                | Role and lifetime                                                                                                   |
| :-------------------- | :------------------------------------------------------------------------------------------------------------------ |
| `pngZlibBackend`      | Returns `?termgfx.PngZlibBackend` wired to `deflate` at level 1 when available on the target platform.              |
| `encodeRgbaJpegAlloc` | Encodes a strided `RGBA32` `termgfx.RgbaView` buffer into a caller-owned JPEG byte slice, or `null` if unsupported. |
| `nativeCodecs`        | Returns `termgfx.NativeCodecs` combining `pngZlibBackend()` and `encodeRgbaJpegAlloc` for `termgfx` async encoders. |

## Testing

Run the isolated module unit suite with:

```bash
zig build test-codecs
```

Tests verify that `pngZlibBackend()` tracks `deflate.available` and that `encodeRgbaJpegAlloc` produces valid JPEG SOI bytes (`0xFF 0xD8`) without leaks.
