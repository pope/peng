//! Sixel Color Quantization and SIMD Bayer Dithering
//! Provides RGB555 histogramming, median-cut palette generation, SIMD
//! nearest-palette lookup, and 4x4 Bayer ordered dithering.

const builtin = @import("builtin");
const std = @import("std");

/// Maximum Sixel palette size (256 colors).
pub const max_colors: usize = 256;
/// Number of RGB555 histogram buckets (`32^3 = 32768`).
pub const hist_size: usize = 32 * 32 * 32;
/// Byte length of a precomputed little-endian `u32` RGB555 histogram
/// (`32768 * 4 = 131072` bytes).
pub const hist_byte_len: usize = hist_size * @sizeOf(u32);
/// Pixel count threshold above which histogramming subsamples every 2x2 pixel.
pub const hist_subsample_threshold: usize = 256 * 256;
/// Sentinel value marking an unpopulated RGB555-to-palette LUT entry.
pub const lut_empty: u16 = 0xFFFF;

/// Compact 16-byte histogram bucket (`u32` sums cannot overflow up to
/// `4096 * 4096 * 255 = 4,278,190,080 < maxInt(u32)`).
pub const HistEntry = struct {
    count: u32 = 0,
    r_sum: u32 = 0,
    g_sum: u32 = 0,
    b_sum: u32 = 0,
};

/// Quantized RGB555 histogram bucket with weighted color average.
pub const Bucket = struct {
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

/// SoA 256-entry RGB palette for SIMD nearest-color lookup.
pub const Palette = struct {
    r: [max_colors]i16 = @splat(0),
    g: [max_colors]i16 = @splat(0),
    b: [max_colors]i16 = @splat(0),
    len: usize = 0,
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

/// Packs an 8-bit `(r, g, b)` triple into a 15-bit RGB555 histogram key.
pub inline fn rgbToKey(r: u8, g: u8, b: u8) u16 {
    return (@as(u16, r >> 3) << 10) |
        (@as(u16, g >> 3) << 5) |
        @as(u16, b >> 3);
}

/// Populates the 5-bit RGB histogram directly from `rgba_pixels`
/// (premultiplying alpha onto black). Uses a 2x2 stride above
/// `hist_subsample_threshold` to keep large images fast without visibly
/// degrading median-cut palettes.
pub fn buildHistogram(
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
pub fn buildPaletteMedianCut(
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

/// Builds a median-cut palette from a precomputed RGB555 `u32` histogram.
pub fn buildPaletteFromKeyCounts(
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

/// Builds a median-cut palette from a little-endian RGB555 byte histogram.
pub fn buildPaletteFromKeyCountBytes(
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
pub fn findNearestPaletteSimd(pal: *const Palette, r: i16, g: i16, b: i16) u8 {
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
pub inline fn lutKeyCenter(key: u16) [3]i16 {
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
pub fn ditherBayerSimdRows(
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

fn oracleNearestPalette(pal: *const Palette, r: i16, g: i16, b: i16) u8 {
    var best_dist: i32 = std.math.maxInt(i32);
    var best_idx: u8 = 0;
    for (0..pal.len) |i| {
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

fn fuzzNearestPaletteSimd(_: void, smith: *std.testing.Smith) !void {
    const pal_len: usize = smith.valueRangeAtMost(u16, 1, max_colors);
    var pal: Palette = .{ .len = pal_len };
    var rgb_buf: [max_colors * 3]u8 = undefined;
    smith.bytes(rgb_buf[0 .. pal_len * 3]);
    for (0..pal_len) |i| {
        pal.r[i] = rgb_buf[i * 3 + 0];
        pal.g[i] = rgb_buf[i * 3 + 1];
        pal.b[i] = rgb_buf[i * 3 + 2];
    }
    const r: i16 = smith.value(u8);
    const g: i16 = smith.value(u8);
    const b: i16 = smith.value(u8);
    try std.testing.expectEqual(
        oracleNearestPalette(&pal, r, g, b),
        findNearestPaletteSimd(&pal, r, g, b),
    );
}

test "fuzz termgfx sixel_quant SIMD nearest vs scalar oracle" {
    try std.testing.fuzz({}, fuzzNearestPaletteSimd, .{});
}

test "property termgfx sixel_quant median-cut and Bayer dither invariants" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x50454e47_73717561);
    const rng = prng.random();

    const hist = try alloc.alloc(HistEntry, hist_size);
    defer alloc.free(hist);
    const lut = try alloc.alloc(u16, hist_size);
    defer alloc.free(lut);

    var px_buf: [(24 * 4 + 12) * 16]u8 = undefined;
    var idx_buf: [24 * 16]u8 = undefined;

    for (0..48) |_| {
        const w = rng.intRangeAtMost(usize, 1, 24);
        const h = rng.intRangeAtMost(usize, 1, 16);
        const pad = rng.intRangeAtMost(usize, 0, 12);
        const pitch = w * 4 + pad;
        const pixels = px_buf[0 .. pitch * h];
        rng.bytes(pixels);

        @memset(hist, .{});
        @memset(lut, lut_empty);
        buildHistogram(pixels, pitch, w, h, hist);
        const pal = try buildPaletteMedianCut(alloc, hist, lut);

        try std.testing.expect(pal.len >= 1 and pal.len <= max_colors);
        for (0..pal.len) |i| {
            try std.testing.expect(pal.r[i] >= 0 and pal.r[i] <= 255);
            try std.testing.expect(pal.g[i] >= 0 and pal.g[i] <= 255);
            try std.testing.expect(pal.b[i] >= 0 and pal.b[i] <= 255);
        }

        const indexed = idx_buf[0 .. w * h];
        ditherBayerSimdRows(pixels, pitch, w, 0, h, &pal, lut, indexed);
        for (indexed) |ci| {
            try std.testing.expect(@as(usize, ci) < pal.len);
        }

        for (0..8) |_| {
            const qr: i16 = rng.int(u8);
            const qg: i16 = rng.int(u8);
            const qb: i16 = rng.int(u8);
            try std.testing.expectEqual(
                oracleNearestPalette(&pal, qr, qg, qb),
                findNearestPaletteSimd(&pal, qr, qg, qb),
            );
        }
    }
}

test "ditherBayerSimdRows matches independent scalar oracle across widths" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x50454e47_64697468);
    const rng = prng.random();

    const lut_simd = try alloc.alloc(u16, hist_size);
    defer alloc.free(lut_simd);
    const lut_scalar = try alloc.alloc(u16, hist_size);
    defer alloc.free(lut_scalar);

    // Build a deterministic 64-color palette covering the RGB cube.
    var pal: Palette = .{ .len = 64 };
    var idx: usize = 0;
    for (0..4) |ri| {
        for (0..4) |gi| {
            for (0..4) |bi| {
                pal.r[idx] = @intCast(ri * 85);
                pal.g[idx] = @intCast(gi * 85);
                pal.b[idx] = @intCast(bi * 85);
                idx += 1;
            }
        }
    }

    var px_buf: [(25 * 4 + 12) * 8]u8 = undefined;
    var simd_out: [25 * 8]u8 = undefined;
    var scalar_out: [25 * 8]u8 = undefined;

    for (1..26) |w| {
        const h: usize = (w % 7) + 1;
        const pad: usize = (w % 4) * 4;
        const pitch = w * 4 + pad;
        const pixels = px_buf[0 .. pitch * h];
        rng.bytes(pixels);

        // Make odd widths test the opaque-fast SIMD branch on even rows and
        // translucent premultiply branch on odd rows.
        for (0..h) |y| {
            if ((y & 1) == 0) {
                for (0..w) |x| {
                    pixels[y * pitch + x * 4 + 3] = 255;
                }
            }
        }

        @memset(lut_simd, lut_empty);
        @memset(lut_scalar, lut_empty);
        ditherBayerSimdRows(
            pixels,
            pitch,
            w,
            0,
            h,
            &pal,
            lut_simd,
            simd_out[0 .. w * h],
        );

        // Independent scalar reference oracle.
        for (0..h) |y| {
            const bayer_arr: [8]i16 = bayer_rows[y & 3];
            for (0..w) |x| {
                const off = y * pitch + x * 4;
                const a = pixels[off + 3];
                const r0: i16 = if (a == 255)
                    pixels[off + 0]
                else
                    premultiplyChannel(pixels[off + 0], a);
                const g0: i16 = if (a == 255)
                    pixels[off + 1]
                else
                    premultiplyChannel(pixels[off + 1], a);
                const b0: i16 = if (a == 255)
                    pixels[off + 2]
                else
                    premultiplyChannel(pixels[off + 2], a);

                const d = bayer_arr[x & 3];
                const r: u8 = @intCast(std.math.clamp(r0 + d, 0, 255));
                const g: u8 = @intCast(std.math.clamp(g0 + d, 0, 255));
                const b: u8 = @intCast(std.math.clamp(b0 + d, 0, 255));
                const key = rgbToKey(r, g, b);
                if (lut_scalar[key] == lut_empty) {
                    const center = lutKeyCenter(key);
                    lut_scalar[key] = oracleNearestPalette(
                        &pal,
                        center[0],
                        center[1],
                        center[2],
                    );
                }
                scalar_out[y * w + x] = @intCast(lut_scalar[key]);
            }
        }

        try std.testing.expectEqualSlices(
            u8,
            scalar_out[0 .. w * h],
            simd_out[0 .. w * h],
        );
    }
}
