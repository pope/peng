//! CBZ/ZIP Comic Archive Indexing and Streaming Decompression
//! Scans central directory headers in natural path order and extracts
//! individual image entries using O(1) indexed seeks when available.

const std = @import("std");
const types = @import("types.zig");

const ArchiveMediaEntry = types.ArchiveMediaEntry;
const DecompressCbzResult = types.DecompressCbzResult;
const isImageFile = types.isImageFile;
const max_cbz_entry_bytes = types.max_cbz_entry_bytes;
const MediaEntry = types.MediaEntry;

/// Holds parsed components of an archive entry virtual path
/// (e.g. `path/to/archive.cbz::entry.jpg`).
pub const ArchiveEntryPath = struct {
    archive_path: []const u8,
    entry_name: []const u8,
};

/// Splits a compound path of the form `archive_path::entry_name` into an
/// `ArchiveEntryPath` struct, or returns `null`.
pub fn parseArchiveEntryPath(path: []const u8) ?ArchiveEntryPath {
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
pub fn naturalPathLessThanIgnoreCase(a: []const u8, b: []const u8) bool {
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

fn checkPairTotalOrder(a: []const u8, b: []const u8) !void {
    const ab = naturalPathLessThanIgnoreCase(a, b);
    const ba = naturalPathLessThanIgnoreCase(b, a);
    if (std.mem.eql(u8, a, b)) {
        try std.testing.expect(!ab and !ba);
    } else {
        try std.testing.expect(ab != ba);
    }
}

fn checkTripleTotalOrder(a: []const u8, b: []const u8, c: []const u8) !void {
    try std.testing.expect(!naturalPathLessThanIgnoreCase(a, a));
    try std.testing.expect(!naturalPathLessThanIgnoreCase(b, b));
    try std.testing.expect(!naturalPathLessThanIgnoreCase(c, c));

    try checkPairTotalOrder(a, b);
    try checkPairTotalOrder(b, c);
    try checkPairTotalOrder(a, c);

    // Transitivity across all 6 permutations of (a, b, c).
    const items = [_][]const u8{ a, b, c };
    for (0..3) |i| {
        for (0..3) |j| {
            for (0..3) |k| {
                if (naturalPathLessThanIgnoreCase(items[i], items[j]) and
                    naturalPathLessThanIgnoreCase(items[j], items[k]))
                {
                    try std.testing.expect(
                        naturalPathLessThanIgnoreCase(items[i], items[k]),
                    );
                }
            }
        }
    }
}

fn fillBiasedPath(smith: *std.testing.Smith, buf: []u8, biased: bool) []u8 {
    const len = smith.slice(buf);
    const out = buf[0..len];
    if (biased) {
        const chars = "001239aAbBcC/.-:";
        for (out) |*ch| {
            ch.* = chars[ch.* % chars.len];
        }
    }
    return out;
}

fn fuzzCbzNaturalOrderAndSplit(_: void, smith: *std.testing.Smith) !void {
    const biased = smith.value(bool);
    var ba: [32]u8 = undefined;
    var bb: [32]u8 = undefined;
    var bc: [32]u8 = undefined;
    const a = fillBiasedPath(smith, &ba, biased);
    const b = fillBiasedPath(smith, &bb, biased);
    const c = fillBiasedPath(smith, &bc, biased);

    try checkTripleTotalOrder(a, b, c);

    if (parseArchiveEntryPath(a)) |parts| {
        try std.testing.expectEqual(
            a.len,
            parts.archive_path.len + 2 + parts.entry_name.len,
        );
        try std.testing.expect(
            std.mem.find(u8, parts.archive_path, "::") == null,
        );
    }
}

test "fuzz vfs cbz natural path total order and archive split" {
    try std.testing.fuzz({}, fuzzCbzNaturalOrderAndSplit, .{});
}

fn sortLess(_: void, a: []const u8, b: []const u8) bool {
    return naturalPathLessThanIgnoreCase(a, b);
}

test "property vfs cbz natural sort order and archive path round-trip" {
    var prng = std.Random.DefaultPrng.init(0x50454e47_63627a31);
    const rng = prng.random();
    const chars = "001239aAbBcC/.-_";

    var storage: [16][24]u8 = undefined;
    var slices: [16][]const u8 = undefined;

    for (0..64) |_| {
        for (0..slices.len) |i| {
            const len = rng.intRangeAtMost(usize, 0, storage[i].len);
            for (storage[i][0..len]) |*ch| {
                ch.* = chars[rng.uintLessThan(usize, chars.len)];
            }
            slices[i] = storage[i][0..len];
        }

        std.mem.sort([]const u8, &slices, {}, sortLess);
        for (0..slices.len) |i| {
            for (i + 1..slices.len) |j| {
                try std.testing.expect(
                    !naturalPathLessThanIgnoreCase(slices[j], slices[i]),
                );
                if (!std.mem.eql(u8, slices[i], slices[j])) {
                    try std.testing.expect(
                        naturalPathLessThanIgnoreCase(slices[i], slices[j]),
                    );
                }
            }
        }

        // Archive path round-trip (neither side contains "::" in `chars`).
        var joined: [64]u8 = undefined;
        const full = try std.mem.print(
            &joined,
            "{s}::{s}",
            .{ slices[0], slices[1] },
        );
        const parsed = parseArchiveEntryPath(full).?;
        try std.testing.expectEqualStrings(slices[0], parsed.archive_path);
        try std.testing.expectEqualStrings(slices[1], parsed.entry_name);
    }
}
