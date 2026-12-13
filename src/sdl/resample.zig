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
