//! CPU Image Surface Decoding, Preparation, and Heap Maintenance
//!
//! Layer 2 adapter fencing `sdl.Surface`, `sdl.PixelFormat`, decode error
//! strings, surface conversion/scaling, DCT padding detection, and C heap
//! arena reclamation behind a single module.

const builtin = @import("builtin");
const sdl = @import("sdl");
const std = @import("std");

const has_glibc_malloc_trim = builtin.link_libc and
    builtin.os.tag == .linux and
    builtin.abi.isGnu();

extern "c" fn malloc_trim(pad: usize) c_int;

/// Returns unused freed pages from C `malloc` arenas (including worker thread
/// arenas created by `SDL_image` / `SDL_Surface` decodes) to the OS kernel.
pub fn reclaimProcessHeap() void {
    if (comptime has_glibc_malloc_trim) {
        _ = malloc_trim(0);
    }
}

/// Scoped minimal decode/SDL session guard for standalone tools.
pub const Session = struct {
    /// Initializes minimal SDL support (`flags = 0`).
    pub fn init() !Session {
        if (!sdl.init(0)) return error.SDLInitFailed;
        return .{};
    }

    /// Shuts down the SDL session initialized by `init`.
    pub fn deinit(_: Session) void {
        sdl.quit();
    }
};

/// Tightly packed RGBA32 image buffer owned by the caller.
pub const RgbaImage = struct {
    w: u32,
    h: u32,
    pixels: []u8,

    /// Frees the pixel buffer allocated by `loadRgbaFileAlloc`.
    pub fn deinit(self: *RgbaImage, gpa: std.mem.Allocator) void {
        gpa.free(self.pixels);
        self.* = undefined;
    }
};

/// Loads an image file from disk and converts it into a tightly packed RGBA32
/// buffer allocated with `gpa`.
pub fn loadRgbaFileAlloc(
    gpa: std.mem.Allocator,
    path: [:0]const u8,
) !RgbaImage {
    const raw = try sdl.Surface.loadFile(path);
    defer raw.destroy();

    const conv = if (raw.format() == sdl.PixelFormat.rgba32)
        raw
    else
        raw.convert(sdl.PixelFormat.rgba32) orelse
            return error.SurfaceConversionFailed;
    defer if (conv.id() != raw.id()) conv.destroy();

    const w: u32 = @intCast(@max(0, conv.w()));
    const h: u32 = @intCast(@max(0, conv.h()));
    const row_bytes: usize = @as(usize, w) * 4;
    const pixels = try gpa.alloc(u8, row_bytes * @as(usize, h));
    errdefer gpa.free(pixels);

    const src = conv.pixels();
    const pitch: usize = @intCast(conv.pitch());
    var y: usize = 0;
    while (y < h) : (y += 1) {
        const dst_off = y * row_bytes;
        const src_off = y * pitch;
        @memcpy(
            pixels[dst_off .. dst_off + row_bytes],
            src[src_off .. src_off + row_bytes],
        );
    }
    return .{ .w = w, .h = h, .pixels = pixels };
}

/// Saves a tightly packed RGBA32 pixel buffer to disk as a PNG file.
pub fn saveRgbaPng(
    path: [:0]const u8,
    w: u32,
    h: u32,
    pixels: []const u8,
) !void {
    const row_bytes: usize = @as(usize, w) * 4;
    if (pixels.len < row_bytes * @as(usize, h)) {
        return error.InvalidPixelBuffer;
    }
    const surf = sdl.Surface.create(
        @intCast(w),
        @intCast(h),
        sdl.PixelFormat.rgba32,
    ) orelse return error.SurfaceCreationFailed;
    defer surf.destroy();

    const dst = surf.pixels();
    const pitch: usize = @intCast(surf.pitch());
    var y: usize = 0;
    while (y < h) : (y += 1) {
        const src_off = y * row_bytes;
        const dst_off = y * pitch;
        @memcpy(
            dst[dst_off .. dst_off + row_bytes],
            pixels[src_off .. src_off + row_bytes],
        );
    }
    if (!surf.savePng(path)) return error.PngSaveFailed;
}

/// Returns the last SDL/decode error string for the current thread.
pub fn lastError() [:0]const u8 {
    return sdl.getError();
}

/// Opaque pixel format tag insulating callers from `sdl.PixelFormat` constants.
pub const PixelFormat = enum(u32) {
    unknown = sdl.PixelFormat.unknown,
    rgba32 = sdl.PixelFormat.rgba32,
    _,

    /// Returns the raw SDL pixel format integer value.
    pub inline fn raw(self: PixelFormat) u32 {
        return @backingInt(self);
    }

    /// Wraps a raw SDL pixel format integer value.
    pub inline fn fromRaw(val: u32) PixelFormat {
        return @fromBackingInt(val);
    }
};

/// Opaque CPU image surface handle wrapping `sdl.Surface`.
pub const CpuSurface = struct {
    raw: sdl.Surface,

    /// Wraps an `sdl.Surface` handle for Layer 2 callers.
    pub inline fn fromSdl(surf: sdl.Surface) CpuSurface {
        return .{ .raw = surf };
    }

    /// Unwraps the underlying `sdl.Surface` handle for Layer 2 callers.
    pub inline fn toSdl(self: CpuSurface) sdl.Surface {
        return self.raw;
    }

    /// Destroys the underlying CPU surface and frees its pixel buffer.
    pub inline fn destroy(self: CpuSurface) void {
        self.raw.destroy();
    }

    /// Returns the surface width in pixels.
    pub inline fn width(self: CpuSurface) i32 {
        return self.raw.w();
    }

    /// Returns the surface height in pixels.
    pub inline fn height(self: CpuSurface) i32 {
        return self.raw.h();
    }

    /// Returns the surface pixel format.
    pub inline fn pixelFormat(self: CpuSurface) PixelFormat {
        return PixelFormat.fromRaw(self.raw.format());
    }

    /// Decodes an image from an in-memory byte slice using default options.
    pub fn loadFromMemory(bytes: []const u8) ?CpuSurface {
        const surf = sdl.Surface.loadConstMemOpt(bytes) orelse return null;
        return .{ .raw = surf };
    }

    /// Result of decoding an image capped to a maximum single-axis dimension.
    pub const CappedResult = struct {
        surface: CpuSurface,
        source_w: u32,
        source_h: u32,
    };

    /// Decodes an image from memory capped to `max_dim`, returning original
    /// source dimensions alongside the decoded surface.
    pub fn loadFromMemoryCapped(
        bytes: []const u8,
        max_dim: u32,
    ) ?CappedResult {
        const dec = sdl.Surface.loadConstMemCappedWithDimsOpt(
            bytes,
            max_dim,
        ) orelse return null;
        return .{
            .surface = .{ .raw = dec.surface },
            .source_w = dec.source_w,
            .source_h = dec.source_h,
        };
    }

    /// Loads an image file from disk into a CPU surface.
    pub fn loadFile(path: [:0]const u8) !CpuSurface {
        const surf = try sdl.Surface.loadFile(path);
        return .{ .raw = surf };
    }

    /// Creates an RGBA32 surface for unit tests only.
    pub fn createRgbaForTest(w: i32, h: i32) !CpuSurface {
        if (!builtin.is_test) {
            @compileError("createRgbaForTest is only for unit tests");
        }
        const surf = sdl.Surface.create(w, h, sdl.PixelFormat.rgba32) orelse
            return error.SurfaceFailed;
        return .{ .raw = surf };
    }
};

fn durationToMs(dur: std.Io.Duration) f64 {
    return @as(f64, @floatFromInt(dur.toNanoseconds())) / 1_000_000.0;
}

/// Inspects the decoded thumbnail CPU surface to detect whether letterbox (or
/// pillarbox) black bars have been padded and snapped to 8-pixel DCT block
/// boundaries by in-camera preview encoders (e.g. Fujifilm RAF, Ricoh GR IIIx
/// JPEG).
/// Requires candidate DCT boundary lines to be black AND active image content
/// to begin at the 8px boundary.
/// If candidate boundary lines contain image data (e.g. Sony ARW, standard
/// JPEGs) OR if the scene itself is an extended solid black background (e.g.
/// astrophotography), returns false to use theoretical aspect-ratio padding.
pub fn detectThumbnailDctPadding(
    surf: CpuSurface,
    full_w: f32,
    full_h: f32,
) bool {
    const raw_surf = surf.raw;
    const sw = raw_surf.w();
    const sh = raw_surf.h();
    if (!std.math.isFinite(full_w) or
        !std.math.isFinite(full_h) or
        full_w <= 0.0 or
        full_h <= 0.0 or
        sw <= 0 or
        sh <= 0)
    {
        return false;
    }

    const thumb_w: f32 = @floatFromInt(sw);
    const thumb_h: f32 = @floatFromInt(sh);
    const ar_full = full_w / full_h;
    const ar_thumb = thumb_w / thumb_h;

    if (@abs(ar_full - ar_thumb) <= 0.01) return false;

    const threshold: u8 = 16;

    if (ar_full > ar_thumb) {
        const raw_pad_px = (thumb_h - (thumb_w / ar_full)) / 2.0;
        const nearest_block_px = @round(raw_pad_px / 8.0) * 8.0;

        if (nearest_block_px > 0.0 and
            nearest_block_px * 2.0 < thumb_h and
            @abs(raw_pad_px - nearest_block_px) <= 2.0)
        {
            const test_row_top: i32 = @intFromFloat(nearest_block_px - 1.0);
            const block_px_i32: i32 = @intFromFloat(nearest_block_px);
            const test_row_bot: i32 = sh - block_px_i32;

            if (raw_surf.isRowBlack(test_row_top, threshold) and
                raw_surf.isRowBlack(test_row_bot, threshold))
            {
                const first_image_row_top: i32 = block_px_i32;
                const last_image_row_bot: i32 = sh - block_px_i32 - 1;

                if (!raw_surf.isRowBlack(first_image_row_top, threshold) or
                    !raw_surf.isRowBlack(last_image_row_bot, threshold))
                {
                    return true;
                }
            }
        }
    } else {
        const raw_pad_px = (thumb_w - (thumb_h * ar_full)) / 2.0;
        const nearest_block_px = @round(raw_pad_px / 8.0) * 8.0;

        if (nearest_block_px > 0.0 and
            nearest_block_px * 2.0 < thumb_w and
            @abs(raw_pad_px - nearest_block_px) <= 2.0)
        {
            const test_col_left: i32 = @intFromFloat(nearest_block_px - 1.0);
            const block_px_i32: i32 = @intFromFloat(nearest_block_px);
            const test_col_right: i32 = sw - block_px_i32;

            if (raw_surf.isColBlack(test_col_left, threshold) and
                raw_surf.isColBlack(test_col_right, threshold))
            {
                const first_image_col_left: i32 = block_px_i32;
                const last_image_col_right: i32 = sw - block_px_i32 - 1;

                if (!raw_surf.isColBlack(first_image_col_left, threshold) or
                    !raw_surf.isColBlack(last_image_col_right, threshold))
                {
                    return true;
                }
            }
        }
    }

    return false;
}

/// Maximum single-axis dimension for decoded CPU surfaces before fallback
/// scaling. 16384px lets 45-100 MP camera previews (e.g. 9504x6336) decode
/// at full 1:1 via libturbojpeg's SIMD 8/8 IDCT while `gpu/upload.zig` still
/// falls back (8192 -> 4096 -> 2048) on GPUs with smaller texture limits.
pub const max_surface_dim: u32 = 16384;

/// Return payload containing converted/scaled surface and elapsed time in ms.
pub const ConvertResult = struct {
    surface: ?CpuSurface,
    conversion_time_ms: f64 = 0.0,
};

/// Scales and converts an image surface on a worker thread to prepare it for
/// GPU upload or CPU display.
pub fn convertAndScaleSurface(
    io: std.Io,
    surface: ?CpuSurface,
    pix_fmt: u32,
    has_gpu_device: bool,
) ConvertResult {
    var final_surface: ?sdl.Surface = if (surface) |s| s.raw else null;
    var conversion_time_ms: f64 = 0.0;
    if (surface) |wrapped| {
        const surf = wrapped.raw;
        if (!has_gpu_device and
            pix_fmt != sdl.PixelFormat.unknown and
            surf.format() != pix_fmt)
        {
            const start_convert = std.Io.Clock.awake.now(io);
            if (surf.convert(pix_fmt)) |conv| {
                conversion_time_ms = durationToMs(
                    start_convert.untilNow(io, .awake),
                );
                surf.destroy();
                final_surface = conv;
            } else {
                std.log.err(
                    "SDL_ConvertSurface failed: {s}",
                    .{sdl.getError()},
                );
            }
        } else if (has_gpu_device) {
            const cur_fmt = surf.format();
            const is_32bit = switch (cur_fmt) {
                sdl.PixelFormat.rgba32,
                sdl.PixelFormat.bgra32,
                sdl.PixelFormat.xrgb8888,
                sdl.PixelFormat.xbgr8888,
                sdl.PixelFormat.rgbx8888,
                sdl.PixelFormat.bgrx8888,
                => true,
                else => false,
            };
            if (!is_32bit and
                cur_fmt != sdl.PixelFormat.rgb24 and
                cur_fmt != sdl.PixelFormat.bgr24)
            {
                const start_convert = std.Io.Clock.awake.now(io);
                if (surf.convert(sdl.PixelFormat.rgba32)) |conv| {
                    conversion_time_ms = durationToMs(
                        start_convert.untilNow(io, .awake),
                    );
                    surf.destroy();
                    final_surface = conv;
                } else {
                    std.log.err(
                        "SDL_ConvertSurface failed: {s}",
                        .{sdl.getError()},
                    );
                }
            }
        }

        if (final_surface) |f_surf| {
            const max_dim: i32 = @intCast(max_surface_dim);
            if (f_surf.w() > max_dim or f_surf.h() > max_dim) {
                var new_w = f_surf.w();
                var new_h = f_surf.h();
                if (f_surf.w() > f_surf.h()) {
                    new_w = max_dim;
                    new_h = @intCast(@divTrunc(
                        @as(i64, f_surf.h()) * max_dim,
                        f_surf.w(),
                    ));
                } else {
                    new_h = max_dim;
                    new_w = @intCast(@divTrunc(
                        @as(i64, f_surf.w()) * max_dim,
                        f_surf.h(),
                    ));
                }
                new_w = @max(1, new_w);
                new_h = @max(1, new_h);

                const scaled = f_surf.scale(new_w, new_h, .linear);
                if (scaled) |sc| {
                    f_surf.destroy();
                    final_surface = sc;
                } else {
                    std.log.err(
                        "convertAndScaleSurface: SDL_ScaleSurface failed: {s}",
                        .{sdl.getError()},
                    );
                }
            }
        }
    }
    return .{
        .surface = if (final_surface) |s| .{ .raw = s } else null,
        .conversion_time_ms = conversion_time_ms,
    };
}

test "detectThumbnailDctPadding - matching aspect ratio returns false" {
    const surf = sdl.Surface.create(160, 120, sdl.PixelFormat.rgb24) orelse
        return error.SurfaceFailed;
    defer surf.destroy();
    try std.testing.expect(
        !detectThumbnailDctPadding(.fromSdl(surf), 1600.0, 1200.0),
    );
}

test "detectThumbnailDctPadding - invalid dimensions return false" {
    const surf = sdl.Surface.create(160, 120, sdl.PixelFormat.rgb24) orelse
        return error.SurfaceFailed;
    defer surf.destroy();
    try std.testing.expect(
        !detectThumbnailDctPadding(.fromSdl(surf), 0.0, 1200.0),
    );
    try std.testing.expect(
        !detectThumbnailDctPadding(.fromSdl(surf), 1600.0, 0.0),
    );
}

test "detectThumbnailDctPadding - detects 8px DCT block snapping" {
    const surf = sdl.Surface.create(160, 120, sdl.PixelFormat.rgb24) orelse
        return error.SurfaceFailed;
    defer surf.destroy();

    const pitch: usize = @intCast(surf.pitch());
    const px = surf.pixels();
    var y: usize = 0;
    while (y < 120) : (y += 1) {
        const val: u8 = if (y < 8 or y >= 112) 0 else 200;
        const row = px + y * pitch;
        @memset(row[0 .. 160 * 3], val);
    }
    try std.testing.expect(
        detectThumbnailDctPadding(.fromSdl(surf), 6000.0, 4000.0),
    );
}

test "detectThumbnailDctPadding - false when row 7 has active image pixels" {
    const surf = sdl.Surface.create(160, 120, sdl.PixelFormat.rgb24) orelse
        return error.SurfaceFailed;
    defer surf.destroy();

    const pitch: usize = @intCast(surf.pitch());
    const px = surf.pixels();
    var y: usize = 0;
    while (y < 120) : (y += 1) {
        const val: u8 = if (y < 7 or y >= 113) 0 else 200;
        const row = px + y * pitch;
        @memset(row[0 .. 160 * 3], val);
    }
    try std.testing.expect(
        !detectThumbnailDctPadding(.fromSdl(surf), 6000.0, 4000.0),
    );
}

test "detectThumbnailDctPadding - solid black background returns false" {
    const surf = sdl.Surface.create(160, 120, sdl.PixelFormat.rgb24) orelse
        return error.SurfaceFailed;
    defer surf.destroy();

    const pitch: usize = @intCast(surf.pitch());
    const px = surf.pixels();
    var y: usize = 0;
    while (y < 120) : (y += 1) {
        const row = px + y * pitch;
        @memset(row[0 .. 160 * 3], 0);
    }
    try std.testing.expect(
        !detectThumbnailDctPadding(.fromSdl(surf), 6000.0, 4000.0),
    );
}

test "detectThumbnailDctPadding handles pillarbox bars and dark images" {
    const surf = sdl.Surface.create(160, 120, sdl.PixelFormat.rgb24) orelse
        return error.SurfaceFailed;
    defer surf.destroy();
    const pitch: usize = @intCast(surf.pitch());
    const px = surf.pixels();

    @memset(px[0 .. pitch * 120], 0);
    try std.testing.expect(
        !detectThumbnailDctPadding(.fromSdl(surf), 4000.0, 6000.0),
    );

    for (0..120) |y| {
        for (40..120) |x| {
            const off = y * pitch + x * 3;
            px[off + 0] = 200;
            px[off + 1] = 180;
            px[off + 2] = 160;
        }
    }
    try std.testing.expect(
        detectThumbnailDctPadding(.fromSdl(surf), 4000.0, 6000.0),
    );

    px[60 * pitch + 39 * 3] = 100;
    try std.testing.expect(
        !detectThumbnailDctPadding(.fromSdl(surf), 4000.0, 6000.0),
    );
}

test "convertAndScaleSurface converts formats and caps dims at 16384px" {
    const io = std.testing.io;

    const empty = convertAndScaleSurface(
        io,
        null,
        sdl.PixelFormat.rgba32,
        false,
    );
    try std.testing.expect(empty.surface == null);
    try std.testing.expectEqual(@as(f64, 0.0), empty.conversion_time_ms);

    const rgb_cpu = sdl.Surface.create(4, 2, sdl.PixelFormat.rgb24) orelse
        return error.SurfaceFailed;
    const cpu_px = rgb_cpu.pixels();
    cpu_px[0] = 10;
    cpu_px[1] = 20;
    cpu_px[2] = 30;
    const conv_cpu = convertAndScaleSurface(
        io,
        .fromSdl(rgb_cpu),
        sdl.PixelFormat.rgba32,
        false,
    );
    const out_cpu = conv_cpu.surface orelse return error.SurfaceFailed;
    defer out_cpu.destroy();
    try std.testing.expectEqual(PixelFormat.rgba32, out_cpu.pixelFormat());
    try std.testing.expectEqualSlices(
        u8,
        &[_]u8{ 10, 20, 30, 255 },
        out_cpu.raw.pixels()[0..4],
    );

    const rgb_gpu = sdl.Surface.create(4, 2, sdl.PixelFormat.rgb24) orelse
        return error.SurfaceFailed;
    const conv_gpu = convertAndScaleSurface(
        io,
        .fromSdl(rgb_gpu),
        sdl.PixelFormat.rgba32,
        true,
    );
    const out_gpu = conv_gpu.surface orelse return error.SurfaceFailed;
    defer out_gpu.destroy();
    try std.testing.expectEqual(
        PixelFormat.fromRaw(sdl.PixelFormat.rgb24),
        out_gpu.pixelFormat(),
    );

    const raw60mp = sdl.Surface.create(9504, 1, sdl.PixelFormat.rgb24) orelse
        return error.SurfaceFailed;
    const raw60mp_res = convertAndScaleSurface(
        io,
        .fromSdl(raw60mp),
        sdl.PixelFormat.rgba32,
        true,
    );
    const out_60mp = raw60mp_res.surface orelse return error.SurfaceFailed;
    defer out_60mp.destroy();
    try std.testing.expectEqual(@as(i32, 9504), out_60mp.width());
    try std.testing.expectEqual(@as(i32, 1), out_60mp.height());

    const wide = sdl.Surface.create(17000, 1, sdl.PixelFormat.rgba32) orelse
        return error.SurfaceFailed;
    const wide_res = convertAndScaleSurface(
        io,
        .fromSdl(wide),
        sdl.PixelFormat.rgba32,
        true,
    );
    const out_wide = wide_res.surface orelse return error.SurfaceFailed;
    defer out_wide.destroy();
    try std.testing.expectEqual(@as(i32, 16384), out_wide.width());
    try std.testing.expectEqual(@as(i32, 1), out_wide.height());

    const tall = sdl.Surface.create(1, 17000, sdl.PixelFormat.rgba32) orelse
        return error.SurfaceFailed;
    const tall_res = convertAndScaleSurface(
        io,
        .fromSdl(tall),
        sdl.PixelFormat.rgba32,
        true,
    );
    const out_tall = tall_res.surface orelse return error.SurfaceFailed;
    defer out_tall.destroy();
    try std.testing.expectEqual(@as(i32, 1), out_tall.width());
    try std.testing.expectEqual(@as(i32, 16384), out_tall.height());
}

test "saveRgbaPng and loadRgbaFileAlloc roundtrip pixels" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const io = std.Io.Threaded.global_single_threaded.io();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &buf);
    const png_path = try allocator.print(
        "{s}/roundtrip.png",
        .{buf[0..len]},
    );
    defer allocator.free(png_path);
    const png_path_z = try allocator.dupeSentinel(u8, png_path, 0);
    defer allocator.free(png_path_z);

    const src = [_]u8{
        255, 0, 0,   255, 0,   255, 0,   255,
        0,   0, 255, 255, 255, 255, 255, 128,
    };
    try saveRgbaPng(png_path_z, 2, 2, &src);

    var loaded = try loadRgbaFileAlloc(allocator, png_path_z);
    defer loaded.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 2), loaded.w);
    try std.testing.expectEqual(@as(u32, 2), loaded.h);
    try std.testing.expectEqualSlices(u8, &src, loaded.pixels);
}
