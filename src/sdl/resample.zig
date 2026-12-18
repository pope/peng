//! Pure-Pixel SIMD Format Conversion and Resampling Kernels
//! Provides SIMD RGB24/BGR24-to-RGBA32 expansion, integer box-filter
//! downscaling, and fixed-point 16.16 bilinear resampling.

const std = @import("std");

/// Expands 24-bit RGB/BGR pixels into RGBA32 using 16-byte SIMD shuffles.
pub fn convert24ToRgba32Simd(
    comptime swap_rb: bool,
    src: []const u8,
    dst: []u8,
    width: usize,
    height: usize,
    src_pitch: usize,
    dst_pitch: usize,
) void {
    const Vec16 = @Vector(16, u8);
    const alphas: Vec16 = @splat(255);
    const mask: @Vector(16, i32) = if (swap_rb)
        .{ 2, 1, 0, -1, 5, 4, 3, -1, 8, 7, 6, -1, 11, 10, 9, -1 }
    else
        .{ 0, 1, 2, -1, 3, 4, 5, -1, 6, 7, 8, -1, 9, 10, 11, -1 };

    var y: usize = 0;
    while (y < height) : (y += 1) {
        const src_row = src[y * src_pitch .. y * src_pitch + width * 3];
        const dst_row = dst[y * dst_pitch .. y * dst_pitch + width * 4];

        var x_src: usize = 0;
        var x_dst: usize = 0;

        while (x_src + 16 <= src_row.len and x_dst + 16 <= dst_row.len) : ({
            x_src += 12;
            x_dst += 16;
        }) {
            const chunk =
                @as(*align(1) const Vec16, @ptrCast(&src_row[x_src])).*;
            const rgba_vec = @shuffle(u8, chunk, alphas, mask);
            @as(*align(1) Vec16, @ptrCast(&dst_row[x_dst])).* = rgba_vec;
        }

        while (x_src + 3 <= src_row.len and x_dst + 4 <= dst_row.len) : ({
            x_src += 3;
            x_dst += 4;
        }) {
            dst_row[x_dst + 0] = src_row[x_src + if (swap_rb) 2 else 0];
            dst_row[x_dst + 1] = src_row[x_src + 1];
            dst_row[x_dst + 2] = src_row[x_src + if (swap_rb) 0 else 2];
            dst_row[x_dst + 3] = 255;
        }
    }
}

/// High-performance SIMD-accelerated 24-bit RGB to 32-bit RGBA pixel
/// conversion using Zig `@Vector` and `@shuffle`.
pub fn convertRgb24ToRgba32Simd(
    src: []const u8,
    dst: []u8,
    width: usize,
    height: usize,
    src_pitch: usize,
    dst_pitch: usize,
) void {
    convert24ToRgba32Simd(false, src, dst, width, height, src_pitch, dst_pitch);
}

/// High-performance SIMD-accelerated 24-bit BGR to 32-bit RGBA pixel
/// conversion using Zig `@Vector` and `@shuffle`.
pub fn convertBgr24ToRgba32Simd(
    src: []const u8,
    dst: []u8,
    width: usize,
    height: usize,
    src_pitch: usize,
    dst_pitch: usize,
) void {
    convert24ToRgba32Simd(true, src, dst, width, height, src_pitch, dst_pitch);
}

test "convertBgr24ToRgba32Simd correctness" {
    // 6 pixels = 18 bytes (exercises 16-byte SIMD loop + scalar tail)
    const src = [_]u8{
        30, 20, 10, // Pixel 0 -> RGBA: 10, 20, 30, 255
        60, 50, 40, // Pixel 1 -> RGBA: 40, 50, 60, 255
        90, 80, 70, // Pixel 2 -> RGBA: 70, 80, 90, 255
        120, 110, 100, // Pixel 3 -> RGBA: 100, 110, 120, 255
        150, 140, 130, // Pixel 4 -> RGBA: 130, 140, 150, 255
        180, 170, 160, // Pixel 5 -> RGBA: 160, 170, 180, 255
    };
    var dst: [24]u8 = undefined;

    convertBgr24ToRgba32Simd(&src, &dst, 6, 1, 18, 24);

    // Pixel 0 (SIMD path)
    try std.testing.expectEqual(@as(u8, 10), dst[0]);
    try std.testing.expectEqual(@as(u8, 20), dst[1]);
    try std.testing.expectEqual(@as(u8, 30), dst[2]);
    try std.testing.expectEqual(@as(u8, 255), dst[3]);

    // Pixel 3 (SIMD path)
    try std.testing.expectEqual(@as(u8, 100), dst[12]);
    try std.testing.expectEqual(@as(u8, 110), dst[13]);
    try std.testing.expectEqual(@as(u8, 120), dst[14]);
    try std.testing.expectEqual(@as(u8, 255), dst[15]);

    // Pixel 5 (tail path)
    try std.testing.expectEqual(@as(u8, 160), dst[20]);
    try std.testing.expectEqual(@as(u8, 170), dst[21]);
    try std.testing.expectEqual(@as(u8, 180), dst[22]);
    try std.testing.expectEqual(@as(u8, 255), dst[23]);
}

inline fn readPixelRgbaU32(
    comptime bpp: u8,
    comptime swap_rb: bool,
    row: [*]const u8,
    x: usize,
) @Vector(4, u32) {
    const p = row + x * bpp;
    if (bpp == 4) {
        const v: @Vector(4, u8) = p[0..4].*;
        return v;
    }
    if (swap_rb) {
        return .{ p[2], p[1], p[0], 255 };
    }
    return .{ p[0], p[1], p[2], 255 };
}

/// Separable integer box-filter downscale for opaque 3- or 4-byte pixels.
pub fn resampleBoxDownscale(
    comptime bpp: u8,
    comptime swap_rb: bool,
    comptime grid_shift: u2,
    src_base: [*]const u8,
    src_w_i64: i64,
    src_h_i64: i64,
    max_x: i64,
    max_y: i64,
    src_pitch: usize,
    dst_base: [*]u8,
    dst_w: usize,
    dst_h: usize,
    dst_pitch: usize,
) void {
    const Vec4u8 = @Vector(4, u8);
    const Vec4u32 = @Vector(4, u32);
    const grid_n: usize = @as(usize, 1) << grid_shift;
    const total_shift: u5 = @as(u5, grid_shift) * 2;
    const bias: Vec4u32 = @splat(@as(u32, 1) << (total_shift - 1));
    const shift_vec: @Vector(4, u5) = @splat(total_shift);

    const dst_w_i64: i64 = @intCast(dst_w);
    const dst_h_i64: i64 = @intCast(dst_h);
    const sub_step_x: i64 = @divTrunc(
        src_w_i64 << 16,
        dst_w_i64 << grid_shift,
    );
    const sub_step_y: i64 = @divTrunc(
        src_h_i64 << 16,
        dst_h_i64 << grid_shift,
    );

    var sy_sub_fp: i64 = sub_step_y >> 1;
    for (0..dst_h) |dy| {
        var rows: [grid_n][*]const u8 = undefined;
        inline for (0..grid_n) |gy| {
            const y_idx: usize = @intCast(
                std.math.clamp(sy_sub_fp >> 16, 0, max_y),
            );
            rows[gy] = src_base + y_idx * src_pitch;
            sy_sub_fp += sub_step_y;
        }
        const dst_row = dst_base + dy * dst_pitch;

        var sx_sub_fp: i64 = sub_step_x >> 1;
        for (0..dst_w) |dx| {
            var x_indices: [grid_n]usize = undefined;
            inline for (0..grid_n) |gx| {
                x_indices[gx] = @intCast(
                    std.math.clamp(sx_sub_fp >> 16, 0, max_x),
                );
                sx_sub_fp += sub_step_x;
            }

            var acc: Vec4u32 = @splat(0);
            inline for (0..grid_n) |gy| {
                const r_ptr = rows[gy];
                inline for (0..grid_n) |gx| {
                    acc += readPixelRgbaU32(
                        bpp,
                        swap_rb,
                        r_ptr,
                        x_indices[gx],
                    );
                }
            }
            const out_px: Vec4u8 = @intCast((acc + bias) >> shift_vec);
            dst_row[dx * 4 ..][0..4].* = out_px;
        }
    }
}

/// Fixed-point 16.16 bilinear resampler into an RGBA32 destination buffer.
pub fn resampleBilinearFixedToRgba32(
    comptime bpp: u8,
    comptime swap_rb: bool,
    src_base: [*]const u8,
    src_w: usize,
    src_h: usize,
    src_pitch: usize,
    dst_base: [*]u8,
    dst_w: usize,
    dst_h: usize,
    dst_pitch: usize,
    start_x_fp: i64,
    start_y_fp: i64,
    step_x_fp: i64,
    step_y_fp: i64,
) void {
    const Vec4u8 = @Vector(4, u8);
    const Vec4u32 = @Vector(4, u32);
    const round_bias: Vec4u32 = @splat(32768);
    const shift16: @Vector(4, u5) = @splat(16);
    const max_x: i64 = @intCast(src_w - 1);
    const max_y: i64 = @intCast(src_h - 1);

    var sy_fp: i64 = start_y_fp;
    for (0..dst_h) |dy| {
        defer sy_fp += step_y_fp;
        const y0_raw = sy_fp >> 16;
        const fy: u32 = if (y0_raw < 0 or y0_raw >= max_y)
            0
        else
            @intCast((sy_fp >> 8) & 0xFF);
        const y0: usize = @intCast(std.math.clamp(y0_raw, 0, max_y));
        const y1: usize = if (y0 + 1 < src_h) y0 + 1 else y0;
        const inv_fy: u32 = 256 - fy;

        const row0 = src_base + y0 * src_pitch;
        const row1 = src_base + y1 * src_pitch;
        const dst_row = dst_base + dy * dst_pitch;

        var sx_fp: i64 = start_x_fp;
        for (0..dst_w) |dx| {
            defer sx_fp += step_x_fp;
            const x0_raw = sx_fp >> 16;
            const fx: u32 = if (x0_raw < 0 or x0_raw >= max_x)
                0
            else
                @intCast((sx_fp >> 8) & 0xFF);
            const x0: usize = @intCast(std.math.clamp(x0_raw, 0, max_x));
            const x1: usize = if (x0 + 1 < src_w) x0 + 1 else x0;
            const inv_fx: u32 = 256 - fx;

            const w00: Vec4u32 = @splat(inv_fx * inv_fy);
            const w10: Vec4u32 = @splat(fx * inv_fy);
            const w01: Vec4u32 = @splat(inv_fx * fy);
            const w11: Vec4u32 = @splat(fx * fy);

            const p00 = readPixelRgbaU32(bpp, swap_rb, row0, x0);
            const p10 = readPixelRgbaU32(bpp, swap_rb, row0, x1);
            const p01 = readPixelRgbaU32(bpp, swap_rb, row1, x0);
            const p11 = readPixelRgbaU32(bpp, swap_rb, row1, x1);

            const top_sum = p00 * w00 + p10 * w10;
            const bot_sum = p01 * w01 + p11 * w11;
            const sum = top_sum + bot_sum + round_bias;
            const out_px: Vec4u8 = @intCast(sum >> shift16);
            dst_row[dx * 4 ..][0..4].* = out_px;
        }
    }
}

test "convertRgb24ToRgba32Simd and Bgr24 match scalar oracle across widths" {
    var prng = std.Random.DefaultPrng.init(0x50454e47_72657331);
    const rng = prng.random();

    var src_buf: [(21 * 3 + 7) * 3]u8 = undefined;
    var dst_buf: [(21 * 4 + 8) * 3]u8 = undefined;
    var exp_buf: [(21 * 4 + 8) * 3]u8 = undefined;

    inline for (.{ false, true }) |swap_rb| {
        for (1..22) |w| {
            const h: usize = 3;
            const src_pitch = w * 3 + (w % 5);
            const dst_pitch = w * 4 + ((w % 3) * 4);
            const src = src_buf[0 .. src_pitch * h];
            const dst = dst_buf[0 .. dst_pitch * h];
            const exp = exp_buf[0 .. dst_pitch * h];
            rng.bytes(src);
            @memset(dst, 0xCC);
            @memset(exp, 0xCC);

            if (swap_rb) {
                convertBgr24ToRgba32Simd(src, dst, w, h, src_pitch, dst_pitch);
            } else {
                convertRgb24ToRgba32Simd(src, dst, w, h, src_pitch, dst_pitch);
            }

            for (0..h) |y| {
                for (0..w) |x| {
                    const s = y * src_pitch + x * 3;
                    const d = y * dst_pitch + x * 4;
                    exp[d + 0] = src[s + if (swap_rb) 2 else 0];
                    exp[d + 1] = src[s + 1];
                    exp[d + 2] = src[s + if (swap_rb) 0 else 2];
                    exp[d + 3] = 255;
                }
            }
            try std.testing.expectEqualSlices(u8, exp, dst);
        }
    }
}

test "resampleBoxDownscale matches scalar oracle across formats and grids" {
    var prng = std.Random.DefaultPrng.init(0x50454e47_626f7832);
    const rng = prng.random();

    const Cases = [_]struct { bpp: u8, swap: bool, shift: u2 }{
        .{ .bpp = 4, .swap = false, .shift = 1 },
        .{ .bpp = 3, .swap = false, .shift = 2 },
        .{ .bpp = 3, .swap = true, .shift = 1 },
    };
    const src_w: usize = 17;
    const src_h: usize = 13;
    const dst_w: usize = 5;
    const dst_h: usize = 4;

    var src_buf: [(17 * 4 + 7) * 13]u8 = undefined;
    var dst_buf: [(5 * 4 + 4) * 4]u8 = undefined;
    var exp_buf: [(5 * 4 + 4) * 4]u8 = undefined;

    inline for (Cases) |cfg| {
        const src_pitch = src_w * cfg.bpp + 5;
        const dst_pitch = dst_w * 4 + 4;
        const src = src_buf[0 .. src_pitch * src_h];
        const dst = dst_buf[0 .. dst_pitch * dst_h];
        const exp = exp_buf[0 .. dst_pitch * dst_h];
        rng.bytes(src);
        @memset(dst, 0xAA);
        @memset(exp, 0xAA);

        resampleBoxDownscale(
            cfg.bpp,
            cfg.swap,
            cfg.shift,
            src.ptr,
            @intCast(src_w),
            @intCast(src_h),
            @intCast(src_w - 1),
            @intCast(src_h - 1),
            src_pitch,
            dst.ptr,
            dst_w,
            dst_h,
            dst_pitch,
        );

        const grid_n: usize = @as(usize, 1) << cfg.shift;
        const total_shift: u5 = @as(u5, cfg.shift) * 2;
        const bias: u32 = @as(u32, 1) << (total_shift - 1);
        const step_x: i64 = @divTrunc(
            @as(i64, src_w) << 16,
            @as(i64, dst_w) << cfg.shift,
        );
        const step_y: i64 = @divTrunc(
            @as(i64, src_h) << 16,
            @as(i64, dst_h) << cfg.shift,
        );
        var sy_fp: i64 = step_y >> 1;
        for (0..dst_h) |dy| {
            var y_idx: [4]usize = undefined;
            for (0..grid_n) |gy| {
                y_idx[gy] = @intCast(
                    std.math.clamp(sy_fp >> 16, 0, @as(i64, src_h - 1)),
                );
                sy_fp += step_y;
            }
            var sx_fp: i64 = step_x >> 1;
            for (0..dst_w) |dx| {
                var x_idx: [4]usize = undefined;
                for (0..grid_n) |gx| {
                    x_idx[gx] = @intCast(
                        std.math.clamp(sx_fp >> 16, 0, @as(i64, src_w - 1)),
                    );
                    sx_fp += step_x;
                }
                var sum = [_]u32{ 0, 0, 0, 0 };
                for (0..grid_n) |gy| {
                    for (0..grid_n) |gx| {
                        const off = y_idx[gy] * src_pitch + x_idx[gx] * cfg.bpp;
                        if (cfg.bpp == 4) {
                            for (0..4) |c| sum[c] += src[off + c];
                        } else {
                            sum[0] += src[off + if (cfg.swap) 2 else 0];
                            sum[1] += src[off + 1];
                            sum[2] += src[off + if (cfg.swap) 0 else 2];
                            sum[3] += 255;
                        }
                    }
                }
                const d_off = dy * dst_pitch + dx * 4;
                for (0..4) |c| {
                    exp[d_off + c] = @intCast((sum[c] + bias) >> total_shift);
                }
            }
        }
        try std.testing.expectEqualSlices(u8, exp, dst);
    }
}

test "resampleBilinearFixedToRgba32 matches scalar oracle and clamps edges" {
    var prng = std.Random.DefaultPrng.init(0x50454e47_62696c33);
    const rng = prng.random();

    const src_w: usize = 5;
    const src_h: usize = 4;
    const dst_w: usize = 9;
    const dst_h: usize = 7;
    var src_buf: [(5 * 4 + 4) * 4]u8 = undefined;
    var dst_buf: [(9 * 4 + 4) * 7]u8 = undefined;
    var exp_buf: [(9 * 4 + 4) * 7]u8 = undefined;

    const Formats = [_]struct { bpp: u8, swap: bool }{
        .{ .bpp = 4, .swap = false },
        .{ .bpp = 3, .swap = false },
        .{ .bpp = 3, .swap = true },
    };
    inline for (Formats) |fmt| {
        const src_pitch = src_w * fmt.bpp + 3;
        const dst_pitch = dst_w * 4 + 4;
        const src = src_buf[0 .. src_pitch * src_h];
        const dst = dst_buf[0 .. dst_pitch * dst_h];
        const exp = exp_buf[0 .. dst_pitch * dst_h];
        rng.bytes(src);
        @memset(dst, 0x77);
        @memset(exp, 0x77);

        // Start slightly negative (-0.25px) and step past right/bottom edge to
        // verify edge clamping and fractional weights.
        const start_x_fp: i64 = -16384;
        const start_y_fp: i64 = -16384;
        const step_x_fp: i64 = 45000;
        const step_y_fp: i64 = 48000;

        resampleBilinearFixedToRgba32(
            fmt.bpp,
            fmt.swap,
            src.ptr,
            src_w,
            src_h,
            src_pitch,
            dst.ptr,
            dst_w,
            dst_h,
            dst_pitch,
            start_x_fp,
            start_y_fp,
            step_x_fp,
            step_y_fp,
        );

        const max_x: i64 = @intCast(src_w - 1);
        const max_y: i64 = @intCast(src_h - 1);
        for (0..dst_h) |dy| {
            const sy_fp = start_y_fp + @as(i64, @intCast(dy)) * step_y_fp;
            const y0_raw = sy_fp >> 16;
            const fy: u32 = if (y0_raw < 0 or y0_raw >= max_y)
                0
            else
                @intCast((sy_fp >> 8) & 0xFF);
            const y0: usize = @intCast(std.math.clamp(y0_raw, 0, max_y));
            const y1: usize = if (y0 + 1 < src_h) y0 + 1 else y0;
            const inv_fy: u32 = 256 - fy;

            for (0..dst_w) |dx| {
                const sx_fp = start_x_fp + @as(i64, @intCast(dx)) * step_x_fp;
                const x0_raw = sx_fp >> 16;
                const fx: u32 = if (x0_raw < 0 or x0_raw >= max_x)
                    0
                else
                    @intCast((sx_fp >> 8) & 0xFF);
                const x0: usize = @intCast(std.math.clamp(x0_raw, 0, max_x));
                const x1: usize = if (x0 + 1 < src_w) x0 + 1 else x0;
                const inv_fx: u32 = 256 - fx;

                const d_off = dy * dst_pitch + dx * 4;
                for (0..4) |c| {
                    const readC = struct {
                        fn at(
                            buf: []const u8,
                            pitch: usize,
                            x: usize,
                            y: usize,
                            ch: usize,
                        ) u32 {
                            const off = y * pitch + x * fmt.bpp;
                            if (fmt.bpp == 4) return buf[off + ch];
                            if (ch == 3) return 255;
                            const mapped = if (fmt.swap and ch == 0)
                                2
                            else if (fmt.swap and ch == 2)
                                0
                            else
                                ch;
                            return buf[off + mapped];
                        }
                    }.at;
                    const s00 = readC(src, src_pitch, x0, y0, c) *
                        (inv_fx * inv_fy);
                    const s10 = readC(src, src_pitch, x1, y0, c) *
                        (fx * inv_fy);
                    const s01 = readC(src, src_pitch, x0, y1, c) *
                        (inv_fx * fy);
                    const s11 = readC(src, src_pitch, x1, y1, c) * (fx * fy);
                    exp[d_off + c] = @intCast((s00 + s10 + s01 + s11 + 32768) >>
                        16);
                }
            }
        }
        try std.testing.expectEqualSlices(u8, exp, dst);
    }
}
