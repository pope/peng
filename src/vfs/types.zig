//! VFS Core Domain Types and File Classification Predicates
//! Defines `MediaEntry`, `DirectoryEntry`, `FilePair`, `CancelCheck`,
//! archive seek descriptors, and filename extension helpers.

const std = @import("std");

/// Pre-discovered byte offsets and compression parameters for O(1) instant
/// seeking in ZIP/CBZ archives.
pub const ZipSeekOffsets = struct {
    header_zip_offset: u64,
    file_offset: u64,
    uncompressed_size: u64,
    compression_method: std.zip.CompressionMethod,
};

/// Tagged union representing indexing status of an archive media entry.
pub const ArchiveSeekInfo = union(enum) {
    unindexed,
    indexed: ZipSeekOffsets,
};

/// Media entry descriptor for an image stored inside a compressed or
/// uncompressed archive (CBZ, CBR, ZIP).
pub const ArchiveMediaEntry = struct {
    archive_path: []const u8,
    entry_name: []const u8,
    seek_info: ArchiveSeekInfo = .unindexed,
};

/// Maximum permissible uncompressed size for a single CBZ archive entry
/// (256 MB) to prevent out-of-memory denial of service.
pub const max_cbz_entry_bytes: u64 = 256 * 1024 * 1024;

/// Result payload containing decompressed byte slice and extraction timings.
pub const DecompressCbzResult = struct {
    bytes: []u8,
    read_time_ms: f64,
    decompress_time_ms: f64,
    compressed_size: u64,
};

/// Holds paths to paired RAW and JPEG files sharing the same base stem.
pub const FilePair = struct {
    raw_path: []const u8,
    jpeg_path: []const u8,
};

/// Target stream selection for stacked RAW+JPEG file pairs.
pub const PairStreamTarget = enum {
    adaptive,
    raw_preview,
    standalone_jpeg,
};

/// Stable 1-based media identity handle within an application session.
///
/// `MediaId.none` (0) serves as the 4-byte in-band sentinel within storage
/// arrays (`MediaItem`), whereas optional `?MediaId` occupies 8 bytes due
/// to the non-exhaustive tag `_`.
pub const MediaId = enum(u32) {
    none = 0,
    _,

    /// Returns `true` if this handle represents a valid assigned media item.
    pub inline fn isValid(self: MediaId) bool {
        return self != .none;
    }

    /// Converts the strongly typed handle to its raw integer representation.
    pub inline fn toU32(self: MediaId) u32 {
        return @backingInt(self);
    }

    /// Creates a strongly typed handle from a raw integer representation.
    pub inline fn fromU32(val: u32) MediaId {
        return @fromBackingInt(val);
    }

    /// Formats the MediaId for debugging output.
    pub fn format(self: MediaId, writer: anytype) !void {
        if (self == .none) {
            try writer.writeAll("MediaId(none)");
        } else {
            try writer.print("MediaId({d})", .{@backingInt(self)});
        }
    }
};

/// Discriminated union representing either a filesystem path, a virtual entry
/// inside an archive, or a stacked RAW+JPEG file pair.
pub const MediaEntry = union(enum) {
    /// Standard file on local filesystem
    filesystem: struct {
        path: []const u8,
    },

    /// Virtual file entry inside an archive (CBZ, CBR, ZIP)
    archive_entry: ArchiveMediaEntry,

    /// Stacked RAW and companion JPEG file pair
    pair: FilePair,

    /// Returns the leaf filename of the media entry (file basename or archive
    /// entry basename).
    pub fn getBasename(self: MediaEntry) []const u8 {
        return switch (self) {
            .filesystem => |f| std.Io.Dir.path.basename(f.path),
            .archive_entry => |a| std.Io.Dir.path.basename(a.entry_name),
            .pair => |p| std.Io.Dir.path.basename(p.raw_path),
        };
    }

    /// Returns the directory containing this media file or archive container.
    pub fn getContainerName(self: MediaEntry) []const u8 {
        const raw_dir = switch (self) {
            .filesystem => |f| f.path,
            .archive_entry => |a| a.archive_path,
            .pair => |p| p.raw_path,
        };
        return std.Io.Dir.path.dirname(raw_dir) orelse ".";
    }

    /// Returns the file path or archive internal member path string.
    pub fn getPath(self: MediaEntry) []const u8 {
        return switch (self) {
            .filesystem => |f| f.path,
            .archive_entry => |a| a.entry_name,
            .pair => |p| p.raw_path,
        };
    }

    /// Returns the filesystem source path (or containing archive path for
    /// `.archive_entry`) suitable for reopening or refreshing on disk.
    pub fn getSourcePath(self: MediaEntry) []const u8 {
        return switch (self) {
            .filesystem => |f| f.path,
            .archive_entry => |a| a.archive_path,
            .pair => |p| p.raw_path,
        };
    }

    /// Returns `true` if this media item resides inside an archive container
    /// (e.g. CBZ).
    pub fn isArchive(self: MediaEntry) bool {
        return self == .archive_entry;
    }

    /// Returns `true` if this media item is a stacked RAW + JPEG pair.
    pub fn isPair(self: MediaEntry) bool {
        return self == .pair;
    }

    /// Returns the companion JPEG file path if this is a pair, or null.
    pub fn getJpegPath(self: MediaEntry) ?[]const u8 {
        return switch (self) {
            .pair => |p| p.jpeg_path,
            .filesystem, .archive_entry => null,
        };
    }

    /// Compares two path strings, normalizing any leading `"./"` prefix.
    pub fn pathsMatch(path: []const u8, target: []const u8) bool {
        if (std.mem.eql(u8, path, target)) return true;
        const p = if (std.mem.startsWith(u8, path, "./")) path[2..] else path;
        const t = if (std.mem.startsWith(u8, target, "./"))
            target[2..]
        else
            target;
        return std.mem.eql(u8, p, t);
    }

    /// Returns `true` if this media entry matches `target_path` (accounting for
    /// `./` prefixes and matching either member of a RAW+JPEG `.pair`).
    pub fn matchesTarget(self: MediaEntry, target_path: []const u8) bool {
        return switch (self) {
            .filesystem => |f| pathsMatch(f.path, target_path),
            .archive_entry => |a| pathsMatch(a.archive_path, target_path),
            .pair => |p| pathsMatch(p.raw_path, target_path) or
                pathsMatch(p.jpeg_path, target_path),
        };
    }

    /// Deeply duplicates string paths belonging to this media entry using
    /// `allocator`.
    pub fn dupe(self: MediaEntry, allocator: std.mem.Allocator) !MediaEntry {
        return switch (self) {
            .filesystem => |f| .{
                .filesystem = .{ .path = try allocator.dupe(u8, f.path) },
            },
            .archive_entry => |a| blk: {
                const archive_path = try allocator.dupe(u8, a.archive_path);
                errdefer allocator.free(archive_path);
                const entry_name = try allocator.dupe(u8, a.entry_name);
                break :blk .{
                    .archive_entry = .{
                        .archive_path = archive_path,
                        .entry_name = entry_name,
                        .seek_info = a.seek_info,
                    },
                };
            },
            .pair => |p| blk: {
                const raw = try allocator.dupe(u8, p.raw_path);
                errdefer allocator.free(raw);
                const jpeg = try allocator.dupe(u8, p.jpeg_path);
                break :blk .{
                    .pair = .{
                        .raw_path = raw,
                        .jpeg_path = jpeg,
                    },
                };
            },
        };
    }

    /// Frees allocated path strings for this media entry.
    pub fn deinit(self: MediaEntry, allocator: std.mem.Allocator) void {
        switch (self) {
            .filesystem => |f| allocator.free(f.path),
            .archive_entry => |a| {
                allocator.free(a.archive_path);
                allocator.free(a.entry_name);
            },
            .pair => |p| {
                allocator.free(p.raw_path);
                allocator.free(p.jpeg_path);
            },
        }
    }
};

/// Container holding image and subdirectory counts for a directory or archive
/// entry.
pub const EntryScanCounts = struct {
    image_count: usize = 0,
    subdir_count: usize = 0,
};

/// Scan status and discovery metrics for a directory or archive entry.
pub const EntryScanState = union(enum) {
    /// Entry has not yet been scanned.
    unscanned,
    /// Background scan finished with complete image and subdirectory counts.
    scanned: EntryScanCounts,
    /// Background scan failed due to I/O or decode error.
    failed,
    /// Background scan failed due to filesystem permissions.
    permission_denied,
};

/// Tagged union representing a single item in directory navigator listings.
pub const DirectoryEntry = union(enum) {
    parent: struct {
        name: []const u8,
        full_path: []const u8 = "",
    },
    directory: struct {
        name: []const u8,
        full_path: []const u8 = "",
        scan: EntryScanState = .unscanned,
    },
    archive_file: struct {
        name: []const u8,
        full_path: []const u8 = "",
        scan: EntryScanState = .unscanned,
    },

    /// Returns the display basename of this directory item.
    pub fn getName(self: DirectoryEntry) []const u8 {
        return switch (self) {
            .parent => |p| p.name,
            .directory => |d| d.name,
            .archive_file => |a| a.name,
        };
    }

    /// Returns the full filesystem path of this directory item.
    pub fn getFullPath(self: DirectoryEntry) []const u8 {
        return switch (self) {
            .parent => |p| p.full_path,
            .directory => |d| d.full_path,
            .archive_file => |a| a.full_path,
        };
    }

    /// Returns `true` if this entry represents an archive file (e.g. CBZ).
    pub fn isArchive(self: DirectoryEntry) bool {
        return self == .archive_file;
    }

    /// Returns the active `EntryScanState` if this entry is a directory or
    /// archive; otherwise `null`.
    pub fn getScanState(self: DirectoryEntry) ?EntryScanState {
        return switch (self) {
            .directory => |d| d.scan,
            .archive_file => |a| a.scan,
            .parent => null,
        };
    }
};

/// Lightweight callback wrapper allowing cooperative cancellation checks
/// during long-running VFS scan operations without coupling to worker types.
pub const CancelCheck = struct {
    ctx: ?*const anyopaque = null,
    is_canceled_fn: ?*const fn (?*const anyopaque) bool = null,

    /// Queries whether the underlying cancellation source has signaled cancel.
    pub inline fn isCanceled(self: CancelCheck) bool {
        if (self.is_canceled_fn) |f| return f(self.ctx);
        return false;
    }
};

/// Returns `true` if filename is an AppleDouble metadata file starting with
/// `._`.
pub fn isAppleDouble(filename: []const u8) bool {
    const basename = std.Io.Dir.path.basename(filename);
    return std.mem.startsWith(u8, basename, "._");
}

/// Returns `true` if the file extension matches a supported image format.
pub fn isImageExtension(ext: []const u8) bool {
    const extensions = [_][]const u8{
        ".png", ".jpg", ".jpeg", ".bmp", ".gif", ".tga", ".webp",
        ".arw", ".raf", ".cr2",  ".nef", ".dng", ".orf", ".rw2",
        ".pef",
    };
    for (extensions) |e| {
        if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    }
    return false;
}

/// Returns `true` if the file extension matches a supported Camera RAW format.
pub fn isRawExtension(ext: []const u8) bool {
    const raw_extensions = [_][]const u8{
        ".arw", ".raf", ".cr2", ".nef", ".dng", ".orf", ".rw2", ".pef",
    };
    for (raw_extensions) |e| {
        if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    }
    return false;
}

/// Returns `true` if the path points to a supported Camera RAW file and
/// is not AppleDouble metadata.
pub fn isRawFile(filename: []const u8) bool {
    if (isAppleDouble(filename)) return false;
    return isRawExtension(std.Io.Dir.path.extension(filename));
}

/// Returns `true` if the file extension is `.cbz` (case-insensitive).
pub fn isCbzExtension(ext: []const u8) bool {
    return std.ascii.eqlIgnoreCase(ext, ".cbz");
}

/// Returns `true` if the path points to a valid comic archive (`.cbz`) file
/// and is not AppleDouble metadata.
pub fn isCbzFile(filename: []const u8) bool {
    if (isAppleDouble(filename)) return false;
    return isCbzExtension(std.Io.Dir.path.extension(filename));
}

/// Returns `true` if the path points to a supported image file and is not
/// AppleDouble metadata.
pub fn isImageFile(filename: []const u8) bool {
    if (isAppleDouble(filename)) return false;
    return isImageExtension(std.Io.Dir.path.extension(filename));
}

/// Returns `true` if the path points to any supported image or CBZ archive
/// file and is not AppleDouble metadata.
pub fn isSupportedFile(filename: []const u8) bool {
    if (isAppleDouble(filename)) return false;
    return isImageFile(filename) or isCbzFile(filename);
}

/// Returns the stem of `path` (the leaf basename without its file extension).
pub fn getPathStem(path: []const u8) []const u8 {
    const base = std.Io.Dir.path.basename(path);
    const ext = std.Io.Dir.path.extension(base);
    return base[0 .. base.len - ext.len];
}

/// Returns `true` if the file extension matches a standard JPEG format.
pub fn isJpegExtension(ext: []const u8) bool {
    return std.ascii.eqlIgnoreCase(ext, ".jpg") or
        std.ascii.eqlIgnoreCase(ext, ".jpeg");
}

/// Returns `true` if the path points to a standard JPEG file and is not
/// AppleDouble metadata.
pub fn isJpegFile(filename: []const u8) bool {
    if (isAppleDouble(filename)) return false;
    return isJpegExtension(std.Io.Dir.path.extension(filename));
}

test "MediaEntry.dupe handles all variants without leaking on OOM" {
    const TestCase = struct {
        fn run(allocator: std.mem.Allocator) !void {
            const samples = [_]MediaEntry{
                .{ .filesystem = .{ .path = "/photos/a.jpg" } },
                .{
                    .archive_entry = .{
                        .archive_path = "/books/vol1.cbz",
                        .entry_name = "ch01/001.jpg",
                        .seek_info = .{
                            .indexed = .{
                                .header_zip_offset = 64,
                                .file_offset = 128,
                                .uncompressed_size = 1024,
                                .compression_method = .deflate,
                            },
                        },
                    },
                },
                .{
                    .pair = .{
                        .raw_path = "/photos/DSC0001.ARW",
                        .jpeg_path = "/photos/DSC0001.JPG",
                    },
                },
            };
            for (samples) |sample| {
                const duped = try sample.dupe(allocator);
                defer duped.deinit(allocator);
                switch (sample) {
                    .filesystem => |f| switch (duped) {
                        .filesystem => |df| {
                            try std.testing.expectEqualStrings(f.path, df.path);
                        },
                        .archive_entry, .pair => {
                            return error.TestUnexpectedVariant;
                        },
                    },
                    .archive_entry => |a| switch (duped) {
                        .archive_entry => |da| {
                            try std.testing.expectEqualStrings(
                                a.archive_path,
                                da.archive_path,
                            );
                            try std.testing.expectEqualStrings(
                                a.entry_name,
                                da.entry_name,
                            );
                            try std.testing.expectEqual(
                                a.seek_info,
                                da.seek_info,
                            );
                        },
                        .filesystem, .pair => {
                            return error.TestUnexpectedVariant;
                        },
                    },
                    .pair => |p| switch (duped) {
                        .pair => |dp| {
                            try std.testing.expectEqualStrings(
                                p.raw_path,
                                dp.raw_path,
                            );
                            try std.testing.expectEqualStrings(
                                p.jpeg_path,
                                dp.jpeg_path,
                            );
                        },
                        .filesystem, .archive_entry => {
                            return error.TestUnexpectedVariant;
                        },
                    },
                }
            }
        }
    };
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        TestCase.run,
        .{},
    );
}

test "MediaEntry.pathsMatch and matchesTarget normalize ./ across variants" {
    try std.testing.expect(MediaEntry.pathsMatch("a/b.jpg", "a/b.jpg"));
    try std.testing.expect(MediaEntry.pathsMatch("./a/b.jpg", "a/b.jpg"));
    try std.testing.expect(MediaEntry.pathsMatch("a/b.jpg", "./a/b.jpg"));
    try std.testing.expect(MediaEntry.pathsMatch("./a/b.jpg", "./a/b.jpg"));
    try std.testing.expect(!MediaEntry.pathsMatch("a/b.jpg", "a/c.jpg"));
    try std.testing.expect(!MediaEntry.pathsMatch("../a.jpg", "a.jpg"));

    const fs: MediaEntry = .{ .filesystem = .{ .path = "./dir/img.png" } };
    try std.testing.expect(fs.matchesTarget("dir/img.png"));
    try std.testing.expect(!fs.matchesTarget("dir/other.png"));

    const arch: MediaEntry = .{
        .archive_entry = .{
            .archive_path = "books/vol1.cbz",
            .entry_name = "01.jpg",
        },
    };
    try std.testing.expect(arch.matchesTarget("./books/vol1.cbz"));
    try std.testing.expect(!arch.matchesTarget("01.jpg"));

    const pair: MediaEntry = .{
        .pair = .{
            .raw_path = "./shoot/IMG_0001.ARW",
            .jpeg_path = "./shoot/IMG_0001.JPG",
        },
    };
    try std.testing.expect(pair.matchesTarget("shoot/IMG_0001.ARW"));
    try std.testing.expect(pair.matchesTarget("shoot/IMG_0001.JPG"));
    try std.testing.expect(!pair.matchesTarget("shoot/IMG_0002.JPG"));
}
