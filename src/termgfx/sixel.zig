const builtin = @import("builtin");
const geom = @import("geom");
const parallel = @import("parallel.zig");
const std = @import("std");

const PositiveDimsU32 = geom.PositiveDimsU32;

const max_colors: usize = 256;
const max_preview_dim: u32 = 4096;
const hist_size: usize = 32 * 32 * 32;
/// Byte length of a precomputed little-endian `u32` RGB555 histogram
/// (`32768 * 4 = 131072` bytes).
pub const hist_byte_len: usize = hist_size * @sizeOf(u32);
const hist_subsample_threshold: usize = 256 * 256;
const lut_empty: u16 = 0xFFFF;

/// Compact 16-byte histogram bucket (`u32` sums cannot overflow up to
/// `4096 * 4096 * 255 = 4,278,190,080 < maxInt(u32)`).
const HistEntry = struct {
    count: u32 = 0,
    r_sum: u32 = 0,
    g_sum: u32 = 0,
    b_sum: u32 = 0,
};

const Bucket = struct {
    key: u16,
    count: u32,
    r: u8,
    g: u8,
    b: u8,
};

const ColorBox = struct {
    start: usize,
    end: usize,
    count: u64,
    r_min: u8,
    r_max: u8,
    g_min: u8,
    g_max: u8,
    b_min: u8,
    b_max: u8,

    fn longestAxis(self: ColorBox) u2 {
        const dr = self.r_max - self.r_min;
        const dg = self.g_max - self.g_min;
        const db = self.b_max - self.b_min;
        if (dg >= dr and dg >= db) return 1;
        if (dr >= dg and dr >= db) return 0;
        return 2;
    }

    fn maxRange(self: ColorBox) u8 {
        return @max(
            self.r_max - self.r_min,
            @max(self.g_max - self.g_min, self.b_max - self.b_min),
        );
    }

    fn splitScore(self: ColorBox) u64 {
        if (self.end - self.start <= 1) return 0;
        const range: u64 = self.maxRange();
        if (range == 0) return 0;
        return range * self.count;
    }
};

const Palette = struct {
    r: [max_colors]i16 = @splat(0),
    g: [max_colors]i16 = @splat(0),
    b: [max_colors]i16 = @splat(0),
    len: usize = 0,
};

const BandEntry = packed struct(u32) {
    x: u16,
    color: u8,
    mask: u8,
};

/// 4x4 Bayer ordered dither offsets scaled to [-12..+10] for 256-color
/// palettes, tiled across 8 SIMD lanes per row.
const bayer_rows = [4]@Vector(8, i16){
    .{ -12, 0, -9, 3, -12, 0, -9, 3 },
    .{ 6, -6, 9, -3, 6, -6, 9, -3 },
    .{ -7, 4, -10, 1, -7, 4, -10, 1 },
    .{ 10, -1, 7, -4, 10, -1, 7, -4 },
};

inline fn premultiplyChannel(c: u8, a: u8) u8 {
    return @intCast((@as(u16, c) * @as(u16, a) + 127) / 255);
}

inline fn rgbToKey(r: u8, g: u8, b: u8) u16 {
    return (@as(u16, r >> 3) << 10) |
        (@as(u16, g >> 3) << 5) |
        @as(u16, b >> 3);
}

const DecLutEntry = struct {
    bytes: [4]u8,
    len: u8,
};

const dec_lut: [1024]DecLutEntry = blk: {
    @setEvalBranchQuota(10000);
    var lut: [1024]DecLutEntry = undefined;
    for (0..1024) |n| {
        var bytes: [4]u8 = .{ 0, 0, 0, 0 };
        var len: u8 = 0;
        if (n >= 1000) {
            bytes[0] = @intCast('0' + (n / 1000));
            bytes[1] = @intCast('0' + ((n / 100) % 10));
            bytes[2] = @intCast('0' + ((n / 10) % 10));
            bytes[3] = @intCast('0' + (n % 10));
            len = 4;
        } else if (n >= 100) {
            bytes[0] = @intCast('0' + (n / 100));
            bytes[1] = @intCast('0' + ((n / 10) % 10));
            bytes[2] = @intCast('0' + (n % 10));
            len = 3;
        } else if (n >= 10) {
            bytes[0] = @intCast('0' + (n / 10));
            bytes[1] = @intCast('0' + (n % 10));
            len = 2;
        } else {
            bytes[0] = @intCast('0' + n);
            len = 1;
        }
        lut[n] = .{ .bytes = bytes, .len = len };
    }
    break :blk lut;
};

/// Local stack-buffered Sixel byte emitter that coalesces millions of 1–4 byte
/// RLE/header writes into large 16 KiB `writer.writeAll` flushes.
const BandBuf = struct {
    writer: *std.Io.Writer,
    buf: [16384]u8 = undefined,
    len: usize = 0,

    inline fn flush(self: *BandBuf) !void {
        if (self.len > 0) {
            try self.writer.writeAll(self.buf[0..self.len]);
            self.len = 0;
        }
    }

    inline fn ensure(self: *BandBuf, need: usize) !void {
        if (self.len + need > self.buf.len) {
            try self.flush();
        }
    }

    inline fn appendByte(self: *BandBuf, b: u8) !void {
        try self.ensure(1);
        self.buf[self.len] = b;
        self.len += 1;
    }

    inline fn appendSlice(self: *BandBuf, bytes: []const u8) !void {
        if (bytes.len <= self.buf.len) {
            try self.ensure(bytes.len);
            @memcpy(self.buf[self.len .. self.len + bytes.len], bytes);
            self.len += bytes.len;
        } else {
            try self.flush();
            try self.writer.writeAll(bytes);
        }
    }

    /// Encodes `val` in ASCII decimal into a fixed 20-byte buffer, returning
    /// the number of bytes written (`1..20`).
    inline fn encodeUint(dst: *[20]u8, val: usize) usize {
        if (val < dec_lut.len) {
            const e = dec_lut[val];
            dst[0..4].* = e.bytes;
            return e.len;
        }
        var tmp: [20]u8 = undefined;
        var i: usize = tmp.len;
        var n = val;
        while (n > 0) : (n /= 10) {
            i -= 1;
            tmp[i] = @intCast('0' + (n % 10));
        }
        const digits = tmp[i..];
        @memcpy(dst[0..digits.len], digits);
        return digits.len;
    }

    /// Encodes one Sixel RLE run into a fixed 22-byte buffer, returning the
    /// number of bytes written (`0..22`).
    inline fn encodeRleRun(dst: *[22]u8, ch: u8, count: usize) usize {
        if (count == 0) return 0;
        if (count >= 4) {
            dst[0] = '!';
            const n = encodeUint(dst[1..21], count);
            dst[1 + n] = ch;
            return n + 2;
        }
        dst[0..4].* = .{ ch, ch, ch, ch };
        return count;
    }

    inline fn reserve(self: *BandBuf, comptime n: usize) !*[n]u8 {
        comptime std.debug.assert(n <= 16384);
        try self.ensure(n);
        return self.buf[self.len..][0..n];
    }

    inline fn commit(self: *BandBuf, n: usize) void {
        std.debug.assert(self.len + n <= self.buf.len);
        self.len += n;
    }

    inline fn appendUint(self: *BandBuf, val: usize) !void {
        const dst = try self.reserve(20);
        self.commit(encodeUint(dst, val));
    }
};

/// Populates the 5-bit RGB histogram directly from `rgba_pixels`
/// (premultiplying alpha onto black). Uses a 2x2 stride above
/// `hist_subsample_threshold` to cut random histogram updates by 4x without
/// degrading median-cut palettes.
fn buildHistogram(
    rgba_pixels: []const u8,
    pitch: usize,
    w: usize,
    h: usize,
    hist: []HistEntry,
) void {
    const step: usize = if (w * h >= hist_subsample_threshold) 2 else 1;
    var y: usize = 0;
    while (y < h) : (y += step) {
        const row = rgba_pixels[y * pitch .. y * pitch + w * 4];
        var x: usize = 0;
        while (x < w) : (x += step) {
            const base = x * 4;
            const a = row[base + 3];
            const r = if (a == 255)
                row[base + 0]
            else
                premultiplyChannel(row[base + 0], a);
            const g = if (a == 255)
                row[base + 1]
            else
                premultiplyChannel(row[base + 1], a);
            const b = if (a == 255)
                row[base + 2]
            else
                premultiplyChannel(row[base + 2], a);

            const entry = &hist[rgbToKey(r, g, b)];
            entry.count += 1;
            entry.r_sum += r;
            entry.g_sum += g;
            entry.b_sum += b;
        }
    }
}

fn computeBox(buckets: []const Bucket, start: usize, end: usize) ColorBox {
    var r_min: u8 = 255;
    var r_max: u8 = 0;
    var g_min: u8 = 255;
    var g_max: u8 = 0;
    var b_min: u8 = 255;
    var b_max: u8 = 0;
    var total: u64 = 0;
    for (buckets[start..end]) |bk| {
        r_min = @min(r_min, bk.r);
        r_max = @max(r_max, bk.r);
        g_min = @min(g_min, bk.g);
        g_max = @max(g_max, bk.g);
        b_min = @min(b_min, bk.b);
        b_max = @max(b_max, bk.b);
        total += bk.count;
    }
    return .{
        .start = start,
        .end = end,
        .count = total,
        .r_min = r_min,
        .r_max = r_max,
        .g_min = g_min,
        .g_max = g_max,
        .b_min = b_min,
        .b_max = b_max,
    };
}

fn sortBucketsByAxis(buckets: []Bucket, axis: u2) void {
    const Ctx = struct {
        fn lessR(_: void, a: Bucket, b: Bucket) bool {
            return a.r < b.r;
        }
        fn lessG(_: void, a: Bucket, b: Bucket) bool {
            return a.g < b.g;
        }
        fn lessB(_: void, a: Bucket, b: Bucket) bool {
            return a.b < b.b;
        }
    };
    switch (axis) {
        0 => std.mem.sortUnstable(Bucket, buckets, {}, Ctx.lessR),
        1 => std.mem.sortUnstable(Bucket, buckets, {}, Ctx.lessG),
        2 => std.mem.sortUnstable(Bucket, buckets, {}, Ctx.lessB),
        3 => unreachable,
    }
}

/// Runs Median-Cut quantization on `hist` to produce up to 256 palette
/// colors and seeds `lut` for direct histogram keys.
fn buildPaletteMedianCut(
    allocator: std.mem.Allocator,
    hist: []const HistEntry,
    lut: []u16,
) !Palette {
    var buckets: std.ArrayList(Bucket) = .empty;
    defer buckets.deinit(allocator);
    try buckets.ensureTotalCapacity(allocator, 512);

    for (hist, 0..) |e, k| {
        if (e.count == 0) continue;
        try buckets.append(allocator, .{
            .key = @intCast(k),
            .count = e.count,
            .r = @intCast((@as(u64, e.r_sum) + e.count / 2) / e.count),
            .g = @intCast((@as(u64, e.g_sum) + e.count / 2) / e.count),
            .b = @intCast((@as(u64, e.b_sum) + e.count / 2) / e.count),
        });
    }

    if (buckets.items.len == 0) {
        var pal: Palette = .{};
        pal.len = 1;
        return pal;
    }

    return buildPaletteFromBuckets(buckets.items, hist, lut);
}

fn appendKeyCountBucket(
    buckets: *std.ArrayList(Bucket),
    allocator: std.mem.Allocator,
    bin: usize,
    count: u32,
) !void {
    const center = lutKeyCenter(@intCast(bin));
    try buckets.append(allocator, .{
        .key = @intCast(bin),
        .count = count,
        .r = @intCast(center[0]),
        .g = @intCast(center[1]),
        .b = @intCast(center[2]),
    });
}

fn buildPaletteFromKeyCounts(
    allocator: std.mem.Allocator,
    counts: []const u32,
    lut: []u16,
) !Palette {
    const Vec8 = @Vector(8, u32);

    var buckets: std.ArrayList(Bucket) = .empty;
    defer buckets.deinit(allocator);
    try buckets.ensureTotalCapacity(allocator, 512);

    var k: usize = 0;
    while (k + 8 <= counts.len) : (k += 8) {
        const chunk: Vec8 = counts[k..][0..8].*;
        if (@reduce(.Or, chunk) == 0) continue;
        const lanes: [8]u32 = chunk;
        for (lanes, 0..) |c, lane| {
            if (c == 0) continue;
            try appendKeyCountBucket(&buckets, allocator, k + lane, c);
        }
    }
    while (k < counts.len) : (k += 1) {
        const c = counts[k];
        if (c == 0) continue;
        try appendKeyCountBucket(&buckets, allocator, k, c);
    }

    if (buckets.items.len == 0) {
        var pal: Palette = .{};
        pal.len = 1;
        return pal;
    }

    return buildPaletteFromBuckets(buckets.items, null, lut);
}

fn buildPaletteFromKeyCountBytes(
    allocator: std.mem.Allocator,
    hist_le_bytes: []const u8,
    lut: []u16,
) !Palette {
    var buckets: std.ArrayList(Bucket) = .empty;
    defer buckets.deinit(allocator);
    try buckets.ensureTotalCapacity(allocator, 512);

    if (comptime builtin.cpu.arch.endian() == .little) {
        const Vec8 = @Vector(8, u32);
        var k: usize = 0;
        while (k + 8 <= hist_size) : (k += 8) {
            const chunk: Vec8 = @bitCast(hist_le_bytes[k * 4 ..][0..32].*);
            if (@reduce(.Or, chunk) == 0) continue;
            const lanes: [8]u32 = chunk;
            for (lanes, 0..) |c, lane| {
                if (c == 0) continue;
                try appendKeyCountBucket(&buckets, allocator, k + lane, c);
            }
        }
    } else {
        for (0..hist_size) |k| {
            const c = std.mem.readInt(
                u32,
                hist_le_bytes[k * 4 ..][0..4],
                .little,
            );
            if (c == 0) continue;
            try appendKeyCountBucket(&buckets, allocator, k, c);
        }
    }

    if (buckets.items.len == 0) {
        var pal: Palette = .{};
        pal.len = 1;
        return pal;
    }

    return buildPaletteFromBuckets(buckets.items, null, lut);
}

fn buildPaletteFromBuckets(
    buckets: []Bucket,
    hist_opt: ?[]const HistEntry,
    lut: []u16,
) Palette {
    var pal: Palette = .{};
    var boxes: [max_colors]ColorBox = undefined;
    var box_count: usize = 1;
    boxes[0] = computeBox(buckets, 0, buckets.len);

    while (box_count < max_colors) {
        var best_idx: ?usize = null;
        var best_score: u64 = 0;
        for (boxes[0..box_count], 0..) |box, bi| {
            const score = box.splitScore();
            if (score > best_score) {
                best_score = score;
                best_idx = bi;
            }
        }
        const split_i = best_idx orelse break;
        const box = boxes[split_i];

        sortBucketsByAxis(buckets[box.start..box.end], box.longestAxis());

        const half = box.count / 2;
        var accum: u64 = 0;
        var mid = box.start + 1;
        while (mid < box.end - 1) : (mid += 1) {
            accum += buckets[mid - 1].count;
            if (accum >= half) break;
        }

        boxes[split_i] = computeBox(buckets, box.start, mid);
        boxes[box_count] = computeBox(buckets, mid, box.end);
        box_count += 1;
    }

    pal.len = box_count;
    for (boxes[0..box_count], 0..) |box, pi| {
        var r_sum: u64 = 0;
        var g_sum: u64 = 0;
        var b_sum: u64 = 0;
        var total: u64 = 0;
        for (buckets[box.start..box.end]) |bk| {
            if (hist_opt) |hist| {
                const e = hist[bk.key];
                r_sum += e.r_sum;
                g_sum += e.g_sum;
                b_sum += e.b_sum;
                total += e.count;
            } else {
                const cnt: u64 = bk.count;
                r_sum += @as(u64, bk.r) * cnt;
                g_sum += @as(u64, bk.g) * cnt;
                b_sum += @as(u64, bk.b) * cnt;
                total += cnt;
            }
            lut[bk.key] = @intCast(pi);
        }
        if (total > 0) {
            pal.r[pi] = @intCast((r_sum + total / 2) / total);
            pal.g[pi] = @intCast((g_sum + total / 2) / total);
            pal.b[pi] = @intCast((b_sum + total / 2) / total);
        }
    }
    return pal;
}

/// Finds the nearest palette index for `(r, g, b)` using 16-wide SIMD
/// squared Euclidean distance comparisons across the SoA palette arrays.
fn findNearestPaletteSimd(pal: *const Palette, r: i16, g: i16, b: i16) u8 {
    const Vec16i32 = @Vector(16, i32);
    const rv: Vec16i32 = @splat(@as(i32, r));
    const gv: Vec16i32 = @splat(@as(i32, g));
    const bv: Vec16i32 = @splat(@as(i32, b));

    var best_dist: i32 = std.math.maxInt(i32);
    var best_idx: u8 = 0;

    var i: usize = 0;
    while (i + 16 <= pal.len) : (i += 16) {
        const pr: Vec16i32 = @as(@Vector(16, i16), pal.r[i..][0..16].*);
        const pg: Vec16i32 = @as(@Vector(16, i16), pal.g[i..][0..16].*);
        const pb: Vec16i32 = @as(@Vector(16, i16), pal.b[i..][0..16].*);
        const dr = rv - pr;
        const dg = gv - pg;
        const db = bv - pb;
        const dists = dr * dr + dg * dg + db * db;
        const min_d = @reduce(.Min, dists);
        if (min_d < best_dist) {
            best_dist = min_d;
            const d_arr: [16]i32 = dists;
            inline for (0..16) |lane| {
                if (d_arr[lane] == min_d) {
                    best_idx = @intCast(i + lane);
                    break;
                }
            }
        }
    }

    while (i < pal.len) : (i += 1) {
        const dr = @as(i32, r) - @as(i32, pal.r[i]);
        const dg = @as(i32, g) - @as(i32, pal.g[i]);
        const db = @as(i32, b) - @as(i32, pal.b[i]);
        const d = dr * dr + dg * dg + db * db;
        if (d < best_dist) {
            best_dist = d;
            best_idx = @intCast(i);
        }
    }

    return best_idx;
}

/// Returns the 8-bit RGB center of a 5-bit histogram cell `key` so lazy
/// LUT fills are independent of pixel scan order.
inline fn lutKeyCenter(key: u16) [3]i16 {
    return .{
        @intCast((((key >> 10) & 31) << 3) | 4),
        @intCast((((key >> 5) & 31) << 3) | 4),
        @intCast(((key & 31) << 3) | 4),
    };
}

/// Premultiplies rows `[start_y..end_y)` of `rgba_pixels` onto black and maps
/// them to palette indices using 8-wide SIMD 4x4 Bayer ordered dithering
/// backed by the 5-bit `lut` (monotonic atomic cache) and 16-wide SIMD
/// nearest-color lookup.
fn ditherBayerSimdRows(
    rgba_pixels: []const u8,
    pitch: usize,
    w: usize,
    start_y: usize,
    end_y: usize,
    pal: *const Palette,
    lut: []u16,
    indexed: []u8,
) void {
    const Vec8u8 = @Vector(8, u8);
    const Vec8i16 = @Vector(8, i16);
    const Vec8u16 = @Vector(8, u16);
    const opaque_mask: Vec8u8 = @splat(255);
    const round_127: Vec8u16 = @splat(127);
    const div_255: Vec8u16 = @splat(255);
    const zero: Vec8i16 = @splat(0);
    const max_255: Vec8i16 = @splat(255);

    for (start_y..end_y) |y| {
        const bayer_vec = bayer_rows[y & 3];
        const bayer_arr: [8]i16 = bayer_vec;
        const row = rgba_pixels[y * pitch .. y * pitch + w * 4];
        const row_base = y * w;
        var x: usize = 0;

        while (x + 8 <= w) : (x += 8) {
            const base = x * 4;
            var rv: [8]u8 = undefined;
            var gv: [8]u8 = undefined;
            var bv: [8]u8 = undefined;
            var av: [8]u8 = undefined;
            inline for (0..8) |i| {
                rv[i] = row[base + i * 4 + 0];
                gv[i] = row[base + i * 4 + 1];
                bv[i] = row[base + i * 4 + 2];
                av[i] = row[base + i * 4 + 3];
            }
            var r_vec: Vec8u8 = rv;
            var g_vec: Vec8u8 = gv;
            var b_vec: Vec8u8 = bv;
            const a_vec: Vec8u8 = av;

            if (!@reduce(.And, a_vec == opaque_mask)) {
                const a16: Vec8u16 = a_vec;
                const r16: Vec8u16 = r_vec;
                const g16: Vec8u16 = g_vec;
                const b16: Vec8u16 = b_vec;
                r_vec = @intCast((r16 * a16 + round_127) / div_255);
                g_vec = @intCast((g16 * a16 + round_127) / div_255);
                b_vec = @intCast((b16 * a16 + round_127) / div_255);
            }

            const rc = @min(
                @max(@as(Vec8i16, r_vec) + bayer_vec, zero),
                max_255,
            );
            const gc = @min(
                @max(@as(Vec8i16, g_vec) + bayer_vec, zero),
                max_255,
            );
            const bc = @min(
                @max(@as(Vec8i16, b_vec) + bayer_vec, zero),
                max_255,
            );

            const r_u: Vec8u16 = @intCast(rc);
            const g_u: Vec8u16 = @intCast(gc);
            const b_u: Vec8u16 = @intCast(bc);

            const rk = r_u >> @as(@Vector(8, u4), @splat(3));
            const gk = g_u >> @as(@Vector(8, u4), @splat(3));
            const bk = b_u >> @as(@Vector(8, u4), @splat(3));
            const keys: [8]u16 = (rk << @as(@Vector(8, u4), @splat(10))) |
                (gk << @as(@Vector(8, u4), @splat(5))) |
                bk;

            inline for (0..8) |i| {
                const key = keys[i];
                var ci = @atomicLoad(u16, &lut[key], .monotonic);
                if (ci == lut_empty) {
                    const center = lutKeyCenter(key);
                    ci = findNearestPaletteSimd(
                        pal,
                        center[0],
                        center[1],
                        center[2],
                    );
                    @atomicStore(u16, &lut[key], ci, .monotonic);
                }
                indexed[row_base + x + i] = @intCast(ci);
            }
        }

        while (x < w) : (x += 1) {
            const base = x * 4;
            const a = row[base + 3];
            const r0 = if (a == 255)
                row[base + 0]
            else
                premultiplyChannel(row[base + 0], a);
            const g0 = if (a == 255)
                row[base + 1]
            else
                premultiplyChannel(row[base + 1], a);
            const b0 = if (a == 255)
                row[base + 2]
            else
                premultiplyChannel(row[base + 2], a);

            const d = bayer_arr[x & 3];
            const r = std.math.clamp(@as(i16, r0) + d, 0, 255);
            const g = std.math.clamp(@as(i16, g0) + d, 0, 255);
            const b = std.math.clamp(@as(i16, b0) + d, 0, 255);

            const key = rgbToKey(@intCast(r), @intCast(g), @intCast(b));
            var ci = @atomicLoad(u16, &lut[key], .monotonic);
            if (ci == lut_empty) {
                const center = lutKeyCenter(key);
                ci = findNearestPaletteSimd(
                    pal,
                    center[0],
                    center[1],
                    center[2],
                );
                @atomicStore(u16, &lut[key], ci, .monotonic);
            }
            indexed[row_base + x] = @intCast(ci);
        }
    }
}

inline fn emitColumn6(
    x: usize,
    c0: u8,
    c1: u8,
    c2: u8,
    c3: u8,
    c4: u8,
    c5: u8,
    raw_entries: []BandEntry,
    raw_len: *usize,
    color_counts: *[max_colors]u32,
) void {
    const x16: u16 = @intCast(x);
    const m0: u8 = 1 |
        (@as(u8, @intFromBool(c1 == c0)) << 1) |
        (@as(u8, @intFromBool(c2 == c0)) << 2) |
        (@as(u8, @intFromBool(c3 == c0)) << 3) |
        (@as(u8, @intFromBool(c4 == c0)) << 4) |
        (@as(u8, @intFromBool(c5 == c0)) << 5);
    raw_entries[raw_len.*] = .{ .x = x16, .color = c0, .mask = m0 };
    raw_len.* += 1;
    color_counts[c0] += 1;
    var seen: u8 = m0;
    if (seen == 0x3F) return;

    if ((seen & 2) == 0) {
        const m1: u8 = 2 |
            (@as(u8, @intFromBool(c2 == c1)) << 2) |
            (@as(u8, @intFromBool(c3 == c1)) << 3) |
            (@as(u8, @intFromBool(c4 == c1)) << 4) |
            (@as(u8, @intFromBool(c5 == c1)) << 5);
        raw_entries[raw_len.*] = .{ .x = x16, .color = c1, .mask = m1 };
        raw_len.* += 1;
        color_counts[c1] += 1;
        seen |= m1;
        if (seen == 0x3F) return;
    }
    if ((seen & 4) == 0) {
        const m2: u8 = 4 |
            (@as(u8, @intFromBool(c3 == c2)) << 3) |
            (@as(u8, @intFromBool(c4 == c2)) << 4) |
            (@as(u8, @intFromBool(c5 == c2)) << 5);
        raw_entries[raw_len.*] = .{ .x = x16, .color = c2, .mask = m2 };
        raw_len.* += 1;
        color_counts[c2] += 1;
        seen |= m2;
        if (seen == 0x3F) return;
    }
    if ((seen & 8) == 0) {
        const m3: u8 = 8 |
            (@as(u8, @intFromBool(c4 == c3)) << 4) |
            (@as(u8, @intFromBool(c5 == c3)) << 5);
        raw_entries[raw_len.*] = .{ .x = x16, .color = c3, .mask = m3 };
        raw_len.* += 1;
        color_counts[c3] += 1;
        seen |= m3;
        if (seen == 0x3F) return;
    }
    if ((seen & 16) == 0) {
        const m4: u8 = 16 | (@as(u8, @intFromBool(c5 == c4)) << 5);
        raw_entries[raw_len.*] = .{ .x = x16, .color = c4, .mask = m4 };
        raw_len.* += 1;
        color_counts[c4] += 1;
        seen |= m4;
        if (seen == 0x3F) return;
    }
    if ((seen & 32) == 0) {
        raw_entries[raw_len.*] = .{ .x = x16, .color = c5, .mask = 32 };
        raw_len.* += 1;
        color_counts[c5] += 1;
    }
}

/// Emits one 6-row Sixel band using a single-pass sparse column scan and
/// counting sort (`O(6 * w)`), eliminating per-color full-width rescans.
fn writeSixelBandSparse(
    out: *BandBuf,
    indexed: []const u8,
    w: usize,
    y: usize,
    band_h: usize,
    pal_len: usize,
    raw_entries: []BandEntry,
    sorted_entries: []BandEntry,
) !void {
    var row_slices: [6][]const u8 = undefined;
    for (0..band_h) |bit| {
        const row_start = (y + bit) * w;
        row_slices[bit] = indexed[row_start .. row_start + w];
    }

    var color_counts: [max_colors]u32 = @splat(0);
    var raw_len: usize = 0;

    if (band_h == 6) {
        const r0 = row_slices[0];
        const r1 = row_slices[1];
        const r2 = row_slices[2];
        const r3 = row_slices[3];
        const r4 = row_slices[4];
        const r5 = row_slices[5];
        const Vec16 = @Vector(16, u8);
        var x: usize = 0;
        while (x + 16 <= w) : (x += 16) {
            const v0: Vec16 = r0[x..][0..16].*;
            const v1: Vec16 = r1[x..][0..16].*;
            const v2: Vec16 = r2[x..][0..16].*;
            const v3: Vec16 = r3[x..][0..16].*;
            const v4: Vec16 = r4[x..][0..16].*;
            const v5: Vec16 = r5[x..][0..16].*;
            const all_eq = (v0 == v1) & (v0 == v2) & (v0 == v3) &
                (v0 == v4) & (v0 == v5);
            const uniform_mask: u16 = @bitCast(all_eq);
            if (uniform_mask == 0xFFFF) {
                inline for (0..16) |i| {
                    const ci = r0[x + i];
                    raw_entries[raw_len] = .{
                        .x = @intCast(x + i),
                        .color = ci,
                        .mask = 0x3F,
                    };
                    raw_len += 1;
                    color_counts[ci] += 1;
                }
            } else {
                for (0..16) |i| {
                    const col_x = x + i;
                    if (((uniform_mask >> @intCast(i)) & 1) != 0) {
                        const ci = r0[col_x];
                        raw_entries[raw_len] = .{
                            .x = @intCast(col_x),
                            .color = ci,
                            .mask = 0x3F,
                        };
                        raw_len += 1;
                        color_counts[ci] += 1;
                    } else {
                        emitColumn6(
                            col_x,
                            r0[col_x],
                            r1[col_x],
                            r2[col_x],
                            r3[col_x],
                            r4[col_x],
                            r5[col_x],
                            raw_entries,
                            &raw_len,
                            &color_counts,
                        );
                    }
                }
            }
        }
        while (x < w) : (x += 1) {
            emitColumn6(
                x,
                r0[x],
                r1[x],
                r2[x],
                r3[x],
                r4[x],
                r5[x],
                raw_entries,
                &raw_len,
                &color_counts,
            );
        }
    } else {
        for (0..w) |x| {
            var col_colors: [6]u8 = undefined;
            var col_masks: [6]u8 = undefined;
            var col_len: usize = 0;

            for (0..band_h) |bit| {
                const ci = row_slices[bit][x];
                const bit_mask = @as(u8, 1) << @intCast(bit);
                var merged = false;
                for (0..col_len) |j| {
                    if (col_colors[j] == ci) {
                        col_masks[j] |= bit_mask;
                        merged = true;
                        break;
                    }
                }
                if (!merged) {
                    col_colors[col_len] = ci;
                    col_masks[col_len] = bit_mask;
                    col_len += 1;
                }
            }

            for (0..col_len) |j| {
                const ci = col_colors[j];
                raw_entries[raw_len] = .{
                    .x = @intCast(x),
                    .color = ci,
                    .mask = col_masks[j],
                };
                raw_len += 1;
                color_counts[ci] += 1;
            }
        }
    }

    var offsets: [max_colors]u32 = undefined;
    var cursors: [max_colors]u32 = undefined;
    var sum: u32 = 0;
    for (0..pal_len) |ci| {
        offsets[ci] = sum;
        cursors[ci] = sum;
        sum += color_counts[ci];
    }

    for (raw_entries[0..raw_len]) |entry| {
        const dst = cursors[entry.color];
        sorted_entries[dst] = entry;
        cursors[entry.color] = dst + 1;
    }

    var active_colors: [max_colors]u8 = undefined;
    var active_len: usize = 0;
    for (0..pal_len) |ci| {
        if (color_counts[ci] > 0) {
            active_colors[active_len] = @intCast(ci);
            active_len += 1;
        }
    }
    if (active_len == 0) return;

    // Sort active colors descending by column count so the dominant color
    // emits first as a single full-band run and earlier colors maximize
    // don't-care overdraw bits for RLE merging.
    for (1..active_len) |i| {
        const key = active_colors[i];
        const key_cnt = color_counts[key];
        var j = i;
        while (j > 0 and color_counts[active_colors[j - 1]] < key_cnt) {
            active_colors[j] = active_colors[j - 1];
            j -= 1;
        }
        active_colors[j] = key;
    }

    const full_band_mask: u8 = @intCast((@as(u16, 1) << @intCast(band_h)) - 1);
    var later_mask_buf: [max_preview_dim]u8 = undefined;
    const later_mask = later_mask_buf[0..w];
    @memset(later_mask, full_band_mask);

    for (active_colors[0..active_len], 0..) |ci, order_idx| {
        const count = color_counts[ci];
        const start = offsets[ci];
        const entries = sorted_entries[start .. start + count];

        // Remove this color's own bits from `later_mask`; any remaining 1-bits
        // belong to colors drawn strictly later and are safe to overdraw.
        for (entries) |entry| {
            later_mask[entry.x] &= ~entry.mask;
        }

        if (order_idx > 0) {
            try out.appendByte('$');
        }
        try out.appendByte('#');
        try out.appendUint(ci);

        // The dominant color (drawn first) can fill the entire band in one run
        // because every other pixel in the band will be overwritten later.
        if (order_idx == 0) {
            const slot = try out.reserve(22);
            out.commit(BandBuf.encodeRleRun(slot, 63 + full_band_mask, w));
            continue;
        }

        var prev_x: i32 = -1;
        var run_mask: u8 = 0;
        var run_len: usize = 0;

        for (entries, 0..) |entry, e_idx| {
            // Reserve a fixed 44-byte window (two 22-byte RLE runs max) once
            // per entry so inner `encodeRleRun` calls write into typed
            // `*[22]u8` slices without unchecked APIs or error propagation.
            const slot = try out.reserve(44);
            var n: usize = 0;
            const cur_x: i32 = entry.x;
            const gap: usize = @intCast(cur_x - prev_x - 1);
            if (gap > 0) {
                var bridged = false;
                if (run_len > 0 and gap <= 12) {
                    const gx_start: usize = @intCast(prev_x + 1);
                    bridged = true;
                    for (gx_start..gx_start + gap) |gx| {
                        if ((run_mask & ~later_mask[gx]) != 0) {
                            bridged = false;
                            break;
                        }
                    }
                }
                if (bridged) {
                    run_len += gap;
                } else {
                    if (run_len > 0) {
                        n += BandBuf.encodeRleRun(
                            slot[0..22],
                            63 + run_mask,
                            run_len,
                        );
                        run_len = 0;
                    }
                    n += BandBuf.encodeRleRun(slot[n..][0..22], '?', gap);
                }
            }

            const req = entry.mask;
            const allowed = req | later_mask[entry.x];
            if (run_len > 0 and
                (run_mask & req) == req and
                (run_mask & ~allowed) == 0)
            {
                run_len += 1;
            } else {
                if (run_len > 0) {
                    n += BandBuf.encodeRleRun(
                        slot[0..22],
                        63 + run_mask,
                        run_len,
                    );
                }
                var next_mask = req;
                if (e_idx + 1 < entries.len) {
                    const nxt = entries[e_idx + 1];
                    if (nxt.x == entry.x + 1) {
                        const combined = req | nxt.mask;
                        const nxt_allowed = nxt.mask | later_mask[nxt.x];
                        if ((combined & ~allowed) == 0 and
                            (combined & ~nxt_allowed) == 0)
                        {
                            next_mask = combined;
                        }
                    }
                }
                run_mask = next_mask;
                run_len = 1;
            }
            out.commit(n);
            prev_x = cur_x;
        }
        if (run_len > 0) {
            const slot = try out.reserve(22);
            out.commit(BandBuf.encodeRleRun(slot, 63 + run_mask, run_len));
        }
    }
}

/// Encodes `rgba_pixels` (with row stride `pitch` bytes and dimensions `dims`)
/// into a VT340 Sixel DCS sequence (`\x1bP0;1;0q...\x1b\\`) with a 256-color
/// median-cut palette, 8-wide SIMD 4x4 Bayer dithering, and single-pass
/// sparse band packing. Fans dithering and 6-row band encoding across CPU
/// cores via `io` and `parallel.parallelRanges`.
///
/// `allocator` **MUST** be thread-safe (e.g. `init.gpa` or an `ArenaAllocator`
/// backed by a thread-safe child allocator).
pub fn writeSixelPreview(
    allocator: std.mem.Allocator,
    io: std.Io,
    writer: *std.Io.Writer,
    rgba_pixels: []const u8,
    pitch: usize,
    dims: PositiveDimsU32,
) !void {
    return writeSixelPreviewImpl(
        allocator,
        io,
        parallel.workerCount(),
        writer,
        rgba_pixels,
        pitch,
        dims,
    );
}

fn encodeBandRangeAlloc(
    allocator: std.mem.Allocator,
    indexed: []const u8,
    w: usize,
    h: usize,
    pal_len: usize,
    start_band: usize,
    end_band: usize,
    raw_entries: []BandEntry,
    sorted_entries: []BandEntry,
) !std.ArrayList(u8) {
    var aw = std.Io.Writer.Allocating.init(allocator);
    errdefer aw.deinit();
    // Photographic 6-row Sixel bands typically emit ~4-6 bytes per column;
    // pre-sizing avoids 3-4 growth reallocations per worker, and returning
    // `toArrayList()` avoids `toOwnedSlice()`'s trailing shrink+copy.
    const est_bytes = (end_band - start_band) *| w *| 6;
    try aw.ensureUnusedCapacity(
        @min(@as(usize, 16 * 1024 * 1024), @max(@as(usize, 4096), est_bytes)),
    );
    var out: BandBuf = .{ .writer = &aw.writer };

    for (start_band..end_band) |band_idx| {
        const y = band_idx * 6;
        const band_h = @min(6, h - y);
        try writeSixelBandSparse(
            &out,
            indexed,
            w,
            y,
            band_h,
            pal_len,
            raw_entries,
            sorted_entries,
        );
        if (band_idx + 1 < end_band) {
            try out.appendByte('-');
        }
    }
    try out.flush();
    return aw.toArrayList();
}

fn writeSixelPreviewImpl(
    allocator: std.mem.Allocator,
    io: std.Io,
    max_workers: usize,
    writer: *std.Io.Writer,
    rgba_pixels: []const u8,
    pitch: usize,
    dims: PositiveDimsU32,
) !void {
    if (dims.w == 0 or dims.h == 0) return error.InvalidDimensions;
    if (dims.w > max_preview_dim or dims.h > max_preview_dim) {
        return error.DimensionsTooLarge;
    }
    const w: usize = @intCast(dims.w);
    const h: usize = @intCast(dims.h);
    const row_bytes = w * 4;
    if (pitch < row_bytes) return error.InvalidPitch;
    if (@as(u64, h - 1) *| @as(u64, pitch) +| row_bytes > rgba_pixels.len) {
        return error.BufferTooSmall;
    }

    const indexed = try allocator.alloc(u8, w * h);
    defer allocator.free(indexed);

    const pal = blk: {
        const lut = try allocator.alloc(u16, hist_size);
        defer allocator.free(lut);
        @memset(lut, lut_empty);

        const pal = hist_blk: {
            const hist = try allocator.alloc(HistEntry, hist_size);
            defer allocator.free(hist);
            @memset(hist, .{});

            buildHistogram(rgba_pixels, pitch, w, h, hist);
            break :hist_blk try buildPaletteMedianCut(allocator, hist, lut);
        };

        if (pal.len <= 1) {
            @memset(indexed, 0);
        } else {
            const DitherCtx = struct {
                px: []const u8,
                src_pitch: usize,
                width: usize,
                palette: *const Palette,
                cache: []u16,
                out_idx: []u8,

                fn work(
                    self: @This(),
                    _: usize,
                    start_y: usize,
                    end_y: usize,
                ) void {
                    ditherBayerSimdRows(
                        self.px,
                        self.src_pitch,
                        self.width,
                        start_y,
                        end_y,
                        self.palette,
                        self.cache,
                        self.out_idx,
                    );
                }
            };
            parallel.parallelRanges(
                io,
                h,
                64,
                max_workers,
                DitherCtx{
                    .px = rgba_pixels,
                    .src_pitch = pitch,
                    .width = w,
                    .palette = &pal,
                    .cache = lut,
                    .out_idx = indexed,
                },
                DitherCtx.work,
            );
        }
        break :blk pal;
    };

    return emitSixelDcs(
        allocator,
        io,
        max_workers,
        writer,
        w,
        h,
        &pal,
        indexed,
    );
}

/// Encodes pre-quantized little-endian 15-bit RGB555 Bayer-dithered keys
/// (`dims.w * dims.h * 2` bytes, e.g. produced by `sixel_quant.comp.glsl`)
/// into a VT340 Sixel DCS sequence with a 256-color median-cut palette and
/// parallel sparse band packing. When `precomputed_hist_le_bytes` is provided
/// (`hist_byte_len` bytes of little-endian `u32` counts from the GPU), skips
/// the CPU histogram scan pass. `allocator` **MUST** be thread-safe.
pub fn writeSixelPreviewFromKeys(
    allocator: std.mem.Allocator,
    io: std.Io,
    writer: *std.Io.Writer,
    keys_le_bytes: []const u8,
    precomputed_hist_le_bytes: ?[]const u8,
    dims: PositiveDimsU32,
) !void {
    if (dims.w == 0 or dims.h == 0) return error.InvalidDimensions;
    if (dims.w > max_preview_dim or dims.h > max_preview_dim) {
        return error.DimensionsTooLarge;
    }
    const w: usize = @intCast(dims.w);
    const h: usize = @intCast(dims.h);
    const total_px = w * h;
    if (keys_le_bytes.len < total_px * 2) return error.BufferTooSmall;
    if (precomputed_hist_le_bytes) |hb| {
        if (hb.len < hist_byte_len) return error.BufferTooSmall;
    }

    const indexed = try allocator.alloc(u8, total_px);
    defer allocator.free(indexed);

    const max_workers = parallel.workerCount();
    const pal = blk: {
        const lut = try allocator.alloc(u16, hist_size);
        defer allocator.free(lut);
        @memset(lut, lut_empty);

        const pal = if (precomputed_hist_le_bytes) |hb|
            try buildPaletteFromKeyCountBytes(
                allocator,
                hb[0..hist_byte_len],
                lut,
            )
        else hist_blk: {
            const counts = try allocator.alloc(u32, hist_size);
            defer allocator.free(counts);
            @memset(counts, 0);

            if (total_px >= hist_subsample_threshold) {
                // Step `y += 1, x += 4` with phase `(y >> 1) & 1` (25%
                // sample rate) so subsampling visits balanced 4x4 Bayer
                // offsets (-12, +6, +4, -1; mean -0.75) rather than only
                // even-even cells (all negative, mean -9.5).
                for (0..h) |y| {
                    const row_off = y * w * 2;
                    var x: usize = (y >> 1) & 1;
                    while (x < w) : (x += 4) {
                        const raw = std.mem.readInt(
                            u16,
                            keys_le_bytes[row_off + x * 2 ..][0..2],
                            .little,
                        );
                        counts[raw & 0x7FFF] += 1;
                    }
                }
            } else {
                for (0..total_px) |i| {
                    const raw = std.mem.readInt(
                        u16,
                        keys_le_bytes[i * 2 ..][0..2],
                        .little,
                    );
                    counts[raw & 0x7FFF] += 1;
                }
            }
            break :hist_blk try buildPaletteFromKeyCounts(
                allocator,
                counts,
                lut,
            );
        };

        if (pal.len <= 1) {
            @memset(indexed, 0);
        } else {
            const MapCtx = struct {
                keys: []const u8,
                width: usize,
                palette: *const Palette,
                cache: []u16,
                out_idx: []u8,

                fn work(
                    self: @This(),
                    _: usize,
                    start_y: usize,
                    end_y: usize,
                ) void {
                    for (start_y..end_y) |row_y| {
                        const row_base = row_y * self.width;
                        const byte_base = row_base * 2;
                        for (0..self.width) |x| {
                            const key = std.mem.readInt(
                                u16,
                                self.keys[byte_base + x * 2 ..][0..2],
                                .little,
                            ) & 0x7FFF;
                            var ci = @atomicLoad(
                                u16,
                                &self.cache[key],
                                .monotonic,
                            );
                            if (ci == lut_empty) {
                                const center = lutKeyCenter(key);
                                ci = findNearestPaletteSimd(
                                    self.palette,
                                    center[0],
                                    center[1],
                                    center[2],
                                );
                                @atomicStore(
                                    u16,
                                    &self.cache[key],
                                    ci,
                                    .monotonic,
                                );
                            }
                            self.out_idx[row_base + x] = @intCast(ci);
                        }
                    }
                }
            };
            parallel.parallelRanges(
                io,
                h,
                64,
                max_workers,
                MapCtx{
                    .keys = keys_le_bytes,
                    .width = w,
                    .palette = &pal,
                    .cache = lut,
                    .out_idx = indexed,
                },
                MapCtx.work,
            );
        }
        break :blk pal;
    };

    return emitSixelDcs(
        allocator,
        io,
        max_workers,
        writer,
        w,
        h,
        &pal,
        indexed,
    );
}

fn emitSixelDcs(
    allocator: std.mem.Allocator,
    io: std.Io,
    max_workers: usize,
    writer: *std.Io.Writer,
    w: usize,
    h: usize,
    pal: *const Palette,
    indexed: []const u8,
) !void {
    var out: BandBuf = .{ .writer = writer };

    // DCS header: P1=0, P2=1 (transparent background for 0 bits), P3=0,
    // plus 1:1 raster attributes ("1;1;w;h).
    try out.appendSlice("\x1bP0;1;0q\"1;1;");
    try out.appendUint(w);
    try out.appendByte(';');
    try out.appendUint(h);

    // Emit Sixel RGB palette definitions (0..100 scale).
    for (0..pal.len) |pi| {
        const rp: usize = (@as(usize, @intCast(pal.r[pi])) * 100 + 127) / 255;
        const gp: usize = (@as(usize, @intCast(pal.g[pi])) * 100 + 127) / 255;
        const bp: usize = (@as(usize, @intCast(pal.b[pi])) * 100 + 127) / 255;
        try out.appendByte('#');
        try out.appendUint(pi);
        try out.appendSlice(";2;");
        try out.appendUint(rp);
        try out.appendByte(';');
        try out.appendUint(gp);
        try out.appendByte(';');
        try out.appendUint(bp);
    }

    const num_bands = @divCeil(h, 6);
    const min_bands: usize = 16;
    const band_cap = w * 6;
    if (num_bands > min_bands and max_workers > 1) {
        const num_w = @min(max_workers, @divCeil(num_bands, min_bands));
        // Pre-allocate per-worker band scratch buffers on the calling thread
        // so workers reuse disjoint slices without scratch-alloc contention.
        const raw_all = try allocator.alloc(BandEntry, num_w * band_cap);
        defer allocator.free(raw_all);
        const sorted_all = try allocator.alloc(BandEntry, num_w * band_cap);
        defer allocator.free(sorted_all);

        var strip_outs: [parallel.default_max_workers]std.ArrayList(u8) =
            @splat(.empty);
        var strip_errs: [parallel.default_max_workers]?anyerror = @splat(null);
        defer for (&strip_outs) |*s| {
            s.deinit(allocator);
        };

        const BandCtx = struct {
            alloc: std.mem.Allocator,
            idx: []const u8,
            width: usize,
            height: usize,
            palette_len: usize,
            per_worker_cap: usize,
            raw_bufs: []BandEntry,
            sorted_bufs: []BandEntry,
            outs: *[parallel.default_max_workers]std.ArrayList(u8),
            errs: *[parallel.default_max_workers]?anyerror,

            fn work(
                self: @This(),
                worker_idx: usize,
                start_band: usize,
                end_band: usize,
            ) void {
                const off = worker_idx * self.per_worker_cap;
                const raw_slice = self.raw_bufs[off..][0..self.per_worker_cap];
                const sorted_slice =
                    self.sorted_bufs[off..][0..self.per_worker_cap];
                self.outs[worker_idx] = encodeBandRangeAlloc(
                    self.alloc,
                    self.idx,
                    self.width,
                    self.height,
                    self.palette_len,
                    start_band,
                    end_band,
                    raw_slice,
                    sorted_slice,
                ) catch |err| {
                    self.errs[worker_idx] = err;
                    return;
                };
            }
        };

        parallel.parallelRanges(
            io,
            num_bands,
            min_bands,
            num_w,
            BandCtx{
                .alloc = allocator,
                .idx = indexed,
                .width = w,
                .height = h,
                .palette_len = pal.len,
                .per_worker_cap = band_cap,
                .raw_bufs = raw_all,
                .sorted_bufs = sorted_all,
                .outs = &strip_outs,
                .errs = &strip_errs,
            },
            BandCtx.work,
        );

        for (strip_errs[0..num_w]) |err_opt| {
            if (err_opt) |err| return err;
        }

        try out.flush();
        for (0..num_w) |i| {
            try writer.writeAll(strip_outs[i].items);
            if (i + 1 < num_w) {
                try writer.writeByte('-');
            }
        }
        try writer.writeAll("\x1b\\");
        return;
    }

    const raw_entries = try allocator.alloc(BandEntry, band_cap);
    defer allocator.free(raw_entries);
    const sorted_entries = try allocator.alloc(BandEntry, band_cap);
    defer allocator.free(sorted_entries);

    var y: usize = 0;
    while (y < h) : (y += 6) {
        const band_h = @min(6, h - y);
        try writeSixelBandSparse(
            &out,
            indexed,
            w,
            y,
            band_h,
            pal.len,
            raw_entries,
            sorted_entries,
        );
        if (y + 6 < h) {
            try out.appendByte('-');
        }
    }

    try out.appendSlice("\x1b\\");
    try out.flush();
}

test "writeSixelPreview encodes solid 20x6 image with RLE" {
    const allocator = std.testing.allocator;
    const w: u32 = 20;
    const h: u32 = 6;
    var pixels: [w * h * 4]u8 = undefined;
    var i: usize = 0;
    while (i < pixels.len) : (i += 4) {
        pixels[i + 0] = 255;
        pixels[i + 1] = 0;
        pixels[i + 2] = 0;
        pixels[i + 3] = 255;
    }

    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();

    try writeSixelPreview(
        allocator,
        std.testing.io,
        &aw.writer,
        &pixels,
        w * 4,
        .{
            .w = w,
            .h = h,
        },
    );
    const encoded = aw.written();
    try std.testing.expectEqualStrings(
        "\x1bP0;1;0q\"1;1;20;6#0;2;100;0;0#0!20~\x1b\\",
        encoded,
    );
}

test "writeSixelPreview encodes 2-color horizontal split with gap RLE" {
    const allocator = std.testing.allocator;
    const w: usize = 10;
    const h: usize = 6;
    var pixels: [w * h * 4]u8 = undefined;
    for (0..h) |y| {
        for (0..w) |x| {
            const off = (y * w + x) * 4;
            const is_right = x >= 5;
            pixels[off + 0] = if (is_right) 0 else 255;
            pixels[off + 1] = if (is_right) 255 else 0;
            pixels[off + 2] = 0;
            pixels[off + 3] = 255;
        }
    }

    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();
    try writeSixelPreview(
        allocator,
        std.testing.io,
        &aw.writer,
        &pixels,
        w * 4,
        .{
            .w = w,
            .h = h,
        },
    );
    const encoded = aw.written();
    // Both colors have 5-wide runs; right half starts with a 5-wide '?' gap.
    try std.testing.expect(std.mem.find(u8, encoded, "!5~") != null);
    try std.testing.expect(std.mem.find(u8, encoded, "!5?!5~") != null);
}

test "writeSixelPreview handles multi-band gradient and strided pitch" {
    const allocator = std.testing.allocator;
    const w: usize = 33;
    const h: usize = 13;
    const pitch: usize = w * 4 + 16;
    const pixels = try allocator.alloc(u8, pitch * h);
    defer allocator.free(pixels);
    @memset(pixels, 0);

    for (0..h) |y| {
        for (0..w) |x| {
            const off = y * pitch + x * 4;
            pixels[off + 0] = @intCast((x * 255) / (w - 1));
            pixels[off + 1] = @intCast((y * 255) / (h - 1));
            pixels[off + 2] = @intCast(((x + y) * 255) / (w + h));
            pixels[off + 3] = 255;
        }
    }

    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();

    try writeSixelPreview(
        allocator,
        std.testing.io,
        &aw.writer,
        pixels,
        pitch,
        .{
            .w = @intCast(w),
            .h = @intCast(h),
        },
    );
    const encoded = aw.written();
    try std.testing.expect(
        std.mem.startsWith(u8, encoded, "\x1bP0;1;0q\"1;1;33;13"),
    );
    try std.testing.expect(std.mem.endsWith(u8, encoded, "\x1b\\"));
    // 13 rows -> 3 sixel bands -> exactly 2 band separators ('-').
    var dashes: usize = 0;
    for (encoded) |c| {
        if (c == '-') dashes += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), dashes);
}

test "writeSixelPreview rejects invalid dims, pitch, and overflow" {
    const allocator = std.testing.allocator;
    var buf: [16]u8 = @splat(255);
    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();

    const io = std.testing.io;
    try std.testing.expectError(
        error.InvalidDimensions,
        writeSixelPreview(allocator, io, &aw.writer, &buf, 8, .{
            .w = 0,
            .h = 2,
        }),
    );
    try std.testing.expectError(
        error.InvalidDimensions,
        writeSixelPreview(allocator, io, &aw.writer, &buf, 8, .{
            .w = 2,
            .h = 0,
        }),
    );
    try std.testing.expectError(
        error.InvalidPitch,
        writeSixelPreview(allocator, io, &aw.writer, &buf, 4, .{
            .w = 2,
            .h = 2,
        }),
    );
    try std.testing.expectError(
        error.BufferTooSmall,
        writeSixelPreview(
            allocator,
            io,
            &aw.writer,
            buf[0..8],
            8,
            .{ .w = 2, .h = 2 },
        ),
    );
    try std.testing.expectError(
        error.BufferTooSmall,
        writeSixelPreview(
            allocator,
            io,
            &aw.writer,
            &buf,
            std.math.maxInt(usize),
            .{ .w = 2, .h = 2 },
        ),
    );
}

test "writeSixelPreview subsamples histogram above threshold with alpha" {
    const allocator = std.testing.allocator;
    const w: usize = 260;
    const h: usize = 260;
    const pitch: usize = w * 4 + 8;
    const pixels = try allocator.alloc(u8, pitch * h);
    defer allocator.free(pixels);
    @memset(pixels, 0);

    for (0..h) |y| {
        for (0..w) |x| {
            const off = y * pitch + x * 4;
            pixels[off + 0] = @intCast((x * 255) / (w - 1));
            pixels[off + 1] = @intCast((y * 255) / (h - 1));
            pixels[off + 2] = 128;
            pixels[off + 3] = if (x < 8) 128 else 255;
        }
    }

    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();

    try writeSixelPreview(
        allocator,
        std.testing.io,
        &aw.writer,
        pixels,
        pitch,
        .{
            .w = @intCast(w),
            .h = @intCast(h),
        },
    );
    const encoded = aw.written();
    try std.testing.expect(
        std.mem.startsWith(u8, encoded, "\x1bP0;1;0q\"1;1;260;260"),
    );
    try std.testing.expect(std.mem.endsWith(u8, encoded, "\x1b\\"));
}

test "writeSixelPreview premultiplies translucent alpha across SIMD and tail" {
    const allocator = std.testing.allocator;
    const w: u32 = 9;
    const h: u32 = 1;
    var pixels: [w * h * 4]u8 = undefined;
    var i: usize = 0;
    while (i < pixels.len) : (i += 4) {
        pixels[i + 0] = 255;
        pixels[i + 1] = 0;
        pixels[i + 2] = 0;
        pixels[i + 3] = 128;
    }

    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();

    try writeSixelPreview(
        allocator,
        std.testing.io,
        &aw.writer,
        &pixels,
        w * 4,
        .{
            .w = w,
            .h = h,
        },
    );
    try std.testing.expectEqualStrings(
        "\x1bP0;1;0q\"1;1;9;1#0;2;50;0;0#0!9@\x1b\\",
        aw.written(),
    );
}

test "writeSixelPreview overdraw RLE decodes bit-for-bit losslessly" {
    const allocator = std.testing.allocator;
    const w: usize = 37;
    const h: usize = 15;
    const pitch: usize = w * 4;
    const pixels = try allocator.alloc(u8, pitch * h);
    defer allocator.free(pixels);

    // 4-color periodic pattern + sparse 5th accent (> 12-col gap) and partial
    // final band (15 % 6 == 3) to exercise bridging, unbridged gaps, and
    // `full_band_mask` bounds.
    const swatches = [4][3]u8{
        .{ 255, 0, 0 },
        .{ 0, 255, 0 },
        .{ 0, 0, 255 },
        .{ 255, 255, 0 },
    };
    for (0..h) |y| {
        for (0..w) |x| {
            const c: [3]u8 = if (x == 1 or x == 30)
                .{ 0, 255, 255 }
            else
                swatches[(x / 2 + y * 3 + (x & 1)) & 3];
            const off = y * pitch + x * 4;
            pixels[off + 0] = c[0];
            pixels[off + 1] = c[1];
            pixels[off + 2] = c[2];
            pixels[off + 3] = 255;
        }
    }

    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();
    try writeSixelPreview(
        allocator,
        std.testing.io,
        &aw.writer,
        pixels,
        pitch,
        .{
            .w = @intCast(w),
            .h = @intCast(h),
        },
    );
    const encoded = aw.written();

    // Decode Sixel DCS back to RGB using its emitted palette.
    var pal_rgb: [max_colors][3]u8 = @splat(.{ 0, 0, 0 });
    const out_rgb = try allocator.alloc([3]u8, w * h);
    defer allocator.free(out_rgb);
    @memset(out_rgb, .{ 0, 0, 0 });

    const q_idx = std.mem.findScalar(u8, encoded, 'q').?;
    var i: usize = q_idx + 1;
    var cur_color: u8 = 0;
    var cur_x: usize = 0;
    var band_y: usize = 0;
    while (i < encoded.len) {
        const ch = encoded[i];
        if (ch == '\x1b') break;
        if (ch == '"') {
            i += 1;
            while (i < encoded.len and
                (std.ascii.isDigit(encoded[i]) or encoded[i] == ';')) : (i += 1)
            {}
            continue;
        }
        if (ch == '#') {
            i += 1;
            var ci: usize = 0;
            while (i < encoded.len and std.ascii.isDigit(encoded[i])) {
                ci = ci * 10 + (encoded[i] - '0');
                i += 1;
            }
            cur_color = @intCast(ci);
            if (i < encoded.len and encoded[i] == ';') {
                // Palette definition: #ci;2;r;g;b
                i += 1; // skip ';'
                while (i < encoded.len and encoded[i] != ';') : (i += 1) {}
                i += 1;
                var vals = [3]u8{ 0, 0, 0 };
                for (0..3) |comp| {
                    var v: usize = 0;
                    while (i < encoded.len and
                        std.ascii.isDigit(encoded[i])) : (i += 1)
                    {
                        v = v * 10 + (encoded[i] - '0');
                    }
                    vals[comp] = @intCast((v * 255 + 50) / 100);
                    if (comp < 2 and i < encoded.len and encoded[i] == ';') {
                        i += 1;
                    }
                }
                pal_rgb[cur_color] = vals;
            }
            continue;
        }
        if (ch == '$') {
            cur_x = 0;
            i += 1;
            continue;
        }
        if (ch == '-') {
            cur_x = 0;
            band_y += 6;
            i += 1;
            continue;
        }
        var repeat: usize = 1;
        var sixel_ch = ch;
        if (ch == '!') {
            i += 1;
            repeat = 0;
            while (i < encoded.len and std.ascii.isDigit(encoded[i])) {
                repeat = repeat * 10 + (encoded[i] - '0');
                i += 1;
            }
            sixel_ch = encoded[i];
        }
        const mask: u8 = sixel_ch - 63;
        for (0..repeat) |_| {
            for (0..6) |bit| {
                if ((mask & (@as(u8, 1) << @intCast(bit))) != 0) {
                    try std.testing.expect(band_y + bit < h);
                    try std.testing.expect(cur_x < w);
                    out_rgb[(band_y + bit) * w + cur_x] = pal_rgb[cur_color];
                }
            }
            cur_x += 1;
        }
        i += 1;
    }

    for (0..h) |y| {
        for (0..w) |x| {
            const off = y * pitch + x * 4;
            const got = out_rgb[y * w + x];
            try std.testing.expectEqual(pixels[off + 0], got[0]);
            try std.testing.expectEqual(pixels[off + 1], got[1]);
            try std.testing.expectEqual(pixels[off + 2], got[2]);
        }
    }
}

test "writeSixelPreview parallel output matches single-worker byte-for-byte" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    // 256x195 (33 bands, non-multiple-of-6 height) with padded pitch & alpha.
    const w: u32 = 256;
    const h: u32 = 195;
    const pitch: usize = w * 4 + 16;
    const pixels = try allocator.alloc(u8, pitch * h);
    defer allocator.free(pixels);
    @memset(pixels, 0xCC);
    for (0..h) |y| {
        for (0..w) |x| {
            const off = y * pitch + x * 4;
            pixels[off + 0] = @truncate(x *% 3 +% y);
            pixels[off + 1] = @truncate(y *% 5 +% (x >> 1));
            pixels[off + 2] = @truncate((x ^ y) *% 7);
            pixels[off + 3] = if ((x + y) % 17 == 0) 180 else 255;
        }
    }

    var seq_aw = std.Io.Writer.Allocating.init(allocator);
    defer seq_aw.deinit();
    try writeSixelPreviewImpl(
        allocator,
        io,
        1,
        &seq_aw.writer,
        pixels,
        pitch,
        .{ .w = w, .h = h },
    );

    var par_aw = std.Io.Writer.Allocating.init(allocator);
    defer par_aw.deinit();
    try writeSixelPreview(
        allocator,
        io,
        &par_aw.writer,
        pixels,
        pitch,
        .{ .w = w, .h = h },
    );

    try std.testing.expectEqualStrings(seq_aw.written(), par_aw.written());
}

test "writeSixelPreviewFromKeys encodes pre-quantized 15-bit RGB555 keys" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const w: u32 = 8;
    const h: u32 = 6;
    var keys_le: [w * h * 2]u8 = undefined;
    for (0..h) |y| {
        for (0..w) |x| {
            const key: u16 = if (x < 4)
                rgbToKey(252, 4, 4)
            else
                rgbToKey(4, 252, 4);
            std.mem.writeInt(
                u16,
                keys_le[(y * w + x) * 2 ..][0..2],
                key,
                .little,
            );
        }
    }

    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();
    try writeSixelPreviewFromKeys(
        allocator,
        io,
        &aw.writer,
        &keys_le,
        null,
        .{ .w = w, .h = h },
    );
    const out = aw.written();
    try std.testing.expect(std.mem.startsWith(u8, out, "\x1bP0;1;0q\"1;1;8;6"));
    try std.testing.expect(std.mem.endsWith(u8, out, "\x1b\\"));

    // Precomputed GPU histogram (even at an unaligned byte offset) produces
    // byte-for-byte identical output.
    const hist_backing = try allocator.alloc(u8, hist_byte_len + 1);
    defer allocator.free(hist_backing);
    const hist_bytes = hist_backing[1..];
    @memset(hist_bytes, 0);
    for (0..w * h) |i| {
        const k: usize = std.mem.readInt(
            u16,
            keys_le[i * 2 ..][0..2],
            .little,
        );
        const prev = std.mem.readInt(u32, hist_bytes[k * 4 ..][0..4], .little);
        std.mem.writeInt(u32, hist_bytes[k * 4 ..][0..4], prev + 1, .little);
    }
    var aw_gpu = std.Io.Writer.Allocating.init(allocator);
    defer aw_gpu.deinit();
    try writeSixelPreviewFromKeys(
        allocator,
        io,
        &aw_gpu.writer,
        &keys_le,
        hist_bytes,
        .{ .w = w, .h = h },
    );
    try std.testing.expectEqualStrings(out, aw_gpu.written());
}
