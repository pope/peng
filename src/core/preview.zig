//! Terminal Preview Renderer
//!
//! Decodes standard raster images, Camera RAW embedded previews, `.cbz`
//! archives, and Freedesktop cached thumbnails, scales and orients them to
//! RGBA32, and writes temporary files for the Kitty Graphics Protocol (`t=t`).

const builtin = @import("builtin");
const geom = @import("geom");
const probe = @import("probe");
const sdl = @import("sdl");
const std = @import("std");
const thumbcache = @import("thumbcache");
const thumbcache_sdl = @import("thumbcache.zig");
const vfs = @import("vfs");

const decompressCbzMediaEntry = vfs.decompressCbzMediaEntry;
const isRawFile = vfs.isRawFile;
const loadCachedThumbnail = thumbcache_sdl.loadCachedThumbnail;
const max_cbz_entry_bytes = vfs.max_cbz_entry_bytes;
const MediaEntry = vfs.MediaEntry;
const Orientation = probe.Orientation;
const PositiveDimsU32 = geom.PositiveDimsU32;
const readLocationBytes = probe.readLocationBytes;
const readRangePositional = probe.readRangePositional;
const scaleAndOrientSurface = thumbcache_sdl.scaleAndOrientSurface;
const scanCbzImageEntries = vfs.scanCbzImageEntries;
const ThumbCacheConfig = thumbcache.ThumbCacheConfig;
const ThumbCacheKey = thumbcache.ThumbCacheKey;
const ThumbnailLocation = probe.ThumbnailLocation;

const header_probe_limit: usize = 256 * 1024;
var preview_file_seq: std.atomic.Value(u64) = .init(0);

/// Zero-cost non-canceling token for one-shot CLI preview rendering.
pub const NoCancel = struct {
    /// Always returns `false`.
    pub inline fn isCanceled(_: NoCancel) bool {
        return false;
    }
};

/// Result of rendering a scaled, EXIF-oriented RGBA32 preview surface in
/// memory (used directly by inline terminal encoders like Sixel or written
/// to a temp file for Kitty `t=t`).
pub const PreviewSurface = struct {
    surface: sdl.Surface,
    dims: PositiveDimsU32,

    /// Destroys the owned `sdl.Surface`.
    pub fn deinit(self: PreviewSurface) void {
        self.surface.destroy();
    }
};

/// Maximum byte length of a local Kitty transfer path or shared-memory name
/// (`384` raw bytes encode to `512` base64 characters, matching `termgfx`).
pub const max_kitty_path_len: usize = 384;

/// Result of rendering a raw RGBA32 preview file for the Kitty Graphics
/// Protocol (`t=t`).
pub const PreviewRenderResult = struct {
    path_buf: [max_kitty_path_len]u8 = undefined,
    path_len: usize,
    dims: PositiveDimsU32,

    /// Returns the written temporary file path slice.
    pub fn path(self: *const PreviewRenderResult) []const u8 {
        return self.path_buf[0..self.path_len];
    }
};

const DecodedPreviewSource = struct {
    surface: sdl.Surface,
    orientation: Orientation,
};

fn preRotationMaxDims(
    max_dims: PositiveDimsU32,
    orientation: Orientation,
) PositiveDimsU32 {
    const quarter_turns: u2 = @backingInt(orientation);
    const is_swapped = (quarter_turns & 1) != 0;
    const raw_w = if (is_swapped) max_dims.h else max_dims.w;
    const raw_h = if (is_swapped) max_dims.w else max_dims.h;
    return .{
        .w = @min(raw_w, 4096),
        .h = @min(raw_h, 4096),
    };
}

fn decodeEmbeddedLocSurface(
    allocator: std.mem.Allocator,
    file: std.Io.File,
    io: std.Io,
    cancel: anytype,
    header_slice: []const u8,
    file_size: u64,
    loc: ThumbnailLocation,
    raw_max: PositiveDimsU32,
) !?sdl.Surface {
    if (cancel.isCanceled()) return error.Canceled;
    var loc_bytes = (try readLocationBytes(
        allocator,
        file,
        io,
        cancel,
        header_slice,
        file_size,
        loc,
        null,
    )) orelse return null;
    defer loc_bytes.deinit(allocator);
    if (cancel.isCanceled()) return error.Canceled;
    return sdl.Surface.loadConstMemScaledOpt(
        loc_bytes.bytes,
        raw_max.w,
        raw_max.h,
    );
}

fn decodePreviewSourceSurface(
    allocator: std.mem.Allocator,
    io: std.Io,
    thumb_cfg: ThumbCacheConfig,
    path: []const u8,
    max_dims: PositiveDimsU32,
    cancel: anytype,
) !DecodedPreviewSource {
    if (cancel.isCanceled()) return error.Canceled;

    const s = try std.Io.Dir.statFile(std.Io.Dir.cwd(), io, path, .{});
    if (s.kind == .directory) return error.IsDir;
    if (s.kind != .file) return error.UnsupportedFileType;
    const file_size: u64 = s.size;
    if (file_size == 0) return error.EmptyFile;
    const mtime_sec = s.mtime.toSeconds();

    if (std.ascii.endsWithIgnoreCase(path, ".cbz")) {
        var cbz_entries: std.ArrayList(MediaEntry) = .empty;
        defer {
            for (cbz_entries.items) |item| item.deinit(allocator);
            cbz_entries.deinit(allocator);
        }
        try scanCbzImageEntries(allocator, io, path, &cbz_entries);
        if (cbz_entries.items.len == 0) return error.NoImagesInArchive;
        if (cancel.isCanceled()) return error.Canceled;
        const decomp = try decompressCbzMediaEntry(
            allocator,
            io,
            cbz_entries.items[0].archive_entry,
            null,
        );
        defer allocator.free(decomp.bytes);
        if (cancel.isCanceled()) return error.Canceled;
        const hdr = decomp.bytes[0..@min(decomp.bytes.len, header_probe_limit)];
        const orientation = probe.parseExifOrientation(hdr) orelse .normal;
        const raw_max = preRotationMaxDims(max_dims, orientation);
        const surf = sdl.Surface.loadConstMemScaledOpt(
            decomp.bytes,
            raw_max.w,
            raw_max.h,
        ) orelse return error.DecodeFailed;
        return .{ .surface = surf, .orientation = orientation };
    }

    const req_max_dim = @max(max_dims.w, max_dims.h);
    if (req_max_dim <= 1024) {
        switch (thumb_cfg) {
            .enabled => |cfg| {
                if (ThumbCacheKey.fromFilePath(
                    io,
                    path,
                    cfg.cache_dir,
                )) |cache_key| {
                    if (loadCachedThumbnail(
                        allocator,
                        io,
                        cfg,
                        &cache_key,
                        mtime_sec,
                        req_max_dim,
                    )) |cached| {
                        return .{
                            .surface = cached.surface,
                            .orientation = .normal,
                        };
                    }
                }
            },
            .disabled => {},
        }
    }

    var file = try std.Io.Dir.openFile(std.Io.Dir.cwd(), io, path, .{});
    defer file.close(io);

    const header_target: usize = @intCast(@min(file_size, header_probe_limit));
    const header_buf = try allocator.alloc(u8, header_target);
    defer allocator.free(header_buf);

    const header_n = try readRangePositional(
        file,
        io,
        cancel,
        header_buf,
        0,
    );
    if (header_n == 0) return error.EmptyFile;
    const header_slice = header_buf[0..header_n];

    const mime_type = probe.detectMimeType(header_slice, path);
    const is_raw = isRawFile(path) or
        probe.isRawContainer(header_slice, mime_type);

    if (is_raw) {
        const raw_probe = probe.probeRawFileHeader(
            io,
            &file,
            file_size,
            header_slice,
            mime_type,
        );
        if (cancel.isCanceled()) return error.Canceled;

        const orientation = raw_probe.orientation;
        const raw_max = preRotationMaxDims(max_dims, orientation);
        const candidates = raw_probe.selectPreviewCandidates(max_dims);
        var small_fallback: ?sdl.Surface = null;
        errdefer if (small_fallback) |fb| fb.destroy();

        for (candidates, 0..) |cand_opt, idx| {
            const loc = cand_opt orelse continue;
            if (try decodeEmbeddedLocSurface(
                allocator,
                file,
                io,
                cancel,
                header_slice,
                file_size,
                loc,
                raw_max,
            )) |surf| {
                const is_small_medium = idx == 0 and
                    raw_probe.medium != null and
                    raw_probe.preview != null and
                    loc.file_offset == raw_probe.medium.?.file_offset and
                    @as(u32, @intCast(@max(0, surf.w()))) < raw_max.w and
                    @as(u32, @intCast(@max(0, surf.h()))) < raw_max.h;
                if (is_small_medium) {
                    small_fallback = surf;
                    continue;
                }
                if (small_fallback) |fb| fb.destroy();
                return .{ .surface = surf, .orientation = orientation };
            }
        }
        if (small_fallback) |surf| {
            return .{ .surface = surf, .orientation = orientation };
        }
        return error.DecodeFailed;
    }

    const orientation = probe.parseExifOrientation(header_slice) orelse .normal;
    const raw_max = preRotationMaxDims(max_dims, orientation);
    if (max_dims.w <= 200 and max_dims.h <= 200) {
        if (probe.extractValidJpegThumbnailLocation(
            header_slice,
            mime_type,
            file_size,
            null,
        )) |loc| {
            if (try decodeEmbeddedLocSurface(
                allocator,
                file,
                io,
                cancel,
                header_slice,
                file_size,
                loc,
                raw_max,
            )) |surf| {
                return .{ .surface = surf, .orientation = orientation };
            }
        }
    }

    if (file_size > max_cbz_entry_bytes) return error.FileTooLarge;
    const file_usize = std.math.cast(usize, file_size) orelse
        return error.FileTooLarge;
    var full_allocated: ?[]u8 = null;
    defer if (full_allocated) |b| allocator.free(b);

    const bytes_to_decode: []const u8 = if (file_usize <= header_n)
        header_slice[0..file_usize]
    else blk: {
        const buf = try allocator.alloc(u8, file_usize);
        full_allocated = buf;
        @memcpy(buf[0..header_n], header_slice);
        const rem_n = try readRangePositional(
            file,
            io,
            cancel,
            buf[header_n..],
            header_n,
        );
        if (header_n + rem_n != file_usize) return error.UnexpectedEof;
        break :blk buf;
    };

    if (cancel.isCanceled()) return error.Canceled;
    const surf = sdl.Surface.loadConstMemScaledOpt(
        bytes_to_decode,
        raw_max.w,
        raw_max.h,
    ) orelse return error.DecodeFailed;
    return .{ .surface = surf, .orientation = orientation };
}

/// Decodes `path` (supporting standard raster images, Camera RAW embedded
/// previews, `.cbz` archives, and Freedesktop cached thumbnails), scales and
/// rotates it to fit within `max_dims`, and returns an owned RGBA32 surface.
pub fn renderPreviewSurface(
    allocator: std.mem.Allocator,
    io: std.Io,
    thumb_cfg: ThumbCacheConfig,
    path: []const u8,
    max_dims: PositiveDimsU32,
    cancel: anytype,
) !PreviewSurface {
    const decoded = try decodePreviewSourceSurface(
        allocator,
        io,
        thumb_cfg,
        path,
        max_dims,
        cancel,
    );
    var owns_decoded = true;
    errdefer if (owns_decoded) decoded.surface.destroy();

    if (cancel.isCanceled()) return error.Canceled;

    const src_w = decoded.surface.w();
    const src_h = decoded.surface.h();
    if (src_w <= 0 or src_h <= 0) return error.InvalidDimensions;

    const raw_max = preRotationMaxDims(max_dims, decoded.orientation);
    const eff_max_w: i32 = @intCast(raw_max.w);
    const eff_max_h: i32 = @intCast(raw_max.h);

    var target_w: i32 = src_w;
    var target_h: i32 = src_h;
    if (src_w > eff_max_w or src_h > eff_max_h) {
        const sx = @as(f64, @floatFromInt(eff_max_w)) /
            @as(f64, @floatFromInt(src_w));
        const sy = @as(f64, @floatFromInt(eff_max_h)) /
            @as(f64, @floatFromInt(src_h));
        const factor = @min(sx, sy);
        target_w = @max(
            1,
            @as(
                i32,
                @intFromFloat(@round(@as(f64, @floatFromInt(src_w)) * factor)),
            ),
        );
        target_h = @max(
            1,
            @as(
                i32,
                @intFromFloat(@round(@as(f64, @floatFromInt(src_h)) * factor)),
            ),
        );
    }

    const transformed = try scaleAndOrientSurface(
        decoded.surface,
        target_w,
        target_h,
        decoded.orientation,
        true,
    );
    if (transformed.owned) {
        decoded.surface.destroy();
        owns_decoded = false;
    }
    errdefer if (transformed.owned) transformed.surface.destroy();

    const final_surf = transformed.surface;
    if (cancel.isCanceled()) return error.Canceled;

    const out_w = final_surf.w();
    const out_h = final_surf.h();
    if (out_w <= 0 or out_h <= 0) return error.InvalidDimensions;

    return .{
        .surface = final_surf,
        .dims = .{
            .w = @intCast(out_w),
            .h = @intCast(out_h),
        },
    };
}

const TempPreviewFile = struct {
    file: std.Io.File,
    res: PreviewRenderResult,
};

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

fn createTempPreviewFile(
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

/// Atomically writes `bytes` to `out_path` via temp-file creation and rename.
pub fn writeOutputFileAtomic(
    io: std.Io,
    out_path: []const u8,
    bytes: []const u8,
) !void {
    var atomic_file = try std.Io.Dir.cwd().createFileAtomic(io, out_path, .{
        .replace = true,
    });
    defer atomic_file.deinit(io);
    try atomic_file.file.writeStreamingAll(io, bytes);
    try atomic_file.replace(io);
}

/// Decodes, orients, and scales `path` to fit within `max_dims`, encodes it as
/// JPEG (opaque) or PNG (alpha), and writes it to a temporary file in
/// `/dev/shm` or `/tmp` (or the Windows temp directory via `GetTempPathW`).
/// Caller owns the returned file path.
pub fn renderPreviewEncodedFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    thumb_cfg: ThumbCacheConfig,
    path: []const u8,
    max_dims: PositiveDimsU32,
    cancel: anytype,
) !PreviewRenderResult {
    const preview = try renderPreviewSurface(
        allocator,
        io,
        thumb_cfg,
        path,
        max_dims,
        cancel,
    );
    defer preview.deinit();

    const image_bytes = try preview.surface.encodePreviewImageAlloc(
        allocator,
        85,
    );
    defer allocator.free(image_bytes);
    if (cancel.isCanceled()) return error.Canceled;

    const tmp = try createTempPreviewFile(io, "img", preview.dims);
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

    try out_file.writeStreamingAll(io, image_bytes);
    if (cancel.isCanceled()) return error.Canceled;
    return res;
}

/// Decodes, orients, and scales `path` to fit within `max_dims`, encodes it as
/// JPEG (opaque) or PNG (alpha), and atomically writes the result to
/// `out_path`.
pub fn renderPreviewToOutputFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    thumb_cfg: ThumbCacheConfig,
    path: []const u8,
    out_path: []const u8,
    max_dims: PositiveDimsU32,
    cancel: anytype,
) !PositiveDimsU32 {
    const preview = try renderPreviewSurface(
        allocator,
        io,
        thumb_cfg,
        path,
        max_dims,
        cancel,
    );
    defer preview.deinit();

    const image_bytes = try preview.surface.encodePreviewImageAlloc(
        allocator,
        85,
    );
    defer allocator.free(image_bytes);
    if (cancel.isCanceled()) return error.Canceled;

    try writeOutputFileAtomic(io, out_path, image_bytes);
    return preview.dims;
}

/// Local Kitty Graphics Protocol transfer backend selected for a rendered
/// RGBA32 preview.
pub const KittyTransferKind = enum {
    shared_memory,
    temp_file,
};

/// Result of writing a local RGBA32 preview to POSIX shared memory (`t=s`) or
/// a temporary file (`t=t`) for Kitty Graphics Protocol transmission.
pub const KittyTransferResult = struct {
    kind: KittyTransferKind,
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

const has_posix_shm = builtin.os.tag != .windows and builtin.link_libc;

fn unlinkShmName(shm_name: []const u8) void {
    if (comptime !has_posix_shm) return;
    var name_z: [128]u8 = undefined;
    if (shm_name.len >= name_z.len) return;
    @memcpy(name_z[0..shm_name.len], shm_name);
    name_z[shm_name.len] = 0;
    _ = std.c.shm_unlink(@ptrCast(&name_z));
}

fn validateSurfacePitch(
    surf: sdl.Surface,
    row_bytes: usize,
) !usize {
    const raw_pitch = surf.pitch();
    if (raw_pitch < 0) return error.InvalidPitch;
    const pitch_usize: usize = @intCast(raw_pitch);
    if (pitch_usize < row_bytes) return error.InvalidPitch;
    return pitch_usize;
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

fn writeRgbaToShm(
    io: std.Io,
    final_surf: sdl.Surface,
    dims: PositiveDimsU32,
) !KittyTransferResult {
    if (comptime !has_posix_shm) return error.UnsupportedPlatform;

    const w_usize: usize = @intCast(dims.w);
    const h_usize: usize = @intCast(dims.h);
    const row_bytes = std.math.mul(usize, w_usize, 4) catch
        return error.ShmSizeOverflow;
    const total_bytes = std.math.mul(usize, row_bytes, h_usize) catch
        return error.ShmSizeOverflow;
    if (total_bytes == 0) return error.InvalidDimensions;
    const shm_len = std.math.cast(std.c.off_t, total_bytes) orelse
        return error.ShmSizeOverflow;
    const pitch_usize = try validateSurfacePitch(final_surf, row_bytes);

    const seq = preview_file_seq.fetchAdd(1, .monotonic);
    const raw_ns: u96 = @bitCast(std.Io.Clock.awake.now(io).nanoseconds);
    const tick: u32 = @truncate(raw_ns >> 12);
    const oflag: c_int = @intCast(@backingInt(std.c.O{
        .ACCMODE = .RDWR,
        .CREAT = true,
        .EXCL = true,
    }));

    var res = KittyTransferResult{
        .kind = .shared_memory,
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

    const base_ptr = final_surf.pixels();
    if (comptime builtin.os.tag == .linux) {
        // On Linux, `shm_open` returns a tmpfs fd where `write(2)` /
        // `writev(2)` copies directly into page cache without user-space
        // `mmap` minor page faults or `munmap` TLB shootdowns.
        writeStridedFd(fd, base_ptr, row_bytes, pitch_usize, h_usize) catch
            return error.ShmWriteFailed;
    } else {
        if (std.c.ftruncate(fd, shm_len) != 0) {
            return error.ShmTruncateFailed;
        }

        const mapped = try std.posix.mmap(
            null,
            total_bytes,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .SHARED },
            fd,
            0,
        );
        defer std.posix.munmap(mapped);

        if (pitch_usize == row_bytes) {
            @memcpy(mapped[0..total_bytes], base_ptr[0..total_bytes]);
        } else {
            for (0..h_usize) |row| {
                const src_start = row * pitch_usize;
                const dst_start = row * row_bytes;
                @memcpy(
                    mapped[dst_start .. dst_start + row_bytes],
                    base_ptr[src_start .. src_start + row_bytes],
                );
            }
        }
    }
    return res;
}

fn writeSurfaceRgbaToTempFile(
    io: std.Io,
    final_surf: sdl.Surface,
    dims: PositiveDimsU32,
) !PreviewRenderResult {
    const w_usize: usize = @intCast(dims.w);
    const h_usize: usize = @intCast(dims.h);
    const row_bytes = std.math.mul(usize, w_usize, 4) catch
        return error.InvalidDimensions;
    const total_bytes = std.math.mul(usize, row_bytes, h_usize) catch
        return error.InvalidDimensions;
    if (total_bytes == 0) return error.InvalidDimensions;
    const pitch_usize = try validateSurfacePitch(final_surf, row_bytes);

    const tmp = try createTempPreviewFile(io, "rgba", dims);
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

    const base_ptr = final_surf.pixels();
    if (comptime has_posix_shm) {
        try writeStridedFd(
            out_file.handle,
            base_ptr,
            row_bytes,
            pitch_usize,
            h_usize,
        );
    } else if (pitch_usize == row_bytes) {
        try out_file.writeStreamingAll(io, base_ptr[0..total_bytes]);
    } else {
        var buf: [64 * 1024]u8 = undefined;
        var w = out_file.writerStreaming(io, &buf);
        for (0..h_usize) |row| {
            const row_start = row * pitch_usize;
            try w.interface.writeAll(
                base_ptr[row_start .. row_start + row_bytes],
            );
        }
        try w.interface.flush();
    }
    return res;
}

/// Writes an already-rendered RGBA32 `sdl.Surface` (`dims`) to POSIX shared
/// memory (`t=s`). Returns `error.UnsupportedPlatform` on Windows.
pub fn writeSurfaceKittyShm(
    io: std.Io,
    surface: sdl.Surface,
    dims: PositiveDimsU32,
) !KittyTransferResult {
    return writeRgbaToShm(io, surface, dims);
}

/// Writes an already-rendered RGBA32 `sdl.Surface` (`dims`) to a temporary
/// file (`t=t`) in `/dev/shm`, `/tmp`, or the Windows temp directory.
pub fn writeSurfaceKittyTempFile(
    io: std.Io,
    surface: sdl.Surface,
    dims: PositiveDimsU32,
) !KittyTransferResult {
    const tmp_res = try writeSurfaceRgbaToTempFile(io, surface, dims);
    return .{
        .kind = .temp_file,
        .name_buf = tmp_res.path_buf,
        .name_len = tmp_res.path_len,
        .dims = tmp_res.dims,
    };
}

/// Writes an already-rendered RGBA32 `sdl.Surface` (`dims`) to POSIX shared
/// memory (`t=s`) when available, falling back to a temporary file (`t=t`) if
/// `shm_open` is unavailable.
pub fn writeSurfaceKittyLocal(
    io: std.Io,
    surface: sdl.Surface,
    dims: PositiveDimsU32,
) !KittyTransferResult {
    if (writeSurfaceKittyShm(io, surface, dims)) |shm_res| {
        return shm_res;
    } else |err| {
        std.log.debug(
            "POSIX shm preview unavailable ({s}); falling back to temp file",
            .{@errorName(err)},
        );
    }

    return writeSurfaceKittyTempFile(io, surface, dims);
}

/// Decodes, orients, and scales `path` to fit within `max_dims`, then writes
/// raw packed RGBA32 bytes to a temporary file in `/dev/shm` or `/tmp` (or the
/// Windows temp directory via `GetTempPathW`) for Kitty Graphics Protocol
/// `t=t` transfer.
pub fn renderPreviewRgbaFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    thumb_cfg: ThumbCacheConfig,
    path: []const u8,
    max_dims: PositiveDimsU32,
    cancel: anytype,
) !PreviewRenderResult {
    const preview = try renderPreviewSurface(
        allocator,
        io,
        thumb_cfg,
        path,
        max_dims,
        cancel,
    );
    defer preview.deinit();

    const res = try writeSurfaceRgbaToTempFile(
        io,
        preview.surface,
        preview.dims,
    );
    if (cancel.isCanceled()) {
        std.Io.Dir.deleteFile(std.Io.Dir.cwd(), io, res.path()) catch |del_e| {
            std.log.warn(
                "Failed to clean up canceled preview temp file '{s}': {}",
                .{ res.path(), del_e },
            );
        };
        return error.Canceled;
    }
    return res;
}

test "renderPreviewRgbaFile downscales and writes RGBA32 temp file" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    const res = try renderPreviewRgbaFile(
        allocator,
        io,
        .disabled,
        "testfiles/images/000_0_1024x682.jpg",
        .{ .w = 160, .h = 120 },
        NoCancel{},
    );
    defer std.Io.Dir.deleteFile(
        std.Io.Dir.cwd(),
        io,
        res.path(),
    ) catch {};

    try std.testing.expect(res.dims.w <= 160);
    try std.testing.expect(res.dims.h <= 120);

    const stat = try std.Io.Dir.statFile(
        std.Io.Dir.cwd(),
        io,
        res.path(),
        .{},
    );
    const expected_bytes = @as(u64, res.dims.w) * @as(u64, res.dims.h) * 4;
    try std.testing.expectEqual(expected_bytes, stat.size);
}

test "writeSurfaceKittyLocal writes RGBA32 to local transfer and cleans up" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    const preview = try renderPreviewSurface(
        allocator,
        io,
        .disabled,
        "testfiles/images/000_0_1024x682.jpg",
        .{ .w = 160, .h = 120 },
        NoCancel{},
    );
    defer preview.deinit();

    const res = try writeSurfaceKittyLocal(io, preview.surface, preview.dims);
    defer res.cleanup(io);

    try std.testing.expect(res.dims.w <= 160);
    try std.testing.expect(res.dims.h <= 120);
    try std.testing.expect(res.name().len > 0);
    if (comptime has_posix_shm) {
        try std.testing.expectEqual(KittyTransferKind.shared_memory, res.kind);
        try std.testing.expect(std.mem.startsWith(u8, res.name(), "/peng-"));
        try std.testing.expect(res.name().len <= 30);
        if (comptime builtin.os.tag == .linux) {
            var path_buf: [64]u8 = undefined;
            const shm_path = try std.mem.print(
                &path_buf,
                "/dev/shm{s}",
                .{res.name()},
            );
            const stat = try std.Io.Dir.statFile(
                std.Io.Dir.cwd(),
                io,
                shm_path,
                .{},
            );
            const expected: u64 = @as(u64, res.dims.w) *
                @as(u64, res.dims.h) * 4;
            try std.testing.expectEqual(expected, stat.size);
        }
    } else {
        try std.testing.expectEqual(KittyTransferKind.temp_file, res.kind);
        try std.testing.expect(
            std.mem.find(u8, res.name(), "tty-graphics-protocol-peng-") != null,
        );
        const stat = try std.Io.Dir.statFile(
            std.Io.Dir.cwd(),
            io,
            res.name(),
            .{},
        );
        const expected: u64 = @as(u64, res.dims.w) *
            @as(u64, res.dims.h) * 4;
        try std.testing.expectEqual(expected, stat.size);
    }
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
    // Exact 8-byte ASCII fit.
    const ascii_ok = [_]u16{ 'C', ':', '\\', 'T', 'e', 'm', 'p', '\\' };
    try std.testing.expectEqualStrings(
        "C:\\Temp\\",
        utf16LeToUtf8Bounded(&small, &ascii_ok).?,
    );
    // 9-byte ASCII overflows 8-byte buffer without panicking.
    const ascii_over = [_]u16{ 'C', ':', '\\', 'T', 'e', 'm', 'p', '\\', 'x' };
    try std.testing.expectEqual(
        @as(?[]const u8, null),
        utf16LeToUtf8Bounded(&small, &ascii_over),
    );
    // Three 3-byte BMP chars (9 UTF-8 bytes) overflow 8-byte buffer.
    const bmp_over = [_]u16{ 0x65E5, 0x672C, 0x8A9E };
    try std.testing.expectEqual(
        @as(?[]const u8, null),
        utf16LeToUtf8Bounded(&small, &bmp_over),
    );
    // Two 3-byte BMP chars (6 UTF-8 bytes) fit in 8-byte buffer.
    const bmp_ok = [_]u16{ 0x65E5, 0x672C };
    try std.testing.expectEqualStrings(
        "\xe6\x97\xa5\xe6\x9c\xac",
        utf16LeToUtf8Bounded(&small, &bmp_ok).?,
    );
    // Unpaired high surrogate is rejected cleanly.
    const lone_surrogate = [_]u16{ 0xD800, 'a' };
    try std.testing.expectEqual(
        @as(?[]const u8, null),
        utf16LeToUtf8Bounded(&small, &lone_surrogate),
    );
}

test "strided Kitty shm and temp-file writers pack multi-batch rows cleanly" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    const w: u32 = 4;
    const h: u32 = 300;
    const row_bytes: usize = w * 4;
    const pitch: usize = row_bytes + 8;

    const strided = try allocator.alloc(u8, pitch * h);
    defer allocator.free(strided);
    @memset(strided, 0xEE);

    const expected = try allocator.alloc(u8, row_bytes * h);
    defer allocator.free(expected);
    for (0..h) |row| {
        for (0..row_bytes) |col| {
            const val: u8 = @truncate((row * 17 + col * 3) & 0xFF);
            strided[row * pitch + col] = val;
            expected[row * row_bytes + col] = val;
        }
    }

    const surf = sdl.Surface.createFrom(
        @intCast(w),
        @intCast(h),
        sdl.PixelFormat.rgba32,
        strided.ptr,
        @intCast(pitch),
    ) orelse return error.SurfaceCreationFailed;
    defer surf.destroy();

    const tmp_res = try writeSurfaceKittyTempFile(
        io,
        surf,
        .{ .w = w, .h = h },
    );
    defer tmp_res.cleanup(io);
    const tmp_bytes = try std.Io.Dir.readFileAlloc(
        std.Io.Dir.cwd(),
        io,
        tmp_res.name(),
        allocator,
        .limited(expected.len + 64),
    );
    defer allocator.free(tmp_bytes);
    try std.testing.expectEqualSlices(u8, expected, tmp_bytes);

    if (comptime has_posix_shm and builtin.os.tag == .linux) {
        const shm_res = try writeSurfaceKittyShm(io, surf, .{ .w = w, .h = h });
        defer shm_res.cleanup(io);
        var path_buf: [64]u8 = undefined;
        const shm_path = try std.mem.print(
            &path_buf,
            "/dev/shm{s}",
            .{shm_res.name()},
        );
        const shm_bytes = try std.Io.Dir.readFileAlloc(
            std.Io.Dir.cwd(),
            io,
            shm_path,
            allocator,
            .limited(expected.len + 64),
        );
        defer allocator.free(shm_bytes);
        try std.testing.expectEqualSlices(u8, expected, shm_bytes);
    }
}
