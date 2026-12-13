//! Filesystem Directory Navigation and Folder Content Scanning
//! Provides lexical/real-path parent & basename helpers, symlink-aware
//! directory enumeration, and background folder image/subdir counting.

const std = @import("std");
const types = @import("types.zig");

const DirectoryEntry = types.DirectoryEntry;
const EntryScanCounts = types.EntryScanCounts;
const EntryScanState = types.EntryScanState;
const isCbzFile = types.isCbzFile;
const isImageFile = types.isImageFile;
const isSupportedFile = types.isSupportedFile;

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
pub fn mapScanError(err: anyerror) EntryScanState {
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
