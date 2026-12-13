//! Standalone Virtual File System (VFS) Module
//! Provides pure, zero-SDL filesystem and archive navigation primitives,
//! container abstractions (MediaEntry, DirectoryEntry, FilePair), comic
//! archive (CBZ/ZIP) directory indexing, RAW+JPEG pair consolidation, and
//! directory scanning.

const cbz = @import("cbz.zig");
const dir_scan = @import("dir_scan.zig");
const std = @import("std");
const types = @import("types.zig");

const getPathStem = types.getPathStem;
const isImageExtension = types.isImageExtension;
const isJpegFile = types.isJpegFile;
const isSupportedFile = types.isSupportedFile;
const mapScanError = dir_scan.mapScanError;
const naturalPathLessThanIgnoreCase = cbz.naturalPathLessThanIgnoreCase;
const parseArchiveEntryPath = cbz.parseArchiveEntryPath;

/// Pre-discovered byte offsets and compression params for O(1) ZIP seeks.
pub const ZipSeekOffsets = types.ZipSeekOffsets;
/// Tagged union representing indexing status of an archive media entry.
pub const ArchiveSeekInfo = types.ArchiveSeekInfo;
/// Media entry descriptor for an image stored inside a CBZ/ZIP archive.
pub const ArchiveMediaEntry = types.ArchiveMediaEntry;
/// Maximum permissible uncompressed size for a single CBZ entry (256 MB).
pub const max_cbz_entry_bytes = types.max_cbz_entry_bytes;
/// Result payload containing decompressed byte slice and timings.
pub const DecompressCbzResult = types.DecompressCbzResult;
/// Holds paths to paired RAW and JPEG files sharing the same base stem.
pub const FilePair = types.FilePair;
/// Selects which backing stream of a stacked RAW+JPEG pair to decode.
pub const PairStreamTarget = types.PairStreamTarget;
/// Stable opaque media identifier unique within a loaded playlist.
pub const MediaId = types.MediaId;
/// Tagged union representing a displayable media entry.
pub const MediaEntry = types.MediaEntry;
/// Counts of images and subdirectories discovered in a folder or archive.
pub const EntryScanCounts = types.EntryScanCounts;
/// Scan lifecycle state for a directory or archive entry.
pub const EntryScanState = types.EntryScanState;
/// Tagged union representing an item in the directory navigator.
pub const DirectoryEntry = types.DirectoryEntry;
/// Cooperative cancellation predicate checked during directory scans.
pub const CancelCheck = types.CancelCheck;
/// Target descriptor for an unscanned directory or archive entry.
pub const UnscannedDirectoryTarget = dir_scan.UnscannedDirectoryTarget;
/// Returns `true` if `filename` has a recognized camera RAW extension.
pub const isRawFile = types.isRawFile;
/// Returns `true` if `filename` has a `.cbz` archive extension.
pub const isCbzFile = types.isCbzFile;
/// Returns `true` if `filename` has a supported image extension.
pub const isImageFile = types.isImageFile;
/// Scans central directory headers in a CBZ archive in natural order.
pub const scanCbzImageEntries = cbz.scanCbzImageEntries;
/// Reads and decompresses a single archive entry from a CBZ container.
pub const decompressCbzMediaEntry = cbz.decompressCbzMediaEntry;
/// Strips trailing path separators while preserving filesystem roots.
pub const trimTrailingSeparators = dir_scan.trimTrailingSeparators;
/// Computes the parent directory path of `dir` into `buf`.
pub const getParentDirBuf = dir_scan.getParentDirBuf;
/// Resolves `entry.kind`, following non-hidden symbolic links.
pub const resolveEntryKind = dir_scan.resolveEntryKind;
/// Scans a directory or `.cbz` archive and returns its `EntryScanState`.
pub const scanFolderContents = dir_scan.scanFolderContents;
/// Frees slices returned by `collectUnscannedDirectoryTargets`.
pub const freeUnscannedDirectoryTargets =
    dir_scan.freeUnscannedDirectoryTargets;
/// Collects unscanned directory and archive targets for background scan.
pub const collectUnscannedDirectoryTargets =
    dir_scan.collectUnscannedDirectoryTargets;
/// Scans `dir_path` into sorted `DirectoryEntry` items.
pub const scanDirectoryEntries = dir_scan.scanDirectoryEntries;
/// Returns the lexical leaf basename of `path` without filesystem I/O.
pub const getStaticChildBasename = dir_scan.getStaticChildBasename;
/// Resolves and returns the leaf basename of `path`.
pub const getChildBasename = dir_scan.getChildBasename;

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
        list.items[0].pair.raw_path,
    );
    try std.testing.expectEqualStrings(
        "DSC00941.JPG",
        list.items[0].getJpegPath().?,
    );

    // Pair 2: DSC_0002 (NEF + JPG)
    try std.testing.expect(list.items[1].isPair());
    try std.testing.expectEqualStrings(
        "DSC_0002.NEF",
        list.items[1].pair.raw_path,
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
        list.items[0].pair.raw_path,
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
        list.items[0].pair.raw_path,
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
    try std.testing.expectEqualStrings("A.ARW", list.items[1].pair.raw_path);
    try std.testing.expectEqualStrings("A.JPEG", list.items[1].getJpegPath().?);
    try std.testing.expect(list.items[2].isPair());
    try std.testing.expectEqualStrings("A.DNG", list.items[2].pair.raw_path);
    try std.testing.expectEqualStrings("A.JPG", list.items[2].getJpegPath().?);
    try std.testing.expect(list.items[3].isPair());
    try std.testing.expectEqualStrings("B.RAF", list.items[3].pair.raw_path);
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
        entry.pair.raw_path,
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
        duped.pair.raw_path,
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
    try std.testing.expectEqual(@as(usize, 2), targets[1].entry_index);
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

test {
    _ = cbz;
    _ = dir_scan;
    _ = types;
}
