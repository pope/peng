//! Native Image Codec Adapters
//!
//! Fences `deflate` (`libdeflate` zlib/CRC32) and SDL-backed RGBA-to-JPEG
//! encoding behind a Layer 2 adapter so Layer 4 binaries never import
//! `deflate` or call `sdl.Surface.encodeJpegAlloc` directly.

const deflate = @import("deflate");
const sdl = @import("sdl");
const std = @import("std");
const termgfx = @import("termgfx");

const NativeCodecs = termgfx.NativeCodecs;
const PngZlibBackend = termgfx.PngZlibBackend;
const RgbaView = termgfx.RgbaView;

/// Returns the `libdeflate`-backed PNG zlib backend when available on this
/// platform, or `null` to fall back to the pure-Zig encoder.
pub fn pngZlibBackend() ?PngZlibBackend {
    if (!deflate.available) return null;
    return .{
        .compress_zlib = deflate.zlibCompressAlloc,
        .crc32_chunk = deflate.crc32Chunk,
        .level = 1,
    };
}

/// Encodes a tightly strided `RGBA32` pixel buffer as a JPEG byte slice via
/// `sdl.Surface`. Returns `null` when JPEG encoding is unavailable. Caller
/// frees any returned slice with `gpa`.
pub fn encodeRgbaJpegAlloc(
    gpa: std.mem.Allocator,
    rgba: RgbaView,
    quality: u8,
) !?[]u8 {
    const w_i32 = std.math.cast(i32, rgba.dims.w) orelse
        return error.InvalidDimensions;
    const h_i32 = std.math.cast(i32, rgba.dims.h) orelse
        return error.InvalidDimensions;
    const pitch_i32 = std.math.cast(i32, rgba.pitch) orelse
        return error.InvalidPitch;
    const surf = sdl.Surface.createFrom(
        w_i32,
        h_i32,
        sdl.PixelFormat.rgba32,
        @constCast(rgba.pixels.ptr),
        pitch_i32,
    ) orelse return error.SurfaceCreationFailed;
    defer surf.destroy();
    return surf.encodeJpegAlloc(gpa, quality);
}

/// Returns the combined native PNG and JPEG codec callbacks for
/// `termgfx` encoders.
pub fn nativeCodecs() NativeCodecs {
    return .{
        .png_zlib = pngZlibBackend(),
        .encode_jpeg = encodeRgbaJpegAlloc,
    };
}

test "pngZlibBackend matches deflate availability" {
    const backend = pngZlibBackend();
    try std.testing.expectEqual(deflate.available, backend != null);
    if (backend) |b| {
        try std.testing.expectEqual(@as(u4, 1), b.level);
    }
}

test "encodeRgbaJpegAlloc encodes a 4x4 RGBA buffer to JPEG" {
    const gpa = std.testing.allocator;
    var pixels: [4 * 4 * 4]u8 = @splat(128);
    const rgba: RgbaView = .{
        .pixels = &pixels,
        .pitch = 4 * 4,
        .dims = .{ .w = 4, .h = 4 },
    };
    const encoded_opt = try encodeRgbaJpegAlloc(gpa, rgba, 85);
    const encoded = encoded_opt orelse return;
    defer gpa.free(encoded);
    try std.testing.expect(encoded.len >= 2);
    try std.testing.expectEqual(@as(u8, 0xFF), encoded[0]);
    try std.testing.expectEqual(@as(u8, 0xD8), encoded[1]);
}
