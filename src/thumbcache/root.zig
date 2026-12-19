//! Freedesktop Shared Thumbnail Cache (`$XDG_CACHE_HOME/thumbnails/`)
//!
//! Implements pure Freedesktop Thumbnail Managing Standard logic:
//! - Canonical `file:///` URI with RFC 3986 percent-encoding + lowercase hex
//!   MD5 filename.
//! - PNG `tEXt` metadata validation (`Thumb::MTime`, `Thumb::URI`,
//!   `Thumb::Image::Width/Height`) placed immediately after `IHDR` (prior to
//!   `IDAT`) for compatibility with `libpng` (`png_read_info`), KDE Dolphin
//!   (`KIO::PreviewJob`), GNOME/GLib, and Yazi.
//! - Atomic writing of thumbnail PNG bytes with 0o700/0o600 permissions.
//! - Pure directory and file precache collection.
//! - Raw embedded preview byte extraction and parallel thumbnail scheduling
//!   decoupled from graphics libraries via `EncodeThumbPngFn`.

const builtin = @import("builtin");
const geom = @import("geom");
const probe = @import("probe");
const std = @import("std");
const vfs = @import("vfs");

const header_probe_limit = probe.header_probe_limit;
const isImageFile = vfs.isImageFile;
const Orientation = probe.Orientation;
const PositiveDimsU32 = geom.PositiveDimsU32;
const readFileBytesWithHeader = probe.readFileBytesWithHeader;
const readLocationBytes = probe.readLocationBytes;
const readRangePositional = probe.readRangePositional;
const resolveEntryKind = vfs.resolveEntryKind;

const png_signature = "\x89PNG\r\n\x1a\n";
const ihdr_end_offset: usize = 33; // 8-byte signature + 25-byte IHDR chunk
const max_cached_png_bytes: usize = 2 * 1024 * 1024;
const max_precache_file_bytes: u64 = 256 * 1024 * 1024;
const max_uri_bytes: usize = std.Io.Dir.max_path_bytes * 3 + 16;

/// Standard Freedesktop thumbnail bounding-box size tiers.
pub const ThumbTier = enum {
    normal,
    large,
    x_large,
    xx_large,

    /// Probed in ascending size order so `peng` loads the smallest,
    /// fastest-decoding placeholder available while still utilizing larger
    /// tiers if present.
    pub const read_probe_order = [_]ThumbTier{
        .normal,
        .large,
        .x_large,
        .xx_large,
    };

    /// Subdirectory name under `$XDG_CACHE_HOME/thumbnails/`.
    pub fn dirName(self: ThumbTier) []const u8 {
        return switch (self) {
            .normal => "normal",
            .large => "large",
            .x_large => "x-large",
            .xx_large => "xx-large",
        };
    }

    /// Maximum pixel width and height bounding box for this tier.
    pub fn maxDim(self: ThumbTier) i32 {
        return switch (self) {
            .normal => 128,
            .large => 256,
            .x_large => 512,
            .xx_large => 1024,
        };
    }

    /// Maps a display DPI content scale factor to the matching Freedesktop
    /// thumbnail tier (`<= 1.0` -> `.normal`, `<= 2.0` -> `.large`,
    /// `> 2.0` -> `.x_large`; invalid or non-positive falls back to `.normal`).
    pub fn fromDpiScale(dpi_scale: f32) ThumbTier {
        if (!std.math.isFinite(dpi_scale) or dpi_scale <= 1.0) {
            return .normal;
        }
        if (dpi_scale <= 2.0) return .large;
        return .x_large;
    }

    /// Parses a thumbnail tier name or pixel dimension (`normal`/`128`,
    /// `large`/`256`, `x-large`/`x_large`/`512`, `xx-large`/`xx_large`/`1024`).
    pub fn parse(val: []const u8) ?ThumbTier {
        if (std.mem.eql(u8, val, "normal") or std.mem.eql(u8, val, "128")) {
            return .normal;
        }
        if (std.mem.eql(u8, val, "large") or std.mem.eql(u8, val, "256")) {
            return .large;
        }
        if (std.mem.eql(u8, val, "x-large") or
            std.mem.eql(u8, val, "x_large") or
            std.mem.eql(u8, val, "xlarge") or
            std.mem.eql(u8, val, "512"))
        {
            return .x_large;
        }
        if (std.mem.eql(u8, val, "xx-large") or
            std.mem.eql(u8, val, "xx_large") or
            std.mem.eql(u8, val, "xxlarge") or
            std.mem.eql(u8, val, "1024"))
        {
            return .xx_large;
        }
        return null;
    }

    /// Computes aspect-preserving dimensions scaled to fit within the tier's
    /// bounding box. Returns null if dimensions are invalid (<= 0).
    pub fn computeScaledDims(
        self: ThumbTier,
        src_w: i32,
        src_h: i32,
    ) ?struct { w: i32, h: i32 } {
        if (src_w <= 0 or src_h <= 0) return null;
        const max_dim = self.maxDim();
        var target_w = src_w;
        var target_h = src_h;
        if (src_w > max_dim or src_h > max_dim) {
            if (src_w >= src_h) {
                target_w = max_dim;
                target_h = @intCast(@max(
                    1,
                    @divTrunc(@as(i64, src_h) * max_dim, src_w),
                ));
            } else {
                target_h = max_dim;
                target_w = @intCast(@max(
                    1,
                    @divTrunc(@as(i64, src_w) * max_dim, src_h),
                ));
            }
        }
        return .{ .w = target_w, .h = target_h };
    }
};

/// Policy governing when `peng` contributes newly generated thumbnails back to
/// the Freedesktop thumbnail cache.
pub const ThumbWritePolicy = enum {
    /// Never write thumbnails to disk (read-only cache consumer).
    never,
    /// Only write when the source image lacked an embedded EXIF/RAW thumbnail
    /// (e.g. PNG, WebP, AVIF, TIFF, or stripped JPEG).
    missing_embedded_only,
    /// Write whenever the target Freedesktop tier is missing or stale,
    /// including for RAW and JPEG files (pre-warming Dolphin / Yazi caches).
    all_missing,

    /// Evaluates whether a thumbnail should be written given lookup outcomes.
    pub fn shouldWrite(
        self: ThumbWritePolicy,
        had_embedded_thumb: bool,
        had_target_tier_valid: bool,
    ) bool {
        if (had_target_tier_valid) return false;
        return switch (self) {
            .never => false,
            .missing_embedded_only => !had_embedded_thumb,
            .all_missing => true,
        };
    }
};

/// Freedesktop Shared Thumbnail Cache (`$XDG_CACHE_HOME/thumbnails/`) mode.
pub const ThumbCacheMode = enum {
    /// Read cached thumbnails and write missing thumbnails for all images,
    /// including RAW and JPEG files (pre-warming Dolphin/Yazi caches).
    all,
    /// Read cached thumbnails and only write missing thumbnails when the source
    /// image lacks an embedded EXIF/RAW thumbnail (e.g. PNG, WebP, AVIF, TIFF).
    missing,
    /// Read cached thumbnails only; never write new thumbnails to disk.
    read_only,
    /// Disable reading and writing the Freedesktop thumbnail cache completely.
    off,

    /// Converts this mode into the active `ThumbWritePolicy`, or `null` when
    /// the thumbnail cache is disabled (`.off`).
    pub inline fn toWritePolicy(self: ThumbCacheMode) ?ThumbWritePolicy {
        return switch (self) {
            .off => null,
            .all => .all_missing,
            .missing => .missing_embedded_only,
            .read_only => .never,
        };
    }

    /// Parses a thumbnail cache mode or alias (`read-only`, `readonly`,
    /// `never`, `missing-embedded`, `none`, `disabled`, `false`) into a
    /// `ThumbCacheMode`.
    pub fn parse(val: []const u8) ?ThumbCacheMode {
        if (std.mem.eql(u8, val, "all-missing") or
            std.mem.eql(u8, val, "all_missing"))
        {
            return .all;
        }
        if (std.mem.eql(u8, val, "missing-embedded") or
            std.mem.eql(u8, val, "missing_embedded") or
            std.mem.eql(u8, val, "missing_embedded_only"))
        {
            return .missing;
        }
        if (std.mem.eql(u8, val, "read-only") or
            std.mem.eql(u8, val, "readonly") or
            std.mem.eql(u8, val, "never"))
        {
            return .read_only;
        }
        if (std.mem.eql(u8, val, "none") or
            std.mem.eql(u8, val, "disabled") or
            std.mem.eql(u8, val, "false"))
        {
            return .off;
        }
        return std.meta.stringToEnum(ThumbCacheMode, val);
    }
};

/// Comptime-generated comma-separated list of all valid ThumbCacheMode names
/// via reflection.
pub const thumb_cache_modes_string: []const u8 = blk: {
    var str: []const u8 = "";
    const field_names = @typeInfo(ThumbCacheMode).@"enum".field_names;
    for (field_names, 0..) |name, i| {
        str = if (i > 0) str ++ ", " ++ name else name;
    }
    break :blk str;
};

/// Comptime-generated comma-separated list of valid `ThumbTier` CLI names.
pub const thumb_tiers_string: []const u8 = blk: {
    var str: []const u8 = "";
    for (std.meta.tags(ThumbTier), 0..) |tier, i| {
        const name = tier.dirName();
        str = if (i > 0) str ++ ", " ++ name else name;
    }
    break :blk str;
};

/// Active configuration when Freedesktop thumbnail caching is enabled.
pub const EnabledThumbCacheConfig = struct {
    cache_dir: []const u8,
    write_tier: ThumbTier = .large,
    write_policy: ThumbWritePolicy = .all_missing,
};

/// Tagged union encapsulating platform/user Freedesktop thumbnail cache
/// configuration.
pub const ThumbCacheConfig = union(enum) {
    disabled,
    enabled: EnabledThumbCacheConfig,

    /// Initializes the platform configuration from `environ_map`
    /// (`proc_init.environ_map` provided by `std.process.Init`),
    /// `write_policy_opt`, and `write_tier`:
    /// - Enabled on Linux/FreeBSD using `$XDG_CACHE_HOME/thumbnails` or
    ///   `$HOME/.cache/thumbnails` when `write_policy_opt != null`.
    /// - Disabled when `write_policy_opt == null` or on macOS/Windows.
    pub fn initFromEnviron(
        allocator: std.mem.Allocator,
        environ_map: *const std.process.Environ.Map,
        write_policy_opt: ?ThumbWritePolicy,
        write_tier: ThumbTier,
    ) ThumbCacheConfig {
        if (builtin.os.tag != .linux and builtin.os.tag != .freebsd) {
            return .disabled;
        }
        return initPosixFromEnviron(
            allocator,
            environ_map,
            write_policy_opt,
            write_tier,
        );
    }

    /// Resolves `$XDG_CACHE_HOME/thumbnails` (or `$HOME/.cache/thumbnails` if
    /// `$XDG_CACHE_HOME` is unset or relative) from `environ_map` with
    /// `write_policy_opt` and `write_tier`.
    pub fn initPosixFromEnviron(
        allocator: std.mem.Allocator,
        environ_map: *const std.process.Environ.Map,
        write_policy_opt: ?ThumbWritePolicy,
        write_tier: ThumbTier,
    ) ThumbCacheConfig {
        const policy = write_policy_opt orelse return .disabled;

        if (environ_map.get("XDG_CACHE_HOME")) |xdg| {
            if (xdg.len > 0 and std.Io.Dir.path.isAbsolute(xdg)) {
                if (std.Io.Dir.path.join(
                    allocator,
                    &.{ xdg, "thumbnails" },
                )) |dir| {
                    return .{
                        .enabled = .{
                            .cache_dir = dir,
                            .write_tier = write_tier,
                            .write_policy = policy,
                        },
                    };
                } else |_| {}
            }
        }

        if (environ_map.get("HOME")) |home| {
            if (home.len > 0 and std.Io.Dir.path.isAbsolute(home)) {
                if (std.Io.Dir.path.join(
                    allocator,
                    &.{ home, ".cache", "thumbnails" },
                )) |dir| {
                    return .{
                        .enabled = .{
                            .cache_dir = dir,
                            .write_tier = write_tier,
                            .write_policy = policy,
                        },
                    };
                } else |_| {}
            }
        }

        return .disabled;
    }

    /// Initializes an explicit enabled configuration backed by `dir_path`.
    pub fn initWithDir(
        allocator: std.mem.Allocator,
        dir_path: []const u8,
        write_tier: ThumbTier,
        write_policy: ThumbWritePolicy,
    ) !ThumbCacheConfig {
        const owned = try allocator.dupe(u8, dir_path);
        return .{
            .enabled = .{
                .cache_dir = owned,
                .write_tier = write_tier,
                .write_policy = write_policy,
            },
        };
    }

    /// Releases owned directory path memory and transitions to `.disabled`.
    pub fn deinit(self: *ThumbCacheConfig, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .disabled => {},
            .enabled => |cfg| allocator.free(cfg.cache_dir),
        }
        self.* = undefined;
    }
};

fn isUriUnreserved(b: u8) bool {
    return (b >= 'A' and b <= 'Z') or
        (b >= 'a' and b <= 'z') or
        (b >= '0' and b <= '9') or
        b == '-' or b == '.' or b == '_' or b == '~' or b == '/';
}

fn isPathInsideDir(abs_path: []const u8, dir_path: []const u8) bool {
    const trimmed = std.mem.trimEnd(u8, dir_path, "/");
    if (trimmed.len == 0) return false;
    if (!std.mem.startsWith(u8, abs_path, trimmed)) return false;
    return abs_path.len == trimmed.len or abs_path[trimmed.len] == '/';
}

fn resolveAllowedCanonicalPath(
    io: std.Io,
    path: []const u8,
    cache_dir: []const u8,
    real_buf: *[std.Io.Dir.max_path_bytes]u8,
) ?[]const u8 {
    const real_len = std.Io.Dir.realPathFile(
        std.Io.Dir.cwd(),
        io,
        path,
        real_buf,
    ) catch return null;
    const abs_path = real_buf[0..real_len];

    // Never read or write thumbnails for files inside the thumbnail cache
    // itself or /tmp/.
    if (isPathInsideDir(abs_path, cache_dir) or
        isPathInsideDir(abs_path, "/tmp"))
    {
        return null;
    }
    return abs_path;
}

/// Compact 32-character lowercase hex MD5 digest of a canonical `file:///` URI
/// for read-only Freedesktop thumbnail cache lookups.
pub const ThumbDigest = struct {
    md5_hex: [32]u8,

    /// Streams RFC 3986 percent-encoding of `abs_path` directly into MD5
    /// without allocating a full URI buffer.
    pub fn fromCanonicalPath(abs_path: []const u8) ?ThumbDigest {
        if (abs_path.len == 0 or abs_path[0] != '/') return null;

        var hasher = std.crypto.hash.Md5.init(.{});
        const prefix = "file://";
        hasher.update(prefix);
        var total_len: usize = prefix.len;

        const hex_upper = "0123456789ABCDEF";
        var chunk: [256]u8 = undefined;
        var chunk_pos: usize = 0;

        for (abs_path) |b| {
            if (isUriUnreserved(b)) {
                total_len += 1;
                if (total_len > max_uri_bytes) return null;
                if (chunk_pos + 1 > chunk.len) {
                    hasher.update(chunk[0..chunk_pos]);
                    chunk_pos = 0;
                }
                chunk[chunk_pos] = b;
                chunk_pos += 1;
            } else {
                total_len += 3;
                if (total_len > max_uri_bytes) return null;
                if (chunk_pos + 3 > chunk.len) {
                    hasher.update(chunk[0..chunk_pos]);
                    chunk_pos = 0;
                }
                chunk[chunk_pos] = '%';
                chunk[chunk_pos + 1] = hex_upper[b >> 4];
                chunk[chunk_pos + 2] = hex_upper[b & 0x0F];
                chunk_pos += 3;
            }
        }
        if (chunk_pos > 0) {
            hasher.update(chunk[0..chunk_pos]);
        }

        var digest: [16]u8 = undefined;
        hasher.final(&digest);
        return .{
            .md5_hex = std.fmt.bytesToHex(digest, .lower),
        };
    }

    /// Resolves `path` via `realPathFile`, enforces exclusion rules (skipping
    /// `/tmp/` and files inside `cache_dir`), and returns the 32-byte MD5
    /// digest.
    pub fn fromFilePath(
        io: std.Io,
        path: []const u8,
        cache_dir: []const u8,
    ) ?ThumbDigest {
        var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const abs_path = resolveAllowedCanonicalPath(
            io,
            path,
            cache_dir,
            &real_buf,
        ) orelse return null;
        return fromCanonicalPath(abs_path);
    }
};

/// Canonical `file:///` URI and 32-character lowercase hex MD5 digest key for
/// writing Freedesktop `Thumb::URI` PNG metadata.
pub const ThumbCacheKey = struct {
    uri_buf: [max_uri_bytes]u8,
    uri_len: usize,
    md5_hex: [32]u8,

    /// Returns the formatted `file:///` URI slice.
    pub fn uri(self: *const ThumbCacheKey) []const u8 {
        return self.uri_buf[0..self.uri_len];
    }

    /// Returns the compact 32-byte MD5 digest for cache path formatting.
    pub fn digest(self: *const ThumbCacheKey) ThumbDigest {
        return .{ .md5_hex = self.md5_hex };
    }

    /// Formats an already-canonicalized absolute file path into `self` with
    /// RFC 3986 percent-encoding and computes its MD5 hex digest in place.
    pub fn initFromCanonicalPath(
        self: *ThumbCacheKey,
        abs_path: []const u8,
    ) bool {
        if (abs_path.len == 0 or abs_path[0] != '/') return false;

        const prefix = "file://";
        @memcpy(self.uri_buf[0..prefix.len], prefix);
        var pos: usize = prefix.len;

        const hex_upper = "0123456789ABCDEF";
        for (abs_path) |b| {
            if (isUriUnreserved(b)) {
                if (pos + 1 > self.uri_buf.len) return false;
                self.uri_buf[pos] = b;
                pos += 1;
            } else {
                if (pos + 3 > self.uri_buf.len) return false;
                self.uri_buf[pos] = '%';
                self.uri_buf[pos + 1] = hex_upper[b >> 4];
                self.uri_buf[pos + 2] = hex_upper[b & 0x0F];
                pos += 3;
            }
        }

        var md5: [16]u8 = undefined;
        std.crypto.hash.Md5.hash(self.uri_buf[0..pos], &md5, .{});
        self.uri_len = pos;
        self.md5_hex = std.fmt.bytesToHex(md5, .lower);
        return true;
    }

    /// Resolves `path` via `realPathFile`, enforces exclusion rules (skipping
    /// `/tmp/` and files inside `cache_dir`), and initializes `self` in place.
    pub fn initFromFilePath(
        self: *ThumbCacheKey,
        io: std.Io,
        path: []const u8,
        cache_dir: []const u8,
    ) bool {
        var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const abs_path = resolveAllowedCanonicalPath(
            io,
            path,
            cache_dir,
            &real_buf,
        ) orelse return false;
        return self.initFromCanonicalPath(abs_path);
    }
};

/// Metadata parsed from a cached Freedesktop PNG header (`IHDR` + `tEXt`
/// chunks).
pub const PngThumbMetadata = struct {
    thumb_w: u32,
    thumb_h: u32,
    mtime_sec: ?i64 = null,
    source_dims: ?PositiveDimsU32 = null,
};

/// Parses `IHDR` dimensions and Freedesktop `tEXt` chunks (`Thumb::MTime`,
/// `Thumb::Image::Width`, `Thumb::Image::Height`) from a PNG buffer.
pub fn parsePngThumbnailMetadata(png_bytes: []const u8) ?PngThumbMetadata {
    if (png_bytes.len < ihdr_end_offset) return null;
    if (!std.mem.eql(u8, png_bytes[0..8], png_signature)) return null;

    var thumb_w: u32 = 0;
    var thumb_h: u32 = 0;
    var mtime_sec: ?i64 = null;
    var full_w_opt: ?u32 = null;
    var full_h_opt: ?u32 = null;
    var pos: usize = 8;

    while (pos + 8 <= png_bytes.len) {
        const chunk_len: usize = std.mem.readInt(
            u32,
            png_bytes[pos..][0..4],
            .big,
        );
        const chunk_type = png_bytes[pos + 4 ..][0..4];
        const data_start = pos + 8;

        if (std.mem.eql(u8, chunk_type, "IEND")) {
            break;
        }

        if (data_start +| chunk_len > png_bytes.len) break;
        const payload = png_bytes[data_start .. data_start + chunk_len];

        if (std.mem.eql(u8, chunk_type, "IHDR")) {
            if (payload.len < 8) return null;
            thumb_w = std.mem.readInt(u32, payload[0..4], .big);
            thumb_h = std.mem.readInt(u32, payload[4..8], .big);
        } else if (std.mem.eql(u8, chunk_type, "tEXt")) {
            if (std.mem.findScalar(u8, payload, 0)) |sep_idx| {
                const key = payload[0..sep_idx];
                const val = payload[sep_idx + 1 ..];
                if (std.mem.eql(u8, key, "Thumb::MTime")) {
                    mtime_sec = std.fmt.parseInt(i64, val, 10) catch null;
                } else if (std.mem.eql(u8, key, "Thumb::Image::Width")) {
                    if (std.fmt.parseInt(u32, val, 10)) |w| {
                        if (w > 0) full_w_opt = w;
                    } else |_| {}
                } else if (std.mem.eql(u8, key, "Thumb::Image::Height")) {
                    if (std.fmt.parseInt(u32, val, 10)) |h| {
                        if (h > 0) full_h_opt = h;
                    } else |_| {}
                }
            }
        }

        const next_pos = data_start +| chunk_len +| 4;
        if (next_pos <= pos) break;
        pos = next_pos;
    }

    if (thumb_w == 0 or thumb_h == 0) return null;
    const source_dims: ?PositiveDimsU32 = if (full_w_opt) |fw|
        (if (full_h_opt) |fh|
            .{ .w = fw, .h = fh }
        else
            null)
    else
        null;
    return .{
        .thumb_w = thumb_w,
        .thumb_h = thumb_h,
        .mtime_sec = mtime_sec,
        .source_dims = source_dims,
    };
}

/// Metadata written into Freedesktop PNG `tEXt` chunks.
pub const WriteThumbMetadata = struct {
    uri: []const u8,
    mtime_sec: i64,
    file_size: u64,
    mime_type: []const u8 = "",
    source_dims: ?PositiveDimsU32 = null,
};

fn appendTextChunk(
    list: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    key: []const u8,
    val: []const u8,
) !void {
    const chunk_len = std.math.cast(u32, key.len +| 1 +| val.len) orelse
        return error.ChunkTooLarge;
    var len_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_bytes, chunk_len, .big);
    try list.appendSlice(allocator, &len_bytes);
    try list.appendSlice(allocator, "tEXt");
    try list.appendSlice(allocator, key);
    try list.append(allocator, 0);
    try list.appendSlice(allocator, val);

    var crc = std.hash.Crc32.init();
    crc.update("tEXt");
    crc.update(key);
    crc.update(&.{0});
    crc.update(val);
    var crc_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_bytes, crc.final(), .big);
    try list.appendSlice(allocator, &crc_bytes);
}

/// Splices Freedesktop `tEXt` metadata chunks immediately after the 33-byte
/// `IHDR` header (before `IDAT`) so `libpng` (`png_read_info`), Dolphin, and
/// Yazi recognize them.
pub fn splicePngTextChunks(
    allocator: std.mem.Allocator,
    raw_png: []const u8,
    meta: WriteThumbMetadata,
) ![]u8 {
    if (raw_png.len < ihdr_end_offset or
        !std.mem.eql(u8, raw_png[0..8], png_signature) or
        std.mem.readInt(u32, raw_png[8..12], .big) != 13 or
        !std.mem.eql(u8, raw_png[12..16], "IHDR"))
    {
        return error.InvalidPngHeader;
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, raw_png.len + meta.uri.len + 256);

    // 1. Copy PNG signature + IHDR chunk (first 33 bytes)
    try out.appendSlice(allocator, raw_png[0..ihdr_end_offset]);

    // 2. Insert Freedesktop tEXt chunks prior to IDAT
    try appendTextChunk(&out, allocator, "Software", "peng");
    try appendTextChunk(&out, allocator, "Thumb::URI", meta.uri);

    var num_buf: [64]u8 = undefined;
    const mtime_str = try std.mem.print(&num_buf, "{d}", .{meta.mtime_sec});
    try appendTextChunk(&out, allocator, "Thumb::MTime", mtime_str);

    const size_str = try std.mem.print(&num_buf, "{d}", .{meta.file_size});
    try appendTextChunk(&out, allocator, "Thumb::Size", size_str);

    if (meta.mime_type.len > 0) {
        try appendTextChunk(&out, allocator, "Thumb::Mimetype", meta.mime_type);
    }
    if (meta.source_dims) |px| {
        const w_str = try std.mem.print(&num_buf, "{d}", .{px.w});
        try appendTextChunk(&out, allocator, "Thumb::Image::Width", w_str);
        const h_str = try std.mem.print(&num_buf, "{d}", .{px.h});
        try appendTextChunk(&out, allocator, "Thumb::Image::Height", h_str);
    }

    // 3. Copy remaining chunks (IDAT .. IEND)
    try out.appendSlice(allocator, raw_png[ihdr_end_offset..]);
    return out.toOwnedSlice(allocator);
}

/// Formats the absolute path for a cached thumbnail file within `cache_dir`
/// for the specified `tier` and `md5_hex` digest into `buf`.
pub fn formatTierFilePath(
    buf: *[std.Io.Dir.max_path_bytes]u8,
    cache_dir: []const u8,
    tier: ThumbTier,
    md5_hex: [32]u8,
) ?[]const u8 {
    return std.mem.print(
        buf,
        "{s}/{s}/{s}.png",
        .{ cache_dir, tier.dirName(), md5_hex },
    ) catch null;
}

/// Checks whether the configured target write tier (e.g. `large/<md5>.png`)
/// already exists on disk with a `Thumb::MTime` matching `source_mtime_sec`.
/// Reads at most 2 KB into a stack buffer with zero heap allocations.
pub fn hasValidTargetTierThumbnail(
    io: std.Io,
    cfg: EnabledThumbCacheConfig,
    digest: ThumbDigest,
    source_mtime_sec: i64,
) bool {
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const thumb_path = formatTierFilePath(
        &path_buf,
        cfg.cache_dir,
        cfg.write_tier,
        digest.md5_hex,
    ) orelse return false;

    var file = std.Io.Dir.openFile(
        std.Io.Dir.cwd(),
        io,
        thumb_path,
        .{},
    ) catch return false;
    defer file.close(io);

    var hdr_buf: [2048]u8 = undefined;
    const n = file.readPositional(io, &.{&hdr_buf}, 0) catch return false;
    const meta = parsePngThumbnailMetadata(hdr_buf[0..n]) orelse return false;
    return meta.mtime_sec == source_mtime_sec;
}

/// Cached PNG bytes and metadata read from disk.
pub const CachedThumbBytes = struct {
    png_bytes: []u8,
    tier: ThumbTier,
    source_dims: ?PositiveDimsU32 = null,

    /// Releases the owned PNG memory buffer.
    pub fn deinit(self: CachedThumbBytes, allocator: std.mem.Allocator) void {
        allocator.free(self.png_bytes);
    }
};

fn readTierThumbnailBytes(
    allocator: std.mem.Allocator,
    io: std.Io,
    cache_dir: []const u8,
    tier: ThumbTier,
    digest: ThumbDigest,
    source_mtime_sec: i64,
) ?CachedThumbBytes {
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const thumb_path = formatTierFilePath(
        &path_buf,
        cache_dir,
        tier,
        digest.md5_hex,
    ) orelse return null;

    var file = std.Io.Dir.openFile(
        std.Io.Dir.cwd(),
        io,
        thumb_path,
        .{},
    ) catch return null;
    defer file.close(io);

    const stat = file.stat(io) catch return null;
    if (stat.size < ihdr_end_offset or stat.size > max_cached_png_bytes) {
        return null;
    }
    const size: usize = @intCast(stat.size);

    const bytes = allocator.alloc(u8, size) catch return null;
    errdefer allocator.free(bytes);

    if ((file.readPositionalAll(io, bytes, 0) catch 0) != size) {
        allocator.free(bytes);
        return null;
    }

    const meta = parsePngThumbnailMetadata(bytes) orelse {
        allocator.free(bytes);
        return null;
    };
    if (meta.mtime_sec != source_mtime_sec) {
        allocator.free(bytes);
        return null;
    }

    return .{
        .png_bytes = bytes,
        .tier = tier,
        .source_dims = meta.source_dims,
    };
}

/// Probes cached PNG files across `ThumbTier.read_probe_order` whose bounding
/// box is at least `min_dim` pixels (`0` matches any tier), validates
/// `Thumb::MTime == source_mtime_sec`, and returns the first valid cached
/// thumbnail byte buffer.
pub fn readCachedThumbnailBytes(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: EnabledThumbCacheConfig,
    digest: ThumbDigest,
    source_mtime_sec: i64,
    min_dim: u32,
) ?CachedThumbBytes {
    for (ThumbTier.read_probe_order) |tier| {
        if (@as(u32, @intCast(tier.maxDim())) < min_dim) continue;
        if (readTierThumbnailBytes(
            allocator,
            io,
            cfg.cache_dir,
            tier,
            digest,
            source_mtime_sec,
        )) |cached| {
            return cached;
        }
    }
    return null;
}

/// Slices `tEXt` chunks into `raw_png` and atomically writes
/// `<cache_dir>/<tier>/<md5>.png` with `0o700` directory and `0o600` file
/// permissions.
pub fn writeCachedThumbnailBytes(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: EnabledThumbCacheConfig,
    digest: ThumbDigest,
    raw_png: []const u8,
    meta: WriteThumbMetadata,
) !void {
    const spliced_png = try splicePngTextChunks(allocator, raw_png, meta);
    defer allocator.free(spliced_png);

    const dir_perms: std.Io.File.Permissions =
        if (std.Io.File.Permissions.has_executable_bit)
            .fromMode(0o700)
        else
            .default_dir;
    const file_perms: std.Io.File.Permissions =
        if (std.Io.File.Permissions.has_executable_bit)
            .fromMode(0o600)
        else
            .default_file;

    var tier_dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tier_dir_path = try std.mem.print(
        &tier_dir_buf,
        "{s}/{s}",
        .{ cfg.cache_dir, cfg.write_tier.dirName() },
    );
    var tier_dir = try std.Io.Dir.cwd().createDirPathOpen(io, tier_dir_path, .{
        .permissions = dir_perms,
    });
    defer tier_dir.close(io);

    var filename_buf: [32 + 4]u8 = undefined;
    const filename = try std.mem.print(
        &filename_buf,
        "{s}.png",
        .{digest.md5_hex},
    );

    var atomic_file = try tier_dir.createFileAtomic(io, filename, .{
        .permissions = file_perms,
        .replace = true,
    });
    defer atomic_file.deinit(io);

    try atomic_file.file.writeStreamingAll(io, spliced_png);
    try atomic_file.replace(io);
}

/// Encoded thumbnail PNG payload and decoded pixel dimensions.
pub const EncodedThumbPng = struct {
    png_bytes: []u8,
    decoded_dims: ?PositiveDimsU32 = null,
};

/// Function pointer type for decoding raw source image bytes and encoding
/// an aspect-scaled, oriented thumbnail PNG.
pub const EncodeThumbPngFn = *const fn (
    allocator: std.mem.Allocator,
    source_bytes: []const u8,
    tier: ThumbTier,
    orientation: Orientation,
) ?EncodedThumbPng;

/// Result of attempting to pre-cache a single image file's Freedesktop
/// thumbnail.
pub const PrecacheOutcome = enum {
    written,
    already_valid,
    skipped,
    failed,
    canceled,
};

/// Aggregated statistics from a batch thumbnail pre-caching run.
pub const PrecacheStats = struct {
    total_files: usize = 0,
    written: usize = 0,
    already_valid: usize = 0,
    skipped: usize = 0,
    failed: usize = 0,
};

/// Cooperative cancellation state for thumbnail pre-caching operations.
pub const PrecacheCancel = struct {
    exiting: ?*const std.atomic.Value(bool) = null,
    generation: usize = 0,
    current_generation: ?*const std.atomic.Value(usize) = null,

    /// Returns true if cancellation has been requested.
    pub inline fn isCanceled(self: PrecacheCancel) bool {
        if (self.exiting) |ex| {
            if (ex.load(.acquire)) return true;
        }
        if (self.current_generation) |cur| {
            if (cur.load(.acquire) != self.generation) return true;
        }
        return false;
    }
};

fn encodeEmbeddedRangePng(
    allocator: std.mem.Allocator,
    file: std.Io.File,
    io: std.Io,
    cancel: PrecacheCancel,
    header_slice: []const u8,
    file_size: u64,
    loc: probe.ThumbnailLocation,
    tier: ThumbTier,
    orientation: Orientation,
    encode_fn: EncodeThumbPngFn,
) error{Canceled}!?EncodedThumbPng {
    if (cancel.isCanceled()) return error.Canceled;
    var loc_bytes = (readLocationBytes(
        allocator,
        file,
        io,
        cancel,
        header_slice,
        file_size,
        loc,
        null,
    ) catch |err| {
        if (err == error.Canceled or cancel.isCanceled()) {
            return error.Canceled;
        }
        return null;
    }) orelse {
        if (cancel.isCanceled()) return error.Canceled;
        return null;
    };
    defer loc_bytes.deinit(allocator);
    if (cancel.isCanceled()) return error.Canceled;
    const res = encode_fn(
        allocator,
        loc_bytes.slice(),
        tier,
        orientation,
    );
    if (cancel.isCanceled()) {
        if (res) |enc| allocator.free(enc.png_bytes);
        return error.Canceled;
    }
    return res;
}

fn writePrecachedThumb(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: EnabledThumbCacheConfig,
    abs_path: []const u8,
    digest: ThumbDigest,
    png_bytes: []const u8,
    mtime_sec: i64,
    file_size: u64,
    mime_type: []const u8,
    source_dims: ?PositiveDimsU32,
) PrecacheOutcome {
    var key: ThumbCacheKey = undefined;
    if (!key.initFromCanonicalPath(abs_path)) return .failed;
    writeCachedThumbnailBytes(
        allocator,
        io,
        cfg,
        digest,
        png_bytes,
        .{
            .uri = key.uri(),
            .mtime_sec = mtime_sec,
            .file_size = file_size,
            .mime_type = mime_type,
            .source_dims = source_dims,
        },
    ) catch return .failed;
    return .written;
}

/// Checks whether `path` already has an up-to-date Freedesktop thumbnail in
/// `cfg.cache_dir`, and if missing or stale, extracts an embedded preview (for
/// RAW files) or reads the image and atomically writes the PNG thumbnail.
pub fn precacheFileThumbnail(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: EnabledThumbCacheConfig,
    path: []const u8,
    cancel: PrecacheCancel,
    encode_fn: EncodeThumbPngFn,
) PrecacheOutcome {
    if (cancel.isCanceled()) return .canceled;
    if (cfg.write_policy == .never) return .skipped;

    var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const abs_path = resolveAllowedCanonicalPath(
        io,
        path,
        cfg.cache_dir,
        &real_buf,
    ) orelse return .skipped;
    const digest = ThumbDigest.fromCanonicalPath(abs_path) orelse
        return .skipped;

    const s = std.Io.Dir.statFile(std.Io.Dir.cwd(), io, path, .{}) catch |err| {
        if (err == error.Canceled or cancel.isCanceled()) {
            return .canceled;
        }
        return .failed;
    };
    const file_size: u64 = s.size;
    if (file_size == 0) return .failed;
    const mtime_sec = s.mtime.toSeconds();

    if (hasValidTargetTierThumbnail(io, cfg, digest, mtime_sec)) {
        return .already_valid;
    }

    var file = std.Io.Dir.openFile(
        std.Io.Dir.cwd(),
        io,
        path,
        .{},
    ) catch |err| {
        if (err == error.Canceled or cancel.isCanceled()) {
            return .canceled;
        }
        return .failed;
    };
    defer file.close(io);

    const header_target: usize =
        @intCast(@min(file_size, header_probe_limit));
    const header_buf = allocator.alloc(u8, header_target) catch return .failed;
    defer allocator.free(header_buf);
    const header_n = readRangePositional(
        file,
        io,
        cancel,
        header_buf,
        0,
    ) catch |err| {
        if (err == error.Canceled or cancel.isCanceled()) {
            return .canceled;
        }
        return .failed;
    };
    if (header_n == 0) return .failed;
    const header_slice = header_buf[0..header_n];

    const fmt = probe.ImageFormat.detect(header_slice, path);
    const mime_type = fmt.mimeType();

    if (fmt.isRaw()) {
        const raw_probe = probe.probeRawFileHeader(
            io,
            &file,
            file_size,
            header_slice,
            mime_type,
        );
        if (cancel.isCanceled()) return .canceled;

        const prev_loc_opt = raw_probe.preview;
        const med_loc_opt = raw_probe.medium;
        const thumb_loc_opt = raw_probe.thumbnail;
        const raw_sensor_dims = raw_probe.sensor_dims;
        const orientation = raw_probe.orientation;

        const had_embedded_thumb = (thumb_loc_opt != null) or
            (med_loc_opt != null);
        if (!cfg.write_policy.shouldWrite(had_embedded_thumb, false)) {
            return .skipped;
        }

        const candidates = [_]?probe.ThumbnailLocation{
            med_loc_opt,
            prev_loc_opt,
            thumb_loc_opt,
        };
        var encoded_thumb: ?EncodedThumbPng = null;
        for (candidates) |cand_opt| {
            const loc = cand_opt orelse continue;
            const res_opt = encodeEmbeddedRangePng(
                allocator,
                file,
                io,
                cancel,
                header_slice,
                file_size,
                loc,
                cfg.write_tier,
                orientation,
                encode_fn,
            ) catch return .canceled;
            if (res_opt) |enc| {
                encoded_thumb = enc;
                break;
            }
        }
        const encoded = encoded_thumb orelse return .failed;
        defer allocator.free(encoded.png_bytes);

        if (cancel.isCanceled()) return .canceled;

        const source_dims = (if (raw_sensor_dims) |d|
            d.toPositiveU32()
        else
            null) orelse encoded.decoded_dims;

        return writePrecachedThumb(
            allocator,
            io,
            cfg,
            abs_path,
            digest,
            encoded.png_bytes,
            mtime_sec,
            file_size,
            mime_type,
            source_dims,
        );
    }

    const orientation = probe.parseExifOrientation(header_slice) orelse .normal;
    const full_dims = probe.parseImageDimensions(header_slice, mime_type);
    const had_embedded_thumb = probe.extractValidJpegThumbnailLocation(
        header_slice,
        mime_type,
        file_size,
        512 * 1024,
    ) != null;

    if (!cfg.write_policy.shouldWrite(had_embedded_thumb, false)) {
        return .skipped;
    }

    var full_bytes = readFileBytesWithHeader(
        allocator,
        file,
        io,
        cancel,
        header_slice,
        file_size,
        max_precache_file_bytes,
    ) catch |err| {
        if (err == error.FileTooLarge) return .skipped;
        if (err == error.Canceled or cancel.isCanceled()) return .canceled;
        return .failed;
    };
    defer full_bytes.deinit(allocator);

    if (cancel.isCanceled()) return .canceled;

    const encoded = encode_fn(
        allocator,
        full_bytes.slice(),
        cfg.write_tier,
        orientation,
    ) orelse return .failed;
    defer allocator.free(encoded.png_bytes);

    if (cancel.isCanceled()) return .canceled;

    const source_dims = (if (full_dims) |d|
        d.toPositiveU32()
    else
        null) orelse encoded.decoded_dims;

    return writePrecachedThumb(
        allocator,
        io,
        cfg,
        abs_path,
        digest,
        encoded.png_bytes,
        mtime_sec,
        file_size,
        mime_type,
        source_dims,
    );
}

const ParallelPrecacheContext = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: EnabledThumbCacheConfig,
    paths: []const []const u8,
    cancel: PrecacheCancel,
    encode_fn: EncodeThumbPngFn,
    next_idx: std.atomic.Value(usize) = .init(0),
    written: std.atomic.Value(usize) = .init(0),
    already_valid: std.atomic.Value(usize) = .init(0),
    skipped: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(usize) = .init(0),

    fn workerTask(self: *ParallelPrecacheContext) void {
        var scratch_arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer scratch_arena.deinit();

        while (!self.cancel.isCanceled()) {
            defer _ = scratch_arena.reset(.{
                .retain_with_limit = 4 * 1024 * 1024,
            });
            const idx = self.next_idx.fetchAdd(1, .monotonic);
            if (idx >= self.paths.len) break;

            switch (precacheFileThumbnail(
                scratch_arena.allocator(),
                self.io,
                self.cfg,
                self.paths[idx],
                self.cancel,
                self.encode_fn,
            )) {
                .written => _ = self.written.fetchAdd(1, .monotonic),
                .already_valid => _ = self.already_valid.fetchAdd(
                    1,
                    .monotonic,
                ),
                .skipped => _ = self.skipped.fetchAdd(1, .monotonic),
                .failed => _ = self.failed.fetchAdd(1, .monotonic),
                .canceled => break,
            }
        }
    }
};

/// Pre-caches Freedesktop thumbnails for `paths` in parallel across up to
/// `max_workers` concurrent worker tasks using `std.Io.Group`.
pub fn precachePathsParallel(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: EnabledThumbCacheConfig,
    paths: []const []const u8,
    max_workers: usize,
    cancel: PrecacheCancel,
    encode_fn: EncodeThumbPngFn,
) PrecacheStats {
    if (paths.len == 0) return .{};

    var ctx: ParallelPrecacheContext = .{
        .allocator = allocator,
        .io = io,
        .cfg = cfg,
        .paths = paths,
        .cancel = cancel,
        .encode_fn = encode_fn,
    };

    const worker_count = @max(1, @min(paths.len, max_workers));
    if (worker_count == 1) {
        ctx.workerTask();
    } else {
        var group: std.Io.Group = .init;
        for (0..worker_count) |_| {
            group.async(io, ParallelPrecacheContext.workerTask, .{&ctx});
        }
        group.await(io) catch |err| {
            std.log.warn(
                "Thumbnail precache worker group wait failed: {}",
                .{err},
            );
        };
    }

    return .{
        .total_files = paths.len,
        .written = ctx.written.load(.acquire),
        .already_valid = ctx.already_valid.load(.acquire),
        .skipped = ctx.skipped.load(.acquire),
        .failed = ctx.failed.load(.acquire),
    };
}

fn collectPrecacheDirInner(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    recursive: bool,
    out_paths: *std.ArrayList([]const u8),
) !void {
    var dir = std.Io.Dir.openDir(
        std.Io.Dir.cwd(),
        io,
        dir_path,
        .{ .iterate = true },
    ) catch |err| {
        std.log.warn(
            "collectPrecacheFiles: openDir failed for '{s}': {}",
            .{ dir_path, err },
        );
        return;
    };
    defer dir.close(io);

    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        const kind = resolveEntryKind(dir, io, entry) orelse continue;
        if (kind == .file) {
            if (isImageFile(entry.name)) {
                const full = try std.Io.Dir.path.join(
                    allocator,
                    &.{ dir_path, entry.name },
                );
                errdefer allocator.free(full);
                try out_paths.append(allocator, full);
            }
        } else if (recursive and kind == .directory) {
            if (std.mem.startsWith(u8, entry.name, ".")) continue;
            var sub_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            var sub_sfa: std.heap.BufferFirstAllocator = .init(
                &sub_buf,
                allocator,
            );
            const sub_alloc = sub_sfa.allocator();
            const sub_path = try std.Io.Dir.path.join(
                sub_alloc,
                &.{ dir_path, entry.name },
            );
            defer sub_alloc.free(sub_path);
            try collectPrecacheDirInner(
                allocator,
                io,
                sub_path,
                true,
                out_paths,
            );
        }
    }
}

/// Discovers supported image files in `target_path` (either a single file or a
/// directory, optionally traversing non-hidden subdirectories when `recursive`
/// is true) and appends path slices allocated with `allocator` (typically an
/// `ArenaAllocator`) to `out_paths` in sorted order.
pub fn collectPrecacheFiles(
    allocator: std.mem.Allocator,
    io: std.Io,
    target_path: []const u8,
    recursive: bool,
    out_paths: *std.ArrayList([]const u8),
) !void {
    const start_len = out_paths.items.len;
    errdefer {
        for (out_paths.items[start_len..]) |p| allocator.free(p);
        out_paths.shrinkRetainingCapacity(start_len);
    }

    const stat = try std.Io.Dir.statFile(
        std.Io.Dir.cwd(),
        io,
        target_path,
        .{},
    );
    if (stat.kind == .file) {
        if (isImageFile(target_path)) {
            const dup = try allocator.dupe(u8, target_path);
            errdefer allocator.free(dup);
            try out_paths.append(allocator, dup);
        }
        return;
    }

    if (stat.kind == .directory) {
        try collectPrecacheDirInner(
            allocator,
            io,
            target_path,
            recursive,
            out_paths,
        );
        std.mem.sort([]const u8, out_paths.items[start_len..], {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.ascii.lessThanIgnoreCase(a, b);
            }
        }.lessThan);
    }
}

test "ThumbCacheKey and ThumbDigest RFC 3986 URI encoding and MD5" {
    {
        const path =
            "/home/pope/Pictures/Dane/20200130-Dane Halo Boudoir-0026.RAF";
        var key: ThumbCacheKey = undefined;
        try std.testing.expect(key.initFromCanonicalPath(path));

        const expected_uri =
            "file:///home/pope/Pictures/Dane/" ++
            "20200130-Dane%20Halo%20Boudoir-0026.RAF";
        try std.testing.expectEqualStrings(expected_uri, key.uri());
        try std.testing.expectEqualStrings(
            "471d74bb412f63823a18d8ea393ef5c2",
            &key.md5_hex,
        );
        const digest = ThumbDigest.fromCanonicalPath(path).?;
        try std.testing.expectEqualStrings(&key.md5_hex, &digest.md5_hex);
    }

    {
        const path = "/photos/café+resumé [2024].jpg";
        var key: ThumbCacheKey = undefined;
        try std.testing.expect(key.initFromCanonicalPath(path));

        const expected_uri =
            "file:///photos/caf%C3%A9%2Bresum%C3%A9%20%5B2024%5D.jpg";
        try std.testing.expectEqualStrings(expected_uri, key.uri());
        try std.testing.expectEqualStrings(
            "583eeb77cb22f2517919b3aea3630d2e",
            &key.md5_hex,
        );
        const digest = ThumbDigest.fromCanonicalPath(path).?;
        try std.testing.expectEqualStrings(&key.md5_hex, &digest.md5_hex);
    }

    // Long path with percent-encoding exercises streaming MD5 chunk flushes.
    {
        var long_path: [400]u8 = undefined;
        long_path[0] = '/';
        for (long_path[1..], 0..) |*c, idx| {
            c.* = if (idx % 5 == 0) ' ' else 'a';
        }
        var key: ThumbCacheKey = undefined;
        try std.testing.expect(key.initFromCanonicalPath(&long_path));
        const digest = ThumbDigest.fromCanonicalPath(&long_path).?;
        try std.testing.expectEqualStrings(&key.md5_hex, &digest.md5_hex);
        try std.testing.expectEqual(@as(usize, 32), @sizeOf(ThumbDigest));
    }

    // Empty, relative, and oversized paths must be rejected identically.
    {
        var key: ThumbCacheKey = undefined;
        try std.testing.expect(!key.initFromCanonicalPath(""));
        try std.testing.expect(ThumbDigest.fromCanonicalPath("") == null);
        try std.testing.expect(!key.initFromCanonicalPath("rel/path.jpg"));
        try std.testing.expect(
            ThumbDigest.fromCanonicalPath("rel/path.jpg") == null,
        );

        var oversized: [max_uri_bytes]u8 = @splat('a');
        oversized[0] = '/';
        try std.testing.expect(!key.initFromCanonicalPath(&oversized));
        try std.testing.expect(
            ThumbDigest.fromCanonicalPath(&oversized) == null,
        );
    }
}

test "ThumbCacheConfig.initPosixFromEnviron resolves XDG_CACHE_HOME and HOME" {
    const allocator = std.testing.allocator;

    // 1. XDG_CACHE_HOME set to absolute path takes precedence
    {
        var env = std.process.Environ.Map.init(allocator);
        defer env.deinit();
        try env.put("XDG_CACHE_HOME", "/custom/xdg_cache");
        try env.put("HOME", "/home/tester");

        var cfg = ThumbCacheConfig.initPosixFromEnviron(
            allocator,
            &env,
            .all_missing,
            .normal,
        );
        defer cfg.deinit(allocator);
        try std.testing.expect(cfg == .enabled);
        const exp_xdg = try std.Io.Dir.path.join(
            allocator,
            &.{ "/custom/xdg_cache", "thumbnails" },
        );
        defer allocator.free(exp_xdg);
        try std.testing.expectEqualStrings(exp_xdg, cfg.enabled.cache_dir);
        try std.testing.expectEqual(ThumbTier.normal, cfg.enabled.write_tier);
        try std.testing.expectEqual(
            ThumbWritePolicy.all_missing,
            cfg.enabled.write_policy,
        );
    }

    // 2. Relative XDG_CACHE_HOME is ignored per XDG Base Directory
    //    Specification, falling back to $HOME/.cache/thumbnails
    {
        var env = std.process.Environ.Map.init(allocator);
        defer env.deinit();
        try env.put("XDG_CACHE_HOME", "relative/cache");
        try env.put("HOME", "/home/tester");

        var cfg = ThumbCacheConfig.initPosixFromEnviron(
            allocator,
            &env,
            .missing_embedded_only,
            .large,
        );
        defer cfg.deinit(allocator);
        try std.testing.expect(cfg == .enabled);
        const exp_home = try std.Io.Dir.path.join(
            allocator,
            &.{ "/home/tester", ".cache", "thumbnails" },
        );
        defer allocator.free(exp_home);
        try std.testing.expectEqualStrings(exp_home, cfg.enabled.cache_dir);
        try std.testing.expectEqual(
            ThumbWritePolicy.missing_embedded_only,
            cfg.enabled.write_policy,
        );
    }

    // 3. Empty environment or null policy returns .disabled
    {
        var env = std.process.Environ.Map.init(allocator);
        defer env.deinit();

        var cfg = ThumbCacheConfig.initPosixFromEnviron(
            allocator,
            &env,
            .all_missing,
            .large,
        );
        defer cfg.deinit(allocator);
        try std.testing.expect(cfg == .disabled);

        try env.put("HOME", "/home/tester");
        var off_cfg = ThumbCacheConfig.initPosixFromEnviron(
            allocator,
            &env,
            null,
            .large,
        );
        defer off_cfg.deinit(allocator);
        try std.testing.expect(off_cfg == .disabled);
    }
}

test "ThumbTier.fromDpiScale and ThumbTier.parse map scales and names" {
    try std.testing.expectEqual(ThumbTier.normal, ThumbTier.fromDpiScale(1.0));
    try std.testing.expectEqual(ThumbTier.normal, ThumbTier.fromDpiScale(0.75));
    try std.testing.expectEqual(ThumbTier.large, ThumbTier.fromDpiScale(1.25));
    try std.testing.expectEqual(ThumbTier.large, ThumbTier.fromDpiScale(1.5));
    try std.testing.expectEqual(ThumbTier.large, ThumbTier.fromDpiScale(2.0));
    try std.testing.expectEqual(ThumbTier.x_large, ThumbTier.fromDpiScale(2.5));
    try std.testing.expectEqual(ThumbTier.x_large, ThumbTier.fromDpiScale(3.0));
    try std.testing.expectEqual(ThumbTier.normal, ThumbTier.fromDpiScale(0.0));
    try std.testing.expectEqual(
        ThumbTier.normal,
        ThumbTier.fromDpiScale(std.math.nan(f32)),
    );

    try std.testing.expectEqual(ThumbTier.normal, ThumbTier.parse("normal").?);
    try std.testing.expectEqual(ThumbTier.normal, ThumbTier.parse("128").?);
    try std.testing.expectEqual(ThumbTier.large, ThumbTier.parse("large").?);
    try std.testing.expectEqual(ThumbTier.large, ThumbTier.parse("256").?);
    try std.testing.expectEqual(
        ThumbTier.x_large,
        ThumbTier.parse("x-large").?,
    );
    try std.testing.expectEqual(ThumbTier.x_large, ThumbTier.parse("512").?);
    try std.testing.expectEqual(
        ThumbTier.xx_large,
        ThumbTier.parse("xx-large").?,
    );
    try std.testing.expectEqual(ThumbTier.xx_large, ThumbTier.parse("1024").?);
    try std.testing.expect(ThumbTier.parse("bogus") == null);
}

test "collectPrecacheFiles respects flat vs recursive directory traversal" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "nested");
    try tmp.dir.createDirPath(io, ".hidden");
    {
        var f1 = try tmp.dir.createFile(io, "a.jpg", .{});
        f1.close(io);
        var f2 = try tmp.dir.createFile(io, "nested/b.png", .{});
        f2.close(io);
        var f3 = try tmp.dir.createFile(io, ".hidden/c.png", .{});
        f3.close(io);
        var f4 = try tmp.dir.createFile(io, "notes.txt", .{});
        f4.close(io);
    }

    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_path = try std.mem.print(
        &root_buf,
        ".zig-cache/tmp/{s}",
        .{tmp.sub_path},
    );

    // Flat scan finds only a.jpg
    {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        var flat_paths: std.ArrayList([]const u8) = .empty;
        try collectPrecacheFiles(
            arena.allocator(),
            io,
            root_path,
            false,
            &flat_paths,
        );
        try std.testing.expectEqual(@as(usize, 1), flat_paths.items.len);
        try std.testing.expect(
            std.mem.endsWith(u8, flat_paths.items[0], "a.jpg"),
        );
    }

    // Recursive scan finds a.jpg and nested/b.png (ignoring .hidden and .txt)
    {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        var rec_paths: std.ArrayList([]const u8) = .empty;
        try collectPrecacheFiles(
            arena.allocator(),
            io,
            root_path,
            true,
            &rec_paths,
        );
        try std.testing.expectEqual(@as(usize, 2), rec_paths.items.len);
        try std.testing.expect(
            std.mem.endsWith(u8, rec_paths.items[0], "a.jpg"),
        );
        const nested_suffix = if (builtin.os.tag == .windows)
            "nested\\b.png"
        else
            "nested/b.png";
        try std.testing.expect(
            std.mem.endsWith(u8, rec_paths.items[1], nested_suffix),
        );
    }
}

test "splicePngTextChunks and parsePngThumbnailMetadata roundtrip before IDAT" {
    const allocator = std.testing.allocator;

    // Minimal valid PNG: 8B sig + 25B IHDR + 12B IDAT + 12B IEND
    var fake_png: [8 + 25 + 12 + 12]u8 = undefined;
    @memcpy(fake_png[0..8], png_signature);

    // IHDR chunk
    std.mem.writeInt(u32, fake_png[8..12], 13, .big);
    @memcpy(fake_png[12..16], "IHDR");
    std.mem.writeInt(u32, fake_png[16..20], 64, .big); // w = 64
    std.mem.writeInt(u32, fake_png[20..24], 32, .big); // h = 32
    fake_png[24] = 8; // bit depth
    fake_png[25] = 6; // color type RGBA
    fake_png[26] = 0; // compression
    fake_png[27] = 0; // filter
    fake_png[28] = 0; // interlace
    var ihdr_crc = std.hash.Crc32.init();
    ihdr_crc.update(fake_png[12..29]);
    std.mem.writeInt(u32, fake_png[29..33], ihdr_crc.final(), .big);

    // IDAT chunk
    std.mem.writeInt(u32, fake_png[33..37], 0, .big);
    @memcpy(fake_png[37..41], "IDAT");
    var idat_crc = std.hash.Crc32.init();
    idat_crc.update(fake_png[37..41]);
    std.mem.writeInt(u32, fake_png[41..45], idat_crc.final(), .big);

    // IEND chunk
    std.mem.writeInt(u32, fake_png[45..49], 0, .big);
    @memcpy(fake_png[49..53], "IEND");
    var iend_crc = std.hash.Crc32.init();
    iend_crc.update(fake_png[49..53]);
    std.mem.writeInt(u32, fake_png[53..57], iend_crc.final(), .big);

    const meta: WriteThumbMetadata = .{
        .uri = "file:///photos/sample.jpg",
        .mtime_sec = 1712345678,
        .file_size = 1048576,
        .mime_type = "image/jpeg",
        .source_dims = .{ .w = 1920, .h = 1080 },
    };

    const spliced = try splicePngTextChunks(allocator, &fake_png, meta);
    defer allocator.free(spliced);

    try std.testing.expect(spliced.len > fake_png.len);
    try std.testing.expectEqualStrings(png_signature, spliced[0..8]);
    try std.testing.expectEqualStrings("IHDR", spliced[12..16]);

    // Walk every PNG chunk to verify CRC-32s, tEXt-before-IDAT ordering,
    // required Freedesktop metadata keys, and intact IDAT/IEND tail.
    var pos: usize = 8;
    var saw_idat = false;
    var saw_iend = false;
    var saw_software = false;
    var saw_uri = false;
    var saw_mtime = false;
    var saw_size = false;
    var saw_mime = false;
    while (pos + 12 <= spliced.len) {
        const chunk_len = std.mem.readInt(u32, spliced[pos..][0..4], .big);
        const chunk_type = spliced[pos + 4 ..][0..4];
        const data_start = pos + 8;
        const data_end = data_start + chunk_len;
        const crc_stored = std.mem.readInt(
            u32,
            spliced[data_end..][0..4],
            .big,
        );
        var crc_calc = std.hash.Crc32.init();
        crc_calc.update(spliced[pos + 4 .. data_end]);
        try std.testing.expectEqual(crc_calc.final(), crc_stored);

        if (std.mem.eql(u8, chunk_type, "tEXt")) {
            try std.testing.expect(!saw_idat);
            const payload = spliced[data_start..data_end];
            const nul = std.mem.findScalar(u8, payload, 0).?;
            const key = payload[0..nul];
            const val = payload[nul + 1 ..];
            if (std.mem.eql(u8, key, "Software")) {
                saw_software = val.len > 0;
            } else if (std.mem.eql(u8, key, "Thumb::URI")) {
                try std.testing.expectEqualStrings(meta.uri, val);
                saw_uri = true;
            } else if (std.mem.eql(u8, key, "Thumb::MTime")) {
                try std.testing.expectEqualStrings("1712345678", val);
                saw_mtime = true;
            } else if (std.mem.eql(u8, key, "Thumb::Size")) {
                try std.testing.expectEqualStrings("1048576", val);
                saw_size = true;
            } else if (std.mem.eql(u8, key, "Thumb::Mimetype")) {
                try std.testing.expectEqualStrings("image/jpeg", val);
                saw_mime = true;
            }
        } else if (std.mem.eql(u8, chunk_type, "IDAT")) {
            saw_idat = true;
        } else if (std.mem.eql(u8, chunk_type, "IEND")) {
            saw_iend = true;
        }
        pos = data_end + 4;
    }
    try std.testing.expectEqual(spliced.len, pos);
    try std.testing.expect(saw_software and saw_uri and saw_mtime);
    try std.testing.expect(saw_size and saw_mime and saw_idat and saw_iend);

    const parsed = parsePngThumbnailMetadata(spliced) orelse
        return error.MetadataNotFound;

    try std.testing.expectEqual(@as(u32, 64), parsed.thumb_w);
    try std.testing.expectEqual(@as(u32, 32), parsed.thumb_h);
    try std.testing.expectEqual(@as(?i64, 1712345678), parsed.mtime_sec);
    try std.testing.expect(parsed.source_dims != null);
    try std.testing.expectEqual(@as(u32, 1920), parsed.source_dims.?.w);
    try std.testing.expectEqual(@as(u32, 1080), parsed.source_dims.?.h);

    const invalid_res = splicePngTextChunks(allocator, "not_png_bytes", meta);
    try std.testing.expectError(error.InvalidPngHeader, invalid_res);
}

test "writeCachedThumbnailBytes and hasValidTargetTierThumbnail roundtrip" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var cache_dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const rel_cache_dir = try std.mem.print(
        &cache_dir_buf,
        ".zig-cache/tmp/{s}/thumbnails",
        .{tmp.sub_path},
    );
    try std.Io.Dir.createDirPath(std.Io.Dir.cwd(), io, rel_cache_dir);

    var real_cache_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const real_cache_len = try std.Io.Dir.realPathFile(
        std.Io.Dir.cwd(),
        io,
        rel_cache_dir,
        &real_cache_buf,
    );
    const abs_cache_dir = real_cache_buf[0..real_cache_len];

    var cfg = try ThumbCacheConfig.initWithDir(
        allocator,
        abs_cache_dir,
        .large,
        .all_missing,
    );
    defer cfg.deinit(allocator);
    const enabled_cfg = cfg.enabled;

    var key: ThumbCacheKey = undefined;
    try std.testing.expect(key.initFromCanonicalPath("/photos/test_img.jpg"));
    const digest = key.digest();
    const mtime_sec: i64 = 1729800000;

    try std.testing.expect(
        !hasValidTargetTierThumbnail(io, enabled_cfg, digest, mtime_sec),
    );

    var fake_png: [8 + 25 + 12 + 12]u8 = undefined;
    @memcpy(fake_png[0..8], png_signature);
    std.mem.writeInt(u32, fake_png[8..12], 13, .big);
    @memcpy(fake_png[12..16], "IHDR");
    std.mem.writeInt(u32, fake_png[16..20], 128, .big);
    std.mem.writeInt(u32, fake_png[20..24], 128, .big);
    fake_png[24] = 8;
    fake_png[25] = 6;
    fake_png[26] = 0;
    fake_png[27] = 0;
    fake_png[28] = 0;
    var ihdr_crc = std.hash.Crc32.init();
    ihdr_crc.update(fake_png[12..29]);
    std.mem.writeInt(u32, fake_png[29..33], ihdr_crc.final(), .big);
    std.mem.writeInt(u32, fake_png[33..37], 0, .big);
    @memcpy(fake_png[37..41], "IDAT");
    var idat_crc = std.hash.Crc32.init();
    idat_crc.update(fake_png[37..41]);
    std.mem.writeInt(u32, fake_png[41..45], idat_crc.final(), .big);
    std.mem.writeInt(u32, fake_png[45..49], 0, .big);
    @memcpy(fake_png[49..53], "IEND");
    var iend_crc = std.hash.Crc32.init();
    iend_crc.update(fake_png[49..53]);
    std.mem.writeInt(u32, fake_png[53..57], iend_crc.final(), .big);

    try writeCachedThumbnailBytes(
        allocator,
        io,
        enabled_cfg,
        digest,
        &fake_png,
        .{
            .uri = key.uri(),
            .mtime_sec = mtime_sec,
            .file_size = 54321,
            .mime_type = "image/jpeg",
            .source_dims = .{ .w = 800, .h = 600 },
        },
    );

    try std.testing.expect(
        hasValidTargetTierThumbnail(io, enabled_cfg, digest, mtime_sec),
    );
    try std.testing.expect(
        !hasValidTargetTierThumbnail(io, enabled_cfg, digest, mtime_sec + 1),
    );

    // Also test readCachedThumbnailBytes (with min_dim filtering)
    const read_bytes = readCachedThumbnailBytes(
        allocator,
        io,
        enabled_cfg,
        digest,
        mtime_sec,
        0,
    ) orelse return error.ReadTierFailed;
    defer read_bytes.deinit(allocator);

    try std.testing.expectEqual(ThumbTier.large, read_bytes.tier);
    try std.testing.expect(read_bytes.source_dims != null);
    try std.testing.expectEqual(@as(u32, 800), read_bytes.source_dims.?.w);
    try std.testing.expectEqual(@as(u32, 600), read_bytes.source_dims.?.h);

    // min_dim <= 256 still matches .large; min_dim > 256 skips .large
    const read_256 = readCachedThumbnailBytes(
        allocator,
        io,
        enabled_cfg,
        digest,
        mtime_sec,
        256,
    ) orelse return error.ReadTierFailed;
    defer read_256.deinit(allocator);
    try std.testing.expectEqual(ThumbTier.large, read_256.tier);

    try std.testing.expect(
        readCachedThumbnailBytes(
            allocator,
            io,
            enabled_cfg,
            digest,
            mtime_sec,
            512,
        ) == null,
    );

    // Mismatched mtime must return null
    try std.testing.expect(
        readCachedThumbnailBytes(
            allocator,
            io,
            enabled_cfg,
            digest,
            mtime_sec + 1,
            0,
        ) == null,
    );
}

test "ThumbCacheMode.parse, toWritePolicy, and thumb_cache_modes_string" {
    // Exact enum names
    try std.testing.expectEqual(
        ThumbCacheMode.all,
        ThumbCacheMode.parse("all"),
    );
    try std.testing.expectEqual(
        ThumbCacheMode.missing,
        ThumbCacheMode.parse("missing"),
    );
    try std.testing.expectEqual(
        ThumbCacheMode.read_only,
        ThumbCacheMode.parse("read_only"),
    );
    try std.testing.expectEqual(
        ThumbCacheMode.off,
        ThumbCacheMode.parse("off"),
    );

    // Aliases
    try std.testing.expectEqual(
        ThumbCacheMode.all,
        ThumbCacheMode.parse("all-missing"),
    );
    try std.testing.expectEqual(
        ThumbCacheMode.all,
        ThumbCacheMode.parse("all_missing"),
    );
    try std.testing.expectEqual(
        ThumbCacheMode.missing,
        ThumbCacheMode.parse("missing-embedded"),
    );
    try std.testing.expectEqual(
        ThumbCacheMode.missing,
        ThumbCacheMode.parse("missing_embedded"),
    );
    try std.testing.expectEqual(
        ThumbCacheMode.missing,
        ThumbCacheMode.parse("missing_embedded_only"),
    );
    try std.testing.expectEqual(
        ThumbCacheMode.read_only,
        ThumbCacheMode.parse("read-only"),
    );
    try std.testing.expectEqual(
        ThumbCacheMode.read_only,
        ThumbCacheMode.parse("readonly"),
    );
    try std.testing.expectEqual(
        ThumbCacheMode.read_only,
        ThumbCacheMode.parse("never"),
    );
    try std.testing.expectEqual(
        ThumbCacheMode.off,
        ThumbCacheMode.parse("none"),
    );
    try std.testing.expectEqual(
        ThumbCacheMode.off,
        ThumbCacheMode.parse("disabled"),
    );
    try std.testing.expectEqual(
        ThumbCacheMode.off,
        ThumbCacheMode.parse("false"),
    );

    // Invalid string
    try std.testing.expect(ThumbCacheMode.parse("invalid") == null);
    try std.testing.expect(ThumbCacheMode.parse("") == null);

    // toWritePolicy
    try std.testing.expectEqual(
        @as(?ThumbWritePolicy, .all_missing),
        ThumbCacheMode.all.toWritePolicy(),
    );
    try std.testing.expectEqual(
        @as(?ThumbWritePolicy, .missing_embedded_only),
        ThumbCacheMode.missing.toWritePolicy(),
    );
    try std.testing.expectEqual(
        @as(?ThumbWritePolicy, .never),
        ThumbCacheMode.read_only.toWritePolicy(),
    );
    try std.testing.expectEqual(
        @as(?ThumbWritePolicy, null),
        ThumbCacheMode.off.toWritePolicy(),
    );

    // thumb_cache_modes_string
    try std.testing.expectEqualStrings(
        "all, missing, read_only, off",
        thumb_cache_modes_string,
    );
}

fn buildMinimalTestPng(w: u32, h: u32) [8 + 25 + 12 + 12]u8 {
    var png: [8 + 25 + 12 + 12]u8 = undefined;
    @memcpy(png[0..8], png_signature);
    std.mem.writeInt(u32, png[8..12], 13, .big);
    @memcpy(png[12..16], "IHDR");
    std.mem.writeInt(u32, png[16..20], w, .big);
    std.mem.writeInt(u32, png[20..24], h, .big);
    png[24] = 8;
    png[25] = 6;
    png[26] = 0;
    png[27] = 0;
    png[28] = 0;
    var ihdr_crc = std.hash.Crc32.init();
    ihdr_crc.update(png[12..29]);
    std.mem.writeInt(u32, png[29..33], ihdr_crc.final(), .big);
    std.mem.writeInt(u32, png[33..37], 0, .big);
    @memcpy(png[37..41], "IDAT");
    var idat_crc = std.hash.Crc32.init();
    idat_crc.update(png[37..41]);
    std.mem.writeInt(u32, png[41..45], idat_crc.final(), .big);
    std.mem.writeInt(u32, png[45..49], 0, .big);
    @memcpy(png[49..53], "IEND");
    var iend_crc = std.hash.Crc32.init();
    iend_crc.update(png[49..53]);
    std.mem.writeInt(u32, png[53..57], iend_crc.final(), .big);
    return png;
}

test "ThumbTier.computeScaledDims, fromDpiScale, and ThumbWritePolicy" {
    try std.testing.expect(ThumbTier.large.computeScaledDims(0, 100) == null);
    try std.testing.expect(ThumbTier.large.computeScaledDims(100, -5) == null);

    // Smaller than tier max stays unchanged
    const small = ThumbTier.large.computeScaledDims(100, 80).?;
    try std.testing.expectEqual(@as(i32, 100), small.w);
    try std.testing.expectEqual(@as(i32, 80), small.h);

    // Landscape & portrait downscaling
    const land = ThumbTier.large.computeScaledDims(6000, 4000).?;
    try std.testing.expectEqual(@as(i32, 256), land.w);
    try std.testing.expectEqual(@as(i32, 170), land.h);

    const port = ThumbTier.large.computeScaledDims(4000, 6000).?;
    try std.testing.expectEqual(@as(i32, 170), port.w);
    try std.testing.expectEqual(@as(i32, 256), port.h);

    // Extreme aspect ratio clamps minority axis to 1
    const wide = ThumbTier.normal.computeScaledDims(10000, 1).?;
    try std.testing.expectEqual(@as(i32, 128), wide.w);
    try std.testing.expectEqual(@as(i32, 1), wide.h);

    const tall = ThumbTier.normal.computeScaledDims(1, 10000).?;
    try std.testing.expectEqual(@as(i32, 1), tall.w);
    try std.testing.expectEqual(@as(i32, 128), tall.h);

    // DPI tier selection
    try std.testing.expectEqual(
        ThumbTier.normal,
        ThumbTier.fromDpiScale(std.math.nan(f32)),
    );
    try std.testing.expectEqual(ThumbTier.normal, ThumbTier.fromDpiScale(0.0));
    try std.testing.expectEqual(ThumbTier.normal, ThumbTier.fromDpiScale(1.0));
    try std.testing.expectEqual(ThumbTier.large, ThumbTier.fromDpiScale(1.5));
    try std.testing.expectEqual(ThumbTier.large, ThumbTier.fromDpiScale(2.0));
    try std.testing.expectEqual(ThumbTier.x_large, ThumbTier.fromDpiScale(2.5));

    // ThumbWritePolicy full truth table
    try std.testing.expect(!ThumbWritePolicy.never.shouldWrite(false, false));
    try std.testing.expect(!ThumbWritePolicy.never.shouldWrite(true, false));
    try std.testing.expect(
        ThumbWritePolicy.missing_embedded_only.shouldWrite(false, false),
    );
    try std.testing.expect(
        !ThumbWritePolicy.missing_embedded_only.shouldWrite(true, false),
    );
    try std.testing.expect(
        !ThumbWritePolicy.missing_embedded_only.shouldWrite(false, true),
    );
    try std.testing.expect(
        ThumbWritePolicy.all_missing.shouldWrite(true, false),
    );
    try std.testing.expect(
        !ThumbWritePolicy.all_missing.shouldWrite(false, true),
    );
}

test "precacheFileThumbnail and precachePathsParallel full pipeline" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const root_dir = dir_buf[0..dir_len];

    const cache_dir = try std.Io.Dir.path.join(
        allocator,
        &.{ root_dir, "thumbnails" },
    );
    defer allocator.free(cache_dir);
    try std.Io.Dir.createDirPath(std.Io.Dir.cwd(), io, cache_dir);

    const sample_png = buildMinimalTestPng(640, 480);
    const img_a = try std.Io.Dir.path.join(allocator, &.{ root_dir, "a.png" });
    defer allocator.free(img_a);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.png", .data = &sample_png });

    const img_b = try std.Io.Dir.path.join(allocator, &.{ root_dir, "b.png" });
    defer allocator.free(img_b);
    try tmp.dir.writeFile(io, .{ .sub_path = "b.png", .data = &sample_png });

    // Empty file -> .failed
    const img_empty = try std.Io.Dir.path.join(
        allocator,
        &.{ root_dir, "empty.png" },
    );
    defer allocator.free(img_empty);
    try tmp.dir.writeFile(io, .{ .sub_path = "empty.png", .data = "" });

    // File inside cache_dir -> excluded (.skipped)
    const inside_cache = try std.Io.Dir.path.join(
        allocator,
        &.{ cache_dir, "nested.png" },
    );
    defer allocator.free(inside_cache);
    try tmp.dir.writeFile(io, .{
        .sub_path = "thumbnails/nested.png",
        .data = &sample_png,
    });

    // Synthetic SubIFD ARW RAW file with minimal embedded JPEG bytes
    const fake_jpg = [_]u8{ 0xFF, 0xD8, 0xFF, 0xD9 };
    const arw_bytes = try probe.buildSyntheticSubIfdArwAlloc(
        allocator,
        6000,
        4000,
        6,
        &fake_jpg,
    );
    defer allocator.free(arw_bytes);
    const img_raw = try std.Io.Dir.path.join(
        allocator,
        &.{ root_dir, "shot.arw" },
    );
    defer allocator.free(img_raw);
    try tmp.dir.writeFile(io, .{ .sub_path = "shot.arw", .data = arw_bytes });

    const FakeEncoder = struct {
        fn encode(
            alloc: std.mem.Allocator,
            source_bytes: []const u8,
            _: ThumbTier,
            _: Orientation,
        ) ?EncodedThumbPng {
            if (source_bytes.len == 0) return null;
            const out = buildMinimalTestPng(128, 96);
            const dup = alloc.dupe(u8, &out) catch return null;
            return .{
                .png_bytes = dup,
                .decoded_dims = .{ .w = 640, .h = 480 },
            };
        }
    };

    const cfg: EnabledThumbCacheConfig = .{
        .cache_dir = cache_dir,
        .write_tier = .large,
        .write_policy = .all_missing,
    };

    // 1. Policy .never skips immediately
    var never_cfg = cfg;
    never_cfg.write_policy = .never;
    try std.testing.expectEqual(
        PrecacheOutcome.skipped,
        precacheFileThumbnail(
            allocator,
            io,
            never_cfg,
            img_a,
            .{},
            FakeEncoder.encode,
        ),
    );

    // 2. Cancellation via exiting flag and generation mismatch
    var exiting: std.atomic.Value(bool) = .init(true);
    try std.testing.expectEqual(
        PrecacheOutcome.canceled,
        precacheFileThumbnail(
            allocator,
            io,
            cfg,
            img_a,
            .{ .exiting = &exiting },
            FakeEncoder.encode,
        ),
    );
    var cur_gen: std.atomic.Value(usize) = .init(2);
    try std.testing.expectEqual(
        PrecacheOutcome.canceled,
        precacheFileThumbnail(
            allocator,
            io,
            cfg,
            img_a,
            .{ .generation = 1, .current_generation = &cur_gen },
            FakeEncoder.encode,
        ),
    );

    // 3. Regular PNG write -> already_valid idempotency
    try std.testing.expectEqual(
        PrecacheOutcome.written,
        precacheFileThumbnail(
            allocator,
            io,
            cfg,
            img_a,
            .{},
            FakeEncoder.encode,
        ),
    );
    try std.testing.expectEqual(
        PrecacheOutcome.already_valid,
        precacheFileThumbnail(
            allocator,
            io,
            cfg,
            img_a,
            .{},
            FakeEncoder.encode,
        ),
    );

    // 4. RAW file: skipped under .missing_embedded_only (has embedded thumb),
    // written under .all_missing preserving 6000x4000 sensor source_dims.
    var missing_cfg = cfg;
    missing_cfg.write_policy = .missing_embedded_only;
    try std.testing.expectEqual(
        PrecacheOutcome.skipped,
        precacheFileThumbnail(
            allocator,
            io,
            missing_cfg,
            img_raw,
            .{},
            FakeEncoder.encode,
        ),
    );
    try std.testing.expectEqual(
        PrecacheOutcome.written,
        precacheFileThumbnail(
            allocator,
            io,
            cfg,
            img_raw,
            .{},
            FakeEncoder.encode,
        ),
    );
    const raw_digest = ThumbDigest.fromCanonicalPath(img_raw).?;
    const raw_stat = try std.Io.Dir.statFile(
        std.Io.Dir.cwd(),
        io,
        img_raw,
        .{},
    );
    const raw_cached = readCachedThumbnailBytes(
        allocator,
        io,
        cfg,
        raw_digest,
        raw_stat.mtime.toSeconds(),
        0,
    ) orelse return error.ReadTierFailed;
    defer raw_cached.deinit(allocator);
    try std.testing.expectEqual(
        @as(?PositiveDimsU32, .{ .w = 6000, .h = 4000 }),
        raw_cached.source_dims,
    );

    // 5. precachePathsParallel across mixed outcomes (and empty list)
    const empty_stats = precachePathsParallel(
        allocator,
        io,
        cfg,
        &.{},
        4,
        .{},
        FakeEncoder.encode,
    );
    try std.testing.expectEqual(@as(usize, 0), empty_stats.total_files);

    const batch = [_][]const u8{ img_a, img_b, inside_cache, img_empty };
    const stats = precachePathsParallel(
        allocator,
        io,
        cfg,
        &batch,
        4,
        .{},
        FakeEncoder.encode,
    );
    try std.testing.expectEqual(@as(usize, 4), stats.total_files);
    try std.testing.expectEqual(@as(usize, 1), stats.written);
    try std.testing.expectEqual(@as(usize, 1), stats.already_valid);
    try std.testing.expectEqual(@as(usize, 1), stats.skipped);
    try std.testing.expectEqual(@as(usize, 1), stats.failed);
}

fn checkParsedMetadataInvariants(buf: []const u8) !void {
    if (parsePngThumbnailMetadata(buf)) |meta| {
        try std.testing.expect(meta.thumb_w > 0);
        try std.testing.expect(meta.thumb_h > 0);
        if (meta.source_dims) |sd| {
            try std.testing.expect(sd.w > 0 and sd.h > 0);
        }
    }
}

fn wrapSmithSliceSeed(
    allocator: std.mem.Allocator,
    payload: []const u8,
) ![]u8 {
    // Zig 0.17 `Smith.slice` reads a 4-byte little-endian length prefix before
    // the slice bytes when replaying `.corpus` inputs.
    const out = try allocator.alloc(u8, 4 + payload.len);
    std.mem.writeInt(u32, out[0..4], @intCast(payload.len), .little);
    @memcpy(out[4..], payload);
    return out;
}

fn fuzzParsePngThumbnailMetadata(_: void, smith: *std.testing.Smith) !void {
    var buf: [512]u8 = undefined;
    const len = smith.slice(&buf);
    try checkParsedMetadataInvariants(buf[0..len]);
}

test "fuzz thumbcache parsePngThumbnailMetadata" {
    const allocator = std.testing.allocator;
    const base_png = buildMinimalTestPng(128, 96);
    const with_text = try splicePngTextChunks(allocator, &base_png, .{
        .uri = "file:///photos/seed.png",
        .mtime_sec = 1700000000,
        .file_size = 4096,
        .mime_type = "image/png",
        .source_dims = .{ .w = 4000, .h = 3000 },
    });
    defer allocator.free(with_text);

    var overflow_png = base_png;
    std.mem.writeInt(u32, overflow_png[33..37], std.math.maxInt(u32), .big);

    const seed_base = try wrapSmithSliceSeed(allocator, &base_png);
    defer allocator.free(seed_base);
    const seed_text = try wrapSmithSliceSeed(allocator, with_text);
    defer allocator.free(seed_text);
    const seed_overflow = try wrapSmithSliceSeed(allocator, &overflow_png);
    defer allocator.free(seed_overflow);

    try std.testing.fuzz({}, fuzzParsePngThumbnailMetadata, .{
        .corpus = &.{
            seed_base,
            seed_text,
            seed_overflow,
        },
    });
}

test "property thumbcache parsePngThumbnailMetadata adversarial chunks" {
    const allocator = std.testing.allocator;
    const base_png = buildMinimalTestPng(128, 96);
    const valid = try splicePngTextChunks(allocator, &base_png, .{
        .uri = "file:///photos/fuzz.png",
        .mtime_sec = 1700000000,
        .file_size = 1234,
        .mime_type = "image/png",
        .source_dims = .{ .w = 800, .h = 600 },
    });
    defer allocator.free(valid);

    // Every prefix truncation must fail gracefully or preserve invariants.
    for (0..valid.len) |cut| {
        try checkParsedMetadataInvariants(valid[0..cut]);
    }

    // Randomized chunk corruption and length-overflow mutation loop.
    var prng = std.Random.DefaultPrng.init(0x50454e47_74686d62);
    const rng = prng.random();
    const work = try allocator.alloc(u8, valid.len);
    defer allocator.free(work);
    for (0..128) |_| {
        @memcpy(work, valid);
        const flips = rng.intRangeAtMost(usize, 1, 6);
        for (0..flips) |_| {
            const idx = rng.uintLessThan(usize, work.len);
            work[idx] = rng.int(u8);
        }
        try checkParsedMetadataInvariants(work);
    }

    // Explicit maxInt(u32) chunk length must not integer-overflow.
    var overflow_png = base_png;
    std.mem.writeInt(u32, overflow_png[33..37], std.math.maxInt(u32), .big);
    try checkParsedMetadataInvariants(&overflow_png);
}
