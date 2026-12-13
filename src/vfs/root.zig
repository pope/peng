//! Standalone Virtual File System (VFS) Module
//!
//! Provides pure, zero-SDL filesystem and archive navigation primitives,
//! container abstractions (MediaEntry, DirectoryEntry, FilePair), comic
//! archive (CBZ/ZIP) directory indexing, RAW+JPEG pair consolidation, and
//! directory scanning.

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

    /// Returns the raw file path if this is a pair, or null.
    pub fn getRawPath(self: MediaEntry) ?[]const u8 {
        return switch (self) {
            .pair => |p| p.raw_path,
            .filesystem, .archive_entry => null,
        };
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
            .archive_entry => |a| .{
                .archive_entry = .{
                    .archive_path = try allocator.dupe(u8, a.archive_path),
                    .entry_name = try allocator.dupe(u8, a.entry_name),
                    .seek_info = a.seek_info,
                },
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
    /// Partial count available during incremental background scanning.
    partial_counted: EntryScanCounts,
    /// Background scan finished with complete image and subdirectory counts.
    scanned: EntryScanCounts,
    /// Counts retrieved from in-memory or on-disk metadata cache.
    cached: EntryScanCounts,
    /// Background scan failed due to I/O or decode error.
    failed,
    /// Background scan failed due to filesystem permissions.
    permission_denied,
};

/// Supported comic / compressed container formats for directory navigation.
pub const ArchiveType = enum {
    cbz,
    zip,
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
        archive_type: ArchiveType = .cbz,
    },
    image_file: struct {
        name: []const u8,
        full_path: []const u8 = "",
    },

    /// Returns the display basename of this directory item.
    pub fn getName(self: DirectoryEntry) []const u8 {
        return switch (self) {
            .parent => |p| p.name,
            .directory => |d| d.name,
            .archive_file => |a| a.name,
            .image_file => |f| f.name,
        };
    }

    /// Returns the full filesystem path of this directory item.
    pub fn getFullPath(self: DirectoryEntry) []const u8 {
        return switch (self) {
            .parent => |p| p.full_path,
            .directory => |d| d.full_path,
            .archive_file => |a| a.full_path,
            .image_file => |f| f.full_path,
        };
    }

    /// Returns `true` if this entry represents an archive file (e.g. CBZ/ZIP).
    pub fn isArchive(self: DirectoryEntry) bool {
        return self == .archive_file;
    }

    /// Returns the active `EntryScanState` if this entry is a directory or
    /// archive; otherwise `null`.
    pub fn getScanState(self: DirectoryEntry) ?EntryScanState {
        return switch (self) {
            .directory => |d| d.scan,
            .archive_file => |a| a.scan,
            .parent, .image_file => null,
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
fn isAppleDouble(filename: []const u8) bool {
    const basename = std.Io.Dir.path.basename(filename);
    return std.mem.startsWith(u8, basename, "._");
}

/// Returns `true` if the file extension matches a supported image format.
fn isImageExtension(ext: []const u8) bool {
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
fn isRawExtension(ext: []const u8) bool {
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
fn isCbzExtension(ext: []const u8) bool {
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
fn isSupportedFile(filename: []const u8) bool {
    if (isAppleDouble(filename)) return false;
    return isImageFile(filename) or isCbzFile(filename);
}

/// Returns the stem of `path` (the leaf basename without its file extension).
fn getPathStem(path: []const u8) []const u8 {
    const base = std.Io.Dir.path.basename(path);
    const ext = std.Io.Dir.path.extension(base);
    return base[0 .. base.len - ext.len];
}

/// Returns `true` if the file extension matches a standard JPEG format.
fn isJpegExtension(ext: []const u8) bool {
    return std.ascii.eqlIgnoreCase(ext, ".jpg") or
        std.ascii.eqlIgnoreCase(ext, ".jpeg");
}

/// Returns `true` if the path points to a standard JPEG file and is not
/// AppleDouble metadata.
fn isJpegFile(filename: []const u8) bool {
    if (isAppleDouble(filename)) return false;
    return isJpegExtension(std.Io.Dir.path.extension(filename));
}

/// Consolidates adjacent sorted RAW and companion JPEG entries sharing the same
/// base filename stem into unified `.pair` entries when `stack_enabled` is
/// true. Inspects contiguous blocks of entries sharing identical stems,
/// correctly handling interleaved non-JPEG/non-RAW formats (e.g. .ARW, .bmp,
/// .JPG).
fn consolidateRawJpegPairs(
    entries: *std.ArrayList(MediaEntry),
    stack_enabled: bool,
) void {
    if (!stack_enabled or entries.items.len < 2) return;

    var write_idx: usize = 0;
    var read_idx: usize = 0;
    while (read_idx < entries.items.len) {
        const item = entries.items[read_idx];
        const p = switch (item) {
            .filesystem => |f| f.path,
            .pair, .archive_entry => {
                if (write_idx != read_idx) {
                    entries.items[write_idx] = item;
                }
                write_idx += 1;
                read_idx += 1;
                continue;
            },
        };
        const stem = getPathStem(p);

        // Find the extent of the contiguous block of entries sharing this stem.
        var end = read_idx + 1;
        while (end < entries.items.len) {
            const next_p = switch (entries.items[end]) {
                .filesystem => |f| f.path,
                .pair, .archive_entry => break,
            };
            if (!std.ascii.eqlIgnoreCase(stem, getPathStem(next_p))) break;
            end += 1;
        }

        // Pair RAW + JPEG entries within this local stem group [read_idx..end]
        // so removals only shift the small stem group instead of the full list.
        var group_len = end - read_idx;
        while (group_len >= 2) {
            const group = entries.items[read_idx .. read_idx + group_len];
            var raw_idx: ?usize = null;
            var jpeg_idx: ?usize = null;
            for (group, 0..) |cand_item, cand_idx| {
                const cand_p = switch (cand_item) {
                    .filesystem => |f| f.path,
                    .pair, .archive_entry => continue,
                };
                if (raw_idx == null and isRawFile(cand_p)) {
                    raw_idx = cand_idx;
                } else if (jpeg_idx == null and isJpegFile(cand_p)) {
                    jpeg_idx = cand_idx;
                }
                if (raw_idx != null and jpeg_idx != null) break;
            }

            if (raw_idx != null and jpeg_idx != null) {
                const r_idx = raw_idx.?;
                const j_idx = jpeg_idx.?;
                const raw_p = group[r_idx].filesystem.path;
                const jpeg_p = group[j_idx].filesystem.path;

                const primary_idx = @min(r_idx, j_idx);
                const secondary_idx = @max(r_idx, j_idx);

                group[primary_idx] = .{
                    .pair = .{
                        .raw_path = raw_p,
                        .jpeg_path = jpeg_p,
                    },
                };
                const tail_start = secondary_idx + 1;
                if (tail_start < group_len) {
                    std.mem.copyForwards(
                        MediaEntry,
                        group[secondary_idx .. group_len - 1],
                        group[tail_start..group_len],
                    );
                }
                group_len -= 1;
            } else {
                break;
            }
        }

        if (write_idx != read_idx) {
            std.mem.copyForwards(
                MediaEntry,
                entries.items[write_idx .. write_idx + group_len],
                entries.items[read_idx .. read_idx + group_len],
            );
        }
        write_idx += group_len;
        read_idx = end;
    }

    entries.shrinkRetainingCapacity(write_idx);
}

/// Holds parsed components of an archive entry virtual path
/// (e.g. `path/to/archive.cbz::entry.jpg`).
const ArchiveEntryPath = struct {
    archive_path: []const u8,
    entry_name: []const u8,
};

/// Splits a compound path of the form `archive_path::entry_name` into an
/// `ArchiveEntryPath` struct, or returns `null`.
fn parseArchiveEntryPath(path: []const u8) ?ArchiveEntryPath {
    if (std.mem.find(u8, path, "::")) |sep_idx| {
        return .{
            .archive_path = path[0..sep_idx],
            .entry_name = path[sep_idx + 2 ..],
        };
    }
    return null;
}

/// Compares two single path segments using case-insensitive natural ordering.
///
/// Contiguous ASCII digit runs are compared by mathematical value (ignoring
/// leading zeros, with no integer-width overflow limit), while non-digit bytes
/// compare case-insensitively. Ties fall back to case-insensitive then raw byte
/// order so the result is a strict total order.
fn orderNaturalSegment(a: []const u8, b: []const u8) std.math.Order {
    var ia: usize = 0;
    var ib: usize = 0;

    while (ia < a.len and ib < b.len) {
        const ca = a[ia];
        const cb = b[ib];

        if (std.ascii.isDigit(ca) and std.ascii.isDigit(cb)) {
            const start_a = ia;
            while (ia < a.len and std.ascii.isDigit(a[ia])) : (ia += 1) {}
            const start_b = ib;
            while (ib < b.len and std.ascii.isDigit(b[ib])) : (ib += 1) {}

            const sig_a = std.mem.trimStart(u8, a[start_a..ia], "0");
            const sig_b = std.mem.trimStart(u8, b[start_b..ib], "0");

            if (sig_a.len != sig_b.len) {
                return std.math.order(sig_a.len, sig_b.len);
            }
            const dig_ord = std.mem.order(u8, sig_a, sig_b);
            if (dig_ord != .eq) return dig_ord;
            continue;
        }

        const la = std.ascii.toLower(ca);
        const lb = std.ascii.toLower(cb);
        if (la != lb) return std.math.order(la, lb);

        ia += 1;
        ib += 1;
    }

    if (ia < a.len) return .gt;
    if (ib < b.len) return .lt;

    const ci_ord = std.ascii.orderIgnoreCase(a, b);
    if (ci_ord != .eq) return ci_ord;
    return std.mem.order(u8, a, b);
}

/// Returns `true` if archive path `a` sorts before `b` using case-insensitive
/// natural ordering compared segment-by-segment across `'/'` separators.
fn naturalPathLessThanIgnoreCase(a: []const u8, b: []const u8) bool {
    var it_a = std.mem.splitScalar(u8, a, '/');
    var it_b = std.mem.splitScalar(u8, b, '/');

    while (true) {
        const seg_a = it_a.next();
        const seg_b = it_b.next();
        if (seg_a == null and seg_b == null) return false;
        if (seg_a == null) return true;
        if (seg_b == null) return false;

        const ord = orderNaturalSegment(seg_a.?, seg_b.?);
        if (ord != .eq) return ord == .lt;
    }
}

/// Scans central directory headers in a CBZ ZIP archive, appending all
/// discovered image entries to `list` in natural path order.
pub fn scanCbzImageEntries(
    allocator: std.mem.Allocator,
    io: std.Io,
    cbz_path: []const u8,
    list: *std.ArrayList(MediaEntry),
) !void {
    var file = try std.Io.Dir.openFile(std.Io.Dir.cwd(), io, cbz_path, .{});
    defer file.close(io);

    // Sized to 64KB:
    // Parsing central directory records involves repeated seek and struct
    // reads. A 64KB stack buffer caches adjacent directory headers, reducing
    // positional pread syscalls during archive indexing from 7 down to 3 on
    // typical multi-hundred-page archives.
    var reader_buf: [64 * 1024]u8 = undefined;
    var f_reader = file.reader(io, &reader_buf);

    var iterator = try std.zip.Iterator.init(&f_reader);

    var stack_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var fb: std.heap.BufferFirstAllocator = .init(&stack_buf, allocator);
    const temp_alloc = fb.allocator();

    var entries: std.ArrayList(MediaEntry) = .empty;
    errdefer {
        for (entries.items) |item| item.deinit(allocator);
        entries.deinit(allocator);
    }

    while (try iterator.next()) |entry| {
        if (entry.filename_len == 0) continue;

        try f_reader.seekTo(
            entry.header_zip_offset +|
                @sizeOf(std.zip.CentralDirectoryFileHeader),
        );
        const entry_name = try temp_alloc.alloc(u8, entry.filename_len);
        defer temp_alloc.free(entry_name);
        try f_reader.interface.readSliceAll(entry_name);

        if (!isImageFile(entry_name)) continue;

        const arch_path_dup = try allocator.dupe(u8, cbz_path);
        errdefer allocator.free(arch_path_dup);

        const entry_name_dup = try allocator.dupe(u8, entry_name);
        errdefer allocator.free(entry_name_dup);

        try entries.append(allocator, .{
            .archive_entry = .{
                .archive_path = arch_path_dup,
                .entry_name = entry_name_dup,
                .seek_info = .{
                    .indexed = .{
                        .header_zip_offset = entry.header_zip_offset,
                        .file_offset = entry.file_offset,
                        .uncompressed_size = entry.uncompressed_size,
                        .compression_method = entry.compression_method,
                    },
                },
            },
        });
    }

    std.mem.sort(MediaEntry, entries.items, {}, struct {
        fn lessThan(_: void, a: MediaEntry, b: MediaEntry) bool {
            return naturalPathLessThanIgnoreCase(
                a.getPath(),
                b.getPath(),
            );
        }
    }.lessThan);

    try list.appendSlice(allocator, entries.items);
    entries.deinit(allocator);
}

/// Reads and decompresses a single archive entry from a CBZ container.
///
/// Allocates memory for decompressed bytes using `alloc`. If `max_bytes` is
/// provided, limits the output buffer length to `max_bytes`.
pub fn decompressCbzMediaEntry(
    alloc: std.mem.Allocator,
    io: std.Io,
    entry: ArchiveMediaEntry,
    max_bytes: ?usize,
) !DecompressCbzResult {
    const start_read = std.Io.Clock.awake.now(io);
    var file = try std.Io.Dir.openFile(
        std.Io.Dir.cwd(),
        io,
        entry.archive_path,
        .{},
    );
    defer file.close(io);

    // Sized to 128KB:
    // - In Zig 0.17.0, `std.compress.flate.Decompress` pulls from
    //   `f_reader.interface` bit-by-bit. A 4KB reader buffer forced ~188
    //   `fileReadPositional` syscalls per 1.1MB compressed page. 128KB drops
    //   syscalls to ~10 (19x reduction) and matches typical CPU L2 cache
    //   boundaries.
    // - Sized comfortably on the stack (< 192KB combined with `flate_buf`),
    //   using < 1.2% of the worker thread's 16MB default stack
    //   (`std.Thread.SpawnConfig.default_stack_size`), completely avoiding heap
    //   allocation, lock contention, and memory fragmentation.
    var reader_buf: [128 * 1024]u8 = undefined;
    var f_reader = file.reader(io, &reader_buf);

    var data_offset: u64 = undefined;
    var uncompressed_size: u64 = undefined;
    var compressed_size: u64 = undefined;
    var comp_method_enum: std.zip.CompressionMethod = undefined;

    switch (entry.seek_info) {
        .indexed => |seek| {
            try f_reader.seekTo(seek.file_offset);
            const local_header = try f_reader.interface.takeStruct(
                std.zip.LocalFileHeader,
                .little,
            );
            if (!std.mem.eql(
                u8,
                &local_header.signature,
                &std.zip.local_file_header_sig,
            )) {
                return error.ZipBadFileOffset;
            }

            data_offset = seek.file_offset +|
                @sizeOf(std.zip.LocalFileHeader) +|
                local_header.filename_len +| local_header.extra_len;
            uncompressed_size = seek.uncompressed_size;
            compressed_size = local_header.compressed_size;
            comp_method_enum = seek.compression_method;
            try f_reader.seekTo(data_offset);
        },
        .unindexed => {
            var iterator = try std.zip.Iterator.init(&f_reader);
            var stack_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            var fb: std.heap.BufferFirstAllocator = .init(&stack_buf, alloc);
            const temp_alloc = fb.allocator();

            var found = false;
            while (try iterator.next()) |zip_entry| {
                if (zip_entry.filename_len == 0) continue;

                try f_reader.seekTo(
                    zip_entry.header_zip_offset +|
                        @sizeOf(std.zip.CentralDirectoryFileHeader),
                );
                const name = try temp_alloc.alloc(u8, zip_entry.filename_len);
                defer temp_alloc.free(name);
                try f_reader.interface.readSliceAll(name);

                if (!std.mem.eql(u8, name, entry.entry_name)) continue;

                try f_reader.seekTo(zip_entry.file_offset);
                const local_header = try f_reader.interface.takeStruct(
                    std.zip.LocalFileHeader,
                    .little,
                );
                if (!std.mem.eql(
                    u8,
                    &local_header.signature,
                    &std.zip.local_file_header_sig,
                )) {
                    return error.ZipBadFileOffset;
                }

                data_offset = zip_entry.file_offset +|
                    @sizeOf(std.zip.LocalFileHeader) +|
                    local_header.filename_len +| local_header.extra_len;
                uncompressed_size = zip_entry.uncompressed_size;
                compressed_size = zip_entry.compressed_size;
                comp_method_enum = zip_entry.compression_method;
                try f_reader.seekTo(data_offset);
                found = true;
                break;
            }
            if (!found) return error.FileNotFound;
        },
    }

    if (uncompressed_size > max_cbz_entry_bytes) return error.FileTooBig;
    const target_len_u64 = if (max_bytes) |mb|
        @min(uncompressed_size, mb)
    else
        uncompressed_size;
    const target_len = std.math.cast(usize, target_len_u64) orelse
        return error.FileTooBig;

    const read_ns = start_read.untilNow(io, .awake).nanoseconds;
    const read_time_ms =
        @as(f64, @floatFromInt(@max(0, read_ns))) / 1_000_000.0;

    const out_buf = try alloc.alloc(u8, target_len);
    errdefer alloc.free(out_buf);

    const start_dec = std.Io.Clock.awake.now(io);
    switch (comp_method_enum) {
        .store => {
            try f_reader.interface.readSliceAll(out_buf);
        },
        .deflate => {
            // Sized to 64KB (`flate.max_window_len = history_len * 2` where
            // `history_len = 32768`):
            // Implements RFC 1951 Deflate's double-buffered LZ77 sliding
            // history window. Benchmarking confirmed that exceeding 64KB
            // yields no additional syscall gains.
            var flate_buf: [std.compress.flate.max_window_len]u8 = undefined;
            var decompress: std.compress.flate.Decompress = .init(
                &f_reader.interface,
                .raw,
                &flate_buf,
            );
            try decompress.reader.readSliceAll(out_buf);
        },
        else => return error.UnsupportedCompressionMethod,
    }

    const dec_ns = start_dec.untilNow(io, .awake).nanoseconds;
    const decompress_time_ms =
        @as(f64, @floatFromInt(@max(0, dec_ns))) / 1_000_000.0;
    return .{
        .bytes = out_buf,
        .read_time_ms = read_time_ms,
        .decompress_time_ms = decompress_time_ms,
        .compressed_size = compressed_size,
    };
}

/// Sorts media entries alphabetically by basename (case-insensitive) and
/// consolidates matching RAW and JPEG pairs into unified `.pair` entries.
fn sortAndConsolidateMediaEntries(
    entries: *std.ArrayList(MediaEntry),
    stack_raw_jpeg: bool,
) void {
    std.mem.sort(MediaEntry, entries.items, {}, struct {
        fn lessThan(_: void, a: MediaEntry, b: MediaEntry) bool {
            return std.ascii.lessThanIgnoreCase(
                a.getBasename(),
                b.getBasename(),
            );
        }
    }.lessThan);
    consolidateRawJpegPairs(entries, stack_raw_jpeg);
}

/// Scans image files within `dir_path`, verifies their file kinds, appends
/// filesystem entries, and performs alphabetical sorting and RAW+JPEG pair
/// consolidation. Respects cooperative cancellation via `cancel`.
pub fn scanDirectoryMediaEntries(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    entries: *std.ArrayList(MediaEntry),
    stack_raw_jpeg: bool,
    cancel: CancelCheck,
) !void {
    if (cancel.isCanceled()) return error.Canceled;

    var dir = try std.Io.Dir.openDir(
        std.Io.Dir.cwd(),
        io,
        dir_path,
        .{ .iterate = true },
    );
    defer dir.close(io);

    var it = dir.iterate();

    while (!cancel.isCanceled()) {
        const entry = (it.next(io) catch |err| switch (err) {
            error.Canceled => break,
            else => {
                std.log.warn(
                    "scanDirectoryMediaEntries iterate failed for '{s}': {}",
                    .{ dir_path, err },
                );
                break;
            },
        }) orelse break;
        if (isImageFile(entry.name)) {
            if (resolveEntryKind(dir, io, entry) == .file) {
                const full_path = try std.Io.Dir.path.join(
                    allocator,
                    &.{ dir_path, entry.name },
                );
                errdefer allocator.free(full_path);
                try entries.append(
                    allocator,
                    .{ .filesystem = .{ .path = full_path } },
                );
            }
        }
    }

    if (cancel.isCanceled()) return error.Canceled;

    sortAndConsolidateMediaEntries(entries, stack_raw_jpeg);
}

/// Dispatches media scanning across either a `.cbz` comic archive or a
/// filesystem target (directory or individual image file path), performing
/// sorting and RAW+JPEG pair consolidation.
pub fn scanTargetMediaEntries(
    allocator: std.mem.Allocator,
    io: std.Io,
    target_path: []const u8,
    is_dir: bool,
    entries: *std.ArrayList(MediaEntry),
    stack_raw_jpeg: bool,
    cancel: CancelCheck,
) !void {
    if (cancel.isCanceled()) return error.Canceled;
    if (isCbzFile(target_path)) {
        try scanCbzImageEntries(allocator, io, target_path, entries);
        if (cancel.isCanceled()) return error.Canceled;
    } else {
        const dir_path = if (is_dir)
            target_path
        else
            (std.Io.Dir.path.dirname(target_path) orelse ".");
        try scanDirectoryMediaEntries(
            allocator,
            io,
            dir_path,
            entries,
            stack_raw_jpeg,
            cancel,
        );
    }
}

fn isAllDotDots(path: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, path, "/\\");
    var count: usize = 0;
    while (it.next()) |comp| {
        if (!std.mem.eql(u8, comp, "..")) return false;
        count += 1;
    }
    return count > 0;
}

/// Strips trailing `/` and `\` path separators from `path` while preserving
/// filesystem roots (`"/"`, `"\\"`, or Windows drive roots such as `"C:\\"`).
pub fn trimTrailingSeparators(path: []const u8) []const u8 {
    if (path.len == 0) return path;
    const trimmed = std.mem.trimEnd(u8, path, "/\\");
    if (trimmed.len == 0) {
        return path[0..1];
    }
    if (trimmed.len == 2 and
        std.ascii.isAlphabetic(trimmed[0]) and
        trimmed[1] == ':' and
        path.len > 2)
    {
        return path[0..3];
    }
    return trimmed;
}

/// Computes the parent directory path of `dir` and writes it into `buf`,
/// handling root paths, relative `..` path chains, and forward/backward slash
/// separators. Returns `null` if at filesystem root.
pub fn getParentDirBuf(dir: []const u8, buf: []u8) ?[]const u8 {
    const trimmed = std.mem.trimEnd(u8, dir, "/\\");
    if (trimmed.len == 0) return null;

    if (isAllDotDots(trimmed)) {
        const sep = if (std.mem.findScalar(u8, trimmed, '\\') != null)
            "\\"
        else
            "/";
        return std.mem.print(buf, "{s}{s}..", .{ trimmed, sep }) catch |err| {
            std.log.warn(
                "Failed to format parent directory for '{s}': {}",
                .{ trimmed, err },
            );
            return null;
        };
    }

    var last_sep: ?usize = null;
    var i: usize = trimmed.len;
    while (i > 0) {
        i -= 1;
        if (trimmed[i] == '/' or trimmed[i] == '\\') {
            last_sep = i;
            break;
        }
    }

    if (last_sep) |sep_idx| {
        if (sep_idx == 0) {
            return trimmed[0..1];
        }
        if (sep_idx == 2 and
            std.ascii.isAlphabetic(trimmed[0]) and
            trimmed[1] == ':')
        {
            return trimmed[0..3];
        }
        return trimmed[0..sep_idx];
    }

    if (std.mem.eql(u8, trimmed, ".")) {
        return "..";
    }

    const is_win_drive = trimmed.len == 2 and
        std.ascii.isAlphabetic(trimmed[0]) and
        trimmed[1] == ':';
    if (std.mem.eql(u8, trimmed, "/") or is_win_drive) {
        return null;
    }

    return ".";
}

/// Resolves `entry.kind`, following symbolic links via `dir.statFile` when
/// `entry.kind == .sym_link`. Returns `null` if a symbolic link is hidden,
/// broken, or inaccessible.
pub inline fn resolveEntryKind(
    dir: std.Io.Dir,
    io: std.Io,
    entry: std.Io.Dir.Entry,
) ?std.Io.File.Kind {
    if (entry.kind != .sym_link) return entry.kind;
    if (std.mem.startsWith(u8, entry.name, ".")) return null;
    const s = dir.statFile(io, entry.name, .{}) catch return null;
    return s.kind;
}

/// Maps a filesystem or archive I/O error into the corresponding
/// `EntryScanState` badge variant (`.permission_denied` vs `.failed`).
fn mapScanError(err: anyerror) EntryScanState {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied => .permission_denied,
        else => .failed,
    };
}

/// Scans `folder_path` (either a filesystem directory or `.cbz` archive) and
/// returns its `EntryScanState`: `.scanned` with image and subdirectory counts,
/// `.permission_denied` when access is denied, or `.failed` on I/O or archive
/// corruption errors.
pub fn scanFolderContents(
    io: std.Io,
    folder_path: []const u8,
) EntryScanState {
    if (isCbzFile(folder_path)) {
        var counts: EntryScanCounts = .{};
        var file = std.Io.Dir.openFile(
            std.Io.Dir.cwd(),
            io,
            folder_path,
            .{},
        ) catch |err| return mapScanError(err);
        defer file.close(io);

        // Sized to 64KB to minimize positional pread syscalls during rapid
        // central directory traversal when counting archive pages.
        var reader_buf: [64 * 1024]u8 = undefined;
        var f_reader = file.reader(io, &reader_buf);
        var iterator = std.zip.Iterator.init(&f_reader) catch |err| {
            return mapScanError(err);
        };

        var name_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        while (true) {
            const entry = (iterator.next() catch |err| {
                return mapScanError(err);
            }) orelse break;
            if (entry.filename_len == 0 or
                entry.filename_len > name_buf.len) continue;
            const hdr_size = @sizeOf(std.zip.CentralDirectoryFileHeader);
            f_reader.seekTo(entry.header_zip_offset +| hdr_size) catch |err| {
                return mapScanError(err);
            };
            const entry_name = name_buf[0..entry.filename_len];
            f_reader.interface.readSliceAll(entry_name) catch |err| {
                return mapScanError(err);
            };
            if (isImageFile(entry_name)) {
                counts.image_count += 1;
            }
        }
        return .{ .scanned = counts };
    }

    var dir = std.Io.Dir.openDir(
        std.Io.Dir.cwd(),
        io,
        folder_path,
        .{ .iterate = true },
    ) catch |err| {
        std.log.debug(
            "scanFolderContents openDir failed for '{s}': {}",
            .{ folder_path, err },
        );
        return mapScanError(err);
    };
    defer dir.close(io);

    var counts: EntryScanCounts = .{};
    var it = dir.iterate();
    while (true) {
        const entry = (it.next(io) catch |err| {
            std.log.debug(
                "scanFolderContents iterate failed for '{s}': {}",
                .{ folder_path, err },
            );
            return mapScanError(err);
        }) orelse break;
        const kind = resolveEntryKind(dir, io, entry) orelse continue;
        if (kind == .file) {
            if (isImageFile(entry.name) or isCbzFile(entry.name)) {
                counts.image_count += 1;
            }
        } else if (kind == .directory) {
            if (!std.mem.startsWith(u8, entry.name, ".")) {
                counts.subdir_count += 1;
            }
        }
    }
    return .{ .scanned = counts };
}

/// Unscanned directory or archive entry paired with its stable index in the
/// parent `DirectoryEntry` list for O(1) Stage-2 scan result updates.
pub const UnscannedDirectoryTarget = struct {
    entry_index: usize,
    path: []const u8,
};

/// Frees each owned `path` in `targets` and then frees `targets` itself using
/// `allocator`.
pub fn freeUnscannedDirectoryTargets(
    allocator: std.mem.Allocator,
    targets: []const UnscannedDirectoryTarget,
) void {
    for (targets) |t| allocator.free(t.path);
    allocator.free(targets);
}

/// Collects and duplicates the full filesystem paths and entry indices of all
/// `.unscanned` directory and archive entries in `items` with non-empty
/// `full_path`. Returns `null` without allocating if none are present.
pub fn collectUnscannedDirectoryTargets(
    allocator: std.mem.Allocator,
    items: []const DirectoryEntry,
) !?[]UnscannedDirectoryTarget {
    if (items.len == 0) return null;

    var count: usize = 0;
    for (items) |entry| {
        if (entry.getScanState()) |scan| {
            if (scan == .unscanned and entry.getFullPath().len > 0) {
                count += 1;
            }
        }
    }
    if (count == 0) return null;

    const targets = try allocator.alloc(UnscannedDirectoryTarget, count);
    var filled: usize = 0;
    errdefer {
        for (targets[0..filled]) |t| allocator.free(t.path);
        allocator.free(targets);
    }
    for (items, 0..) |entry, idx| {
        if (entry.getScanState()) |scan| {
            if (scan == .unscanned and entry.getFullPath().len > 0) {
                targets[filled] = .{
                    .entry_index = idx,
                    .path = try allocator.dupe(u8, entry.getFullPath()),
                };
                filled += 1;
            }
        }
    }
    std.debug.assert(filled == count);
    return targets;
}

/// Scans immediate non-hidden child subdirectories and CBZ archives within
/// `dir_path`, populates `entries` with initialized `.unscanned`
/// DirectoryEntry records, and returns the count of image files directly
/// present in `dir_path`.
pub fn scanDirectoryEntries(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    entries: *std.ArrayList(DirectoryEntry),
) !usize {
    const start_len = entries.items.len;
    errdefer {
        for (entries.items[start_len..]) |entry| {
            if (entry.getName().len > 0) allocator.free(entry.getName());
            if (entry.getFullPath().len > 0) {
                allocator.free(entry.getFullPath());
            }
        }
        entries.shrinkRetainingCapacity(start_len);
    }

    // Reserve initial unused capacity for up to 32 subfolder entries to avoid
    // heap reallocation churn during directory scanning.
    try entries.ensureUnusedCapacity(allocator, 32);

    var dir = try std.Io.Dir.openDir(
        std.Io.Dir.cwd(),
        io,
        dir_path,
        .{ .iterate = true },
    );
    defer dir.close(io);

    var current_dir_images: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const kind = resolveEntryKind(dir, io, entry) orelse continue;
        if (kind == .file and isSupportedFile(entry.name)) {
            current_dir_images += 1;
        }

        const is_dir_entry = (kind == .directory);
        const is_cbz_entry = (kind == .file and isCbzFile(entry.name));

        if (is_dir_entry or is_cbz_entry) {
            if (std.mem.startsWith(u8, entry.name, ".")) continue;

            const full_path = try std.Io.Dir.path.join(
                allocator,
                &.{ dir_path, entry.name },
            );
            errdefer if (full_path.len > 0) allocator.free(full_path);
            const name = try allocator.dupe(u8, entry.name);
            errdefer if (name.len > 0) allocator.free(name);

            if (is_cbz_entry) {
                try entries.append(allocator, .{
                    .archive_file = .{
                        .name = name,
                        .full_path = full_path,
                        .scan = .unscanned,
                        .archive_type = .cbz,
                    },
                });
            } else {
                try entries.append(allocator, .{
                    .directory = .{
                        .name = name,
                        .full_path = full_path,
                        .scan = .unscanned,
                    },
                });
            }
        }
    }

    std.mem.sort(DirectoryEntry, entries.items[start_len..], {}, struct {
        fn lessThan(_: void, a: DirectoryEntry, b: DirectoryEntry) bool {
            return std.ascii.lessThanIgnoreCase(a.getName(), b.getName());
        }
    }.lessThan);

    return current_dir_images;
}

/// Returns the lexical leaf basename of `path` after stripping trailing
/// separators (`/` and `\`), without performing filesystem I/O.
pub fn getStaticChildBasename(path: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/\\");
    var i = trimmed.len;
    while (i > 0) {
        i -= 1;
        if (trimmed[i] == '/' or trimmed[i] == '\\') {
            return trimmed[i + 1 ..];
        }
    }
    return trimmed;
}

/// Resolves and returns the leaf basename of `path`. If `path` ends in `.` or
/// `..`, resolves the real filesystem path into `buf` to return the actual
/// directory name.
pub fn getChildBasename(io: std.Io, path: []const u8, buf: []u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/\\");
    const base = getStaticChildBasename(trimmed);
    if (std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) {
        if (std.Io.Dir.openDir(std.Io.Dir.cwd(), io, trimmed, .{})) |dir| {
            var mut_dir = dir;
            defer mut_dir.close(io);
            if (mut_dir.realPath(io, buf)) |len| {
                return getStaticChildBasename(buf[0..len]);
            } else |err| {
                std.log.debug(
                    "realPath failed for '{s}': {}",
                    .{ trimmed, err },
                );
            }
        } else |err| {
            std.log.debug("openDir failed for '{s}': {}", .{ trimmed, err });
        }
    }
    return base;
}

test "getStaticChildBasename" {
    try std.testing.expectEqualStrings(
        "home",
        getStaticChildBasename("/home/"),
    );
    try std.testing.expectEqualStrings(
        "bar",
        getStaticChildBasename("foo/bar"),
    );
    try std.testing.expectEqualStrings(
        "",
        getStaticChildBasename("/"),
    );
    try std.testing.expectEqualStrings(
        ".",
        getStaticChildBasename("/tmp/./"),
    );
    try std.testing.expectEqualStrings(
        "..",
        getStaticChildBasename("foo/.."),
    );
}

test "getChildBasename" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "child_dir/nested");

    var dot_path_buf: [128]u8 = undefined;
    const dot_path = try std.mem.print(
        &dot_path_buf,
        ".zig-cache/tmp/{s}/child_dir/.",
        .{tmp.sub_path},
    );

    var dotdot_path_buf: [128]u8 = undefined;
    const dotdot_path = try std.mem.print(
        &dotdot_path_buf,
        ".zig-cache/tmp/{s}/child_dir/nested/..",
        .{tmp.sub_path},
    );

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(
        "child_dir",
        getChildBasename(io, dot_path, &buf),
    );
    try std.testing.expectEqualStrings(
        "child_dir",
        getChildBasename(io, dotdot_path, &buf),
    );
}

test "CBZ file functions and archive path parsing" {
    try std.testing.expect(isCbzFile("comic.cbz"));
    try std.testing.expect(isCbzFile("path/to/manga.CBZ"));
    try std.testing.expect(!isCbzFile("image.png"));
    try std.testing.expect(isSupportedFile("comic.cbz"));

    const parsed = parseArchiveEntryPath("comic.cbz::pages/page01.jpg");
    try std.testing.expect(parsed != null);
    try std.testing.expectEqualStrings("comic.cbz", parsed.?.archive_path);
    try std.testing.expectEqualStrings("pages/page01.jpg", parsed.?.entry_name);

    try std.testing.expectEqual(
        null,
        parseArchiveEntryPath("regular_path.jpg"),
    );
}

test "isRawFile and isImageExtension recognition" {
    try std.testing.expect(isRawFile("photo.arw"));
    try std.testing.expect(isRawFile("photo.ARW"));
    try std.testing.expect(isRawFile("photo.raf"));
    try std.testing.expect(isRawFile("photo.RAF"));
    try std.testing.expect(isRawFile("photo.cr2"));
    try std.testing.expect(isRawFile("photo.nef"));
    try std.testing.expect(isRawFile("photo.dng"));
    try std.testing.expect(isRawFile("photo.orf"));
    try std.testing.expect(isRawFile("photo.rw2"));
    try std.testing.expect(isRawFile("photo.pef"));

    try std.testing.expect(!isRawFile("photo.jpg"));
    try std.testing.expect(!isRawFile("photo.png"));
    try std.testing.expect(!isRawFile("._photo.arw")); // AppleDouble ignored

    try std.testing.expect(isImageFile("photo.arw"));
    try std.testing.expect(isImageFile("photo.raf"));
    try std.testing.expect(isSupportedFile("photo.arw"));
    try std.testing.expect(isSupportedFile("photo.raf"));
}

test "scanCbzImageEntries on sample archive" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    var entries: std.ArrayList(MediaEntry) = .empty;
    defer {
        for (entries.items) |e| e.deinit(allocator);
        entries.deinit(allocator);
    }

    try scanCbzImageEntries(allocator, io, "testfiles/sample.cbz", &entries);
    try std.testing.expectEqual(@as(usize, 2), entries.items.len);
    try std.testing.expectEqualStrings(
        "000_0_1024x682.jpg",
        entries.items[0].archive_entry.entry_name,
    );
    try std.testing.expect(
        entries.items[0].archive_entry.seek_info == .indexed,
    );
}

test "vfs scanCbzImageEntries O(1) central directory seek" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    var entries: std.ArrayList(MediaEntry) = .empty;
    defer {
        for (entries.items) |e| e.deinit(allocator);
        entries.deinit(allocator);
    }

    try scanCbzImageEntries(allocator, io, "testfiles/sample.cbz", &entries);
    try std.testing.expectEqual(@as(usize, 2), entries.items.len);

    const first = entries.items[0].archive_entry;
    try std.testing.expect(first.seek_info == .indexed);
    try std.testing.expect(first.seek_info.indexed.uncompressed_size > 0);
    try std.testing.expect(first.seek_info.indexed.header_zip_offset > 0);

    const second = entries.items[1].archive_entry;
    try std.testing.expect(second.seek_info.indexed.file_offset > 0);
}

test "scanCbzImageEntries utilizes scan arena" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    var scan_arena = std.heap.ArenaAllocator.init(allocator);
    defer scan_arena.deinit();
    const scan_alloc = scan_arena.allocator();

    var entries: std.ArrayList(MediaEntry) = .empty;
    defer entries.deinit(scan_alloc);

    try scanCbzImageEntries(
        scan_alloc,
        io,
        "testfiles/sample.cbz",
        &entries,
    );
    try std.testing.expectEqual(@as(usize, 2), entries.items.len);
    try std.testing.expectEqualStrings(
        "000_0_1024x682.jpg",
        entries.items[0].archive_entry.entry_name,
    );
    try std.testing.expect(
        entries.items[0].archive_entry.seek_info == .indexed,
    );
}

test "scanDirectoryEntries includes CBZ and scanFolderContents counts" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    try std.testing.expectEqual(
        @as(usize, 2),
        scanFolderContents(io, "testfiles/sample.cbz").scanned.image_count,
    );

    var dir_entries: std.ArrayList(DirectoryEntry) = .empty;
    defer {
        for (dir_entries.items) |e| {
            allocator.free(e.getName());
            if (e.getFullPath().len > 0) allocator.free(e.getFullPath());
        }
        dir_entries.deinit(allocator);
    }

    _ = try scanDirectoryEntries(allocator, io, "testfiles", &dir_entries);
    var found_cbz = false;
    for (dir_entries.items) |e| {
        if (std.mem.eql(u8, e.getName(), "sample.cbz")) {
            found_cbz = true;
            try std.testing.expectEqual(
                EntryScanState.unscanned,
                e.getScanState().?,
            );
            break;
        }
    }
    try std.testing.expect(found_cbz);
}

test "scanDirectoryEntries - nested directory hierarchy" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [128]u8 = undefined;
    const tmp_dir_path = try std.mem.print(
        &path_buf,
        ".zig-cache/tmp/{s}",
        .{tmp.sub_path},
    );

    // Setup directory structure
    try tmp.dir.createDirPath(io, "sub_b");
    try tmp.dir.createDirPath(io, "sub_a");
    try tmp.dir.createDirPath(io, "sub_empty");

    // Create test files
    {
        var f0 = try tmp.dir.createFile(io, "root.png", .{});
        f0.close(io);

        var f1 = try tmp.dir.createFile(io, "sub_b/img1.png", .{});
        f1.close(io);
        var f2 = try tmp.dir.createFile(io, "sub_b/img2.jpg", .{});
        f2.close(io);
        var f3 = try tmp.dir.createFile(io, "sub_b/txt1.txt", .{});
        f3.close(io);

        var f4 = try tmp.dir.createFile(io, "sub_a/pic.webp", .{});
        f4.close(io);
    }

    var entries: std.ArrayList(DirectoryEntry) = .empty;
    defer {
        for (entries.items) |e| {
            allocator.free(e.getName());
            if (e.getFullPath().len > 0) allocator.free(e.getFullPath());
        }
        entries.deinit(allocator);
    }

    const img_count = try scanDirectoryEntries(
        allocator,
        io,
        tmp_dir_path,
        &entries,
    );

    try std.testing.expectEqual(@as(usize, 1), img_count);
    try std.testing.expectEqual(@as(usize, 3), entries.items.len);

    var exp_buf: [160]u8 = undefined;
    const sep = std.Io.Dir.path.sep;

    // Index 0: sub_a
    try std.testing.expectEqualStrings("sub_a", entries.items[0].getName());
    try std.testing.expectEqualStrings(
        try std.mem.print(&exp_buf, "{s}{c}sub_a", .{ tmp_dir_path, sep }),
        entries.items[0].getFullPath(),
    );
    try std.testing.expectEqual(
        EntryScanState.unscanned,
        entries.items[0].directory.scan,
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        scanFolderContents(
            io,
            entries.items[0].getFullPath(),
        ).scanned.image_count,
    );

    // Index 1: sub_b
    try std.testing.expectEqualStrings("sub_b", entries.items[1].getName());
    try std.testing.expectEqualStrings(
        try std.mem.print(&exp_buf, "{s}{c}sub_b", .{ tmp_dir_path, sep }),
        entries.items[1].getFullPath(),
    );
    try std.testing.expectEqual(
        EntryScanState.unscanned,
        entries.items[1].directory.scan,
    );
    try std.testing.expectEqual(
        @as(usize, 2),
        scanFolderContents(
            io,
            entries.items[1].getFullPath(),
        ).scanned.image_count,
    );

    // Index 2: sub_empty
    try std.testing.expectEqualStrings("sub_empty", entries.items[2].getName());
    try std.testing.expectEqualStrings(
        try std.mem.print(&exp_buf, "{s}{c}sub_empty", .{ tmp_dir_path, sep }),
        entries.items[2].getFullPath(),
    );
    try std.testing.expectEqual(
        EntryScanState.unscanned,
        entries.items[2].directory.scan,
    );
    try std.testing.expectEqual(
        @as(usize, 0),
        scanFolderContents(
            io,
            entries.items[2].getFullPath(),
        ).scanned.image_count,
    );
}

test "scanCbzImageEntries - scans archive entries using 64KB reader buffer" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    const cbz_path = "testfiles/sample.cbz";
    var file = try std.Io.Dir.openFile(std.Io.Dir.cwd(), io, cbz_path, .{});
    file.close(io);

    var entries: std.ArrayList(MediaEntry) = .empty;
    defer {
        for (entries.items) |e| e.deinit(allocator);
        entries.deinit(allocator);
    }

    try scanCbzImageEntries(allocator, io, cbz_path, &entries);
    try std.testing.expectEqual(@as(usize, 2), entries.items.len);
    try std.testing.expectEqualStrings(
        "000_0_1024x682.jpg",
        entries.items[0].archive_entry.entry_name,
    );
}

test "decompressCbzMediaEntry - deflate entry with 128KB buffer" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    const cbz_path = "testfiles/sample.cbz";
    var file = try std.Io.Dir.openFile(std.Io.Dir.cwd(), io, cbz_path, .{});
    file.close(io);

    const entry = ArchiveMediaEntry{
        .archive_path = cbz_path,
        .entry_name = "000_0_1024x682.jpg",
    };

    const res = try decompressCbzMediaEntry(allocator, io, entry, null);
    defer allocator.free(res.bytes);

    try std.testing.expectEqual(@as(usize, 58713), res.bytes.len);
    try std.testing.expectEqual(@as(u64, 57867), res.compressed_size);
    try std.testing.expect(res.compressed_size != res.bytes.len);
    try std.testing.expect(res.decompress_time_ms >= 0.0);

    // Partial prefix read (max_bytes = 4096)
    const prefix_res = try decompressCbzMediaEntry(allocator, io, entry, 4096);
    defer allocator.free(prefix_res.bytes);
    try std.testing.expectEqual(@as(usize, 4096), prefix_res.bytes.len);
    try std.testing.expectEqualSlices(
        u8,
        res.bytes[0..4096],
        prefix_res.bytes,
    );

    // Oversized uncompressed_size is rejected with error.FileTooBig
    const oversized_entry = ArchiveMediaEntry{
        .archive_path = cbz_path,
        .entry_name = "000_0_1024x682.jpg",
        .seek_info = .{
            .indexed = .{
                .header_zip_offset = 0,
                .file_offset = 0,
                .uncompressed_size = max_cbz_entry_bytes + 1,
                .compression_method = .deflate,
            },
        },
    };
    try std.testing.expectError(
        error.FileTooBig,
        decompressCbzMediaEntry(allocator, io, oversized_entry, null),
    );
}

test "getParentDirBuf - path variations and edge cases" {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;

    // Relative nested path
    try std.testing.expectEqualStrings("a", getParentDirBuf("a/b", &buf).?);
    try std.testing.expectEqualStrings("a/b", getParentDirBuf("a/b/c", &buf).?);

    // Trailing slashes
    try std.testing.expectEqualStrings("a", getParentDirBuf("a/b/", &buf).?);
    try std.testing.expectEqualStrings(
        "a/b",
        getParentDirBuf("a/b/c/", &buf).?,
    );

    // Single-component relative path steps up to "."
    try std.testing.expectEqualStrings(".", getParentDirBuf("photos", &buf).?);

    // Current directory "." steps up to ".."
    try std.testing.expectEqualStrings("..", getParentDirBuf(".", &buf).?);

    // Parent directory ".." steps up to "../.."
    try std.testing.expectEqualStrings("../..", getParentDirBuf("..", &buf).?);
    try std.testing.expectEqualStrings(
        "../../..",
        getParentDirBuf("../..", &buf).?,
    );

    // Root directory returns null
    try std.testing.expect(getParentDirBuf("/", &buf) == null);
    try std.testing.expect(getParentDirBuf("///", &buf) == null);

    // Empty path returns null
    try std.testing.expect(getParentDirBuf("", &buf) == null);
}

test "vfs trimTrailingSeparators and getParentDirBuf" {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;

    try std.testing.expectEqualStrings("/", trimTrailingSeparators("/"));
    try std.testing.expectEqualStrings(".", getParentDirBuf("photo", &buf).?);
    try std.testing.expectEqualStrings(
        "photos",
        getParentDirBuf("photos/item.png", &buf).?,
    );
    try std.testing.expect(getParentDirBuf("/", &buf) == null);
}

test "getPathStem and isJpegFile" {
    try std.testing.expectEqualStrings("photo", getPathStem("photo.jpg"));
    try std.testing.expectEqualStrings("photo", getPathStem("photo.ARW"));
    try std.testing.expectEqualStrings(
        "photo",
        getPathStem("sub/dir/photo.nef"),
    );
    try std.testing.expectEqualStrings(
        "test.archive",
        getPathStem("test.archive.jpeg"),
    );

    try std.testing.expect(isJpegFile("img.jpg"));
    try std.testing.expect(isJpegFile("img.JPEG"));
    try std.testing.expect(!isJpegFile("img.arw"));
    try std.testing.expect(!isJpegFile("._img.jpg"));
}

test "consolidateRawJpegPairs - bidirectional pairing and unmatched isolation" {
    const allocator = std.testing.allocator;

    var list: std.ArrayList(MediaEntry) = .empty;
    defer {
        for (list.items) |item| item.deinit(allocator);
        list.deinit(allocator);
    }

    // 1. Sony ARW (< .JPG in alphabetical order)
    const arw1 = try allocator.dupe(u8, "DSC00941.ARW");
    const jpg1 = try allocator.dupe(u8, "DSC00941.JPG");
    try list.append(allocator, .{ .filesystem = .{ .path = arw1 } });
    try list.append(allocator, .{ .filesystem = .{ .path = jpg1 } });

    // 2. Nikon NEF (> .JPG in alphabetical order)
    const jpg2 = try allocator.dupe(u8, "DSC_0002.JPG");
    const nef2 = try allocator.dupe(u8, "DSC_0002.NEF");
    try list.append(allocator, .{ .filesystem = .{ .path = jpg2 } });
    try list.append(allocator, .{ .filesystem = .{ .path = nef2 } });

    // 3. Unmatched standalone PNG
    const png3 = try allocator.dupe(u8, "single.png");
    try list.append(allocator, .{ .filesystem = .{ .path = png3 } });

    // 4. Unmatched standalone RAW
    const raw4 = try allocator.dupe(u8, "lone.raf");
    try list.append(allocator, .{ .filesystem = .{ .path = raw4 } });

    try std.testing.expectEqual(@as(usize, 6), list.items.len);

    consolidateRawJpegPairs(&list, true);

    // Should collapse 6 entries to 4 entries (2 pairs + 2 standalone)
    try std.testing.expectEqual(@as(usize, 4), list.items.len);

    // Pair 1: DSC00941 (ARW + JPG)
    try std.testing.expect(list.items[0].isPair());
    try std.testing.expectEqualStrings(
        "DSC00941.ARW",
        list.items[0].getRawPath().?,
    );
    try std.testing.expectEqualStrings(
        "DSC00941.JPG",
        list.items[0].getJpegPath().?,
    );

    // Pair 2: DSC_0002 (NEF + JPG)
    try std.testing.expect(list.items[1].isPair());
    try std.testing.expectEqualStrings(
        "DSC_0002.NEF",
        list.items[1].getRawPath().?,
    );
    try std.testing.expectEqualStrings(
        "DSC_0002.JPG",
        list.items[1].getJpegPath().?,
    );

    // Standalone 3: single.png
    try std.testing.expect(!list.items[2].isPair());
    try std.testing.expectEqualStrings("single.png", list.items[2].getPath());

    // Standalone 4: lone.raf
    try std.testing.expect(!list.items[3].isPair());
    try std.testing.expectEqualStrings("lone.raf", list.items[3].getPath());
}

test "vfs consolidateRawJpegPairs case insensitivity" {
    const allocator = std.testing.allocator;

    var list: std.ArrayList(MediaEntry) = .empty;
    defer {
        for (list.items) |item| item.deinit(allocator);
        list.deinit(allocator);
    }

    const raw = try allocator.dupe(u8, "img.CR2");
    const jpg = try allocator.dupe(u8, "img.jpg");
    try list.append(allocator, .{ .filesystem = .{ .path = raw } });
    try list.append(allocator, .{ .filesystem = .{ .path = jpg } });

    consolidateRawJpegPairs(&list, true);

    try std.testing.expectEqual(@as(usize, 1), list.items.len);
    try std.testing.expect(list.items[0].isPair());
    try std.testing.expectEqualStrings(
        "img.CR2",
        list.items[0].getRawPath().?,
    );
    try std.testing.expectEqualStrings(
        "img.jpg",
        list.items[0].getJpegPath().?,
    );
}

test "consolidateRawJpegPairs - interleaved formats with identical stem" {
    const allocator = std.testing.allocator;

    var list: std.ArrayList(MediaEntry) = .empty;
    defer {
        for (list.items) |item| item.deinit(allocator);
        list.deinit(allocator);
    }

    // Alphabetical order: .ARW < .bmp < .JPG
    const arw = try allocator.dupe(u8, "DSC001.ARW");
    const bmp = try allocator.dupe(u8, "DSC001.bmp");
    const jpg = try allocator.dupe(u8, "DSC001.JPG");
    try list.append(allocator, .{ .filesystem = .{ .path = arw } });
    try list.append(allocator, .{ .filesystem = .{ .path = bmp } });
    try list.append(allocator, .{ .filesystem = .{ .path = jpg } });

    consolidateRawJpegPairs(&list, true);

    // Should collapse 3 entries to 2 (1 pair + 1 standalone bmp)
    try std.testing.expectEqual(@as(usize, 2), list.items.len);
    try std.testing.expect(list.items[0].isPair());
    try std.testing.expectEqualStrings(
        "DSC001.ARW",
        list.items[0].getRawPath().?,
    );
    try std.testing.expectEqualStrings(
        "DSC001.JPG",
        list.items[0].getJpegPath().?,
    );

    try std.testing.expect(!list.items[1].isPair());
    try std.testing.expectEqualStrings("DSC001.bmp", list.items[1].getPath());
}

test "consolidateRawJpegPairs - disabled stacking leaves entries unchanged" {
    const allocator = std.testing.allocator;

    var list: std.ArrayList(MediaEntry) = .empty;
    defer {
        for (list.items) |item| item.deinit(allocator);
        list.deinit(allocator);
    }

    const arw = try allocator.dupe(u8, "DSC001.ARW");
    const jpg = try allocator.dupe(u8, "DSC001.JPG");
    try list.append(allocator, .{ .filesystem = .{ .path = arw } });
    try list.append(allocator, .{ .filesystem = .{ .path = jpg } });

    consolidateRawJpegPairs(&list, false);

    try std.testing.expectEqual(@as(usize, 2), list.items.len);
    try std.testing.expect(!list.items[0].isPair());
    try std.testing.expect(!list.items[1].isPair());
}

test "consolidateRawJpegPairs - multi-pair stem and compacted tail" {
    const allocator = std.testing.allocator;

    var list: std.ArrayList(MediaEntry) = .empty;
    defer {
        for (list.items) |item| item.deinit(allocator);
        list.deinit(allocator);
    }

    const paths = [_][]const u8{
        "A.bmp",
        "A.ARW",
        "A.DNG",
        "A.JPEG",
        "A.JPG",
        "B.RAF",
        "B.JPG",
        "C.png",
    };
    for (paths) |p| {
        const dup = try allocator.dupe(u8, p);
        try list.append(allocator, .{ .filesystem = .{ .path = dup } });
    }

    consolidateRawJpegPairs(&list, true);

    // A: [A.bmp, pair(A.ARW, A.JPEG), pair(A.DNG, A.JPG)]
    // B: [pair(B.RAF, B.JPG)]
    // C: [C.png]
    try std.testing.expectEqual(@as(usize, 5), list.items.len);
    try std.testing.expectEqualStrings("A.bmp", list.items[0].getPath());
    try std.testing.expect(list.items[1].isPair());
    try std.testing.expectEqualStrings("A.ARW", list.items[1].getRawPath().?);
    try std.testing.expectEqualStrings("A.JPEG", list.items[1].getJpegPath().?);
    try std.testing.expect(list.items[2].isPair());
    try std.testing.expectEqualStrings("A.DNG", list.items[2].getRawPath().?);
    try std.testing.expectEqualStrings("A.JPG", list.items[2].getJpegPath().?);
    try std.testing.expect(list.items[3].isPair());
    try std.testing.expectEqualStrings("B.RAF", list.items[3].getRawPath().?);
    try std.testing.expectEqualStrings("B.JPG", list.items[3].getJpegPath().?);
    try std.testing.expectEqualStrings("C.png", list.items[4].getPath());
}

test "scanFolderContents and mapScanError classify errors and corrupt CBZ" {
    const io = std.Io.Threaded.global_single_threaded.io();

    try std.testing.expectEqual(
        EntryScanState.permission_denied,
        mapScanError(error.AccessDenied),
    );
    try std.testing.expectEqual(
        EntryScanState.permission_denied,
        mapScanError(error.PermissionDenied),
    );
    try std.testing.expectEqual(
        EntryScanState.failed,
        mapScanError(error.FileNotFound),
    );

    // Non-existent directory -> .failed
    try std.testing.expectEqual(
        EntryScanState.failed,
        scanFolderContents(io, "testfiles/does_not_exist_dir"),
    );

    // Corrupt CBZ archive -> .failed
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [128]u8 = undefined;
    const corrupt_cbz = try std.mem.print(
        &path_buf,
        ".zig-cache/tmp/{s}/corrupt.cbz",
        .{tmp.sub_path},
    );
    {
        var f = try tmp.dir.createFile(io, "corrupt.cbz", .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "not a valid zip archive");
    }
    try std.testing.expectEqual(
        EntryScanState.failed,
        scanFolderContents(io, corrupt_cbz),
    );
}

test "scanDirectoryEntries and scanFolderContents follow symlinks" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "target_dir");
    {
        var f = try tmp.dir.createFile(io, "target_dir/real.jpg", .{});
        f.close(io);
    }
    try tmp.dir.createDirPath(io, "scan_root");

    try tmp.dir.symLink(io, "../target_dir", "scan_root/linked_dir", .{
        .is_directory = true,
    });
    try tmp.dir.symLink(
        io,
        "../target_dir/real.jpg",
        "scan_root/linked.jpg",
        .{},
    );
    try tmp.dir.symLink(
        io,
        "../target_dir/real.jpg",
        "scan_root/.hidden_link.jpg",
        .{},
    );
    try tmp.dir.symLink(io, "../missing.jpg", "scan_root/broken.jpg", .{});

    var path_buf: [128]u8 = undefined;
    const scan_root = try std.mem.print(
        &path_buf,
        ".zig-cache/tmp/{s}/scan_root",
        .{tmp.sub_path},
    );

    try std.testing.expectEqual(
        @as(usize, 1),
        scanFolderContents(io, scan_root).scanned.image_count,
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        scanFolderContents(io, scan_root).scanned.subdir_count,
    );

    var entries: std.ArrayList(DirectoryEntry) = .empty;
    defer {
        for (entries.items) |e| {
            allocator.free(e.getName());
            if (e.getFullPath().len > 0) allocator.free(e.getFullPath());
        }
        entries.deinit(allocator);
    }
    const direct_imgs = try scanDirectoryEntries(
        allocator,
        io,
        scan_root,
        &entries,
    );
    try std.testing.expectEqual(@as(usize, 1), direct_imgs);
    try std.testing.expectEqual(@as(usize, 1), entries.items.len);
    try std.testing.expectEqualStrings(
        "linked_dir",
        entries.items[0].getName(),
    );
}

test "trimTrailingSeparators preserves root paths and strips trailing slashes" {
    try std.testing.expectEqualStrings("", trimTrailingSeparators(""));
    try std.testing.expectEqualStrings("/", trimTrailingSeparators("/"));
    try std.testing.expectEqualStrings("/", trimTrailingSeparators("///"));
    try std.testing.expectEqualStrings("\\", trimTrailingSeparators("\\"));
    try std.testing.expectEqualStrings(
        "/usr/local",
        trimTrailingSeparators("/usr/local/"),
    );
    try std.testing.expectEqualStrings(
        "/usr/local",
        trimTrailingSeparators("/usr/local"),
    );
    try std.testing.expectEqualStrings("C:\\", trimTrailingSeparators("C:\\"));
    try std.testing.expectEqualStrings("C:/", trimTrailingSeparators("C:/"));
    try std.testing.expectEqualStrings("C:", trimTrailingSeparators("C:"));
    try std.testing.expectEqualStrings(
        "C:\\Users",
        trimTrailingSeparators("C:\\Users\\"),
    );
}

test "MediaEntry - pair dupe, deinit, and accessors" {
    const allocator = std.testing.allocator;
    const raw = try allocator.dupe(u8, "photos/DSC00941.ARW");
    errdefer allocator.free(raw);
    const jpg = try allocator.dupe(u8, "photos/DSC00941.JPG");
    errdefer allocator.free(jpg);

    const entry = MediaEntry{
        .pair = .{
            .raw_path = raw,
            .jpeg_path = jpg,
        },
    };
    defer entry.deinit(allocator);

    try std.testing.expect(entry.isPair());
    try std.testing.expect(!entry.isArchive());
    try std.testing.expectEqualStrings("DSC00941.ARW", entry.getBasename());
    try std.testing.expectEqualStrings("photos", entry.getContainerName());
    try std.testing.expectEqualStrings("photos/DSC00941.ARW", entry.getPath());
    try std.testing.expectEqualStrings(
        "photos/DSC00941.ARW",
        entry.getSourcePath(),
    );
    try std.testing.expectEqualStrings(
        "photos/DSC00941.ARW",
        entry.getRawPath().?,
    );
    try std.testing.expectEqualStrings(
        "photos/DSC00941.JPG",
        entry.getJpegPath().?,
    );

    const duped = try entry.dupe(allocator);
    defer duped.deinit(allocator);

    try std.testing.expect(duped.isPair());
    try std.testing.expectEqualStrings(
        "photos/DSC00941.ARW",
        duped.getRawPath().?,
    );
    try std.testing.expectEqualStrings(
        "photos/DSC00941.JPG",
        duped.getJpegPath().?,
    );

    const archive_item = MediaEntry{
        .archive_entry = .{
            .archive_path = "comics/issue1.cbz",
            .entry_name = "pages/001.jpg",
            .seek_info = .unindexed,
        },
    };
    try std.testing.expectEqualStrings("pages/001.jpg", archive_item.getPath());
    try std.testing.expectEqualStrings(
        "comics/issue1.cbz",
        archive_item.getSourcePath(),
    );
}

test "DirectoryEntry accessors and scan state" {
    const p = DirectoryEntry{
        .parent = .{ .name = "..", .full_path = "/home/pope" },
    };
    try std.testing.expectEqualStrings("..", p.getName());
    try std.testing.expectEqualStrings("/home/pope", p.getFullPath());
    try std.testing.expect(!p.isArchive());
    try std.testing.expect(p.getScanState() == null);

    const d = DirectoryEntry{
        .directory = .{
            .name = "photos",
            .full_path = "/photos",
            .scan = .{
                .scanned = .{ .image_count = 42, .subdir_count = 3 },
            },
        },
    };
    try std.testing.expectEqualStrings("photos", d.getName());
    try std.testing.expectEqualStrings("/photos", d.getFullPath());
    try std.testing.expect(!d.isArchive());
    try std.testing.expect(d.getScanState() != null);
    try std.testing.expectEqual(
        @as(usize, 42),
        d.getScanState().?.scanned.image_count,
    );
    try std.testing.expectEqual(
        @as(usize, 3),
        d.getScanState().?.scanned.subdir_count,
    );

    const a = DirectoryEntry{
        .archive_file = .{
            .name = "comic.cbz",
            .full_path = "/comic.cbz",
            .scan = .unscanned,
        },
    };
    try std.testing.expectEqualStrings("comic.cbz", a.getName());
    try std.testing.expect(a.isArchive());
    try std.testing.expectEqual(EntryScanState.unscanned, a.getScanState().?);

    const f = DirectoryEntry{
        .image_file = .{ .name = "img.png", .full_path = "/img.png" },
    };
    try std.testing.expectEqualStrings("img.png", f.getName());
    try std.testing.expect(!f.isArchive());
    try std.testing.expect(f.getScanState() == null);
}

test "vfs scanDirectoryMediaEntries and scanTargetMediaEntries" {
    const io = std.Io.Threaded.global_single_threaded.io();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // 1. scanDirectoryMediaEntries on testfiles/images
    {
        var entries: std.ArrayList(MediaEntry) = .empty;
        try scanDirectoryMediaEntries(
            alloc,
            io,
            "testfiles/images",
            &entries,
            true,
            .{},
        );
        try std.testing.expect(entries.items.len > 0);
        for (
            entries.items[0 .. entries.items.len - 1],
            entries.items[1..],
        ) |a, b| {
            try std.testing.expect(
                std.ascii.lessThanIgnoreCase(
                    a.getBasename(),
                    b.getBasename(),
                ) or std.mem.eql(u8, a.getBasename(), b.getBasename()),
            );
        }
    }

    // 2. scanTargetMediaEntries on CBZ archive
    {
        var entries: std.ArrayList(MediaEntry) = .empty;
        try scanTargetMediaEntries(
            alloc,
            io,
            "testfiles/sample.cbz",
            false,
            &entries,
            true,
            .{},
        );
        try std.testing.expectEqual(@as(usize, 2), entries.items.len);
        for (entries.items) |item| {
            try std.testing.expect(item == .archive_entry);
        }
    }

    // 3. scanTargetMediaEntries on directory target
    {
        var entries: std.ArrayList(MediaEntry) = .empty;
        try scanTargetMediaEntries(
            alloc,
            io,
            "testfiles/images",
            true,
            &entries,
            true,
            .{},
        );
        try std.testing.expect(entries.items.len > 0);
    }

    // 4. CancelCheck returning error.Canceled
    {
        var entries: std.ArrayList(MediaEntry) = .empty;
        var cancel_flag = true;
        const cancel: CancelCheck = .{
            .ctx = &cancel_flag,
            .is_canceled_fn = struct {
                fn check(ctx: ?*const anyopaque) bool {
                    const f: *const bool = @ptrCast(@alignCast(ctx.?));
                    return f.*;
                }
            }.check,
        };
        const res = scanDirectoryMediaEntries(
            alloc,
            io,
            "testfiles/images",
            &entries,
            true,
            cancel,
        );
        try std.testing.expectError(error.Canceled, res);
    }
}

test "collectUnscannedDirectoryTargets - empty items returns null" {
    const items = [_]DirectoryEntry{};
    const res = try collectUnscannedDirectoryTargets(
        std.testing.allocator,
        &items,
    );
    try std.testing.expect(res == null);
}

test "collectUnscannedDirectoryTargets - no unscanned entries returns null" {
    const items = [_]DirectoryEntry{
        .{ .parent = .{ .name = "..", .full_path = "/path/to/parent" } },
        .{
            .image_file = .{
                .name = "pic.jpg",
                .full_path = "/path/to/pic.jpg",
            },
        },
        .{
            .directory = .{
                .name = "scanned_dir",
                .full_path = "/path/to/scanned_dir",
                .scan = .{ .scanned = .{} },
            },
        },
        .{
            .archive_file = .{
                .name = "sample.cbz",
                .full_path = "/path/to/sample.cbz",
                .scan = .{ .scanned = .{} },
            },
        },
        .{
            .directory = .{
                .name = "empty_path",
                .full_path = "",
                .scan = .unscanned,
            },
        },
    };
    const res = try collectUnscannedDirectoryTargets(
        std.testing.allocator,
        &items,
    );
    try std.testing.expect(res == null);
}

test "collectUnscannedDirectoryTargets - unscanned dirs and archives" {
    const items = [_]DirectoryEntry{
        .{ .parent = .{ .name = "..", .full_path = "/a" } },
        .{
            .directory = .{
                .name = "sub1",
                .full_path = "/a/sub1",
                .scan = .unscanned,
            },
        },
        .{
            .image_file = .{
                .name = "pic.png",
                .full_path = "/a/pic.png",
            },
        },
        .{
            .archive_file = .{
                .name = "book.cbz",
                .full_path = "/a/book.cbz",
                .scan = .unscanned,
            },
        },
        .{
            .directory = .{
                .name = "sub2",
                .full_path = "/a/sub2",
                .scan = .{ .scanned = .{} },
            },
        },
    };
    const maybe_targets = try collectUnscannedDirectoryTargets(
        std.testing.allocator,
        &items,
    );
    try std.testing.expect(maybe_targets != null);
    const targets = maybe_targets.?;
    defer freeUnscannedDirectoryTargets(std.testing.allocator, targets);

    try std.testing.expectEqual(@as(usize, 2), targets.len);
    try std.testing.expectEqual(@as(usize, 1), targets[0].entry_index);
    try std.testing.expectEqualStrings("/a/sub1", targets[0].path);
    try std.testing.expectEqual(@as(usize, 3), targets[1].entry_index);
    try std.testing.expectEqualStrings("/a/book.cbz", targets[1].path);
}

fn testCollectUnscannedOom(
    allocator: std.mem.Allocator,
    items: []const DirectoryEntry,
) !void {
    const targets = (try collectUnscannedDirectoryTargets(
        allocator,
        items,
    )) orelse return;
    freeUnscannedDirectoryTargets(allocator, targets);
}

test "collectUnscannedDirectoryTargets - OOM checkAllAllocationFailures" {
    const items = [_]DirectoryEntry{
        .{
            .directory = .{
                .name = "sub1",
                .full_path = "/a/sub1",
                .scan = .unscanned,
            },
        },
        .{
            .archive_file = .{
                .name = "book.cbz",
                .full_path = "/a/book.cbz",
                .scan = .unscanned,
            },
        },
        .{
            .directory = .{
                .name = "sub2",
                .full_path = "/a/sub2",
                .scan = .unscanned,
            },
        },
    };
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        testCollectUnscannedOom,
        .{&items},
    );
}

test "MediaId - type layout and representation" {
    try std.testing.expectEqual(@as(usize, 4), @sizeOf(MediaId));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(?MediaId));
    try std.testing.expectEqual(
        MediaId.none,
        @as(MediaId, @fromBackingInt(@intCast(0))),
    );
    try std.testing.expect(!MediaId.none.isValid());

    const id1 = MediaId.fromU32(1);
    try std.testing.expect(id1.isValid());
    try std.testing.expectEqual(@as(u32, 1), id1.toU32());

    var buf: [32]u8 = undefined;
    const formatted = try std.mem.print(&buf, "{f}", .{id1});
    try std.testing.expectEqualStrings("MediaId(1)", formatted);

    const formatted_none = try std.mem.print(&buf, "{f}", .{MediaId.none});
    try std.testing.expectEqualStrings("MediaId(none)", formatted_none);
}

fn testScanDirectoryEntriesOom(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
) !void {
    var entries: std.ArrayList(DirectoryEntry) = .empty;
    defer {
        for (entries.items) |e| {
            if (e.getName().len > 0) allocator.free(e.getName());
            if (e.getFullPath().len > 0) allocator.free(e.getFullPath());
        }
        entries.deinit(allocator);
    }

    const pre_name = try allocator.dupe(u8, "..");
    errdefer if (entries.items.len == 0) allocator.free(pre_name);
    const pre_path = try allocator.dupe(u8, "/parent");
    errdefer if (entries.items.len == 0) allocator.free(pre_path);
    try entries.append(allocator, .{
        .parent = .{
            .name = pre_name,
            .full_path = pre_path,
        },
    });

    const count = scanDirectoryEntries(
        allocator,
        io,
        dir_path,
        &entries,
    ) catch |err| {
        try std.testing.expectEqual(@as(usize, 1), entries.items.len);
        try std.testing.expectEqualStrings("..", entries.items[0].getName());
        try std.testing.expectEqualStrings(
            "/parent",
            entries.items[0].getFullPath(),
        );
        return err;
    };
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqual(@as(usize, 4), entries.items.len);
}

test "scanDirectoryEntries - OOM checkAllAllocationFailures preserves start" {
    const io = std.Io.Threaded.global_single_threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [128]u8 = undefined;
    const tmp_dir_path = try std.mem.print(
        &path_buf,
        ".zig-cache/tmp/{s}",
        .{tmp.sub_path},
    );

    try tmp.dir.createDirPath(io, "sub_a");
    try tmp.dir.createDirPath(io, "sub_b");
    {
        var f1 = try tmp.dir.createFile(io, "photo.png", .{});
        f1.close(io);
        var f2 = try tmp.dir.createFile(io, "archive.cbz", .{});
        f2.close(io);
    }

    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        testScanDirectoryEntriesOom,
        .{ io, tmp_dir_path },
    );
}

test "naturalPathLessThanIgnoreCase - numeric pages, spreads, and folders" {
    var items = [_][]const u8{
        "10.jpg",
        "2.jpeg",
        "1.jpg",
        "100.png",
        "12.jpg",
        "10-11.jpg",
        "9.jpg",
        "01.jpg",
        "ch10/1.jpg",
        "ch1-extra/1.jpg",
        "ch2/1.jpg",
        "ch1/10.jpg",
        "ch1/2.jpg",
        "ch1/1.jpg",
    };

    std.mem.sort([]const u8, &items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return naturalPathLessThanIgnoreCase(a, b);
        }
    }.lessThan);

    const expected = [_][]const u8{
        "01.jpg",
        "1.jpg",
        "2.jpeg",
        "9.jpg",
        "10-11.jpg",
        "10.jpg",
        "12.jpg",
        "100.png",
        "ch1/1.jpg",
        "ch1/2.jpg",
        "ch1/10.jpg",
        "ch1-extra/1.jpg",
        "ch2/1.jpg",
        "ch10/1.jpg",
    };

    for (expected, items) |exp, act| {
        try std.testing.expectEqualStrings(exp, act);
    }

    // Arbitrary-length digit runs (> u128) compare without overflow.
    try std.testing.expect(naturalPathLessThanIgnoreCase(
        "9999999999999999999999999999999999999999.jpg",
        "10000000000000000000000000000000000000000.jpg",
    ));
}

test "naturalPathLessThanIgnoreCase - strict total order invariants" {
    const corpus = [_][]const u8{
        "",
        "0",
        "00",
        "01.jpg",
        "1.jpg",
        "1.JPG",
        "1.png",
        "001.jpg",
        "2.jpeg",
        "10.jpg",
        "a/1.jpg",
        "a/2.jpg",
        "a/10.jpg",
        "a-1/1.jpg",
        "ch1/1.jpg",
        "ch1-extra/1.jpg",
        "ch2/1.jpg",
        "Page_1.jpg",
        "page_01.jpg",
        "page_2.jpg",
        "page_10.jpg",
    };

    for (corpus, 0..) |a, i| {
        // Irreflexive: !(a < a)
        try std.testing.expect(!naturalPathLessThanIgnoreCase(a, a));

        for (corpus, 0..) |b, j| {
            const ab = naturalPathLessThanIgnoreCase(a, b);
            const ba = naturalPathLessThanIgnoreCase(b, a);
            // Asymmetric & trichotomous for distinct elements
            if (i == j) {
                try std.testing.expect(!ab and !ba);
            } else {
                try std.testing.expect(ab != ba);
            }

            if (ab) {
                for (corpus) |c| {
                    // Transitive: a < b and b < c => a < c
                    if (naturalPathLessThanIgnoreCase(b, c)) {
                        try std.testing.expect(
                            naturalPathLessThanIgnoreCase(a, c),
                        );
                    }
                }
            }
        }
    }
}

fn writeTestZipEntry(
    buf: *std.ArrayList(u8),
    cd_buf: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
    name: []const u8,
) !void {
    const local_offset: u32 = @intCast(buf.items.len);
    const name_len: u16 = @intCast(name.len);

    // Local file header (stored, 0-byte payload)
    var lfh: [30]u8 = @splat(0);
    std.mem.writeInt(u32, lfh[0..4], 0x04034b50, .little);
    std.mem.writeInt(u16, lfh[4..6], 20, .little);
    std.mem.writeInt(u16, lfh[26..28], name_len, .little);
    try buf.appendSlice(alloc, &lfh);
    try buf.appendSlice(alloc, name);

    // Central directory file header
    var cdfh: [46]u8 = @splat(0);
    std.mem.writeInt(u32, cdfh[0..4], 0x02014b50, .little);
    std.mem.writeInt(u16, cdfh[4..6], 20, .little);
    std.mem.writeInt(u16, cdfh[6..8], 20, .little);
    std.mem.writeInt(u16, cdfh[28..30], name_len, .little);
    std.mem.writeInt(u32, cdfh[42..46], local_offset, .little);
    try cd_buf.appendSlice(alloc, &cdfh);
    try cd_buf.appendSlice(alloc, name);
}

test "scanCbzImageEntries - sorts numeric and nested entries naturally" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const names = [_][]const u8{
        "10.jpg",
        "2.jpeg",
        "1.jpg",
        "ch10/1.jpg",
        "ch1-extra/1.jpg",
        "ch2/1.jpg",
        "ch1/10.jpg",
        "ch1/2.jpg",
    };

    var zip_buf: std.ArrayList(u8) = .empty;
    defer zip_buf.deinit(allocator);
    var cd_buf: std.ArrayList(u8) = .empty;
    defer cd_buf.deinit(allocator);

    for (names) |name| {
        try writeTestZipEntry(&zip_buf, &cd_buf, allocator, name);
    }

    const cd_offset: u32 = @intCast(zip_buf.items.len);
    const cd_size: u32 = @intCast(cd_buf.items.len);
    const count: u16 = @intCast(names.len);
    try zip_buf.appendSlice(allocator, cd_buf.items);

    var eocd: [22]u8 = @splat(0);
    std.mem.writeInt(u32, eocd[0..4], 0x06054b50, .little);
    std.mem.writeInt(u16, eocd[8..10], count, .little);
    std.mem.writeInt(u16, eocd[10..12], count, .little);
    std.mem.writeInt(u32, eocd[12..16], cd_size, .little);
    std.mem.writeInt(u32, eocd[16..20], cd_offset, .little);
    try zip_buf.appendSlice(allocator, &eocd);

    {
        var f = try tmp.dir.createFile(io, "numeric.cbz", .{});
        defer f.close(io);
        try f.writeStreamingAll(io, zip_buf.items);
    }

    var path_buf: [160]u8 = undefined;
    const cbz_path = try std.mem.print(
        &path_buf,
        ".zig-cache/tmp/{s}/numeric.cbz",
        .{tmp.sub_path},
    );

    var entries: std.ArrayList(MediaEntry) = .empty;
    defer {
        for (entries.items) |e| e.deinit(allocator);
        entries.deinit(allocator);
    }

    try scanCbzImageEntries(allocator, io, cbz_path, &entries);

    const expected = [_][]const u8{
        "1.jpg",
        "2.jpeg",
        "10.jpg",
        "ch1/2.jpg",
        "ch1/10.jpg",
        "ch1-extra/1.jpg",
        "ch2/1.jpg",
        "ch10/1.jpg",
    };
    try std.testing.expectEqual(expected.len, entries.items.len);
    for (expected, entries.items) |exp, entry| {
        try std.testing.expectEqualStrings(
            exp,
            entry.archive_entry.entry_name,
        );
    }
}
