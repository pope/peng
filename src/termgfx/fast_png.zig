//! Fast Pure-Zig PNG Encoder & RGBA32-to-RGB24 Utilities
//!
//! Zero-SDL pixel inspection, RGBA32 -> RGB24 stripping (25% wire reduction
//! for opaque frames), and a fast Huffman-only zlib + PNG `Sub`-filter encoder
//! backed by `std.compress.flate.Compress.Huffman` (~30-70x faster than
//! libpng's default level-6 adaptive encoder on photographic frames).

const geom = @import("geom");
const parallel = @import("parallel.zig");
const std = @import("std");
const transfer = @import("transfer.zig");

const PositiveDimsU32 = geom.PositiveDimsU32;
const validateStridedPixels = transfer.validateStridedPixels;

const png_signature = [_]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n' };

/// Compression mode for `encodeFastPngParallelAlloc`:
/// - `.huffman`: Huffman-only deflate (~2-3 ms on 1600x900, ideal for
///   local interactive pan/zoom frames).
/// - `.level_1`: LZ77 + Huffman deflate (~5-8 ms on 1600x900, collapses
///   flat/UI regions to ~25 KB, ideal for settled `.full` or SSH frames).
pub const FastPngMode = enum {
    huffman,
    level_1,
};

/// PNG scanline row filter for `encodeFastPngParallelAlloc`:
/// - `.sub`: horizontal left-neighbor delta (type 1, fastest locally).
/// - `.paeth`: 2D Paeth predictor over left/top/top-left neighbors (type 4,
///   ~6-16% smaller wire payloads on photos/illustrations over SSH).
pub const PngFilter = enum {
    sub,
    paeth,
};

/// Strided CPU RGBA32 pixel view borrowed by pure-CPU `termgfx` encoders.
pub const RgbaView = struct {
    pixels: []const u8,
    pitch: usize,
    dims: PositiveDimsU32,
};

/// Pre-filtered PNG scanlines (`(1 + dims.w * bpp) * dims.h` bytes, e.g.
/// produced by `png_filter.comp.glsl`) ready for parallel DEFLATE + PNG
/// framing without CPU row filtering or opacity scanning.
pub const PreFilteredScanlines = struct {
    scanlines: []const u8,
    dims: PositiveDimsU32,
    opaque_rgb24: bool,
};

/// Input pixel source for `encodePngParallelAlloc`: either raw CPU RGBA32
/// pixels (filtered on CPU) or GPU pre-filtered PNG scanlines.
pub const PngSource = union(enum) {
    rgba: RgbaView,
    pre_filtered: PreFilteredScanlines,
};

/// Optional C-accelerated JPEG encoder hook injected by callers (e.g.
/// `libturbojpeg` via `sdl.Surface`) so `termgfx` and `tui` stay zero-SDL.
/// Returns `null` when JPEG encoding is unavailable on the current platform.
pub const JpegEncodeFn = *const fn (
    allocator: std.mem.Allocator,
    rgba: RgbaView,
    quality: u8,
) anyerror!?[]u8;

/// Optional native C-accelerated codec hooks (e.g. `libdeflate` for PNG
/// zlib/CRC32 and `libturbojpeg` for iTerm2 JPEG) injected at composition
/// roots without introducing C/SDL dependencies into pure packages.
pub const NativeCodecs = struct {
    png_zlib: ?PngZlibBackend = null,
    encode_jpeg: ?JpegEncodeFn = null,
};

/// Encodes `source` (either raw CPU RGBA32 pixels or GPU pre-filtered PNG
/// scanlines) into a complete PNG file using parallel `std.compress.flate`
/// strips (or `backend.compress_zlib` when `num_w <= 2` in `.level_1` mode).
/// Caller owns the returned slice.
pub fn encodePngParallelAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    source: PngSource,
    mode: FastPngMode,
    filter: PngFilter,
    backend: ?PngZlibBackend,
) ![]u8 {
    return switch (source) {
        .rgba => |v| encodeFastPngParallelAlloc(
            allocator,
            io,
            v.pixels,
            v.pitch,
            v.dims,
            isRgbaOpaque(v.pixels, v.pitch, v.dims),
            mode,
            filter,
            backend,
        ),
        .pre_filtered => |pf| encodeFilteredPngParallelAlloc(
            allocator,
            io,
            pf.scanlines,
            pf.dims,
            pf.opaque_rgb24,
            mode,
            backend,
        ),
    };
}

/// Returns `true` when every pixel in the `dims.w x dims.h` RGBA32 image
/// (with byte stride `pitch`) has alpha `== 255`. Uses 8-pixel SIMD loads.
pub fn isRgbaOpaque(
    pixels: []const u8,
    pitch: usize,
    dims: PositiveDimsU32,
) bool {
    if (dims.w == 0 or dims.h == 0) return true;
    const w: usize = @intCast(dims.w);
    const h: usize = @intCast(dims.h);
    const row_bytes = std.math.mul(usize, w, 4) catch return false;
    if (pitch < row_bytes) return false;
    const req = @as(u64, h - 1) *| @as(u64, pitch) +| @as(u64, row_bytes);
    if (req > pixels.len) return false;

    const alpha_mask: Vec16u8 = .{
        0, 0, 0, 255, 0, 0, 0, 255,
        0, 0, 0, 255, 0, 0, 0, 255,
    };

    for (0..h) |y| {
        const row = pixels[y * pitch .. y * pitch + row_bytes];
        var x: usize = 0;
        while (x + 8 <= w) : (x += 8) {
            const off = x * 4;
            const v0: Vec16u8 = row[off..][0..16].*;
            const v1: Vec16u8 = row[off + 16 ..][0..16].*;
            const combined = (v0 & v1) & alpha_mask;
            if (!@reduce(.And, combined == alpha_mask)) return false;
        }
        while (x + 4 <= w) : (x += 4) {
            const v: Vec16u8 = row[x * 4 ..][0..16].*;
            if (!@reduce(.And, (v & alpha_mask) == alpha_mask)) return false;
        }
        while (x < w) : (x += 1) {
            if (row[x * 4 + 3] < 255) return false;
        }
    }
    return true;
}

const Vec16u8 = @Vector(16, u8);
const Vec16i16 = @Vector(16, i16);
const rgb24_pack_mask = [12]i32{ 0, 1, 2, 4, 5, 6, 8, 9, 10, 12, 13, 14 };

/// Packs a strided RGBA32 image (`dims.w x dims.h`, byte stride `pitch`) into
/// tightly-packed RGB24 bytes in `dest`, dropping the alpha channel. Asserts
/// `dest.len >= dims.w * dims.h * 3` and returns the written slice.
pub fn packRgbaToRgb24(
    noalias dest: []u8,
    noalias pixels: []const u8,
    pitch: usize,
    dims: PositiveDimsU32,
) []const u8 {
    const w: usize = @intCast(dims.w);
    const h: usize = @intCast(dims.h);
    const out_len = w * h * 3;
    std.debug.assert(dest.len >= out_len);
    std.debug.assert(pitch >= w * 4);

    var dst_off: usize = 0;
    for (0..h) |y| {
        const row = pixels[y * pitch .. y * pitch + w * 4];
        var x: usize = 0;
        while (x + 4 <= w) : (x += 4) {
            const v: Vec16u8 = row[x * 4 ..][0..16].*;
            dest[dst_off..][0..12].* =
                @shuffle(u8, v, undefined, rgb24_pack_mask);
            dst_off += 12;
        }
        while (x < w) : (x += 1) {
            const src_off = x * 4;
            dest[dst_off + 0] = row[src_off + 0];
            dest[dst_off + 1] = row[src_off + 1];
            dest[dst_off + 2] = row[src_off + 2];
            dst_off += 3;
        }
    }
    return dest[0..out_len];
}

/// Optional external zlib compressor and CRC-32 backend (e.g. `deflate`
/// backed by `libdeflate`) injected by callers outside pure `termgfx`.
pub const PngZlibBackend = struct {
    /// Compresses a full PNG-filtered scanline buffer into a zlib stream.
    compress_zlib: *const fn (
        allocator: std.mem.Allocator,
        input: []const u8,
        level: u8,
    ) anyerror![]u8,
    /// Computes IEEE CRC-32 over a 4-byte PNG chunk type and chunk payload.
    crc32_chunk: *const fn (chunk_type: *const [4]u8, data: []const u8) u32,
    /// Compression level forwarded to `compress_zlib` (e.g. `1..12` for
    /// `libdeflate`).
    level: u8 = 1,
};

fn defaultCrc32Chunk(chunk_type: *const [4]u8, data: []const u8) u32 {
    var crc = std.hash.Crc32.init();
    crc.update(chunk_type);
    crc.update(data);
    return crc.final();
}

fn writeChunk(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    chunk_type: *const [4]u8,
    data: []const u8,
    crc32_fn: *const fn (*const [4]u8, []const u8) u32,
) !void {
    const len_u32 = std.math.cast(u32, data.len) orelse
        return error.PayloadTooLarge;
    var len_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_be, len_u32, .big);

    var crc_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_be, crc32_fn(chunk_type, data), .big);

    try out.ensureUnusedCapacity(allocator, 12 + data.len);
    out.appendSliceAssumeCapacity(&len_be);
    out.appendSliceAssumeCapacity(chunk_type);
    out.appendSliceAssumeCapacity(data);
    out.appendSliceAssumeCapacity(&crc_be);
}

fn filterRowSubRgba(dst: []u8, src: []const u8, w: usize) void {
    dst[0] = 1; // PNG Sub filter
    if (w == 0) return;
    @memcpy(dst[1..5], src[0..4]);
    var i: usize = 4;
    const row_bytes = w * 4;
    while (i + 16 <= row_bytes) : (i += 16) {
        const cur: Vec16u8 = src[i..][0..16].*;
        const left: Vec16u8 = src[i - 4 ..][0..16].*;
        dst[1 + i ..][0..16].* = cur -% left;
    }
    while (i < row_bytes) : (i += 1) {
        dst[1 + i] = src[i] -% src[i - 4];
    }
}

fn filterRowSubRgb24FromRgba(dst: []u8, src: []const u8, w: usize) void {
    dst[0] = 1; // PNG Sub filter
    if (w == 0) return;
    dst[1] = src[0];
    dst[2] = src[1];
    dst[3] = src[2];

    var x: usize = 1;
    var dst_off: usize = 4;
    while (x + 4 <= w) : (x += 4) {
        const cur: Vec16u8 = src[x * 4 ..][0..16].*;
        const left: Vec16u8 = src[(x - 1) * 4 ..][0..16].*;
        const diff = cur -% left;
        dst[dst_off..][0..12].* =
            @shuffle(u8, diff, undefined, rgb24_pack_mask);
        dst_off += 12;
    }
    while (x < w) : (x += 1) {
        const s = x * 4;
        const p = (x - 1) * 4;
        dst[dst_off + 0] = src[s + 0] -% src[p + 0];
        dst[dst_off + 1] = src[s + 1] -% src[p + 1];
        dst[dst_off + 2] = src[s + 2] -% src[p + 2];
        dst_off += 3;
    }
}

inline fn paethPredictor(a: u8, b: u8, c: u8) u8 {
    const ai: i32 = a;
    const bi: i32 = b;
    const ci: i32 = c;
    const p = ai + bi - ci;
    const pa = @abs(p - ai);
    const pb = @abs(p - bi);
    const pc = @abs(p - ci);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

inline fn paethPredictorVec16(a: Vec16u8, b: Vec16u8, c: Vec16u8) Vec16u8 {
    const ai: Vec16i16 = a;
    const bi: Vec16i16 = b;
    const ci: Vec16i16 = c;
    const da = bi - ci;
    const db = ai - ci;
    const pa = @abs(da);
    const pb = @abs(db);
    const pc = @abs(da + db);
    const bc = @select(u8, pb <= pc, b, c);
    return @select(u8, (pa <= pb) & (pa <= pc), a, bc);
}

fn filterRowPaethRgba(
    dst: []u8,
    src: []const u8,
    prev_opt: ?[]const u8,
    w: usize,
) void {
    if (prev_opt) |prev| {
        dst[0] = 4; // PNG Paeth filter
        if (w == 0) return;
        const row_bytes = w * 4;
        for (0..4) |i| {
            dst[1 + i] = src[i] -% prev[i];
        }
        var i: usize = 4;
        while (i + 16 <= row_bytes) : (i += 16) {
            const cur: Vec16u8 = src[i..][0..16].*;
            const left: Vec16u8 = src[i - 4 ..][0..16].*;
            const up: Vec16u8 = prev[i..][0..16].*;
            const ul: Vec16u8 = prev[i - 4 ..][0..16].*;
            dst[1 + i ..][0..16].* = cur -% paethPredictorVec16(left, up, ul);
        }
        while (i < row_bytes) : (i += 1) {
            dst[1 + i] = src[i] -%
                paethPredictor(src[i - 4], prev[i], prev[i - 4]);
        }
    } else {
        filterRowSubRgba(dst, src, w);
        dst[0] = 4;
    }
}

fn filterRowPaethRgb24FromRgba(
    dst: []u8,
    src: []const u8,
    prev_opt: ?[]const u8,
    w: usize,
) void {
    if (prev_opt) |prev| {
        dst[0] = 4; // PNG Paeth filter
        if (w == 0) return;
        dst[1] = src[0] -% prev[0];
        dst[2] = src[1] -% prev[1];
        dst[3] = src[2] -% prev[2];
        var x: usize = 1;
        var dst_off: usize = 4;
        while (x + 4 <= w) : (x += 4) {
            const s = x * 4;
            const p = (x - 1) * 4;
            const cur: Vec16u8 = src[s..][0..16].*;
            const left: Vec16u8 = src[p..][0..16].*;
            const up: Vec16u8 = prev[s..][0..16].*;
            const ul: Vec16u8 = prev[p..][0..16].*;
            const diff = cur -% paethPredictorVec16(left, up, ul);
            dst[dst_off..][0..12].* =
                @shuffle(u8, diff, undefined, rgb24_pack_mask);
            dst_off += 12;
        }
        while (x < w) : (x += 1) {
            const s = x * 4;
            const p = (x - 1) * 4;
            dst[dst_off + 0] = src[s + 0] -%
                paethPredictor(src[p + 0], prev[s + 0], prev[p + 0]);
            dst[dst_off + 1] = src[s + 1] -%
                paethPredictor(src[p + 1], prev[s + 1], prev[p + 1]);
            dst[dst_off + 2] = src[s + 2] -%
                paethPredictor(src[p + 2], prev[s + 2], prev[p + 2]);
            dst_off += 3;
        }
    } else {
        filterRowSubRgb24FromRgba(dst, src, w);
        dst[0] = 4;
    }
}

fn writePngHeaderAndIhdr(
    png: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    dims: PositiveDimsU32,
    opaque_rgb24: bool,
    crc32_fn: *const fn (*const [4]u8, []const u8) u32,
) !void {
    png.appendSliceAssumeCapacity(&png_signature);

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], dims.w, .big);
    std.mem.writeInt(u32, ihdr[4..8], dims.h, .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = if (opaque_rgb24) 2 else 6; // RGB or RGBA
    ihdr[10] = 0; // deflate compression
    ihdr[11] = 0; // adaptive filter method
    ihdr[12] = 0; // non-interlaced
    try writeChunk(png, allocator, "IHDR", &ihdr, crc32_fn);
}

fn assemblePngAlloc(
    allocator: std.mem.Allocator,
    dims: PositiveDimsU32,
    opaque_rgb24: bool,
    idat_bytes: []const u8,
    crc32_fn: *const fn (*const [4]u8, []const u8) u32,
) ![]u8 {
    var png: std.ArrayList(u8) = .empty;
    errdefer png.deinit(allocator);
    try png.ensureTotalCapacity(allocator, 8 + 25 + 12 + idat_bytes.len + 12);

    try writePngHeaderAndIhdr(&png, allocator, dims, opaque_rgb24, crc32_fn);
    try writeChunk(&png, allocator, "IDAT", idat_bytes, crc32_fn);
    try writeChunk(&png, allocator, "IEND", &.{}, crc32_fn);

    return png.toOwnedSlice(allocator);
}

/// Encodes a strided RGBA32 image into a valid in-memory PNG using PNG `Sub`
/// row filtering and an optional external `backend` (such as `libdeflate`).
/// Uses pure-Zig streaming `Compress.Huffman` when `backend` is `null`.
pub fn encodeFastPngWithBackendAlloc(
    allocator: std.mem.Allocator,
    pixels: []const u8,
    pitch: usize,
    dims: PositiveDimsU32,
    opaque_rgb24: bool,
    backend: ?PngZlibBackend,
) ![]u8 {
    const v = try validateStridedPixels(pixels, pitch, dims, 4, null);
    const src_row_bytes = v.row_bytes;
    const w: usize = @intCast(dims.w);
    const h: usize = @intCast(dims.h);

    const dst_bpp: usize = if (opaque_rgb24) 3 else 4;
    const filtered_row_len = 1 + (std.math.mul(usize, w, dst_bpp) catch
        return error.DimensionsTooLarge);

    if (backend) |b| {
        const total_filtered = std.math.mul(usize, filtered_row_len, h) catch
            return error.DimensionsTooLarge;
        const filtered_buf = try allocator.alloc(u8, total_filtered);
        defer allocator.free(filtered_buf);

        for (0..h) |y| {
            const src_row = pixels[y * pitch .. y * pitch + src_row_bytes];
            const dst_start = y * filtered_row_len;
            const dst_row = filtered_buf[dst_start..][0..filtered_row_len];
            if (opaque_rgb24) {
                filterRowSubRgb24FromRgba(dst_row, src_row, w);
            } else {
                filterRowSubRgba(dst_row, src_row, w);
            }
        }
        const idat = try b.compress_zlib(allocator, filtered_buf, b.level);
        defer allocator.free(idat);
        return assemblePngAlloc(
            allocator,
            dims,
            opaque_rgb24,
            idat,
            b.crc32_chunk,
        );
    }

    const row_buf = try allocator.alloc(u8, filtered_row_len);
    defer allocator.free(row_buf);

    // Heap-allocate the 64 KiB Huffman block buffer to keep stack usage low.
    const flate_buf = try allocator.alloc(
        u8,
        std.compress.flate.max_window_len,
    );
    defer allocator.free(flate_buf);

    var idat_aw = std.Io.Writer.Allocating.init(allocator);
    defer idat_aw.deinit();
    try idat_aw.ensureUnusedCapacity(
        @max(@as(usize, 4096), (w * h * dst_bpp) / 4),
    );

    var comp = try std.compress.flate.Compress.Huffman.init(
        &idat_aw.writer,
        flate_buf,
        .zlib,
    );

    for (0..h) |y| {
        const src_row = pixels[y * pitch .. y * pitch + src_row_bytes];
        if (opaque_rgb24) {
            filterRowSubRgb24FromRgba(row_buf, src_row, w);
        } else {
            filterRowSubRgba(row_buf, src_row, w);
        }
        try comp.writer.writeAll(row_buf);
    }
    try comp.finish();

    return assemblePngAlloc(
        allocator,
        dims,
        opaque_rgb24,
        idat_aw.written(),
        defaultCrc32Chunk,
    );
}

fn adler32Combine(adler1: u32, adler2: u32, len2: usize) u32 {
    const base: u64 = 65521;
    const rem: u64 = @intCast(len2 % base);
    var sum1: u64 = adler1 & 0xFFFF;
    var sum2: u64 = (rem * sum1) % base;
    sum1 += (adler2 & 0xFFFF) + base - 1;
    sum2 += ((adler1 >> 16) & 0xFFFF) + ((adler2 >> 16) & 0xFFFF) + base - rem;
    if (sum1 >= base) sum1 -= base;
    if (sum1 >= base) sum1 -= base;
    if (sum2 >= (base << 1)) sum2 -= (base << 1);
    if (sum2 >= base) sum2 -= base;
    return @intCast(sum1 | (sum2 << 16));
}

fn compressFlateStrip(
    allocator: std.mem.Allocator,
    slice: []const u8,
    mode: FastPngMode,
    is_last: bool,
) !std.ArrayList(u8) {
    const flate_buf = try allocator.alloc(
        u8,
        std.compress.flate.max_window_len,
    );
    defer allocator.free(flate_buf);

    var aw = std.Io.Writer.Allocating.init(allocator);
    errdefer aw.deinit();
    try aw.ensureUnusedCapacity(@max(@as(usize, 4096), slice.len / 2));

    switch (mode) {
        .huffman => {
            var comp = try std.compress.flate.Compress.Huffman.init(
                &aw.writer,
                flate_buf,
                .raw,
            );
            try comp.writer.writeAll(slice);
            if (is_last) {
                try comp.finish();
            } else {
                try comp.writer.flush();
            }
        },
        .level_1 => {
            const comp = try allocator.create(std.compress.flate.Compress);
            defer allocator.destroy(comp);
            comp.* = try std.compress.flate.Compress.init(
                &aw.writer,
                flate_buf,
                .raw,
                .level_1,
            );
            try comp.writer.writeAll(slice);
            if (is_last) {
                try comp.finish();
            } else {
                try comp.writer.flush();
            }
        },
    }
    return aw.toArrayList();
}

/// Encodes a strided RGBA32 image into a valid in-memory PNG using parallel
/// PNG row filtering (`filter`: `.sub` or `.paeth`) and parallel
/// `std.compress.flate` strips stitched into a single RFC 1950 zlib stream via
/// byte-aligned `flush()` and `adler32Combine`.
///
/// `allocator` **MUST** be thread-safe (e.g. `init.gpa` or an `ArenaAllocator`
/// backed by a thread-safe child allocator) because worker strips allocate
/// concurrently.
///
/// When `backend` is non-null:
/// - Its `crc32_chunk` is always used for PNG chunk CRCs (e.g. hardware
///   `libdeflate_crc32`).
/// - For `.level_1` when `num_workers <= 2` (low-core hosts or small frames),
///   delegates compression to `backend.compress_zlib` (`libdeflate` L1 is
///   ~2-3x faster than 1-2 core pure-Zig `level_1`).
pub fn encodeFastPngParallelAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    pixels: []const u8,
    pitch: usize,
    dims: PositiveDimsU32,
    opaque_rgb24: bool,
    mode: FastPngMode,
    filter: PngFilter,
    backend: ?PngZlibBackend,
) ![]u8 {
    const v = try validateStridedPixels(pixels, pitch, dims, 4, null);
    const src_row_bytes = v.row_bytes;
    const w: usize = @intCast(dims.w);
    const h: usize = @intCast(dims.h);

    const dst_bpp: usize = if (opaque_rgb24) 3 else 4;
    const filtered_row_len = 1 + (std.math.mul(usize, w, dst_bpp) catch
        return error.DimensionsTooLarge);
    const total_filtered = std.math.mul(usize, filtered_row_len, h) catch
        return error.DimensionsTooLarge;
    const filtered_buf = try allocator.alloc(u8, total_filtered);
    defer allocator.free(filtered_buf);

    const max_w = parallel.workerCount();

    const FilterCtx = struct {
        const Self = @This();
        src: []const u8,
        dst: []u8,
        src_pitch: usize,
        src_row_len: usize,
        dst_row_len: usize,
        width: usize,
        rgb24: bool,
        row_filter: PngFilter,

        fn work(self: Self, _: usize, start_y: usize, end_y: usize) void {
            for (start_y..end_y) |y| {
                const src_off = y * self.src_pitch;
                const dst_off = y * self.dst_row_len;
                const src_row = self.src[src_off..][0..self.src_row_len];
                const dst_row = self.dst[dst_off..][0..self.dst_row_len];
                switch (self.row_filter) {
                    .sub => if (self.rgb24) {
                        filterRowSubRgb24FromRgba(dst_row, src_row, self.width);
                    } else {
                        filterRowSubRgba(dst_row, src_row, self.width);
                    },
                    .paeth => {
                        const prev_row: ?[]const u8 = if (y > 0) blk: {
                            const po = (y - 1) * self.src_pitch;
                            break :blk self.src[po..][0..self.src_row_len];
                        } else null;
                        if (self.rgb24) {
                            filterRowPaethRgb24FromRgba(
                                dst_row,
                                src_row,
                                prev_row,
                                self.width,
                            );
                        } else {
                            filterRowPaethRgba(
                                dst_row,
                                src_row,
                                prev_row,
                                self.width,
                            );
                        }
                    },
                }
            }
        }
    };
    parallel.parallelRanges(
        io,
        h,
        64,
        max_w,
        FilterCtx{
            .src = pixels,
            .dst = filtered_buf,
            .src_pitch = pitch,
            .src_row_len = src_row_bytes,
            .dst_row_len = filtered_row_len,
            .width = w,
            .rgb24 = opaque_rgb24,
            .row_filter = filter,
        },
        FilterCtx.work,
    );

    return encodeFilteredPngParallelAlloc(
        allocator,
        io,
        filtered_buf,
        dims,
        opaque_rgb24,
        mode,
        backend,
    );
}

/// Encodes already-filtered PNG scanlines (`(1 + dims.w * bpp) * dims.h` bytes,
/// e.g. produced by a GPU compute shader) into a complete PNG file using
/// parallel `std.compress.flate` strips (or `backend.compress_zlib` when
/// `num_w <= 2` in `.level_1` mode). Caller owns the returned slice.
pub fn encodeFilteredPngParallelAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    filtered_buf: []const u8,
    dims: PositiveDimsU32,
    opaque_rgb24: bool,
    mode: FastPngMode,
    backend: ?PngZlibBackend,
) ![]u8 {
    if (dims.w == 0 or dims.h == 0) return error.InvalidDimensions;
    const w: usize = @intCast(dims.w);
    const h: usize = @intCast(dims.h);
    const dst_bpp: usize = if (opaque_rgb24) 3 else 4;
    const filtered_row_len = 1 + (std.math.mul(usize, w, dst_bpp) catch
        return error.DimensionsTooLarge);
    const total_filtered = std.math.mul(usize, filtered_row_len, h) catch
        return error.DimensionsTooLarge;
    if (filtered_buf.len != total_filtered) return error.InvalidFilteredSize;

    const max_w = parallel.workerCount();
    const crc_fn = if (backend) |b| b.crc32_chunk else defaultCrc32Chunk;
    const min_strip_bytes: usize = 64 * 1024;
    const num_w = if (total_filtered <= min_strip_bytes or max_w <= 1)
        1
    else
        @min(max_w, @divCeil(total_filtered, min_strip_bytes));

    if (backend) |b| {
        const prefer_native = switch (mode) {
            .level_1 => num_w <= 2,
            .huffman => false,
        };
        if (prefer_native) {
            const idat = try b.compress_zlib(allocator, filtered_buf, b.level);
            defer allocator.free(idat);
            return assemblePngAlloc(
                allocator,
                dims,
                opaque_rgb24,
                idat,
                b.crc32_chunk,
            );
        }
    }

    var strip_outs: [parallel.default_max_workers]std.ArrayList(u8) =
        @splat(.empty);
    var strip_adlers: [parallel.default_max_workers]u32 = @splat(1);
    var strip_lens: [parallel.default_max_workers]usize = @splat(0);
    var strip_errs: [parallel.default_max_workers]?anyerror = @splat(null);
    defer for (&strip_outs) |*s| s.deinit(allocator);

    const FlateCtx = struct {
        const Self = @This();
        alloc: std.mem.Allocator,
        src: []const u8,
        png_mode: FastPngMode,
        total_workers: usize,
        outs: *[parallel.default_max_workers]std.ArrayList(u8),
        adlers: *[parallel.default_max_workers]u32,
        lens: *[parallel.default_max_workers]usize,
        errs: *[parallel.default_max_workers]?anyerror,

        fn work(
            self: Self,
            worker_idx: usize,
            start: usize,
            end: usize,
        ) void {
            const slice = self.src[start..end];
            self.lens[worker_idx] = slice.len;
            self.adlers[worker_idx] = std.hash.Adler32.hash(slice);
            const is_last = (worker_idx + 1 == self.total_workers);
            self.outs[worker_idx] = compressFlateStrip(
                self.alloc,
                slice,
                self.png_mode,
                is_last,
            ) catch |err| {
                self.errs[worker_idx] = err;
                return;
            };
        }
    };

    parallel.parallelRanges(
        io,
        total_filtered,
        min_strip_bytes,
        num_w,
        FlateCtx{
            .alloc = allocator,
            .src = filtered_buf,
            .png_mode = mode,
            .total_workers = num_w,
            .outs = &strip_outs,
            .adlers = &strip_adlers,
            .lens = &strip_lens,
            .errs = &strip_errs,
        },
        FlateCtx.work,
    );

    for (strip_errs[0..num_w]) |err_opt| {
        if (err_opt) |err| return err;
    }

    var idat_len: usize = 2 + 4;
    for (strip_outs[0..num_w]) |s| {
        idat_len += s.items.len;
    }
    const idat_len_u32 = std.math.cast(u32, idat_len) orelse
        return error.PayloadTooLarge;

    var png: std.ArrayList(u8) = .empty;
    errdefer png.deinit(allocator);
    try png.ensureTotalCapacityPrecise(
        allocator,
        8 + 25 + 12 + idat_len + 12,
    );

    try writePngHeaderAndIhdr(&png, allocator, dims, opaque_rgb24, crc_fn);

    var len_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_be, idat_len_u32, .big);
    png.appendSliceAssumeCapacity(&len_be);
    png.appendSliceAssumeCapacity("IDAT");

    const idat_start = png.items.len;
    png.appendSliceAssumeCapacity(&.{ 0x78, 0x01 });
    var combined_adler: u32 = strip_adlers[0];
    for (0..num_w) |i| {
        png.appendSliceAssumeCapacity(strip_outs[i].items);
        if (i > 0) {
            combined_adler = adler32Combine(
                combined_adler,
                strip_adlers[i],
                strip_lens[i],
            );
        }
    }
    var adler_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &adler_be, combined_adler, .big);
    png.appendSliceAssumeCapacity(&adler_be);

    var crc_be: [4]u8 = undefined;
    std.mem.writeInt(
        u32,
        &crc_be,
        crc_fn("IDAT", png.items[idat_start..]),
        .big,
    );
    png.appendSliceAssumeCapacity(&crc_be);

    try writeChunk(&png, allocator, "IEND", &.{}, crc_fn);
    return png.toOwnedSlice(allocator);
}

test "isRgbaOpaque detects opaque vs transparent pixels across SIMD tails" {
    // 10x2 opaque image (exercises 8-pixel SIMD chunk + 2-pixel scalar tail).
    var pixels: [10 * 2 * 4]u8 = @splat(255);
    try std.testing.expect(
        isRgbaOpaque(&pixels, 10 * 4, .{ .w = 10, .h = 2 }),
    );

    // Transparency in SIMD lane.
    pixels[5 * 4 + 3] = 254;
    try std.testing.expect(
        !isRgbaOpaque(&pixels, 10 * 4, .{ .w = 10, .h = 2 }),
    );
    pixels[5 * 4 + 3] = 255;

    // Transparency in scalar tail of row 1.
    pixels[(10 + 9) * 4 + 3] = 0;
    try std.testing.expect(
        !isRgbaOpaque(&pixels, 10 * 4, .{ .w = 10, .h = 2 }),
    );
}

test "packRgbaToRgb24 strips alpha and respects padded pitch" {
    const padded = [_]u8{
        10, 20, 30, 255, 40, 50, 60, 255, 99, 99, 99, 99,
        70, 80, 90, 255, 1,  2,  3,  255, 88, 88, 88, 88,
    };
    var out: [2 * 2 * 3]u8 = undefined;
    const packed_rgb = packRgbaToRgb24(&out, &padded, 12, .{ .w = 2, .h = 2 });
    try std.testing.expectEqualSlices(
        u8,
        &.{ 10, 20, 30, 40, 50, 60, 70, 80, 90, 1, 2, 3 },
        packed_rgb,
    );
}

test "encodeFastPngWithBackendAlloc roundtrips RGB24 and RGBA32" {
    const allocator = std.testing.allocator;
    const pixels = [_]u8{
        10, 20, 30, 255, 40, 50, 60, 255, 70,  80,  90,  255,
        15, 25, 35, 200, 45, 55, 65, 128, 100, 110, 120, 255,
    };

    inline for (.{ true, false }) |opaque_rgb| {
        const png = try encodeFastPngWithBackendAlloc(
            allocator,
            &pixels,
            3 * 4,
            .{ .w = 3, .h = 2 },
            opaque_rgb,
            null,
        );
        defer allocator.free(png);

        try std.testing.expect(std.mem.startsWith(u8, png, &png_signature));
        // Verify IHDR color type (byte offset 8 sig + 4 len + 4 type + 9).
        const expected_ct: u8 = if (opaque_rgb) 2 else 6;
        try std.testing.expectEqual(expected_ct, png[8 + 8 + 9]);

        // Locate IDAT chunk right after IHDR (8 + 25 = 33).
        const idat_len = std.mem.readInt(u32, png[33..37], .big);
        try std.testing.expectEqualStrings("IDAT", png[37..41]);
        const idat = png[41 .. 41 + idat_len];

        // Decompress IDAT zlib stream and unfilter Sub scanlines.
        var reader = std.Io.Reader.fixed(idat);
        var flate_buf: [std.compress.flate.max_window_len]u8 = undefined;
        var decomp: std.compress.flate.Decompress = .init(
            &reader,
            .zlib,
            &flate_buf,
        );
        var raw_aw = std.Io.Writer.Allocating.init(allocator);
        defer raw_aw.deinit();
        _ = try decomp.reader.streamRemaining(&raw_aw.writer);
        const raw = raw_aw.written();

        const bpp: usize = if (opaque_rgb) 3 else 4;
        const row_stride = 1 + 3 * bpp;
        try std.testing.expectEqual(row_stride * 2, raw.len);

        for (0..2) |y| {
            const row = raw[y * row_stride .. (y + 1) * row_stride];
            try std.testing.expectEqual(@as(u8, 1), row[0]);
            var recon: [12]u8 = undefined;
            for (0..3 * bpp) |i| {
                const left: u8 = if (i >= bpp) recon[i - bpp] else 0;
                recon[i] = row[1 + i] +% left;
            }
            for (0..3) |x| {
                const src_off = (y * 3 + x) * 4;
                const dst_off = x * bpp;
                try std.testing.expectEqual(
                    pixels[src_off + 0],
                    recon[dst_off + 0],
                );
                try std.testing.expectEqual(
                    pixels[src_off + 1],
                    recon[dst_off + 1],
                );
                try std.testing.expectEqual(
                    pixels[src_off + 2],
                    recon[dst_off + 2],
                );
                if (!opaque_rgb) {
                    try std.testing.expectEqual(
                        pixels[src_off + 3],
                        recon[dst_off + 3],
                    );
                }
            }
        }
    }
}

test "encodeFastPngWithBackendAlloc respects padded pitch on opaque RGB24" {
    const allocator = std.testing.allocator;
    const padded = [_]u8{
        10, 20, 30, 255, 40, 50, 60, 255, 99, 99, 99, 99,
        70, 80, 90, 255, 1,  2,  3,  255, 88, 88, 88, 88,
    };
    const png = try encodeFastPngWithBackendAlloc(
        allocator,
        &padded,
        12,
        .{ .w = 2, .h = 2 },
        true,
        null,
    );
    defer allocator.free(png);

    const idat_len = std.mem.readInt(u32, png[33..37], .big);
    var reader = std.Io.Reader.fixed(png[41 .. 41 + idat_len]);
    var flate_buf: [std.compress.flate.max_window_len]u8 = undefined;
    var decomp: std.compress.flate.Decompress = .init(
        &reader,
        .zlib,
        &flate_buf,
    );
    var raw_aw = std.Io.Writer.Allocating.init(allocator);
    defer raw_aw.deinit();
    _ = try decomp.reader.streamRemaining(&raw_aw.writer);
    // Row 0: filter=1, [10,20,30], [40-10,50-20,60-30] = [30,30,30]
    // Row 1: filter=1, [70,80,90], [1-70,2-80,3-90] (mod 256)
    try std.testing.expectEqualSlices(
        u8,
        &.{
            1, 10, 20, 30, 30,  30,  30,
            1, 70, 80, 90, 187, 178, 169,
        },
        raw_aw.written(),
    );
}

test "encodeFastPngWithBackendAlloc invokes external zlib and CRC backend" {
    const allocator = std.testing.allocator;
    const Spy = struct {
        var compress_calls: usize = 0;
        var crc_calls: usize = 0;
        var last_level: u8 = 0;

        fn compress(
            alloc: std.mem.Allocator,
            input: []const u8,
            level: u8,
        ) ![]u8 {
            compress_calls += 1;
            last_level = level;
            const flate_buf = try alloc.alloc(
                u8,
                std.compress.flate.max_window_len,
            );
            defer alloc.free(flate_buf);
            var aw = std.Io.Writer.Allocating.init(alloc);
            defer aw.deinit();
            try aw.ensureUnusedCapacity(@max(@as(usize, 64), input.len));
            var comp = try std.compress.flate.Compress.Huffman.init(
                &aw.writer,
                flate_buf,
                .zlib,
            );
            try comp.writer.writeAll(input);
            try comp.finish();
            return alloc.dupe(u8, aw.written());
        }

        fn crc(chunk_type: *const [4]u8, data: []const u8) u32 {
            crc_calls += 1;
            return defaultCrc32Chunk(chunk_type, data);
        }
    };
    Spy.compress_calls = 0;
    Spy.crc_calls = 0;
    Spy.last_level = 0;

    const padded = [_]u8{
        10, 20, 30, 255, 40, 50, 60, 255, 99, 99, 99, 99,
        70, 80, 90, 255, 1,  2,  3,  255, 88, 88, 88, 88,
    };
    const png = try encodeFastPngWithBackendAlloc(
        allocator,
        &padded,
        12,
        .{ .w = 2, .h = 2 },
        true,
        .{
            .compress_zlib = Spy.compress,
            .crc32_chunk = Spy.crc,
            .level = 3,
        },
    );
    defer allocator.free(png);

    try std.testing.expectEqual(@as(usize, 1), Spy.compress_calls);
    // IHDR + IDAT + IEND = 3 chunks.
    try std.testing.expectEqual(@as(usize, 3), Spy.crc_calls);
    try std.testing.expectEqual(@as(u8, 3), Spy.last_level);

    const idat_len = std.mem.readInt(u32, png[33..37], .big);
    var reader = std.Io.Reader.fixed(png[41 .. 41 + idat_len]);
    var flate_buf: [std.compress.flate.max_window_len]u8 = undefined;
    var decomp: std.compress.flate.Decompress = .init(
        &reader,
        .zlib,
        &flate_buf,
    );
    var raw_aw = std.Io.Writer.Allocating.init(allocator);
    defer raw_aw.deinit();
    _ = try decomp.reader.streamRemaining(&raw_aw.writer);
    try std.testing.expectEqualSlices(
        u8,
        &.{
            1, 10, 20, 30, 30,  30,  30,
            1, 70, 80, 90, 187, 178, 169,
        },
        raw_aw.written(),
    );
}

test "encodeFastPngParallelAlloc roundtrips multi-worker huffman and level_1" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    // 256x256 RGB24 = 196 KiB filtered -> fans out across multiple workers.
    const w: u32 = 256;
    const h: u32 = 256;
    const pitch: usize = w * 4;
    const pixels = try allocator.alloc(u8, pitch * h);
    defer allocator.free(pixels);
    for (0..h) |y| {
        for (0..w) |x| {
            const off = y * pitch + x * 4;
            pixels[off + 0] = @truncate(x *% 3 +% y);
            pixels[off + 1] = @truncate(y *% 5 +% (x >> 1));
            pixels[off + 2] = @truncate((x ^ y) *% 7);
            pixels[off + 3] = 255;
        }
    }

    const expected_png = try encodeFastPngWithBackendAlloc(
        allocator,
        pixels,
        pitch,
        .{ .w = w, .h = h },
        true,
        null,
    );
    defer allocator.free(expected_png);
    const exp_idat_len = std.mem.readInt(u32, expected_png[33..37], .big);
    var exp_r = std.Io.Reader.fixed(expected_png[41 .. 41 + exp_idat_len]);
    var fb: [std.compress.flate.max_window_len]u8 = undefined;
    var exp_d: std.compress.flate.Decompress = .init(&exp_r, .zlib, &fb);
    var exp_aw = std.Io.Writer.Allocating.init(allocator);
    defer exp_aw.deinit();
    _ = try exp_d.reader.streamRemaining(&exp_aw.writer);

    inline for (.{ FastPngMode.huffman, FastPngMode.level_1 }) |mode| {
        const png = try encodeFastPngParallelAlloc(
            allocator,
            io,
            pixels,
            pitch,
            .{ .w = w, .h = h },
            true,
            mode,
            .sub,
            null,
        );
        defer allocator.free(png);

        const idat_len = std.mem.readInt(u32, png[33..37], .big);
        var r = std.Io.Reader.fixed(png[41 .. 41 + idat_len]);
        var decomp: std.compress.flate.Decompress = .init(&r, .zlib, &fb);
        var got_aw = std.Io.Writer.Allocating.init(allocator);
        defer got_aw.deinit();
        _ = try decomp.reader.streamRemaining(&got_aw.writer);
        try std.testing.expectEqualSlices(
            u8,
            exp_aw.written(),
            got_aw.written(),
        );
    }

    // Exercise inline num_w == 1, non-opaque RGBA32, and padded pitch.
    const small_padded = [_]u8{
        10, 20, 30, 128, 40, 50, 60, 255, 99, 99, 99, 99,
        70, 80, 90, 64,  1,  2,  3,  200, 88, 88, 88, 88,
    };
    const small_png = try encodeFastPngParallelAlloc(
        allocator,
        io,
        &small_padded,
        12,
        .{ .w = 2, .h = 2 },
        false,
        .level_1,
        .sub,
        null,
    );
    defer allocator.free(small_png);
    try std.testing.expectEqual(@as(u8, 6), small_png[8 + 8 + 9]);
    const s_idat_len = std.mem.readInt(u32, small_png[33..37], .big);
    var sr = std.Io.Reader.fixed(small_png[41 .. 41 + s_idat_len]);
    var s_decomp: std.compress.flate.Decompress = .init(&sr, .zlib, &fb);
    var s_aw = std.Io.Writer.Allocating.init(allocator);
    defer s_aw.deinit();
    _ = try s_decomp.reader.streamRemaining(&s_aw.writer);
    try std.testing.expectEqual(
        @as(usize, (1 + 2 * 4) * 2),
        s_aw.written().len,
    );

    // Verify adler32Combine wraparound when len2 >= 65521.
    const big_len: usize = 70_000;
    const part1 = try allocator.alloc(u8, 5000);
    defer allocator.free(part1);
    const part2 = try allocator.alloc(u8, big_len);
    defer allocator.free(part2);
    for (part1, 0..) |*b, i| b.* = @truncate(i *% 17 +% 3);
    for (part2, 0..) |*b, i| b.* = @truncate(i *% 29 +% 7);
    var full_adler: std.hash.Adler32 = .{};
    full_adler.update(part1);
    full_adler.update(part2);
    const combined = adler32Combine(
        std.hash.Adler32.hash(part1),
        std.hash.Adler32.hash(part2),
        part2.len,
    );
    try std.testing.expectEqual(full_adler.adler, combined);
}

test "encodeFastPngParallelAlloc Paeth filter reconstructs RGB24 and RGBA32" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const w: usize = 5;
    const h: usize = 4;
    const pitch: usize = w * 4 + 8;
    var pixels: [pitch * h]u8 = @splat(0xEE);
    for (0..h) |y| {
        for (0..w) |x| {
            const off = y * pitch + x * 4;
            pixels[off + 0] = @truncate(x *% 37 +% y *% 19 +% 5);
            pixels[off + 1] = @truncate(y *% 53 +% x *% 11 +% 90);
            pixels[off + 2] = @truncate((x ^ y) *% 29 +% 140);
            pixels[off + 3] = if ((x + y) % 2 == 0) 255 else 120;
        }
    }

    inline for (.{ true, false }) |opaque_rgb| {
        const png = try encodeFastPngParallelAlloc(
            allocator,
            io,
            &pixels,
            pitch,
            .{ .w = w, .h = h },
            opaque_rgb,
            .level_1,
            .paeth,
            null,
        );
        defer allocator.free(png);

        const idat_len = std.mem.readInt(u32, png[33..37], .big);
        var r = std.Io.Reader.fixed(png[41 .. 41 + idat_len]);
        var fb: [std.compress.flate.max_window_len]u8 = undefined;
        var decomp: std.compress.flate.Decompress = .init(&r, .zlib, &fb);
        var raw_aw = std.Io.Writer.Allocating.init(allocator);
        defer raw_aw.deinit();
        _ = try decomp.reader.streamRemaining(&raw_aw.writer);
        const raw = raw_aw.written();

        const bpp: usize = if (opaque_rgb) 3 else 4;
        const row_len = w * bpp;
        const row_stride = 1 + row_len;
        try std.testing.expectEqual(row_stride * h, raw.len);

        var prev_recon: [w * 4]u8 = @splat(0);
        var cur_recon: [w * 4]u8 = @splat(0);
        for (0..h) |y| {
            const row = raw[y * row_stride .. (y + 1) * row_stride];
            try std.testing.expectEqual(@as(u8, 4), row[0]);
            for (0..row_len) |i| {
                const a: u8 = if (i >= bpp) cur_recon[i - bpp] else 0;
                const b: u8 = if (y > 0) prev_recon[i] else 0;
                const c_val: u8 = if (y > 0 and i >= bpp)
                    prev_recon[i - bpp]
                else
                    0;
                cur_recon[i] = row[1 + i] +% paethPredictor(a, b, c_val);
            }
            for (0..w) |x| {
                const s = y * pitch + x * 4;
                const d = x * bpp;
                try std.testing.expectEqual(pixels[s + 0], cur_recon[d + 0]);
                try std.testing.expectEqual(pixels[s + 1], cur_recon[d + 1]);
                try std.testing.expectEqual(pixels[s + 2], cur_recon[d + 2]);
                if (!opaque_rgb) {
                    try std.testing.expectEqual(
                        pixels[s + 3],
                        cur_recon[d + 3],
                    );
                }
            }
            @memcpy(prev_recon[0..row_len], cur_recon[0..row_len]);
        }
    }
}

test "SIMD isRgbaOpaque, packRgbaToRgb24, and Sub/Paeth filters match scalar" {
    const w: usize = 19;
    const h: usize = 3;
    const pitch: usize = w * 4 + 8;
    var px: [pitch * h]u8 = @splat(0xAA);
    for (0..h) |y| {
        for (0..w) |x| {
            const off = y * pitch + x * 4;
            px[off + 0] = @intCast((x * 37 + y * 19) & 0xFF);
            px[off + 1] = @intCast((x * 53 + y * 29 + 7) & 0xFF);
            px[off + 2] = @intCast((x * 11 + y * 43 + 13) & 0xFF);
            px[off + 3] = 255;
        }
    }
    try std.testing.expect(isRgbaOpaque(&px, pitch, .{ .w = w, .h = h }));
    px[2 * pitch + 18 * 4 + 3] = 254;
    try std.testing.expect(!isRgbaOpaque(&px, pitch, .{ .w = w, .h = h }));
    px[2 * pitch + 18 * 4 + 3] = 255;

    var packed_rgb: [w * h * 3]u8 = undefined;
    const out_rgb = packRgbaToRgb24(
        &packed_rgb,
        &px,
        pitch,
        .{ .w = w, .h = h },
    );
    for (0..h) |y| {
        for (0..w) |x| {
            const s = y * pitch + x * 4;
            const d = (y * w + x) * 3;
            try std.testing.expectEqualSlices(
                u8,
                px[s .. s + 3],
                out_rgb[d .. d + 3],
            );
        }
    }

    // Verify SIMD + scalar tail on w = 19 for Sub and Paeth (RGBA & RGB24).
    const row0 = px[0 .. w * 4];
    const row1 = px[pitch .. pitch + w * 4];
    var dst_rgba: [1 + w * 4]u8 = undefined;
    var dst_rgb: [1 + w * 3]u8 = undefined;

    filterRowSubRgba(&dst_rgba, row1, w);
    try std.testing.expectEqual(@as(u8, 1), dst_rgba[0]);
    for (0..w * 4) |i| {
        const exp = if (i < 4) row1[i] else row1[i] -% row1[i - 4];
        try std.testing.expectEqual(exp, dst_rgba[1 + i]);
    }

    filterRowSubRgb24FromRgba(&dst_rgb, row1, w);
    try std.testing.expectEqual(@as(u8, 1), dst_rgb[0]);
    for (0..w) |x| {
        for (0..3) |c| {
            const cur = row1[x * 4 + c];
            const left = if (x == 0) 0 else row1[(x - 1) * 4 + c];
            try std.testing.expectEqual(cur -% left, dst_rgb[1 + x * 3 + c]);
        }
    }

    filterRowPaethRgba(&dst_rgba, row1, row0, w);
    try std.testing.expectEqual(@as(u8, 4), dst_rgba[0]);
    for (0..w * 4) |i| {
        const a: u8 = if (i < 4) 0 else row1[i - 4];
        const b: u8 = row0[i];
        const c_val: u8 = if (i < 4) 0 else row0[i - 4];
        try std.testing.expectEqual(
            row1[i] -% paethPredictor(a, b, c_val),
            dst_rgba[1 + i],
        );
    }

    filterRowPaethRgb24FromRgba(&dst_rgb, row1, row0, w);
    try std.testing.expectEqual(@as(u8, 4), dst_rgb[0]);
    for (0..w) |x| {
        for (0..3) |c| {
            const a: u8 = if (x == 0) 0 else row1[(x - 1) * 4 + c];
            const b: u8 = row0[x * 4 + c];
            const c_val: u8 = if (x == 0) 0 else row0[(x - 1) * 4 + c];
            try std.testing.expectEqual(
                row1[x * 4 + c] -% paethPredictor(a, b, c_val),
                dst_rgb[1 + x * 3 + c],
            );
        }
    }
}

fn oracleIsRgbaOpaque(
    pixels: []const u8,
    pitch: usize,
    dims: PositiveDimsU32,
) bool {
    const w: usize = @intCast(dims.w);
    const h: usize = @intCast(dims.h);
    for (0..h) |y| {
        const row = pixels[y * pitch .. y * pitch + w * 4];
        for (0..w) |x| {
            if (row[x * 4 + 3] != 255) return false;
        }
    }
    return true;
}

fn verifyRgbaHelpers(
    pixels: []const u8,
    pitch: usize,
    dims: PositiveDimsU32,
) !void {
    try std.testing.expectEqual(
        oracleIsRgbaOpaque(pixels, pitch, dims),
        isRgbaOpaque(pixels, pitch, dims),
    );

    const w: usize = @intCast(dims.w);
    const h: usize = @intCast(dims.h);
    var rgb_buf: [24 * 8 * 3]u8 = undefined;
    const packed_rgb = packRgbaToRgb24(&rgb_buf, pixels, pitch, dims);
    try std.testing.expectEqual(w * h * 3, packed_rgb.len);

    var off: usize = 0;
    for (0..h) |y| {
        const row = pixels[y * pitch .. y * pitch + w * 4];
        for (0..w) |x| {
            try std.testing.expectEqual(row[x * 4 + 0], packed_rgb[off + 0]);
            try std.testing.expectEqual(row[x * 4 + 1], packed_rgb[off + 1]);
            try std.testing.expectEqual(row[x * 4 + 2], packed_rgb[off + 2]);
            off += 3;
        }
    }
}

fn fuzzFastPngRgbaHelpers(_: void, smith: *std.testing.Smith) !void {
    const w: u32 = smith.valueRangeAtMost(u8, 1, 24);
    const h: u32 = smith.valueRangeAtMost(u8, 1, 8);
    const pad: usize = smith.valueRangeAtMost(u8, 0, 16);
    const pitch: usize = @as(usize, w) * 4 + pad;
    const total = pitch * @as(usize, h);

    var px_buf: [(24 * 4 + 16) * 8]u8 = undefined;
    const pixels = px_buf[0..total];
    smith.bytes(pixels);

    // Explicitly exercise opaque & near-opaque images across SIMD tails.
    if (smith.value(bool)) {
        for (0..h) |y| {
            for (0..w) |x| {
                pixels[y * pitch + x * 4 + 3] = 255;
            }
        }
        if (smith.value(bool)) {
            const bx = smith.index(w);
            const by = smith.index(h);
            pixels[by * pitch + bx * 4 + 3] = smith.value(u8);
        }
    }

    try verifyRgbaHelpers(pixels, pitch, .{ .w = w, .h = h });
}

test "fuzz termgfx fast_png SIMD RGBA helpers vs scalar oracle" {
    try std.testing.fuzz({}, fuzzFastPngRgbaHelpers, .{});
}

fn verifyPngChunks(
    png: []const u8,
    dims: PositiveDimsU32,
    opaque_rgb24: bool,
) !void {
    const sig = "\x89PNG\r\n\x1a\n";
    try std.testing.expect(png.len >= sig.len + 12);
    try std.testing.expectEqualSlices(u8, sig, png[0..8]);

    var pos: usize = 8;
    var saw_ihdr = false;
    var saw_idat = false;
    var saw_iend = false;

    while (pos < png.len) {
        try std.testing.expect(!saw_iend);
        try std.testing.expect(pos + 12 <= png.len);
        const chunk_len = std.mem.readInt(u32, png[pos..][0..4], .big);
        const chunk_type = png[pos + 4 .. pos + 8];
        const data_start = pos + 8;
        const data_end = data_start + @as(usize, chunk_len);
        try std.testing.expect(data_end + 4 <= png.len);

        const stored_crc = std.mem.readInt(u32, png[data_end..][0..4], .big);
        var crc = std.hash.Crc32.init();
        crc.update(png[pos + 4 .. data_end]);
        try std.testing.expectEqual(crc.final(), stored_crc);

        if (std.mem.eql(u8, chunk_type, "IHDR")) {
            try std.testing.expect(!saw_ihdr and pos == 8);
            try std.testing.expectEqual(@as(u32, 13), chunk_len);
            const ihdr_w = std.mem.readInt(u32, png[data_start..][0..4], .big);
            const ihdr_h = std.mem.readInt(
                u32,
                png[data_start + 4 ..][0..4],
                .big,
            );
            try std.testing.expectEqual(dims.w, ihdr_w);
            try std.testing.expectEqual(dims.h, ihdr_h);
            const exp_color: u8 = if (opaque_rgb24) 2 else 6;
            try std.testing.expectEqualSlices(
                u8,
                &.{ 8, exp_color, 0, 0, 0 },
                png[data_start + 8 .. data_start + 13],
            );
            saw_ihdr = true;
        } else if (std.mem.eql(u8, chunk_type, "IDAT")) {
            try std.testing.expect(saw_ihdr and !saw_iend);
            saw_idat = true;
        } else if (std.mem.eql(u8, chunk_type, "IEND")) {
            try std.testing.expect(saw_ihdr and saw_idat);
            try std.testing.expectEqual(@as(u32, 0), chunk_len);
            try std.testing.expectEqual(png.len, data_end + 4);
            saw_iend = true;
        }
        pos = data_end + 4;
    }

    try std.testing.expect(saw_ihdr and saw_idat and saw_iend);
}

test "property termgfx fast_png PNG framing and CRC invariants" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x50454e47_706e6731);
    const rng = prng.random();

    var px_buf: [(19 * 4 + 12) * 13]u8 = undefined;
    for (0..32) |_| {
        const w = rng.intRangeAtMost(u32, 1, 19);
        const h = rng.intRangeAtMost(u32, 1, 13);
        const pad = rng.intRangeAtMost(usize, 0, 12);
        const pitch = @as(usize, w) * 4 + pad;
        const pixels = px_buf[0 .. pitch * @as(usize, h)];
        rng.bytes(pixels);

        const dims: PositiveDimsU32 = .{ .w = w, .h = h };
        const opaque_rgb24 = rng.boolean();
        const png = try encodeFastPngWithBackendAlloc(
            alloc,
            pixels,
            pitch,
            dims,
            opaque_rgb24,
            null,
        );
        defer alloc.free(png);
        try verifyPngChunks(png, dims, opaque_rgb24);
    }
}

test "encodePngParallelAlloc covers rgba opaque/alpha and pre_filtered" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const w: u32 = 17;
    const h: u32 = 11;
    const pitch: usize = @as(usize, w) * 4 + 8;
    const dims: PositiveDimsU32 = .{ .w = w, .h = h };

    const opaque_px = try alloc.alloc(u8, pitch * h);
    defer alloc.free(opaque_px);
    for (0..h) |y| {
        for (0..w) |x| {
            const off = y * pitch + x * 4;
            opaque_px[off + 0] = @intCast((x * 13 + y * 5) & 0xFF);
            opaque_px[off + 1] = @intCast((x * 3 + y * 17) & 0xFF);
            opaque_px[off + 2] = @intCast((x * 7 + y * 11) & 0xFF);
            opaque_px[off + 3] = 255;
        }
    }

    // 1. Opaque RGBA -> color type 2 (RGB24) via .rgba source
    const png_rgb = try encodePngParallelAlloc(
        alloc,
        io,
        .{ .rgba = .{ .pixels = opaque_px, .pitch = pitch, .dims = dims } },
        .level_1,
        .paeth,
        null,
    );
    defer alloc.free(png_rgb);
    try verifyPngChunks(png_rgb, dims, true);

    // 2. Translucent RGBA -> color type 6 (RGBA32) via .rgba source (.huffman)
    opaque_px[pitch * 5 + 3] = 128;
    const png_rgba = try encodePngParallelAlloc(
        alloc,
        io,
        .{ .rgba = .{ .pixels = opaque_px, .pitch = pitch, .dims = dims } },
        .huffman,
        .sub,
        null,
    );
    defer alloc.free(png_rgba);
    try verifyPngChunks(png_rgba, dims, false);

    // 3. Pre-filtered scanlines (.pre_filtered, filter byte 0 = None)
    const scan_row = 1 + @as(usize, w) * 3;
    const scanlines = try alloc.alloc(u8, scan_row * h);
    defer alloc.free(scanlines);
    for (0..h) |y| {
        scanlines[y * scan_row] = 0;
        for (0..@as(usize, w) * 3) |i| {
            scanlines[y * scan_row + 1 + i] = @truncate(y * 19 + i);
        }
    }
    const png_pf = try encodePngParallelAlloc(
        alloc,
        io,
        .{
            .pre_filtered = .{
                .scanlines = scanlines,
                .dims = dims,
                .opaque_rgb24 = true,
            },
        },
        .level_1,
        .sub,
        null,
    );
    defer alloc.free(png_pf);
    try verifyPngChunks(png_pf, dims, true);
}
