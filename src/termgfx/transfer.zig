const builtin = @import("builtin");
const geom = @import("geom");
const std = @import("std");

const PositiveDimsU32 = geom.PositiveDimsU32;

/// Maximum formatted path length for local Kitty shared-memory or temp-file
/// transfer names.
pub const max_kitty_path_len: usize = 384;

/// Metadata returned when a preview image is written to a local temp file.
pub const PreviewRenderResult = struct {
    path_buf: [max_kitty_path_len]u8 = undefined,
    path_len: usize,
    dims: PositiveDimsU32,

    /// Returns the written temporary file path slice.
    pub fn path(self: *const PreviewRenderResult) []const u8 {
        return self.path_buf[0..self.path_len];
    }
};

/// Open exclusive temporary preview file paired with its formatted path and
/// dimensions.
pub const TempPreviewFile = struct {
    file: std.Io.File,
    res: PreviewRenderResult,
};

/// Local Kitty Graphics Protocol transfer backend selected for a rendered
/// pixel preview.
pub const KittyTransferKind = enum {
    shared_memory,
    temp_file,
};

/// Pixel packing stored in a local Kitty transfer object (`f=32` RGBA32 or
/// `f=24` RGB24).
pub const KittyTransferFormat = enum {
    rgba,
    rgb,

    fn bpp(self: KittyTransferFormat) usize {
        return switch (self) {
            .rgba => 4,
            .rgb => 3,
        };
    }

    fn ext(self: KittyTransferFormat) []const u8 {
        return switch (self) {
            .rgba => "rgba",
            .rgb => "rgb",
        };
    }
};

/// Result of writing a local RGBA32 or RGB24 preview to POSIX shared memory
/// (`t=s`) or a temporary file (`t=t`) for Kitty Graphics Protocol
/// transmission.
pub const KittyTransferResult = struct {
    kind: KittyTransferKind,
    format: KittyTransferFormat = .rgba,
    name_buf: [max_kitty_path_len]u8 = undefined,
    name_len: usize = 0,
    dims: PositiveDimsU32,

    /// Returns the shared-memory object name or temporary file path slice.
    pub fn name(self: *const KittyTransferResult) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    /// Removes the underlying shared-memory object or temporary file (called
    /// when terminal emission fails so nothing leaks).
    pub fn cleanup(self: *const KittyTransferResult, io: std.Io) void {
        switch (self.kind) {
            .shared_memory => unlinkShmName(self.name()),
            .temp_file => {
                std.Io.Dir.deleteFile(
                    std.Io.Dir.cwd(),
                    io,
                    self.name(),
                ) catch |del_e| {
                    std.log.warn(
                        "Failed to clean up preview temp file '{s}': {}",
                        .{ self.name(), del_e },
                    );
                };
            },
        }
    }
};

var preview_file_seq: std.atomic.Value(u64) = .init(0);

const has_posix_shm = builtin.os.tag != .windows and builtin.link_libc;

const win32 = if (builtin.os.tag == .windows) struct {
    extern "kernel32" fn GetTempPathW(
        nBufferLength: u32,
        lpBuffer: [*]u16,
    ) callconv(.winapi) u32;
} else struct {};

fn utf16LeToUtf8Bounded(buf: []u8, utf16le: []const u16) ?[]const u8 {
    var iter = std.unicode.Utf16LeIterator.init(utf16le);
    var out_len: usize = 0;
    while (iter.nextCodepoint() catch return null) |cp| {
        const cp_len = std.unicode.utf8CodepointSequenceLength(cp) catch
            return null;
        if (out_len + cp_len > buf.len) return null;
        _ = std.unicode.utf8Encode(cp, buf[out_len..]) catch return null;
        out_len += cp_len;
    }
    return buf[0..out_len];
}

fn resolveWindowsTempDir(buf: []u8) ?[]const u8 {
    if (comptime builtin.os.tag != .windows) {
        @compileError("resolveWindowsTempDir is Windows-only");
    }
    var wide_buf: [512]u16 = undefined;
    const n = win32.GetTempPathW(@intCast(wide_buf.len), &wide_buf);
    if (n == 0 or n >= wide_buf.len) return null;
    const dir = utf16LeToUtf8Bounded(buf, wide_buf[0..n]) orelse return null;
    if (dir.len == 0) return null;
    return dir;
}

fn formatTempPreviewPath(
    buf: []u8,
    dir_prefix: []const u8,
    tick: u64,
    seq: u64,
    ext: []const u8,
) ![]const u8 {
    if (dir_prefix.len == 0) return error.InvalidTempDir;
    const last = dir_prefix[dir_prefix.len - 1];
    const sep: []const u8 = if (last == '/' or last == '\\')
        ""
    else if (comptime builtin.os.tag == .windows)
        "\\"
    else
        "/";
    return std.mem.print(
        buf,
        "{s}{s}tty-graphics-protocol-peng-{x}-{d}.{s}",
        .{ dir_prefix, sep, tick, seq, ext },
    );
}

/// Creates a unique exclusive temporary preview file in `/dev/shm`, `/tmp`, or
/// the Windows temp directory with `0o600` permissions on POSIX.
pub fn createTempPreviewFile(
    io: std.Io,
    ext: []const u8,
    dims: PositiveDimsU32,
) !TempPreviewFile {
    const seq = preview_file_seq.fetchAdd(1, .monotonic);
    const tick: u64 =
        @intCast(@max(0, std.Io.Clock.awake.now(io).nanoseconds));
    const file_perms: std.Io.File.Permissions =
        if (std.Io.File.Permissions.has_executable_bit)
            .fromMode(0o600)
        else
            .default_file;

    var res: PreviewRenderResult = .{
        .path_len = 0,
        .dims = dims,
    };

    var win_dir_buf: [max_kitty_path_len]u8 = undefined;
    var candidate_buf: [2][]const u8 = undefined;
    const candidate_dirs: []const []const u8 =
        if (comptime builtin.os.tag == .windows) blk: {
            const tmp = resolveWindowsTempDir(&win_dir_buf) orelse
                return error.TempFileCreateFailed;
            candidate_buf[0] = tmp;
            break :blk candidate_buf[0..1];
        } else blk: {
            candidate_buf[0] = "/dev/shm";
            candidate_buf[1] = "/tmp";
            break :blk candidate_buf[0..2];
        };

    dir_loop: for (candidate_dirs) |dir_prefix| {
        for (0..4) |attempt| {
            const candidate_path = formatTempPreviewPath(
                &res.path_buf,
                dir_prefix,
                tick,
                seq + attempt,
                ext,
            ) catch continue :dir_loop;
            if (std.Io.Dir.createFile(
                std.Io.Dir.cwd(),
                io,
                candidate_path,
                .{ .permissions = file_perms, .exclusive = true },
            )) |f| {
                res.path_len = candidate_path.len;
                return .{ .file = f, .res = res };
            } else |err| switch (err) {
                error.PathAlreadyExists => continue,
                else => {
                    std.log.debug(
                        "Preview temp file create failed in '{s}': {}",
                        .{ dir_prefix, err },
                    );
                    continue :dir_loop;
                },
            }
        }
    }
    return error.TempFileCreateFailed;
}

fn unlinkShmName(shm_name: []const u8) void {
    if (comptime !has_posix_shm) return;
    var name_z: [128]u8 = undefined;
    if (shm_name.len >= name_z.len) return;
    @memcpy(name_z[0..shm_name.len], shm_name);
    name_z[shm_name.len] = 0;
    _ = std.c.shm_unlink(@ptrCast(&name_z));
}

fn writeAllFd(fd: std.posix.fd_t, bytes: []const u8) !void {
    var written: usize = 0;
    while (written < bytes.len) {
        const rc = std.c.write(fd, bytes.ptr + written, bytes.len - written);
        if (rc > 0) {
            written += @intCast(rc);
            continue;
        }
        if (rc < 0 and std.posix.errno(rc) == .INTR) continue;
        return error.WriteFailed;
    }
}

fn writeAllIovecsFd(
    fd: std.posix.fd_t,
    iovecs: []std.posix.iovec_const,
) !void {
    var idx: usize = 0;
    while (idx < iovecs.len) {
        const rem = iovecs[idx..];
        const rc = std.c.writev(fd, rem.ptr, @intCast(rem.len));
        if (rc > 0) {
            var n: usize = @intCast(rc);
            while (idx < iovecs.len and n >= iovecs[idx].len) {
                n -= iovecs[idx].len;
                idx += 1;
            }
            if (idx < iovecs.len and n > 0) {
                iovecs[idx].base += n;
                iovecs[idx].len -= n;
            }
            continue;
        }
        if (rc < 0 and std.posix.errno(rc) == .INTR) continue;
        return error.WriteFailed;
    }
}

fn writeStridedFd(
    fd: std.posix.fd_t,
    base_ptr: [*]const u8,
    row_bytes: usize,
    pitch: usize,
    height: usize,
) !void {
    if (pitch == row_bytes) {
        try writeAllFd(fd, base_ptr[0 .. row_bytes * height]);
        return;
    }
    const batch_max: usize = @min(256, std.posix.IOV_MAX);
    var iovecs: [batch_max]std.posix.iovec_const = undefined;
    var row: usize = 0;
    while (row < height) {
        const count = @min(batch_max, height - row);
        for (0..count) |i| {
            iovecs[i] = .{
                .base = base_ptr + (row + i) * pitch,
                .len = row_bytes,
            };
        }
        try writeAllIovecsFd(fd, iovecs[0..count]);
        row += count;
    }
}

/// Validated row stride and byte extents for a strided pixel buffer.
pub const ValidatedStridedPixels = struct {
    row_bytes: usize,
    total_bytes: usize,
    h: usize,
};

/// Validates non-zero `dims` (optionally capped by `max_dim`), `pitch`, and
/// `pixels.len` for a strided `bpp`-byte-per-pixel image buffer.
pub fn validateStridedPixels(
    pixels: []const u8,
    pitch: usize,
    dims: PositiveDimsU32,
    bpp: usize,
    max_dim: ?u32,
) !ValidatedStridedPixels {
    if (dims.w == 0 or dims.h == 0) return error.InvalidDimensions;
    if (max_dim) |cap| {
        if (dims.w > cap or dims.h > cap) return error.DimensionsTooLarge;
    }
    const w: usize = @intCast(dims.w);
    const h: usize = @intCast(dims.h);
    const row_bytes = std.math.mul(usize, w, bpp) catch
        return error.DimensionsTooLarge;
    const total_bytes = std.math.mul(usize, row_bytes, h) catch
        return error.DimensionsTooLarge;
    if (pitch < row_bytes) return error.InvalidPitch;
    const req = @as(u64, h - 1) *| @as(u64, pitch) +| @as(u64, row_bytes);
    if (req > pixels.len) return error.BufferTooSmall;
    return .{ .row_bytes = row_bytes, .total_bytes = total_bytes, .h = h };
}

fn validatePixelBuffer(
    pixels: []const u8,
    pitch: usize,
    dims: PositiveDimsU32,
    bpp: usize,
) !ValidatedStridedPixels {
    return validateStridedPixels(pixels, pitch, dims, bpp, null);
}

fn writePixelsKittyShm(
    io: std.Io,
    pixels: []const u8,
    pitch: usize,
    dims: PositiveDimsU32,
    format: KittyTransferFormat,
) !KittyTransferResult {
    if (comptime !has_posix_shm) return error.UnsupportedPlatform;

    const v = try validatePixelBuffer(pixels, pitch, dims, format.bpp());
    const shm_len = std.math.cast(std.c.off_t, v.total_bytes) orelse
        return error.ShmSizeOverflow;

    const seq = preview_file_seq.fetchAdd(1, .monotonic);
    const raw_ns: u96 = @bitCast(std.Io.Clock.awake.now(io).nanoseconds);
    const tick: u32 = @truncate(raw_ns >> 12);
    const oflag: c_int = @intCast(@backingInt(std.c.O{
        .ACCMODE = .RDWR,
        .CREAT = true,
        .EXCL = true,
    }));

    var res: KittyTransferResult = .{
        .kind = .shared_memory,
        .format = format,
        .dims = dims,
    };
    var fd_opt: ?std.posix.fd_t = null;
    for (0..8) |attempt| {
        // Enforce macOS PSHMNAMLEN (30 chars + NUL = 31 bytes).
        const shm_name = std.mem.print(
            &res.name_buf,
            "/peng-{x}-{x}",
            .{ tick, seq + attempt },
        ) catch return error.NameTooLong;
        if (shm_name.len > 30) return error.NameTooLong;
        res.name_buf[shm_name.len] = 0;
        const name_z: [*:0]const u8 = @ptrCast(&res.name_buf);

        const raw_fd = if (comptime builtin.os.tag.isDarwin())
            std.c.shm_open(name_z, oflag, @as(c_uint, 0o600))
        else
            std.c.shm_open(name_z, oflag, @as(std.c.mode_t, 0o600));
        if (raw_fd >= 0) {
            res.name_len = shm_name.len;
            fd_opt = @intCast(raw_fd);
            break;
        }
    }
    const fd = fd_opt orelse return error.ShmOpenFailed;
    errdefer unlinkShmName(res.name());
    defer _ = std.c.close(fd);

    const base_ptr = pixels.ptr;
    if (comptime builtin.os.tag == .linux) {
        // On Linux, `shm_open` returns a tmpfs fd where `write(2)` /
        // `writev(2)` copies directly into page cache without user-space
        // `mmap` minor page faults or `munmap` TLB shootdowns.
        writeStridedFd(fd, base_ptr, v.row_bytes, pitch, v.h) catch
            return error.ShmWriteFailed;
    } else {
        if (std.c.ftruncate(fd, shm_len) != 0) {
            return error.ShmTruncateFailed;
        }

        const mapped = try std.posix.mmap(
            null,
            v.total_bytes,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .SHARED },
            fd,
            0,
        );
        defer std.posix.munmap(mapped);

        if (pitch == v.row_bytes) {
            @memcpy(mapped[0..v.total_bytes], base_ptr[0..v.total_bytes]);
        } else {
            for (0..v.h) |row| {
                const src_start = row * pitch;
                const dst_start = row * v.row_bytes;
                @memcpy(
                    mapped[dst_start .. dst_start + v.row_bytes],
                    base_ptr[src_start .. src_start + v.row_bytes],
                );
            }
        }
    }
    return res;
}

fn writePixelsKittyTempFile(
    io: std.Io,
    pixels: []const u8,
    pitch: usize,
    dims: PositiveDimsU32,
    format: KittyTransferFormat,
) !KittyTransferResult {
    const v = try validatePixelBuffer(pixels, pitch, dims, format.bpp());
    const tmp = try createTempPreviewFile(io, format.ext(), dims);
    var out_file = tmp.file;
    const res = tmp.res;
    errdefer {
        std.Io.Dir.deleteFile(std.Io.Dir.cwd(), io, res.path()) catch |del_e| {
            std.log.warn(
                "Failed to clean up preview temp file '{s}': {}",
                .{ res.path(), del_e },
            );
        };
    }
    defer out_file.close(io);

    const base_ptr = pixels.ptr;
    if (comptime has_posix_shm) {
        try writeStridedFd(
            out_file.handle,
            base_ptr,
            v.row_bytes,
            pitch,
            v.h,
        );
    } else if (pitch == v.row_bytes) {
        try out_file.writeStreamingAll(io, base_ptr[0..v.total_bytes]);
    } else {
        var buf: [64 * 1024]u8 = undefined;
        var w = out_file.writerStreaming(io, &buf);
        for (0..v.h) |row| {
            const row_start = row * pitch;
            try w.interface.writeAll(
                base_ptr[row_start .. row_start + v.row_bytes],
            );
        }
        try w.interface.flush();
    }
    return .{
        .kind = .temp_file,
        .format = format,
        .name_buf = res.path_buf,
        .name_len = res.path_len,
        .dims = res.dims,
    };
}

fn writePixelsKittyLocal(
    io: std.Io,
    pixels: []const u8,
    pitch: usize,
    dims: PositiveDimsU32,
    format: KittyTransferFormat,
) !KittyTransferResult {
    if (writePixelsKittyShm(io, pixels, pitch, dims, format)) |shm_res| {
        return shm_res;
    } else |err| {
        std.log.debug(
            "POSIX shm preview unavailable ({s}); falling back to temp file",
            .{@errorName(err)},
        );
    }

    return writePixelsKittyTempFile(io, pixels, pitch, dims, format);
}

/// Local OS transport medium selection for `writePixelsKitty`.
pub const KittyLocalMethod = enum {
    shm,
    temp_file,
    auto,
};

/// Writes strided RGB24 or RGBA32 pixels (`dims`) to a local Kitty transfer
/// object using `method` (POSIX shared memory `t=s`, temp file `t=t`, or
/// `.auto` which tries SHM first and falls back to a temp file).
pub fn writePixelsKitty(
    io: std.Io,
    pixels: []const u8,
    pitch: usize,
    dims: PositiveDimsU32,
    format: KittyTransferFormat,
    method: KittyLocalMethod,
) !KittyTransferResult {
    return switch (method) {
        .shm => writePixelsKittyShm(io, pixels, pitch, dims, format),
        .temp_file => writePixelsKittyTempFile(io, pixels, pitch, dims, format),
        .auto => writePixelsKittyLocal(io, pixels, pitch, dims, format),
    };
}

test "writeRgbaKittyTempFile writes strided RGBA32 tightly and cleans up" {
    const io = std.testing.io;
    const w: u32 = 3;
    const h: u32 = 2;
    const pitch: usize = 16; // 12 active bytes + 4 padding bytes per row
    var pixels: [pitch * h]u8 = @splat(0xEE);
    for (0..h) |y| {
        for (0..w) |x| {
            const off = y * pitch + x * 4;
            pixels[off + 0] = @intCast(y * 10 + x);
            pixels[off + 1] = 100;
            pixels[off + 2] = 200;
            pixels[off + 3] = 255;
        }
    }

    const res = try writePixelsKitty(
        io,
        &pixels,
        pitch,
        .{ .w = w, .h = h },
        .rgba,
        .temp_file,
    );
    defer res.cleanup(io);

    try std.testing.expectEqual(KittyTransferKind.temp_file, res.kind);
    const bytes = try std.Io.Dir.readFileAlloc(
        std.Io.Dir.cwd(),
        io,
        res.name(),
        std.testing.allocator,
        .limited(1024),
    );
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqual(@as(usize, 24), bytes.len);
    try std.testing.expectEqualSlices(u8, pixels[0..12], bytes[0..12]);
    try std.testing.expectEqualSlices(u8, pixels[16..28], bytes[12..24]);
}

test "formatTempPreviewPath handles trailing separators and empty dir" {
    var buf: [max_kitty_path_len]u8 = undefined;
    try std.testing.expectError(
        error.InvalidTempDir,
        formatTempPreviewPath(&buf, "", 0x10, 1, "rgba"),
    );

    const with_trailing = try formatTempPreviewPath(
        &buf,
        "C:\\Temp\\",
        0x10,
        2,
        "rgba",
    );
    try std.testing.expectEqualStrings(
        "C:\\Temp\\tty-graphics-protocol-peng-10-2.rgba",
        with_trailing,
    );

    const without_trailing = try formatTempPreviewPath(
        &buf,
        "/tmp",
        0x1a,
        3,
        "rgba",
    );
    const expected_sep = if (comptime builtin.os.tag == .windows) "\\" else "/";
    var exp_buf: [64]u8 = undefined;
    const expected = try std.mem.print(
        &exp_buf,
        "/tmp{s}tty-graphics-protocol-peng-1a-3.rgba",
        .{expected_sep},
    );
    try std.testing.expectEqualStrings(expected, without_trailing);
}

test "utf16LeToUtf8Bounded converts UTF-16LE and rejects overflow/surrogates" {
    var small: [8]u8 = undefined;
    const ascii_ok = [_]u16{ 'C', ':', '\\', 'T', 'e', 'm', 'p', '\\' };
    try std.testing.expectEqualStrings(
        "C:\\Temp\\",
        utf16LeToUtf8Bounded(&small, &ascii_ok).?,
    );
    const ascii_over = [_]u16{ 'C', ':', '\\', 'T', 'e', 'm', 'p', '\\', 'x' };
    try std.testing.expectEqual(
        @as(?[]const u8, null),
        utf16LeToUtf8Bounded(&small, &ascii_over),
    );
    const bmp_over = [_]u16{ 0x65E5, 0x672C, 0x8A9E };
    try std.testing.expectEqual(
        @as(?[]const u8, null),
        utf16LeToUtf8Bounded(&small, &bmp_over),
    );
    const bmp_ok = [_]u16{ 0x65E5, 0x672C };
    try std.testing.expectEqualStrings(
        "\xe6\x97\xa5\xe6\x9c\xac",
        utf16LeToUtf8Bounded(&small, &bmp_ok).?,
    );
    const lone_surrogate = [_]u16{ 0xD800, 'a' };
    try std.testing.expectEqual(
        @as(?[]const u8, null),
        utf16LeToUtf8Bounded(&small, &lone_surrogate),
    );
}

test "writeRgb24KittyTempFile writes tightly packed RGB24 and sets format" {
    const io = std.testing.io;
    const w: u32 = 3;
    const h: u32 = 2;
    const pitch: usize = 12; // 3 * 3 = 9 bytes + 3 padding bytes per row
    const px = [_]u8{
        1,  2,  3,  4,  5,  6,  7,  8,  9,  99, 99, 99,
        10, 11, 12, 13, 14, 15, 16, 17, 18, 88, 88, 88,
    };
    const res = try writePixelsKitty(
        io,
        &px,
        pitch,
        .{ .w = w, .h = h },
        .rgb,
        .temp_file,
    );
    defer res.cleanup(io);

    try std.testing.expectEqual(KittyTransferKind.temp_file, res.kind);
    try std.testing.expectEqual(KittyTransferFormat.rgb, res.format);
    const data = try std.Io.Dir.cwd().readFileAlloc(
        io,
        res.name(),
        std.testing.allocator,
        .limited(1024),
    );
    defer std.testing.allocator.free(data);
    try std.testing.expectEqualSlices(u8, &[_]u8{
        1,  2,  3,  4,  5,  6,  7,  8,  9,
        10, 11, 12, 13, 14, 15, 16, 17, 18,
    }, data);
}

test "writePixelsKitty POSIX SHM writes multi-batch strided rows cleanly" {
    if (comptime !has_posix_shm) return error.SkipZigTest;
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    // 1. Strided h = 270 (> 256 iovec batch limit) verifies multi-batch writev
    // without leaking row padding bytes, plus shm_open readback & cleanup.
    const w: u32 = 3;
    const h: u32 = 270;
    const row_bytes: usize = w * 4;
    const pitch: usize = row_bytes + 4;
    const pixels = try alloc.alloc(u8, pitch * h);
    defer alloc.free(pixels);
    @memset(pixels, 0xEE);

    const expected = try alloc.alloc(u8, row_bytes * h);
    defer alloc.free(expected);
    for (0..h) |y| {
        for (0..row_bytes) |x| {
            const v: u8 = @truncate(y * 13 + x * 7 + 1);
            pixels[y * pitch + x] = v;
            expected[y * row_bytes + x] = v;
        }
    }

    const res = try writePixelsKitty(
        io,
        pixels,
        pitch,
        .{ .w = w, .h = h },
        .rgba,
        .shm,
    );
    var cleaned = false;
    defer if (!cleaned) res.cleanup(io);

    try std.testing.expectEqual(KittyTransferKind.shared_memory, res.kind);
    try std.testing.expectEqual(KittyTransferFormat.rgba, res.format);
    try std.testing.expect(std.mem.startsWith(u8, res.name(), "/peng-"));

    var name_z: [max_kitty_path_len + 1]u8 = undefined;
    @memcpy(name_z[0..res.name().len], res.name());
    name_z[res.name().len] = 0;
    const rdonly: c_int = @intCast(@backingInt(std.c.O{ .ACCMODE = .RDONLY }));
    {
        const raw_fd = if (comptime builtin.os.tag.isDarwin())
            std.c.shm_open(@ptrCast(&name_z), rdonly, @as(c_uint, 0))
        else
            std.c.shm_open(@ptrCast(&name_z), rdonly, @as(std.c.mode_t, 0));
        try std.testing.expect(raw_fd >= 0);
        const fd: std.posix.fd_t = @intCast(raw_fd);
        defer _ = std.c.close(fd);

        const mapped = try std.posix.mmap(
            null,
            expected.len,
            .{ .READ = true },
            .{ .TYPE = .SHARED },
            fd,
            0,
        );
        defer std.posix.munmap(mapped);
        try std.testing.expectEqualSlices(u8, expected, mapped);
    }

    res.cleanup(io);
    cleaned = true;
    const after_fd = if (comptime builtin.os.tag.isDarwin())
        std.c.shm_open(@ptrCast(&name_z), rdonly, @as(c_uint, 0))
    else
        std.c.shm_open(@ptrCast(&name_z), rdonly, @as(std.c.mode_t, 0));
    if (after_fd >= 0) {
        _ = std.c.close(@intCast(after_fd));
    }
    try std.testing.expect(after_fd < 0);

    // 2. Tightly packed RGB24 via .auto exercises writeAllFd fast path.
    const tight_rgb = [_]u8{ 1, 2, 3, 4, 5, 6 };
    const tight_res = try writePixelsKitty(
        io,
        &tight_rgb,
        6,
        .{ .w = 2, .h = 1 },
        .rgb,
        .auto,
    );
    defer tight_res.cleanup(io);
    try std.testing.expectEqual(KittyTransferFormat.rgb, tight_res.format);
}
