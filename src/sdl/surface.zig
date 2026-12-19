const builtin = @import("builtin");
const c_pkg = @import("c.zig");
const resample = @import("resample.zig");
const sdl_options = @import("sdl_options");
const std = @import("std");

const c = c_pkg.c;
const convert24ToRgba32Simd = resample.convert24ToRgba32Simd;
const has_turbojpeg = sdl_options.has_turbojpeg;
const resampleBilinearFixedToRgba32 = resample.resampleBilinearFixedToRgba32;
const resampleBoxDownscale = resample.resampleBoxDownscale;

/// Converts tightly or strided RGB24 pixels to RGBA32 using SIMD shuffles.
pub const convertRgb24ToRgba32Simd = resample.convertRgb24ToRgba32Simd;
/// Converts tightly or strided BGR24 pixels to RGBA32 using SIMD shuffles.
pub const convertBgr24ToRgba32Simd = resample.convertBgr24ToRgba32Simd;

/// SDL pixel format enumeration constants.
pub const PixelFormat = struct {
    pub const rgba32: u32 = c.SDL_PIXELFORMAT_RGBA32;
    pub const bgra32: u32 = c.SDL_PIXELFORMAT_BGRA32;
    pub const xrgb8888: u32 = c.SDL_PIXELFORMAT_XRGB8888;
    pub const xbgr8888: u32 = c.SDL_PIXELFORMAT_XBGR8888;
    pub const rgbx8888: u32 = c.SDL_PIXELFORMAT_RGBX8888;
    pub const bgrx8888: u32 = c.SDL_PIXELFORMAT_BGRX8888;
    pub const rgb24: u32 = c.SDL_PIXELFORMAT_RGB24;
    pub const bgr24: u32 = c.SDL_PIXELFORMAT_BGR24;
    pub const unknown: u32 = c.SDL_PIXELFORMAT_UNKNOWN;
};

pub const ScaleMode = enum(c_int) {
    nearest = c.SDL_SCALEMODE_NEAREST,
    linear = c.SDL_SCALEMODE_LINEAR,
    pixel_art = c.SDL_SCALEMODE_PIXELART,
};

/// Decoded CPU surface paired with the original unscaled source pixel
/// dimensions (which may exceed `surface.w()`/`surface.h()` when DCT-scaled).
pub const DecodedSurface = struct {
    surface: Surface,
    source_w: u32,
    source_h: u32,
};

const linux_thp_threshold_bytes: usize = 4 * 1024 * 1024;
const linux_huge_page_bytes: usize = 2 * 1024 * 1024;

fn cleanupAlignedSurfacePixels(
    _: ?*anyopaque,
    value: ?*anyopaque,
) callconv(.c) void {
    if (value) |ptr| c.SDL_aligned_free(ptr);
}

fn cleanupMmapSurfacePixels(
    userdata: ?*anyopaque,
    value: ?*anyopaque,
) callconv(.c) void {
    if (comptime builtin.os.tag != .linux) return;
    const ptr: [*]align(std.heap.page_size_min) u8 = @ptrCast(
        @alignCast(value orelse return),
    );
    const len: usize = @intFromPtr(userdata orelse return);
    std.posix.munmap(ptr[0..len]);
}

fn allocLinuxHugepageBuffer(
    total_bytes: usize,
) ?[]align(std.heap.page_size_min) u8 {
    if (comptime builtin.os.tag != .linux) return null;
    const page_size = std.heap.pageSize();
    if (page_size == 0 or page_size > linux_huge_page_bytes) return null;

    const padded = std.math.add(usize, total_bytes, page_size - 1) catch
        return null;
    const aligned_len = padded & ~(page_size - 1);
    const over_len = std.math.add(
        usize,
        aligned_len,
        linux_huge_page_bytes,
    ) catch return null;

    const raw = std.posix.mmap(
        null,
        over_len,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    ) catch return null;

    const base_addr = @intFromPtr(raw.ptr);
    const aligned_addr = std.mem.alignForward(
        usize,
        base_addr,
        linux_huge_page_bytes,
    );
    const prefix = aligned_addr - base_addr;
    if (prefix > 0) {
        std.posix.munmap(raw[0..prefix]);
    }
    const suffix_start = prefix + aligned_len;
    if (suffix_start < over_len) {
        const suffix_ptr: [*]align(std.heap.page_size_min) u8 = @ptrCast(
            @alignCast(raw.ptr + suffix_start),
        );
        std.posix.munmap(suffix_ptr[0 .. over_len - suffix_start]);
    }

    const aligned_ptr: [*]align(std.heap.page_size_min) u8 = @ptrCast(
        @alignCast(raw.ptr + prefix),
    );
    std.posix.madvise(
        aligned_ptr,
        aligned_len,
        std.posix.MADV.HUGEPAGE,
    ) catch |err| {
        std.log.debug("madvise(MADV_HUGEPAGE) skipped: {}", .{err});
    };
    return aligned_ptr[0..aligned_len];
}

const OwnedPixelBuffer = union(enum) {
    aligned: *anyopaque,
    mmap: []align(std.heap.page_size_min) u8,

    fn alloc(total_bytes: usize) ?OwnedPixelBuffer {
        if (comptime builtin.os.tag == .linux) {
            if (total_bytes >= linux_thp_threshold_bytes) {
                if (allocLinuxHugepageBuffer(total_bytes)) |slice| {
                    return .{ .mmap = slice };
                }
            }
        }
        const alignment: usize = @max(
            @as(usize, 16),
            c.SDL_GetSIMDAlignment(),
        );
        const buf = c.SDL_aligned_alloc(alignment, total_bytes) orelse
            return null;
        return .{ .aligned = buf };
    }

    fn ptr(self: OwnedPixelBuffer) *anyopaque {
        return switch (self) {
            .aligned => |p| p,
            .mmap => |s| @ptrCast(s.ptr),
        };
    }

    fn free(self: OwnedPixelBuffer) void {
        switch (self) {
            .aligned => |p| c.SDL_aligned_free(p),
            .mmap => |s| if (comptime builtin.os.tag == .linux) {
                std.posix.munmap(s);
            },
        }
    }

    fn attachCleanup(self: OwnedPixelBuffer, props: c.SDL_PropertiesID) bool {
        return switch (self) {
            .aligned => |p| c.SDL_SetPointerPropertyWithCleanup(
                props,
                "peng.owned_pixels",
                p,
                cleanupAlignedSurfacePixels,
                null,
            ),
            .mmap => |s| c.SDL_SetPointerPropertyWithCleanup(
                props,
                "peng.owned_pixels",
                @ptrCast(s.ptr),
                cleanupMmapSurfacePixels,
                @ptrFromInt(s.len),
            ),
        };
    }
};

/// Safe typed wrapper handle around an underlying `SDL_Surface` CPU pixel buffer.
pub const Surface = struct {
    ptr: *c.SDL_Surface,

    /// Creates a newly allocated CPU pixel surface with specified dimensions and pixel format.
    pub fn create(width: i32, height: i32, format_id: u32) ?Surface {
        const raw = c.SDL_CreateSurface(width, height, format_id);
        return if (raw) |r| .{ .ptr = r } else null;
    }

    /// Creates a newly allocated CPU pixel surface without zero-initializing
    /// the backing pixel buffer. Callers must overwrite every pixel before
    /// reading or uploading; `destroy()` frees both the surface and pixels.
    fn createUninitialized(
        width: i32,
        height: i32,
        format_id: u32,
    ) ?Surface {
        if (width <= 0 or height <= 0) return null;
        const details = c.SDL_GetPixelFormatDetails(format_id) orelse
            return null;
        const bpp: u64 = details.*.bytes_per_pixel;
        if (bpp == 0 or details.*.bits_per_pixel < 8) return null;

        const w_u64: u64 = @intCast(width);
        const h_u64: u64 = @intCast(height);
        const raw_row = std.math.mul(u64, w_u64, bpp) catch return null;
        // Match `SDL_CreateSurface`'s 4-byte row pitch alignment so downstream
        // GPU buffer uploads (e.g. Metal `copyFromBuffer`) stay 4-byte aligned.
        const padded_row = std.math.add(u64, raw_row, 3) catch return null;
        const row_bytes = padded_row & ~@as(u64, 3);
        const pitch_i32 = std.math.cast(i32, row_bytes) orelse return null;
        const total_u64 = std.math.mul(u64, row_bytes, h_u64) catch
            return null;
        const total_bytes = std.math.cast(usize, total_u64) orelse return null;

        const backing = OwnedPixelBuffer.alloc(total_bytes) orelse return null;

        const raw = c.SDL_CreateSurfaceFrom(
            width,
            height,
            format_id,
            backing.ptr(),
            pitch_i32,
        ) orelse {
            backing.free();
            return null;
        };

        const props = c.SDL_GetSurfaceProperties(raw);
        if (props == 0) {
            c.SDL_DestroySurface(raw);
            backing.free();
            return null;
        }
        if (!backing.attachCleanup(props)) {
            // SDL3 invokes the cleanup callback on failure, freeing `backing`
            // automatically; only destroy the surface wrapper here.
            c.SDL_DestroySurface(raw);
            return null;
        }
        return .{ .ptr = raw };
    }

    /// Wraps an existing external pixel memory buffer in an SDL surface structure.
    pub fn createFrom(
        width: i32,
        height: i32,
        format_id: u32,
        data_ptr: ?*anyopaque,
        pitch_bytes: i32,
    ) ?Surface {
        const raw = c.SDL_CreateSurfaceFrom(width, height, format_id, data_ptr, pitch_bytes);
        return if (raw) |r| .{ .ptr = r } else null;
    }

    /// Loads and decodes an image file from the filesystem using SDL_image.
    pub fn loadFile(path: [:0]const u8) !Surface {
        const raw = c.IMG_Load(path.ptr) orelse return error.SdlSurfaceLoadFailed;
        return .{ .ptr = raw };
    }

    /// Encodes and writes the surface pixel data out to a PNG file.
    pub fn savePng(self: Surface, path: [:0]const u8) bool {
        return c.IMG_SavePNG(self.ptr, path.ptr);
    }

    /// Encodes the surface pixel data into an in-memory PNG byte slice
    /// allocated with `allocator`.
    pub fn encodePngAlloc(
        self: Surface,
        allocator: std.mem.Allocator,
    ) ![]u8 {
        const io = c.SDL_IOFromDynamicMem() orelse
            return error.SdlIoCreateFailed;
        defer _ = c.SDL_CloseIO(io);

        if (!c.IMG_SavePNG_IO(self.ptr, io, false)) {
            return error.PngEncodeFailed;
        }
        const size_i64 = c.SDL_TellIO(io);
        if (size_i64 <= 0) return error.PngEncodeFailed;
        const size: usize = @intCast(size_i64);

        const props = c.SDL_GetIOProperties(io);
        const raw_ptr = c.SDL_GetPointerProperty(
            props,
            c.SDL_PROP_IOSTREAM_DYNAMIC_MEMORY_POINTER,
            null,
        ) orelse return error.PngEncodeFailed;
        const src_bytes: [*]const u8 = @ptrCast(raw_ptr);
        return allocator.dupe(u8, src_bytes[0..size]);
    }

    /// Returns `true` if any pixel in this surface has alpha `< 255`.
    /// O(1) `false` for formats without an alpha channel; SIMD-accelerated
    /// for `RGBA32`/`BGRA32`.
    pub fn hasTransparency(self: Surface) bool {
        const fmt = self.format();
        if (fmt == PixelFormat.rgb24 or
            fmt == PixelFormat.bgr24 or
            fmt == PixelFormat.xrgb8888 or
            fmt == PixelFormat.xbgr8888 or
            fmt == PixelFormat.rgbx8888 or
            fmt == PixelFormat.bgrx8888)
        {
            return false;
        }

        if (self.ptr.pixels == null) return false;
        const w_i = self.w();
        const h_i = self.h();
        const pitch_i = self.pitch();
        if (w_i <= 0 or h_i <= 0 or pitch_i <= 0) return false;
        if (fmt != PixelFormat.rgba32 and fmt != PixelFormat.bgra32) {
            return true;
        }

        const u_w: usize = @intCast(w_i);
        const u_h: usize = @intCast(h_i);
        const u_pitch: usize = @intCast(pitch_i);
        if (u_pitch < u_w * 4) return true;
        const base = self.pixels();
        const Vec8u32 = @Vector(8, u32);
        const alpha_word: u32 = @bitCast([4]u8{ 0, 0, 0, 255 });
        const alpha_mask: Vec8u32 = @splat(alpha_word);

        for (0..u_h) |y| {
            const row = base[y * u_pitch .. y * u_pitch + u_w * 4];
            var x: usize = 0;
            while (x + 8 <= u_w) : (x += 8) {
                const raw: [8]u32 =
                    @as(*align(1) const [8]u32, @ptrCast(row.ptr + x * 4)).*;
                const px_vec: Vec8u32 = raw;
                if (!@reduce(.And, (px_vec & alpha_mask) == alpha_mask)) {
                    return true;
                }
            }
            while (x < u_w) : (x += 1) {
                if (row[x * 4 + 3] < 255) return true;
            }
        }
        return false;
    }

    /// Encodes the surface pixel data as a JPEG byte slice using
    /// `libturbojpeg` when available, returning `null` if TurboJPEG is
    /// unavailable or the surface format is unsupported.
    pub fn encodeJpegAlloc(
        self: Surface,
        allocator: std.mem.Allocator,
        quality: u8,
    ) !?[]u8 {
        if (!has_turbojpeg) return null;
        if (self.ptr.pixels == null) return null;
        const w_i = self.w();
        const h_i = self.h();
        const pitch_i = self.pitch();
        if (w_i <= 0 or h_i <= 0 or pitch_i <= 0) return null;

        const fmt = self.format();
        const tj_info: struct { fmt: c_int, bpp: i64 } =
            if (fmt == PixelFormat.rgba32)
                .{ .fmt = c.TJPF_RGBA, .bpp = 4 }
            else if (fmt == PixelFormat.bgra32)
                .{ .fmt = c.TJPF_BGRA, .bpp = 4 }
            else if (fmt == PixelFormat.rgb24)
                .{ .fmt = c.TJPF_RGB, .bpp = 3 }
            else if (fmt == PixelFormat.bgr24)
                .{ .fmt = c.TJPF_BGR, .bpp = 3 }
            else
                return null;
        if (@as(i64, pitch_i) < @as(i64, w_i) * tj_info.bpp) return null;

        const handle = c.tjInitCompress() orelse return null;
        defer _ = c.tjDestroy(handle);

        var jpeg_buf: [*c]u8 = null;
        var jpeg_size: c_ulong = 0;
        const rc = c.tjCompress2(
            handle,
            self.pixels(),
            @intCast(w_i),
            @intCast(pitch_i),
            @intCast(h_i),
            tj_info.fmt,
            &jpeg_buf,
            &jpeg_size,
            c.TJSAMP_420,
            @intCast(std.math.clamp(quality, 1, 100)),
            c.TJFLAG_FASTDCT,
        );
        defer if (jpeg_buf != null) c.tjFree(jpeg_buf);
        if (rc != 0 or jpeg_buf == null or jpeg_size == 0) return null;

        const duped = try allocator.dupe(
            u8,
            jpeg_buf[0..@intCast(jpeg_size)],
        );
        return duped;
    }

    /// Encodes this surface for inline terminal image protocols: uses fast
    /// TurboJPEG when the image is fully opaque, falling back to lossless PNG
    /// to preserve alpha transparency (or when TurboJPEG is unavailable).
    pub fn encodePreviewImageAlloc(
        self: Surface,
        allocator: std.mem.Allocator,
        jpeg_quality: u8,
    ) ![]u8 {
        if (!self.hasTransparency()) {
            if (try self.encodeJpegAlloc(allocator, jpeg_quality)) |jpeg| {
                return jpeg;
            }
        }
        return self.encodePngAlloc(allocator);
    }

    /// Returns a newly allocated RGBA32 surface rotated clockwise by
    /// `quarter_turns_cw * 90` degrees.
    pub fn rotateOrthogonal(self: Surface, quarter_turns_cw: u2) ?Surface {
        const src_w_i = self.w();
        const src_h_i = self.h();
        if (src_w_i <= 0 or src_h_i <= 0) return null;

        if (quarter_turns_cw == 0) {
            return self.convert(PixelFormat.rgba32);
        }

        const owned_rgba = if (self.format() != PixelFormat.rgba32)
            self.convert(PixelFormat.rgba32) orelse return null
        else
            null;
        defer if (owned_rgba) |s| s.destroy();
        const src = owned_rgba orelse self;

        const src_w: usize = @intCast(src.w());
        const src_h: usize = @intCast(src.h());
        const is_swapped = (quarter_turns_cw & 1) != 0;
        const dst_w_i: i32 = if (is_swapped) src.h() else src.w();
        const dst_h_i: i32 = if (is_swapped) src.w() else src.h();

        const dst = Surface.createUninitialized(
            dst_w_i,
            dst_h_i,
            PixelFormat.rgba32,
        ) orelse return null;
        const src_pitch: usize = @intCast(src.pitch());
        const dst_pitch: usize = @intCast(dst.pitch());
        const src_base = src.pixels();
        const dst_base = dst.pixels();

        const Vec4u32 = @Vector(4, u32);
        const rev4_mask = [4]i32{ 3, 2, 1, 0 };
        switch (quarter_turns_cw) {
            0 => unreachable,
            1 => {
                // 90° CW: dst(dx, dy) = src(dy, src_h - 1 - dx),
                // dst_w = src_h, dst_h = src_w. Tiled 4x4 SIMD transpose
                // keeps both source reads and destination writes contiguous.
                var sy_tile: usize = 0;
                while (sy_tile + 4 <= src_h) : (sy_tile += 4) {
                    const dx_base = src_h - 4 - sy_tile;
                    var sx_tile: usize = 0;
                    while (sx_tile + 4 <= src_w) : (sx_tile += 4) {
                        const r0 = loadU32x4(
                            src_base + (sy_tile + 3) * src_pitch + sx_tile * 4,
                        );
                        const r1 = loadU32x4(
                            src_base + (sy_tile + 2) * src_pitch + sx_tile * 4,
                        );
                        const r2 = loadU32x4(
                            src_base + (sy_tile + 1) * src_pitch + sx_tile * 4,
                        );
                        const r3 = loadU32x4(
                            src_base + (sy_tile + 0) * src_pitch + sx_tile * 4,
                        );
                        const t = transpose4x4U32(r0, r1, r2, r3);
                        inline for (0..4) |row| {
                            const d = dst_base + (sx_tile + row) * dst_pitch +
                                dx_base * 4;
                            storeU32x4(d, t[row]);
                        }
                    }
                    // Remaining columns (< 4) for this 4-row strip
                    var dy = sx_tile;
                    while (dy < src_w) : (dy += 1) {
                        const dst_row = dst_base + dy * dst_pitch;
                        for (0..4) |k| {
                            const dx = dx_base + k;
                            const sy = src_h - 1 - dx;
                            const sp = src_base + sy * src_pitch + dy * 4;
                            @memcpy((dst_row + dx * 4)[0..4], sp[0..4]);
                        }
                    }
                }
                // Remaining rows (< 4)
                var sy = sy_tile;
                while (sy < src_h) : (sy += 1) {
                    const dx = src_h - 1 - sy;
                    const src_row = src_base + sy * src_pitch;
                    for (0..src_w) |dy| {
                        const dst_px = dst_base + dy * dst_pitch + dx * 4;
                        @memcpy(dst_px[0..4], (src_row + dy * 4)[0..4]);
                    }
                }
            },
            2 => {
                // 180°: dst(dx, dy) = src(src_w - 1 - dx, src_h - 1 - dy)
                for (0..src_h) |dy| {
                    const sy = src_h - 1 - dy;
                    const src_row = src_base + sy * src_pitch;
                    const dst_row = dst_base + dy * dst_pitch;
                    var dx: usize = 0;
                    while (dx + 4 <= src_w) : (dx += 4) {
                        const sx = src_w - 4 - dx;
                        const v = loadU32x4(src_row + sx * 4);
                        const rev: Vec4u32 =
                            @shuffle(u32, v, undefined, rev4_mask);
                        storeU32x4(dst_row + dx * 4, rev);
                    }
                    while (dx < src_w) : (dx += 1) {
                        const sx = src_w - 1 - dx;
                        @memcpy(
                            (dst_row + dx * 4)[0..4],
                            (src_row + sx * 4)[0..4],
                        );
                    }
                }
            },
            3 => {
                // 270° CW (90° CCW): dst(dx, dy) = src(src_w - 1 - dy, dx),
                // dst_w = src_h, dst_h = src_w. Tiled 4x4 SIMD transpose.
                var sy_tile: usize = 0;
                while (sy_tile + 4 <= src_h) : (sy_tile += 4) {
                    var sx_tile: usize = 0;
                    while (sx_tile + 4 <= src_w) : (sx_tile += 4) {
                        const dy_base = src_w - 4 - sx_tile;
                        const r0 = loadU32x4(
                            src_base + (sy_tile + 0) * src_pitch + sx_tile * 4,
                        );
                        const r1 = loadU32x4(
                            src_base + (sy_tile + 1) * src_pitch + sx_tile * 4,
                        );
                        const r2 = loadU32x4(
                            src_base + (sy_tile + 2) * src_pitch + sx_tile * 4,
                        );
                        const r3 = loadU32x4(
                            src_base + (sy_tile + 3) * src_pitch + sx_tile * 4,
                        );
                        const t = transpose4x4U32(r0, r1, r2, r3);
                        inline for (0..4) |row| {
                            const d = dst_base +
                                (dy_base + (3 - row)) * dst_pitch +
                                sy_tile * 4;
                            storeU32x4(d, t[row]);
                        }
                    }
                    // Remaining columns (< 4) for this 4-row strip
                    var sx = sx_tile;
                    while (sx < src_w) : (sx += 1) {
                        const dy = src_w - 1 - sx;
                        const dst_row = dst_base + dy * dst_pitch;
                        for (0..4) |k| {
                            const dx = sy_tile + k;
                            const sp = src_base + dx * src_pitch + sx * 4;
                            @memcpy((dst_row + dx * 4)[0..4], sp[0..4]);
                        }
                    }
                }
                // Remaining rows (< 4)
                var sy = sy_tile;
                while (sy < src_h) : (sy += 1) {
                    const src_row = src_base + sy * src_pitch;
                    for (0..src_w) |sx| {
                        const dy = src_w - 1 - sx;
                        const dst_px = dst_base + dy * dst_pitch + sy * 4;
                        @memcpy(dst_px[0..4], (src_row + sx * 4)[0..4]);
                    }
                }
            },
        }
        return dst;
    }

    fn loadConstMemViaSdlImage(bytes: []const u8) ?Surface {
        const io = c.SDL_IOFromConstMem(bytes.ptr, bytes.len) orelse
            return null;
        const raw = c.IMG_Load_IO(io, true);
        return if (raw) |r| .{ .ptr = r } else null;
    }

    /// Decodes an image from an in-memory byte slice, routing standard JPEGs
    /// through libturbojpeg's fast DCT and fast chroma upsampling into an
    /// uninitialized `RGB24` surface (tuned for thumbnails/placeholders,
    /// avoiding `SDL_CreateSurface`'s full-buffer zero-fill) and falling back
    /// to `SDL_image` for non-JPEG or CMYK inputs. Use
    /// `loadConstMemCappedWithDimsOpt` when accurate IDCT and fancy chroma
    /// upsampling are required.
    pub fn loadConstMemOpt(bytes: []const u8) ?Surface {
        if (has_turbojpeg) {
            if (loadJpegTurbo(bytes, .full_fast_rgb24)) |dec| {
                return dec.surface;
            }
        }
        return loadConstMemViaSdlImage(bytes);
    }

    /// Decodes an image from an in-memory byte slice, using libturbojpeg's
    /// accurate SIMD IDCT into an uninitialized `RGB24` surface (with
    /// power-of-two SIMD DCT downscaling when a JPEG exceeds `max_dim` on
    /// either axis). Always returns the original unscaled source dimensions
    /// alongside the decoded surface.
    pub fn loadConstMemCappedWithDimsOpt(
        bytes: []const u8,
        max_dim: u32,
    ) ?DecodedSurface {
        if (has_turbojpeg and max_dim > 0) {
            if (loadJpegTurbo(bytes, .{ .capped_rgb24 = max_dim })) |dec| {
                return dec;
            }
        }
        const surf = loadConstMemViaSdlImage(bytes) orelse return null;
        return .{
            .surface = surf,
            .source_w = @intCast(@max(0, surf.w())),
            .source_h = @intCast(@max(0, surf.h())),
        };
    }

    /// Decodes an image from an in-memory byte slice, using libturbojpeg fast
    /// SIMD DCT decoding (with power-of-two DCT downscaling when the source
    /// exceeds `(max_w, max_h)`) for JPEG inputs when available, and returning
    /// the original unscaled source dimensions alongside the decoded surface.
    /// Falls back to `SDL_image` for non-JPEG inputs, CMYK JPEGs, fatal
    /// TurboJPEG errors, or builds without TurboJPEG.
    pub fn loadConstMemScaledWithDimsOpt(
        bytes: []const u8,
        max_w: u32,
        max_h: u32,
    ) ?DecodedSurface {
        if (has_turbojpeg and max_w > 0 and max_h > 0) {
            const mode: TurboJpegMode = .{
                .scaled_rgba32 = .{ .max_w = max_w, .max_h = max_h },
            };
            if (loadJpegTurbo(bytes, mode)) |dec| {
                return dec;
            }
        }
        const surf = loadConstMemViaSdlImage(bytes) orelse return null;
        return .{
            .surface = surf,
            .source_w = @intCast(@max(0, surf.w())),
            .source_h = @intCast(@max(0, surf.h())),
        };
    }

    /// Decodes an image from an in-memory byte slice, using libturbojpeg fast
    /// SIMD DCT decoding (with power-of-two DCT downscaling when the source
    /// exceeds `(max_w, max_h)`) for JPEG inputs when available. Falls back to
    /// `SDL_image` for non-JPEG inputs, CMYK JPEGs, fatal TurboJPEG errors, or
    /// builds without TurboJPEG.
    pub fn loadConstMemScaledOpt(
        bytes: []const u8,
        max_w: u32,
        max_h: u32,
    ) ?Surface {
        const dec = loadConstMemScaledWithDimsOpt(bytes, max_w, max_h) orelse
            return null;
        return dec.surface;
    }

    /// Converts this surface to `target_format`, utilizing SIMD-optimized
    /// conversion paths when available.
    pub fn convert(self: Surface, target_format: u32) ?Surface {
        const src_fmt = self.format();
        const w_val = self.w();
        const h_val = self.h();

        if (w_val > 0 and h_val > 0 and
            target_format == c.SDL_PIXELFORMAT_RGBA32 and
            (src_fmt == c.SDL_PIXELFORMAT_RGB24 or
                src_fmt == c.SDL_PIXELFORMAT_BGR24))
        {
            if (Surface.createUninitialized(
                w_val,
                h_val,
                target_format,
            )) |dst| {
                const u_w: usize = @intCast(w_val);
                const u_h: usize = @intCast(h_val);
                const src_pitch: usize = @intCast(self.pitch());
                const dst_pitch: usize = @intCast(dst.pitch());
                const src_pixels = self.pixels()[0 .. src_pitch * u_h];
                const dst_pixels = dst.pixels()[0 .. dst_pitch * u_h];
                if (src_fmt == c.SDL_PIXELFORMAT_BGR24) {
                    convert24ToRgba32Simd(
                        true,
                        src_pixels,
                        dst_pixels,
                        u_w,
                        u_h,
                        src_pitch,
                        dst_pitch,
                    );
                } else {
                    convert24ToRgba32Simd(
                        false,
                        src_pixels,
                        dst_pixels,
                        u_w,
                        u_h,
                        src_pitch,
                        dst_pitch,
                    );
                }
                return dst;
            }
        }

        const raw = c.SDL_ConvertSurface(self.ptr, target_format);
        return if (raw) |r| .{ .ptr = r } else null;
    }

    /// Scales this surface to new pixel dimensions using the chosen scaling filter mode.
    pub fn scale(self: Surface, width: i32, height: i32, mode: ScaleMode) ?Surface {
        const raw = c.SDL_ScaleSurface(
            self.ptr,
            width,
            height,
            @backingInt(mode),
        );
        return if (raw) |r| .{ .ptr = r } else null;
    }

    /// Smoothly scales this surface to `target_w x target_h` in `RGBA32` format
    /// in a single pass with zero intermediate surface allocations, reading
    /// `RGB24`, `BGR24`, and `RGBA32` directly using fixed-point stepping.
    pub fn scaleRgba32Smooth(
        self: Surface,
        target_w: i32,
        target_h: i32,
    ) ?Surface {
        if (target_w <= 0 or target_h <= 0) return null;
        if (self.ptr.pixels == null or self.pitch() <= 0) return null;
        const src_w_i = self.w();
        const src_h_i = self.h();
        if (src_w_i <= 0 or src_h_i <= 0) return null;

        if (src_w_i == target_w and src_h_i == target_h) {
            return self.convert(PixelFormat.rgba32);
        }

        const fmt = self.format();
        if (fmt == PixelFormat.rgb24) {
            return resampleDirectToRgba32(3, false, self, target_w, target_h);
        }
        if (fmt == PixelFormat.bgr24) {
            return resampleDirectToRgba32(3, true, self, target_w, target_h);
        }
        if (fmt == PixelFormat.rgba32) {
            return resampleDirectToRgba32(4, false, self, target_w, target_h);
        }

        const converted = self.convert(PixelFormat.rgba32) orelse return null;
        defer converted.destroy();
        return resampleDirectToRgba32(4, false, converted, target_w, target_h);
    }

    /// Fills the entire surface with an opaque RGB color.
    pub fn fillRgb(self: Surface, r: u8, g: u8, b: u8) bool {
        const mapped = c.SDL_MapSurfaceRGB(self.ptr, r, g, b);
        return c.SDL_FillSurfaceRect(self.ptr, null, mapped);
    }

    /// Resamples the normalized sub-rectangle `[u_min..u_max] x [v_min..v_max]`
    /// of this surface into a `target_w x target_h` `RGBA32` surface using
    /// exact floating-point bilinear UV coordinates matching GPU texture
    /// sampling (zero integer `src_rect` rounding drift on small thumbnails).
    pub fn scaleUvRectRgba32(
        self: Surface,
        u_min: f32,
        v_min: f32,
        u_max: f32,
        v_max: f32,
        target_w: i32,
        target_h: i32,
    ) ?Surface {
        if (target_w <= 0 or target_h <= 0) return null;
        if (!std.math.isFinite(u_min) or !std.math.isFinite(v_min) or
            !std.math.isFinite(u_max) or !std.math.isFinite(v_max) or
            u_max <= u_min or v_max <= v_min)
        {
            return null;
        }
        if (self.ptr.pixels == null or self.pitch() <= 0) return null;
        const src_w_i = self.w();
        const src_h_i = self.h();
        if (src_w_i <= 0 or src_h_i <= 0) return null;

        const fmt = self.format();
        if (fmt == PixelFormat.rgb24) {
            return resampleUvToRgba32(
                3,
                false,
                self,
                u_min,
                v_min,
                u_max,
                v_max,
                target_w,
                target_h,
            );
        }
        if (fmt == PixelFormat.bgr24) {
            return resampleUvToRgba32(
                3,
                true,
                self,
                u_min,
                v_min,
                u_max,
                v_max,
                target_w,
                target_h,
            );
        }
        if (fmt == PixelFormat.rgba32) {
            return resampleUvToRgba32(
                4,
                false,
                self,
                u_min,
                v_min,
                u_max,
                v_max,
                target_w,
                target_h,
            );
        }

        const converted = self.convert(PixelFormat.rgba32) orelse return null;
        defer converted.destroy();
        return resampleUvToRgba32(
            4,
            false,
            converted,
            u_min,
            v_min,
            u_max,
            v_max,
            target_w,
            target_h,
        );
    }

    /// Scales and blits this surface into the specified destination rectangle
    /// on `dst` using `mode`.
    pub fn blitScaledTo(
        self: Surface,
        dst: Surface,
        dst_x: i32,
        dst_y: i32,
        dst_w: i32,
        dst_h: i32,
        mode: ScaleMode,
    ) bool {
        var dst_rect: c.SDL_Rect = .{
            .x = dst_x,
            .y = dst_y,
            .w = dst_w,
            .h = dst_h,
        };
        return c.SDL_BlitSurfaceScaled(
            self.ptr,
            null,
            dst.ptr,
            &dst_rect,
            @backingInt(mode),
        );
    }

    /// Destroys and frees the underlying `SDL_Surface`.
    pub fn destroy(self: Surface) void {
        c.SDL_DestroySurface(self.ptr);
    }

    /// Returns the surface pixel width.
    pub fn w(self: Surface) i32 {
        return self.ptr.w;
    }

    /// Returns the surface pixel height.
    pub fn h(self: Surface) i32 {
        return self.ptr.h;
    }

    /// Returns a pointer to the raw pixel buffer memory.
    pub fn pixels(self: Surface) [*]u8 {
        return @ptrCast(self.ptr.pixels);
    }

    /// Returns the row byte stride (pitch) of the surface.
    pub fn pitch(self: Surface) i32 {
        return self.ptr.pitch;
    }

    /// Returns the SDL pixel format ID of the surface.
    pub fn format(self: Surface) u32 {
        return self.ptr.format;
    }

    /// Checks whether all pixels in row `y` have color components (R, G, B) <= `threshold`.
    /// Accelerated with Zig @Vector SIMD operations across 16-byte chunks.
    /// Handles 24-bit RGB/BGR and 32-bit pixel formats; tolerant to JPEG chroma
    /// subsampling / ringing.
    pub fn isRowBlack(self: Surface, y: i32, threshold: u8) bool {
        const height = self.h();
        const width = self.w();
        if (y < 0 or y >= height or width <= 0) return false;
        if (self.ptr.pixels == null) return false;

        const details = c.SDL_GetPixelFormatDetails(self.ptr.format) orelse return false;
        const bpp = details.*.bytes_per_pixel;
        if (bpp != 3 and bpp != 4) return false;

        const pitch_val = self.pitch();
        if (pitch_val <= 0) return false;
        const surf_pitch: usize = @intCast(pitch_val);

        const px_base = self.pixels();
        const row = px_base + @as(usize, @intCast(y)) * surf_pitch;
        const w_u: usize = @intCast(width);
        const Vec16 = @Vector(16, u8);
        const thresh_vec: Vec16 = @splat(threshold);

        if (bpp == 3) {
            const total_bytes = w_u * 3;
            var idx: usize = 0;
            while (idx + 16 <= total_bytes) : (idx += 16) {
                const chunk = @as(*align(1) const Vec16, @ptrCast(&row[idx])).*;
                if (@reduce(.Or, chunk > thresh_vec)) {
                    return false;
                }
            }
            while (idx < total_bytes) : (idx += 1) {
                if (row[idx] > threshold) return false;
            }
            return true;
        } else if (bpp == 4) {
            const color_mask_u32 = details.*.Rmask | details.*.Gmask | details.*.Bmask;
            const color_mask_4: [4]u8 = std.mem.toBytes(color_mask_u32);
            const mask_words: [4]u32 = @splat(color_mask_u32);
            const color_mask_16: Vec16 = std.mem.toBytes(mask_words);

            const total_bytes = w_u * 4;
            var idx: usize = 0;
            while (idx + 16 <= total_bytes) : (idx += 16) {
                const chunk = @as(*align(1) const Vec16, @ptrCast(&row[idx])).*;
                const masked = chunk & color_mask_16;
                if (@reduce(.Or, masked > thresh_vec)) {
                    return false;
                }
            }
            while (idx < total_bytes) : (idx += 4) {
                const px = @as(*align(1) const [4]u8, @ptrCast(row + idx)).*;
                if ((px[0] & color_mask_4[0]) > threshold or
                    (px[1] & color_mask_4[1]) > threshold or
                    (px[2] & color_mask_4[2]) > threshold or
                    (px[3] & color_mask_4[3]) > threshold)
                {
                    return false;
                }
            }
            return true;
        }
        return false;
    }

    /// Checks whether all pixels in column `x` have color components (R, G, B) <= `threshold`.
    /// Evaluates row-by-row with immediate early-exit on non-black pixels to
    /// minimize cache-line striding.
    /// Handles 24-bit RGB/BGR and 32-bit pixel formats; tolerant to JPEG chroma
    /// subsampling / ringing.
    pub fn isColBlack(self: Surface, x: i32, threshold: u8) bool {
        const height = self.h();
        const width = self.w();
        if (x < 0 or x >= width or height <= 0) return false;
        if (self.ptr.pixels == null) return false;

        const details = c.SDL_GetPixelFormatDetails(self.ptr.format) orelse return false;
        const bpp = details.*.bytes_per_pixel;
        if (bpp != 3 and bpp != 4) return false;

        const pitch_val = self.pitch();
        if (pitch_val <= 0) return false;
        const surf_pitch: usize = @intCast(pitch_val);

        const px_base = self.pixels();
        const x_u: usize = @intCast(x);
        const h_u: usize = @intCast(height);

        if (bpp == 3) {
            var y: usize = 0;
            while (y < h_u) : (y += 1) {
                const px = px_base + y * surf_pitch + x_u * 3;
                if (px[0] > threshold or px[1] > threshold or px[2] > threshold) {
                    return false;
                }
            }
            return true;
        } else if (bpp == 4) {
            const color_mask_u32 = details.*.Rmask | details.*.Gmask | details.*.Bmask;
            const color_mask_4: [4]u8 = std.mem.toBytes(color_mask_u32);
            const Vec4 = @Vector(4, u8);
            const thresh_vec: Vec4 = @splat(threshold);
            const mask_vec: Vec4 = color_mask_4;

            var y: usize = 0;
            while (y < h_u) : (y += 1) {
                const px_offset = y * surf_pitch + x_u * 4;
                const px = @as(*align(1) const Vec4, @ptrCast(px_base + px_offset)).*;
                const masked = px & mask_vec;
                if (@reduce(.Or, masked > thresh_vec)) {
                    return false;
                }
            }
            return true;
        }
        return false;
    }
};

inline fn loadU32x4(ptr: [*]const u8) @Vector(4, u32) {
    return @bitCast(ptr[0..16].*);
}

inline fn storeU32x4(ptr: [*]u8, v: @Vector(4, u32)) void {
    ptr[0..16].* = @bitCast(v);
}

inline fn transpose4x4U32(
    r0: @Vector(4, u32),
    r1: @Vector(4, u32),
    r2: @Vector(4, u32),
    r3: @Vector(4, u32),
) [4]@Vector(4, u32) {
    const t0 = @shuffle(u32, r0, r1, [4]i32{ 0, 1, -1, -2 });
    const t1 = @shuffle(u32, r0, r1, [4]i32{ 2, 3, -3, -4 });
    const t2 = @shuffle(u32, r2, r3, [4]i32{ 0, 1, -1, -2 });
    const t3 = @shuffle(u32, r2, r3, [4]i32{ 2, 3, -3, -4 });
    return .{
        @shuffle(u32, t0, t2, [4]i32{ 0, 2, -1, -3 }),
        @shuffle(u32, t0, t2, [4]i32{ 1, 3, -2, -4 }),
        @shuffle(u32, t1, t3, [4]i32{ 0, 2, -1, -3 }),
        @shuffle(u32, t1, t3, [4]i32{ 1, 3, -2, -4 }),
    };
}

test "Surface.isRowBlack and isColBlack - RGB24" {
    const surf = Surface.create(20, 20, PixelFormat.rgb24) orelse
        return error.SurfaceFailed;
    defer surf.destroy();

    const pitch: usize = @intCast(surf.pitch());
    const px = surf.pixels();
    // Zero out entire surface
    var y: usize = 0;
    while (y < 20) : (y += 1) {
        @memset(px[y * pitch .. y * pitch + 20 * 3], 0);
    }

    // Fully black row and col return true
    try std.testing.expect(surf.isRowBlack(0, 16));
    try std.testing.expect(surf.isRowBlack(10, 16));
    try std.testing.expect(surf.isColBlack(0, 16));
    try std.testing.expect(surf.isColBlack(10, 16));

    // Threshold boundary test (16 is black, 17 is not)
    px[0 * pitch + 5 * 3] = 16;
    try std.testing.expect(surf.isRowBlack(0, 16));
    px[0 * pitch + 5 * 3] = 17;
    try std.testing.expect(!surf.isRowBlack(0, 16));
    px[0 * pitch + 5 * 3] = 0; // reset

    // Non-black pixel in first SIMD chunk of row
    px[3 * pitch + 2 * 3] = 100;
    try std.testing.expect(!surf.isRowBlack(3, 16));
    // Other rows unaffected
    try std.testing.expect(surf.isRowBlack(4, 16));
    px[3 * pitch + 2 * 3] = 0; // reset

    // Non-black pixel in tail of row (x = 19)
    px[3 * pitch + 19 * 3 + 2] = 200;
    try std.testing.expect(!surf.isRowBlack(3, 16));
    px[3 * pitch + 19 * 3 + 2] = 0; // reset

    // Non-black pixel in column
    px[12 * pitch + 7 * 3 + 1] = 50;
    try std.testing.expect(!surf.isColBlack(7, 16));
    try std.testing.expect(surf.isColBlack(8, 16));
    px[12 * pitch + 7 * 3 + 1] = 0; // reset

    // Out-of-bounds checks
    try std.testing.expect(!surf.isRowBlack(-1, 16));
    try std.testing.expect(!surf.isRowBlack(20, 16));
    try std.testing.expect(!surf.isColBlack(-1, 16));
    try std.testing.expect(!surf.isColBlack(20, 16));
}

test "Surface.isRowBlack and isColBlack - RGBA32 ignores alpha channel" {
    const surf = Surface.create(16, 16, PixelFormat.rgba32) orelse
        return error.SurfaceFailed;
    defer surf.destroy();

    const pitch: usize = @intCast(surf.pitch());
    const px = surf.pixels();

    // Fill with black RGB but 100% opaque alpha (255)
    var y: usize = 0;
    while (y < 16) : (y += 1) {
        var x: usize = 0;
        while (x < 16) : (x += 1) {
            const p = px + y * pitch + x * 4;
            p[0] = 0; // R
            p[1] = 0; // G
            p[2] = 0; // B
            p[3] = 255; // Alpha
        }
    }

    // Alpha = 255 must NOT trigger false non-black detection
    try std.testing.expect(surf.isRowBlack(0, 16));
    try std.testing.expect(surf.isRowBlack(15, 16));
    try std.testing.expect(surf.isColBlack(0, 16));
    try std.testing.expect(surf.isColBlack(15, 16));

    // Non-black color component in RGBA32
    px[5 * pitch + 4 * 4 + 1] = 80; // Green channel > 16
    try std.testing.expect(!surf.isRowBlack(5, 16));
    try std.testing.expect(!surf.isColBlack(4, 16));
    // Other rows/cols unaffected
    try std.testing.expect(surf.isRowBlack(6, 16));
    try std.testing.expect(surf.isColBlack(5, 16));
}

test "Surface.isRowBlack and isColBlack - XRGB8888 ignores unused padding byte" {
    const surf = Surface.create(16, 16, PixelFormat.xrgb8888) orelse
        return error.SurfaceFailed;
    defer surf.destroy();

    const pitch: usize = @intCast(surf.pitch());
    const px = surf.pixels();

    // Fill all bytes including padding byte with 0xFF
    var y: usize = 0;
    while (y < 16) : (y += 1) {
        @memset(px[y * pitch .. y * pitch + 16 * 4], 0xFF);
    }

    // Now clear only the color components (using SDL_MapRGB or bitwise mask)
    const details = c.SDL_GetPixelFormatDetails(surf.ptr.format) orelse
        return error.FormatDetailsFailed;
    const color_mask_u32 = details.*.Rmask | details.*.Gmask | details.*.Bmask;
    const color_mask_4: [4]u8 = std.mem.toBytes(color_mask_u32);

    y = 0;
    while (y < 16) : (y += 1) {
        var x: usize = 0;
        while (x < 16) : (x += 1) {
            const p = px + y * pitch + x * 4;
            // Clear color bytes, preserve padding byte as 0xFF
            p[0] &= ~color_mask_4[0];
            p[1] &= ~color_mask_4[1];
            p[2] &= ~color_mask_4[2];
            p[3] &= ~color_mask_4[3];
        }
    }

    // All color bytes are 0, but padding byte is 0xFF. Must return true!
    try std.testing.expect(surf.isRowBlack(0, 16));
    try std.testing.expect(surf.isRowBlack(15, 16));
    try std.testing.expect(surf.isColBlack(0, 16));
    try std.testing.expect(surf.isColBlack(15, 16));

    // Turn one color component on
    px[8 * pitch + 8 * 4] |= color_mask_4[0];
    try std.testing.expect(!surf.isRowBlack(8, 16));
    try std.testing.expect(!surf.isColBlack(8, 16));
}

test "Surface.encodePngAlloc and rotateOrthogonal roundtrip" {
    const allocator = std.testing.allocator;
    const surf = Surface.create(4, 2, PixelFormat.rgba32) orelse
        return error.SurfaceFailed;
    defer surf.destroy();

    const pitch: usize = @intCast(surf.pitch());
    const px = surf.pixels();
    @memset(px[0 .. pitch * 2], 0);
    // Set top-left pixel (0, 0) to red (255, 0, 0, 255)
    px[0] = 255;
    px[1] = 0;
    px[2] = 0;
    px[3] = 255;

    // 90° CW: 4x2 -> 2x4, top-left (0, 0) moves to top-right (1, 0)
    const rot90 = surf.rotateOrthogonal(1) orelse return error.RotateFailed;
    defer rot90.destroy();
    try std.testing.expectEqual(@as(i32, 2), rot90.w());
    try std.testing.expectEqual(@as(i32, 4), rot90.h());
    try std.testing.expectEqual(@as(u8, 255), rot90.pixels()[1 * 4 + 0]);

    // Encode to PNG in memory and decode back
    const png_bytes = try rot90.encodePngAlloc(allocator);
    defer allocator.free(png_bytes);
    try std.testing.expect(png_bytes.len > 33);
    try std.testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", png_bytes[0..8]);

    const decoded = Surface.loadConstMemOpt(png_bytes) orelse
        return error.DecodeFailed;
    defer decoded.destroy();
    try std.testing.expectEqual(@as(i32, 2), decoded.w());
    try std.testing.expectEqual(@as(i32, 4), decoded.h());
}

test "Surface.scaleUvRectRgba32 resamples UV rect and guards invalid inputs" {
    const src = Surface.create(4, 4, PixelFormat.rgba32) orelse
        return error.SurfaceFailed;
    defer src.destroy();

    const pitch: usize = @intCast(src.pitch());
    const px = src.pixels();
    // Fill top half red (200, 10, 20, 255), bottom half blue (10, 20, 220, 255)
    for (0..4) |y| {
        const is_bottom = y >= 2;
        for (0..4) |x| {
            const p = px + y * pitch + x * 4;
            p[0] = if (is_bottom) 10 else 200;
            p[1] = if (is_bottom) 20 else 10;
            p[2] = if (is_bottom) 220 else 20;
            p[3] = 255;
        }
    }

    // Invalid / non-finite UV bounds return null cleanly
    try std.testing.expect(
        src.scaleUvRectRgba32(std.math.nan(f32), 0.0, 1.0, 1.0, 4, 4) == null,
    );
    try std.testing.expect(
        src.scaleUvRectRgba32(0.5, 0.0, 0.5, 1.0, 4, 4) == null,
    );
    try std.testing.expect(
        src.scaleUvRectRgba32(0.0, 0.0, 1.0, 1.0, 0, 4) == null,
    );

    // Sampling strictly the bottom half [0.5..1.0] produces pure blue pixels
    const cropped = src.scaleUvRectRgba32(0.0, 0.5, 1.0, 1.0, 4, 2) orelse
        return error.ScaleUvFailed;
    defer cropped.destroy();
    try std.testing.expectEqual(@as(i32, 4), cropped.w());
    try std.testing.expectEqual(@as(i32, 2), cropped.h());
    const out_px = cropped.pixels();
    try std.testing.expectEqual(@as(u8, 10), out_px[0]);
    try std.testing.expectEqual(@as(u8, 20), out_px[1]);
    try std.testing.expectEqual(@as(u8, 220), out_px[2]);
    try std.testing.expectEqual(@as(u8, 255), out_px[3]);
}

fn resampleDirectToRgba32(
    comptime bpp: u8,
    comptime swap_rb: bool,
    src: Surface,
    dst_w_i: i32,
    dst_h_i: i32,
) ?Surface {
    const dst = Surface.createUninitialized(
        dst_w_i,
        dst_h_i,
        PixelFormat.rgba32,
    ) orelse return null;
    const src_w: usize = @intCast(src.w());
    const src_h: usize = @intCast(src.h());
    const dst_w: usize = @intCast(dst_w_i);
    const dst_h: usize = @intCast(dst_h_i);
    const src_pitch: usize = @intCast(src.pitch());
    const dst_pitch: usize = @intCast(dst.pitch());
    const src_base = src.pixels();
    const dst_base = dst.pixels();

    const max_x: i64 = @intCast(src_w - 1);
    const max_y: i64 = @intCast(src_h - 1);
    const dst_w_i64: i64 = @intCast(dst_w);
    const dst_h_i64: i64 = @intCast(dst_h);
    const src_w_i64: i64 = @intCast(src_w);
    const src_h_i64: i64 = @intCast(src_h);

    if (src_w >= dst_w * 2 and src_h >= dst_h * 2) {
        if (src_w >= dst_w * 4 and src_h >= dst_h * 4) {
            resampleBoxDownscale(
                bpp,
                swap_rb,
                2,
                src_base,
                src_w_i64,
                src_h_i64,
                max_x,
                max_y,
                src_pitch,
                dst_base,
                dst_w,
                dst_h,
                dst_pitch,
            );
        } else {
            resampleBoxDownscale(
                bpp,
                swap_rb,
                1,
                src_base,
                src_w_i64,
                src_h_i64,
                max_x,
                max_y,
                src_pitch,
                dst_base,
                dst_w,
                dst_h,
                dst_pitch,
            );
        }
        return dst;
    }

    const step_x_fp: i64 = @divTrunc(src_w_i64 << 16, dst_w_i64);
    const step_y_fp: i64 = @divTrunc(src_h_i64 << 16, dst_h_i64);
    const start_x_fp: i64 = (step_x_fp >> 1) - 32768;
    const start_y_fp: i64 = (step_y_fp >> 1) - 32768;
    resampleBilinearFixedToRgba32(
        bpp,
        swap_rb,
        src_base,
        src_w,
        src_h,
        src_pitch,
        dst_base,
        dst_w,
        dst_h,
        dst_pitch,
        start_x_fp,
        start_y_fp,
        step_x_fp,
        step_y_fp,
    );
    return dst;
}

fn resampleUvToRgba32(
    comptime bpp: u8,
    comptime swap_rb: bool,
    src: Surface,
    u_min: f32,
    v_min: f32,
    u_max: f32,
    v_max: f32,
    dst_w_i: i32,
    dst_h_i: i32,
) ?Surface {
    const dst = Surface.createUninitialized(
        dst_w_i,
        dst_h_i,
        PixelFormat.rgba32,
    ) orelse return null;
    const src_w: usize = @intCast(src.w());
    const src_h: usize = @intCast(src.h());
    const dst_w: usize = @intCast(dst_w_i);
    const dst_h: usize = @intCast(dst_h_i);
    const src_w_f: f64 = @floatFromInt(src_w);
    const src_h_f: f64 = @floatFromInt(src_h);
    const dst_w_f: f64 = @floatFromInt(dst_w);
    const dst_h_f: f64 = @floatFromInt(dst_h);

    const du: f64 = (@as(f64, u_max) - @as(f64, u_min)) / dst_w_f;
    const dv: f64 = (@as(f64, v_max) - @as(f64, v_min)) / dst_h_f;
    const step_x_fp: i64 = @intFromFloat(@round(du * src_w_f * 65536.0));
    const step_y_fp: i64 = @intFromFloat(@round(dv * src_h_f * 65536.0));
    const start_x_fp: i64 = @intFromFloat(
        @round(((@as(f64, u_min) + 0.5 * du) * src_w_f - 0.5) * 65536.0),
    );
    const start_y_fp: i64 = @intFromFloat(
        @round(((@as(f64, v_min) + 0.5 * dv) * src_h_f - 0.5) * 65536.0),
    );
    resampleBilinearFixedToRgba32(
        bpp,
        swap_rb,
        src.pixels(),
        src_w,
        src_h,
        @intCast(src.pitch()),
        dst.pixels(),
        dst_w,
        dst_h,
        @intCast(dst.pitch()),
        start_x_fp,
        start_y_fp,
        step_x_fp,
        step_y_fp,
    );
    return dst;
}

const TurboJpegMode = union(enum) {
    full_fast_rgb24,
    capped_rgb24: u32,
    scaled_rgba32: struct { max_w: u32, max_h: u32 },
};

// libjpeg-turbo only provides SIMD IDCT kernels for power-of-two denominators
// (8/8, 4/8, 2/8) plus trivial DC-only 1/8 on x86_64 and ARM64 NEON; fractional
// scales (7/8, 6/8, 5/8, 3/8) fall back to scalar C that is slower than 8/8.
fn isSimdJpegScaleFactor(num: c_int, denom: c_int) bool {
    if (num <= 0 or denom <= 0 or num > denom) return false;
    const n: u64 = @intCast(num);
    const d: u64 = @intCast(denom);
    if (d % n != 0) return false;
    const ratio = d / n;
    return ratio == 1 or ratio == 2 or ratio == 4 or ratio == 8;
}

fn loadJpegTurbo(
    bytes: []const u8,
    mode: TurboJpegMode,
) ?DecodedSurface {
    if (!has_turbojpeg) return null;
    if (bytes.len < 3 or
        bytes[0] != 0xFF or
        bytes[1] != 0xD8 or
        bytes[2] != 0xFF)
    {
        return null;
    }
    const jpeg_len = std.math.cast(c_ulong, bytes.len) orelse return null;

    const handle = c.tjInitDecompress() orelse return null;
    defer _ = c.tjDestroy(handle);

    var src_w_c: c_int = 0;
    var src_h_c: c_int = 0;
    var subsamp: c_int = 0;
    var colorspace: c_int = 0;
    if (c.tjDecompressHeader3(
        handle,
        bytes.ptr,
        jpeg_len,
        &src_w_c,
        &src_h_c,
        &subsamp,
        &colorspace,
    ) != 0) {
        return null;
    }
    if (src_w_c <= 0 or src_h_c <= 0) return null;
    if (colorspace == c.TJCS_CMYK or colorspace == c.TJCS_YCCK) return null;

    const src_w: u64 = @intCast(src_w_c);
    const src_h: u64 = @intCast(src_h_c);

    var chosen_w: u64 = src_w;
    var chosen_h: u64 = src_h;
    var num_factors: c_int = 0;
    const factors_opt = c.tjGetScalingFactors(&num_factors);
    const factors: []const c.tjscalingfactor = if (factors_opt) |f|
        (if (num_factors > 0) f[0..@intCast(num_factors)] else &.{})
    else
        &.{};

    switch (mode) {
        .full_fast_rgb24 => {},
        .capped_rgb24 => |max_dim| {
            const cap: u64 = max_dim;
            if (src_w > cap or src_h > cap) {
                var best_fit_w: u64 = 0;
                var best_fit_h: u64 = 0;
                var smallest_w: u64 = src_w;
                var smallest_h: u64 = src_h;
                for (factors) |sf| {
                    if (!isSimdJpegScaleFactor(sf.num, sf.denom)) continue;
                    const num_u: u64 = @intCast(sf.num);
                    const den_u: u64 = @intCast(sf.denom);
                    const sw = @divCeil(src_w * num_u, den_u);
                    const sh = @divCeil(src_h * num_u, den_u);
                    if (sw <= cap and sh <= cap and
                        (sw > best_fit_w or
                            (sw == best_fit_w and sh > best_fit_h)))
                    {
                        best_fit_w = sw;
                        best_fit_h = sh;
                    }
                    if (sw < smallest_w or
                        (sw == smallest_w and sh < smallest_h))
                    {
                        smallest_w = sw;
                        smallest_h = sh;
                    }
                }
                chosen_w = if (best_fit_w > 0) best_fit_w else smallest_w;
                chosen_h = if (best_fit_h > 0) best_fit_h else smallest_h;
            }
        },
        .scaled_rgba32 => |bounds| {
            const max_w_u: u64 = bounds.max_w;
            const max_h_u: u64 = bounds.max_h;
            var target_w = src_w;
            var target_h = src_h;
            if (src_w > max_w_u or src_h > max_h_u) {
                const sx = @as(f64, @floatFromInt(max_w_u)) /
                    @as(f64, @floatFromInt(src_w));
                const sy = @as(f64, @floatFromInt(max_h_u)) /
                    @as(f64, @floatFromInt(src_h));
                const factor = @min(sx, sy);
                const sw_f = @round(@as(f64, @floatFromInt(src_w)) * factor);
                const sh_f = @round(@as(f64, @floatFromInt(src_h)) * factor);
                target_w = @max(1, @as(u64, @intFromFloat(sw_f)));
                target_h = @max(1, @as(u64, @intFromFloat(sh_f)));
            }
            for (factors) |sf| {
                if (!isSimdJpegScaleFactor(sf.num, sf.denom)) continue;
                const num_u: u64 = @intCast(sf.num);
                const den_u: u64 = @intCast(sf.denom);
                const sw = @divCeil(src_w * num_u, den_u);
                const sh = @divCeil(src_h * num_u, den_u);
                if (sw >= target_w and sh >= target_h and
                    (sw < chosen_w or (sw == chosen_w and sh < chosen_h)))
                {
                    chosen_w = sw;
                    chosen_h = sh;
                }
            }
        },
    }

    const out_w = std.math.cast(i32, chosen_w) orelse return null;
    const out_h = std.math.cast(i32, chosen_h) orelse return null;
    const sdl_fmt: u32 = switch (mode) {
        .full_fast_rgb24, .capped_rgb24 => PixelFormat.rgb24,
        .scaled_rgba32 => PixelFormat.rgba32,
    };
    const tj_fmt: c_int = switch (mode) {
        .full_fast_rgb24, .capped_rgb24 => c.TJPF_RGB,
        .scaled_rgba32 => c.TJPF_RGBA,
    };
    const tj_flags: c_int = switch (mode) {
        .capped_rgb24 => c.TJFLAG_ACCURATEDCT,
        .full_fast_rgb24, .scaled_rgba32 => c.TJFLAG_FASTDCT |
            c.TJFLAG_FASTUPSAMPLE,
    };
    const dst = Surface.createUninitialized(out_w, out_h, sdl_fmt) orelse
        return null;
    const rc = c.tjDecompress2(
        handle,
        bytes.ptr,
        jpeg_len,
        dst.pixels(),
        out_w,
        dst.pitch(),
        out_h,
        tj_fmt,
        tj_flags,
    );
    if (rc != 0 and c.tjGetErrorCode(handle) != c.TJERR_WARNING) {
        dst.destroy();
        return null;
    }
    return .{
        .surface = dst,
        .source_w = std.math.cast(u32, src_w) orelse @intCast(@max(0, out_w)),
        .source_h = std.math.cast(u32, src_h) orelse @intCast(@max(0, out_h)),
    };
}

test "Surface.scaleRgba32Smooth box-averages RGB24 and 4x downscales" {
    // Create a 4x4 RGB24 checkerboard of 0 and 200
    const surf = Surface.create(4, 4, PixelFormat.rgb24) orelse
        return error.SurfaceFailed;
    defer surf.destroy();

    const pitch: usize = @intCast(surf.pitch());
    const px = surf.pixels();
    for (0..4) |y| {
        for (0..4) |x| {
            const val: u8 = if (((x + y) & 1) == 0) 200 else 0;
            const p = px + y * pitch + x * 3;
            p[0] = val;
            p[1] = val;
            p[2] = val;
        }
    }

    // Downscaling 4x4 checkerboard to 1x1 must average all 16 pixels to 100
    const scaled = surf.scaleRgba32Smooth(1, 1) orelse return error.ScaleFailed;
    defer scaled.destroy();
    try std.testing.expectEqual(PixelFormat.rgba32, scaled.format());
    try std.testing.expectEqual(@as(u8, 100), scaled.pixels()[0]);
    try std.testing.expectEqual(@as(u8, 100), scaled.pixels()[1]);
    try std.testing.expectEqual(@as(u8, 100), scaled.pixels()[2]);
    try std.testing.expectEqual(@as(u8, 255), scaled.pixels()[3]);
}

test "Surface.loadConstMemScaledOpt decodes JPEG with DCT scaling" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(
        io,
        "testfiles/images/000_0_1024x682.jpg",
        allocator,
        .limited(4 * 1024 * 1024),
    );
    defer allocator.free(bytes);

    const dec = Surface.loadConstMemScaledWithDimsOpt(bytes, 256, 256) orelse
        return error.DecodeFailed;
    defer dec.surface.destroy();

    try std.testing.expectEqual(@as(u32, 1024), dec.source_w);
    try std.testing.expectEqual(@as(u32, 682), dec.source_h);
    try std.testing.expect(dec.surface.w() >= 256);
    try std.testing.expect(dec.surface.h() >= 170);
    if (has_turbojpeg) {
        try std.testing.expectEqual(PixelFormat.rgba32, dec.surface.format());
        try std.testing.expect(dec.surface.w() <= 512);
        try std.testing.expect(dec.surface.h() <= 341);
    }
}

test "Surface.loadConstMemScaledOpt falls back on PNG and corrupt JPEG" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const png_bytes = try std.Io.Dir.cwd().readFileAlloc(
        io,
        "testfiles/golden-screenshots/init.png",
        allocator,
        .limited(4 * 1024 * 1024),
    );
    defer allocator.free(png_bytes);

    const png_surf = Surface.loadConstMemScaledOpt(png_bytes, 128, 128) orelse
        return error.DecodeFailed;
    defer png_surf.destroy();
    try std.testing.expect(png_surf.w() > 0 and png_surf.h() > 0);

    const corrupt_jpg = "\xFF\xD8\xFF\xE0\x00\x02bad";
    try std.testing.expect(
        Surface.loadConstMemScaledOpt(corrupt_jpg, 128, 128) == null,
    );
}

test "isSimdJpegScaleFactor admits only power-of-two DCT ratios" {
    try std.testing.expect(isSimdJpegScaleFactor(1, 1));
    try std.testing.expect(isSimdJpegScaleFactor(8, 8));
    try std.testing.expect(isSimdJpegScaleFactor(1, 2));
    try std.testing.expect(isSimdJpegScaleFactor(4, 8));
    try std.testing.expect(isSimdJpegScaleFactor(1, 4));
    try std.testing.expect(isSimdJpegScaleFactor(2, 8));
    try std.testing.expect(isSimdJpegScaleFactor(1, 8));

    try std.testing.expect(!isSimdJpegScaleFactor(7, 8));
    try std.testing.expect(!isSimdJpegScaleFactor(3, 4));
    try std.testing.expect(!isSimdJpegScaleFactor(6, 8));
    try std.testing.expect(!isSimdJpegScaleFactor(5, 8));
    try std.testing.expect(!isSimdJpegScaleFactor(3, 8));
    try std.testing.expect(!isSimdJpegScaleFactor(2, 1));
    try std.testing.expect(!isSimdJpegScaleFactor(9, 8));
    try std.testing.expect(!isSimdJpegScaleFactor(0, 8));
    try std.testing.expect(!isSimdJpegScaleFactor(-1, 8));
    try std.testing.expect(!isSimdJpegScaleFactor(1, 0));
    try std.testing.expect(!isSimdJpegScaleFactor(1, 16));
}

test "Surface.loadConstMemCappedWithDimsOpt uses SIMD DCT factors and 1:1" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(
        io,
        "testfiles/images/000_0_1024x682.jpg",
        allocator,
        .limited(4 * 1024 * 1024),
    );
    defer allocator.free(bytes);

    // Cap at 800 skips scalar 6/8 (768x512) and selects SIMD 4/8 (512x341).
    const capped = Surface.loadConstMemCappedWithDimsOpt(bytes, 800) orelse
        return error.DecodeFailed;
    defer capped.surface.destroy();
    try std.testing.expectEqual(@as(u32, 1024), capped.source_w);
    try std.testing.expectEqual(@as(u32, 682), capped.source_h);
    if (has_turbojpeg) {
        try std.testing.expectEqual(@as(i32, 512), capped.surface.w());
        try std.testing.expectEqual(@as(i32, 341), capped.surface.h());
        try std.testing.expectEqual(
            PixelFormat.rgb24,
            capped.surface.format(),
        );
    }

    // Cap >= source decodes full 1:1 in RGB24 via TurboJPEG.
    const full = Surface.loadConstMemCappedWithDimsOpt(bytes, 2048) orelse
        return error.DecodeFailed;
    defer full.surface.destroy();
    try std.testing.expectEqual(@as(u32, 1024), full.source_w);
    try std.testing.expectEqual(@as(u32, 682), full.source_h);
    try std.testing.expectEqual(@as(i32, 1024), full.surface.w());
    try std.testing.expectEqual(@as(i32, 682), full.surface.h());
    if (has_turbojpeg) {
        try std.testing.expectEqual(PixelFormat.rgb24, full.surface.format());
    }

    // loadConstMemOpt decodes standard JPEGs via fast uninitialized RGB24.
    const fast = Surface.loadConstMemOpt(bytes) orelse
        return error.DecodeFailed;
    defer fast.destroy();
    try std.testing.expectEqual(@as(i32, 1024), fast.w());
    try std.testing.expectEqual(@as(i32, 682), fast.h());
    if (has_turbojpeg) {
        try std.testing.expectEqual(PixelFormat.rgb24, fast.format());
    }
}

test "Surface.createUninitialized uses 2MiB-aligned THP mmap for >=4MiB Linux" {
    const surf = Surface.createUninitialized(
        1024,
        1024,
        PixelFormat.rgba32,
    ) orelse return error.CreateFailed;
    defer surf.destroy();

    const pitch: usize = @intCast(surf.pitch());
    const px = surf.pixels();
    if (comptime builtin.os.tag == .linux) {
        if (std.heap.pageSize() <= linux_huge_page_bytes) {
            try std.testing.expectEqual(
                @as(usize, 0),
                @intFromPtr(px) % linux_huge_page_bytes,
            );
        }
    }
    const last_off = 1023 * pitch + 1023 * 4;
    px[0] = 0x12;
    px[last_off + 3] = 0xEF;
    try std.testing.expectEqual(@as(u8, 0x12), px[0]);
    try std.testing.expectEqual(@as(u8, 0xEF), px[last_off + 3]);
}

test "Surface.encodePreviewImageAlloc uses JPEG opaque, PNG alpha" {
    const allocator = std.testing.allocator;
    const surf = Surface.create(17, 13, PixelFormat.rgba32) orelse
        return error.CreateFailed;
    defer surf.destroy();

    const pitch_u: usize = @intCast(surf.pitch());
    const px = surf.pixels();
    for (0..13) |y| {
        const row = px[y * pitch_u .. y * pitch_u + 17 * 4];
        for (0..17) |x| {
            row[x * 4 + 0] = 120;
            row[x * 4 + 1] = 180;
            row[x * 4 + 2] = 220;
            row[x * 4 + 3] = 255;
        }
    }

    try std.testing.expect(!surf.hasTransparency());
    const opaque_bytes = try surf.encodePreviewImageAlloc(allocator, 85);
    defer allocator.free(opaque_bytes);
    if (has_turbojpeg) {
        try std.testing.expect(
            opaque_bytes.len >= 2 and
                opaque_bytes[0] == 0xFF and
                opaque_bytes[1] == 0xD8,
        );
    } else {
        try std.testing.expect(
            std.mem.startsWith(u8, opaque_bytes, "\x89PNG"),
        );
    }

    // Introduce one semi-transparent pixel in the tail column (x = 16).
    px[12 * pitch_u + 16 * 4 + 3] = 128;
    try std.testing.expect(surf.hasTransparency());
    const alpha_bytes = try surf.encodePreviewImageAlloc(allocator, 85);
    defer allocator.free(alpha_bytes);
    try std.testing.expect(std.mem.startsWith(u8, alpha_bytes, "\x89PNG"));
}

test "Surface.rotateOrthogonal SIMD tiles and tails match exact coordinates" {
    const w: usize = 11;
    const h: usize = 7;
    const src = Surface.create(w, h, PixelFormat.rgba32) orelse
        return error.CreateFailed;
    defer src.destroy();

    const sp: usize = @intCast(src.pitch());
    const spx = src.pixels();
    for (0..h) |y| {
        for (0..w) |x| {
            const off = y * sp + x * 4;
            spx[off + 0] = @intCast(x * 17 + 3);
            spx[off + 1] = @intCast(y * 31 + 5);
            spx[off + 2] = @intCast((x ^ y) * 13);
            spx[off + 3] = 255;
        }
    }

    for ([_]u2{ 1, 2, 3 }) |turns| {
        const rot = src.rotateOrthogonal(turns) orelse
            return error.RotateFailed;
        defer rot.destroy();
        const rw: usize = @intCast(rot.w());
        const rh: usize = @intCast(rot.h());
        const rp: usize = @intCast(rot.pitch());
        const rpx = rot.pixels();
        if (turns == 2) {
            try std.testing.expectEqual(w, rw);
            try std.testing.expectEqual(h, rh);
        } else {
            try std.testing.expectEqual(h, rw);
            try std.testing.expectEqual(w, rh);
        }
        for (0..rh) |dy| {
            for (0..rw) |dx| {
                const sx: usize = switch (turns) {
                    1 => dy,
                    2 => w - 1 - dx,
                    3 => w - 1 - dy,
                    0 => unreachable,
                };
                const sy: usize = switch (turns) {
                    1 => h - 1 - dx,
                    2 => h - 1 - dy,
                    3 => dx,
                    0 => unreachable,
                };
                try std.testing.expectEqualSlices(
                    u8,
                    (spx + sy * sp + sx * 4)[0..4],
                    (rpx + dy * rp + dx * 4)[0..4],
                );
            }
        }
    }
}

test "Surface.createUninitialized allocates 4-byte-pitched aligned buffers" {
    try std.testing.expect(
        Surface.createUninitialized(0, 10, PixelFormat.rgba32) == null,
    );
    try std.testing.expect(
        Surface.createUninitialized(10, -1, PixelFormat.rgb24) == null,
    );

    const rgb = Surface.createUninitialized(13, 7, PixelFormat.rgb24) orelse
        return error.TestUnexpectedNull;
    defer rgb.destroy();
    try std.testing.expectEqual(@as(i32, 13), rgb.w());
    try std.testing.expectEqual(@as(i32, 7), rgb.h());
    try std.testing.expectEqual(@as(i32, 40), rgb.pitch());
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(rgb.pixels()) % 16);

    const len: usize = @intCast(rgb.pitch() * rgb.h());
    @memset(rgb.pixels()[0..len], 0x5A);
    try std.testing.expectEqual(@as(u8, 0x5A), rgb.pixels()[0]);
    try std.testing.expectEqual(@as(u8, 0x5A), rgb.pixels()[len - 1]);
}

test "Surface.hasTransparency checks 8-pixel SIMD lanes, tail, and formats" {
    // Opaque formats always report false.
    const rgb = Surface.create(9, 2, PixelFormat.rgb24) orelse
        return error.SurfaceFailed;
    defer rgb.destroy();
    try std.testing.expect(!rgb.hasTransparency());

    const bgr = Surface.create(9, 2, PixelFormat.bgr24) orelse
        return error.SurfaceFailed;
    defer bgr.destroy();
    try std.testing.expect(!bgr.hasTransparency());

    // 17x2 RGBA32: two 8-pixel SIMD chunks (x=0..15) + 1 scalar tail (x=16).
    const surf = Surface.create(17, 2, PixelFormat.rgba32) orelse
        return error.SurfaceFailed;
    defer surf.destroy();
    const pitch: usize = @intCast(surf.pitch());
    const px = surf.pixels();
    @memset(px[0 .. pitch * 2], 255);
    try std.testing.expect(!surf.hasTransparency());

    // Probe every SIMD lane (0..15) and the scalar tail (16).
    for (0..17) |x| {
        const off = pitch + x * 4 + 3;
        px[off] = 254;
        try std.testing.expect(surf.hasTransparency());
        px[off] = 255;
        try std.testing.expect(!surf.hasTransparency());
    }
}

test "Surface.convert SIMD RGB24/BGR24 fast paths and RGBA->RGB24 fallback" {
    const rgb = Surface.create(11, 3, PixelFormat.rgb24) orelse
        return error.SurfaceFailed;
    defer rgb.destroy();
    const rp: usize = @intCast(rgb.pitch());
    for (0..3) |y| {
        for (0..11) |x| {
            const off = y * rp + x * 3;
            rgb.pixels()[off + 0] = @intCast(x * 10 + 1);
            rgb.pixels()[off + 1] = @intCast(y * 50 + 2);
            rgb.pixels()[off + 2] = @intCast(x + y + 3);
        }
    }

    const rgba = rgb.convert(PixelFormat.rgba32) orelse
        return error.ConvertFailed;
    defer rgba.destroy();
    try std.testing.expectEqual(PixelFormat.rgba32, rgba.format());
    const ap: usize = @intCast(rgba.pitch());
    for (0..3) |y| {
        for (0..11) |x| {
            const s = y * rp + x * 3;
            const d = y * ap + x * 4;
            try std.testing.expectEqual(rgb.pixels()[s + 0], rgba.pixels()[d]);
            try std.testing.expectEqual(
                rgb.pixels()[s + 1],
                rgba.pixels()[d + 1],
            );
            try std.testing.expectEqual(
                rgb.pixels()[s + 2],
                rgba.pixels()[d + 2],
            );
            try std.testing.expectEqual(@as(u8, 255), rgba.pixels()[d + 3]);
        }
    }

    // RGBA32 -> RGB24 fallback exercises SDL_ConvertSurface path.
    const back_rgb = rgba.convert(PixelFormat.rgb24) orelse
        return error.ConvertFailed;
    defer back_rgb.destroy();
    try std.testing.expectEqual(PixelFormat.rgb24, back_rgb.format());
    const brp: usize = @intCast(back_rgb.pitch());
    for (0..3) |y| {
        for (0..11) |x| {
            const s = y * rp + x * 3;
            const d = y * brp + x * 3;
            try std.testing.expectEqualSlices(
                u8,
                rgb.pixels()[s .. s + 3],
                back_rgb.pixels()[d .. d + 3],
            );
        }
    }

    // BGR24 -> RGBA32 swaps R and B channels.
    const bgr = Surface.create(9, 2, PixelFormat.bgr24) orelse
        return error.SurfaceFailed;
    defer bgr.destroy();
    const bp: usize = @intCast(bgr.pitch());
    for (0..2) |y| {
        for (0..9) |x| {
            const off = y * bp + x * 3;
            bgr.pixels()[off + 0] = 30; // B
            bgr.pixels()[off + 1] = 20; // G
            bgr.pixels()[off + 2] = 10; // R
        }
    }
    const bgr_rgba = bgr.convert(PixelFormat.rgba32) orelse
        return error.ConvertFailed;
    defer bgr_rgba.destroy();
    const bap: usize = @intCast(bgr_rgba.pitch());
    for (0..2) |y| {
        for (0..9) |x| {
            const off = y * bap + x * 4;
            try std.testing.expectEqualSlices(
                u8,
                &[_]u8{ 10, 20, 30, 255 },
                bgr_rgba.pixels()[off .. off + 4],
            );
        }
    }
}

test "Surface.scaleUvRectRgba32 crops quadrant and rejects invalid UVs" {
    const src = Surface.create(4, 4, PixelFormat.rgba32) orelse
        return error.SurfaceFailed;
    defer src.destroy();
    const sp: usize = @intCast(src.pitch());
    for (0..4) |y| {
        for (0..4) |x| {
            const off = y * sp + x * 4;
            const px: [4]u8 = if (y < 2 and x < 2)
                .{ 255, 0, 0, 255 }
            else if (y < 2)
                .{ 0, 255, 0, 255 }
            else if (x < 2)
                .{ 0, 0, 255, 255 }
            else
                .{ 240, 220, 40, 255 };
            @memcpy(src.pixels()[off .. off + 4], &px);
        }
    }

    try std.testing.expect(
        src.scaleUvRectRgba32(0.5, 0.5, 1.0, 1.0, 0, 4) == null,
    );
    try std.testing.expect(
        src.scaleUvRectRgba32(0.8, 0.0, 0.2, 1.0, 4, 4) == null,
    );
    try std.testing.expect(
        src.scaleUvRectRgba32(std.math.nan(f32), 0.0, 1.0, 1.0, 4, 4) == null,
    );

    const crop = src.scaleUvRectRgba32(0.5, 0.5, 1.0, 1.0, 2, 2) orelse
        return error.ScaleFailed;
    defer crop.destroy();
    try std.testing.expectEqual(@as(i32, 2), crop.w());
    try std.testing.expectEqual(@as(i32, 2), crop.h());
    const cp: usize = @intCast(crop.pitch());
    for (0..2) |y| {
        for (0..2) |x| {
            const off = y * cp + x * 4;
            try std.testing.expectEqualSlices(
                u8,
                &[_]u8{ 240, 220, 40, 255 },
                crop.pixels()[off .. off + 4],
            );
        }
    }
}

test "Surface.encodeJpegAlloc roundtrips RGBA32, RGB24, and BGR24" {
    if (!has_turbojpeg) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    const fmts = [_]u32{
        PixelFormat.rgba32,
        PixelFormat.rgb24,
        PixelFormat.bgr24,
    };
    for (fmts) |fmt| {
        const surf = Surface.create(16, 12, fmt) orelse
            return error.SurfaceFailed;
        defer surf.destroy();
        const pitch: usize = @intCast(surf.pitch());
        const bpp: usize = if (fmt == PixelFormat.rgba32) 4 else 3;
        for (0..12) |y| {
            for (0..16) |x| {
                const off = y * pitch + x * bpp;
                if (fmt == PixelFormat.bgr24) {
                    surf.pixels()[off + 0] = 40;
                    surf.pixels()[off + 1] = 160;
                    surf.pixels()[off + 2] = 220;
                } else {
                    surf.pixels()[off + 0] = 220;
                    surf.pixels()[off + 1] = 160;
                    surf.pixels()[off + 2] = 40;
                    if (bpp == 4) surf.pixels()[off + 3] = 255;
                }
            }
        }
        const jpg = (try surf.encodeJpegAlloc(alloc, 90)) orelse
            return error.EncodeFailed;
        defer alloc.free(jpg);
        try std.testing.expect(jpg.len > 4);
        try std.testing.expectEqual(@as(u8, 0xFF), jpg[0]);
        try std.testing.expectEqual(@as(u8, 0xD8), jpg[1]);
        try std.testing.expectEqual(@as(u8, 0xFF), jpg[jpg.len - 2]);
        try std.testing.expectEqual(@as(u8, 0xD9), jpg[jpg.len - 1]);

        const dec = Surface.loadConstMemScaledOpt(jpg, 16, 12) orelse
            return error.DecodeFailed;
        defer dec.destroy();
        try std.testing.expectEqual(@as(i32, 16), dec.w());
        try std.testing.expectEqual(@as(i32, 12), dec.h());

        const dec_rgba = dec.convert(PixelFormat.rgba32) orelse
            return error.ConvertFailed;
        defer dec_rgba.destroy();
        const dp: usize = @intCast(dec_rgba.pitch());
        const center = 6 * dp + 8 * 4;
        const dr = @abs(@as(i32, dec_rgba.pixels()[center + 0]) - 220);
        const dg = @abs(@as(i32, dec_rgba.pixels()[center + 1]) - 160);
        const db = @abs(@as(i32, dec_rgba.pixels()[center + 2]) - 40);
        try std.testing.expect(dr <= 15);
        try std.testing.expect(dg <= 15);
        try std.testing.expect(db <= 15);
    }
}

test {
    _ = resample;
}
