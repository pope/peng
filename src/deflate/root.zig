//! Native `libdeflate` Zlib Compression & Hardware CRC-32 Package
//!
//! Standalone C wrapper around `<libdeflate.h>` on non-Windows platforms
//! (gated by `deflate_options.has_libdeflate`). Callers check
//! `deflate.available` at comptime and fall back to pure-Zig compression
//! when unavailable.

const deflate_options = @import("deflate_options");
const std = @import("std");

/// Whether native `libdeflate` is linked for the current build target.
pub const available = deflate_options.has_libdeflate;
// ziglint-ignore: Z028
const c = if (available) @import("deflate_c") else struct {};

/// Compresses `input` into a freshly allocated zlib-framed byte slice using
/// `libdeflate` at `level` (clamped to `[1, 12]`). Compile error when
/// `!available` (check `deflate.available` at comptime before calling).
pub fn zlibCompressAlloc(
    allocator: std.mem.Allocator,
    input: []const u8,
    level: u8,
) ![]u8 {
    if (!available) {
        @compileError(
            "deflate.zlibCompressAlloc requires deflate.available == true",
        );
    }
    const clamped: c_int = @intCast(std.math.clamp(level, 1, 12));
    const comp = c.libdeflate_alloc_compressor(clamped) orelse
        return error.OutOfMemory;
    defer c.libdeflate_free_compressor(comp);

    const bound = c.libdeflate_zlib_compress_bound(comp, input.len);
    const buf = try allocator.alloc(u8, bound);
    errdefer allocator.free(buf);

    const out_len = c.libdeflate_zlib_compress(
        comp,
        if (input.len == 0) null else input.ptr,
        input.len,
        buf.ptr,
        buf.len,
    );
    if (out_len == 0) return error.CompressFailed;

    return allocator.realloc(buf, out_len) catch blk: {
        const shrunk = try allocator.dupe(u8, buf[0..out_len]);
        allocator.free(buf);
        break :blk shrunk;
    };
}

/// Computes an IEEE CRC-32 checksum over `chunk_type` followed by `data`
/// using hardware-accelerated `libdeflate_crc32`. Compile error when
/// `!available` (check `deflate.available` at comptime before calling).
pub fn crc32Chunk(chunk_type: *const [4]u8, data: []const u8) u32 {
    if (!available) {
        @compileError(
            "deflate.crc32Chunk requires deflate.available == true",
        );
    }
    var crc = c.libdeflate_crc32(0, chunk_type.ptr, chunk_type.len);
    if (data.len > 0) {
        crc = c.libdeflate_crc32(crc, data.ptr, data.len);
    }
    return crc;
}

test "zlibCompressAlloc roundtrips via std.compress.flate.Decompress" {
    if (!available) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const phrase = "Peng libdeflate roundtrip payload! ";
    var sample: [phrase.len * 16]u8 = undefined;
    for (0..16) |i| {
        @memcpy(sample[i * phrase.len ..][0..phrase.len], phrase);
    }
    const compressed = try zlibCompressAlloc(allocator, &sample, 1);
    defer allocator.free(compressed);
    try std.testing.expect(compressed.len < sample.len);

    var reader = std.Io.Reader.fixed(compressed);
    var flate_buf: [std.compress.flate.max_window_len]u8 = undefined;
    var decomp: std.compress.flate.Decompress = .init(
        &reader,
        .zlib,
        &flate_buf,
    );
    var out_aw = std.Io.Writer.Allocating.init(allocator);
    defer out_aw.deinit();
    _ = try decomp.reader.streamRemaining(&out_aw.writer);
    try std.testing.expectEqualStrings(&sample, out_aw.written());
}

test "crc32Chunk matches std.hash.Crc32" {
    if (!available) return error.SkipZigTest;
    const data = "Hello, PNG chunk CRC!";
    var expected = std.hash.Crc32.init();
    expected.update("IDAT");
    expected.update(data);
    try std.testing.expectEqual(expected.final(), crc32Chunk("IDAT", data));
}
