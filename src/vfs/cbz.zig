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

fn appendSyntheticZipEntry(
    zip_buf: *std.ArrayList(u8),
    cd_buf: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
    name: []const u8,
    method: u16,
    compressed_data: []const u8,
    uncompressed_size: u32,
) !u64 {
    const file_offset: u32 = @intCast(zip_buf.items.len);
    const comp_size: u32 = @intCast(compressed_data.len);
    const name_len: u16 = @intCast(name.len);

    var lfh: [30]u8 = @splat(0);
    std.mem.writeInt(u32, lfh[0..4], 0x04034b50, .little);
    std.mem.writeInt(u16, lfh[4..6], 20, .little);
    std.mem.writeInt(u16, lfh[8..10], method, .little);
    std.mem.writeInt(u32, lfh[18..22], comp_size, .little);
    std.mem.writeInt(u32, lfh[22..26], uncompressed_size, .little);
    std.mem.writeInt(u16, lfh[26..28], name_len, .little);
    try zip_buf.appendSlice(alloc, &lfh);
    try zip_buf.appendSlice(alloc, name);
    try zip_buf.appendSlice(alloc, compressed_data);

    var cdfh: [46]u8 = @splat(0);
    std.mem.writeInt(u32, cdfh[0..4], 0x02014b50, .little);
    std.mem.writeInt(u16, cdfh[4..6], 20, .little);
    std.mem.writeInt(u16, cdfh[6..8], 20, .little);
    std.mem.writeInt(u16, cdfh[10..12], method, .little);
    std.mem.writeInt(u32, cdfh[20..24], comp_size, .little);
    std.mem.writeInt(u32, cdfh[24..28], uncompressed_size, .little);
    std.mem.writeInt(u16, cdfh[28..30], name_len, .little);
    std.mem.writeInt(u32, cdfh[42..46], file_offset, .little);
    try cd_buf.appendSlice(alloc, &cdfh);
    try cd_buf.appendSlice(alloc, name);

    return file_offset;
}

test "decompressCbzMediaEntry covers indexed/unindexed store/deflate/errors" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const stored_payload = "HELLO-STORED-CBZ-DATA!";
    // Raw RFC-1951 deflate final uncompressed block: BFINAL=1, BTYPE=00,
    // LEN=12 (0x000c), NLEN=~12 (0xfff3), followed by "DEFLATED1234".
    const deflated_raw = "\x01\x0c\x00\xf3\xffDEFLATED1234";
    const deflated_expected = "DEFLATED1234";

    var zip_buf: std.ArrayList(u8) = .empty;
    defer zip_buf.deinit(alloc);
    var cd_buf: std.ArrayList(u8) = .empty;
    defer cd_buf.deinit(alloc);

    const store_off = try appendSyntheticZipEntry(
        &zip_buf,
        &cd_buf,
        alloc,
        "store.bin",
        0,
        stored_payload,
        stored_payload.len,
    );
    const deflate_off = try appendSyntheticZipEntry(
        &zip_buf,
        &cd_buf,
        alloc,
        "deflate.bin",
        8,
        deflated_raw,
        deflated_expected.len,
    );
    const bzip_off = try appendSyntheticZipEntry(
        &zip_buf,
        &cd_buf,
        alloc,
        "bzip.bin",
        12,
        "xxxx",
        4,
    );

    const cd_offset: u32 = @intCast(zip_buf.items.len);
    const cd_size: u32 = @intCast(cd_buf.items.len);
    try zip_buf.appendSlice(alloc, cd_buf.items);

    var eocd: [22]u8 = @splat(0);
    std.mem.writeInt(u32, eocd[0..4], 0x06054b50, .little);
    std.mem.writeInt(u16, eocd[8..10], 3, .little);
    std.mem.writeInt(u16, eocd[10..12], 3, .little);
    std.mem.writeInt(u32, eocd[12..16], cd_size, .little);
    std.mem.writeInt(u32, eocd[16..20], cd_offset, .little);
    try zip_buf.appendSlice(alloc, &eocd);

    try tmp.dir.writeFile(io, .{
        .sub_path = "mixed.cbz",
        .data = zip_buf.items,
    });
    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const cbz_path = try std.Io.Dir.path.join(
        alloc,
        &.{ dir_buf[0..dir_len], "mixed.cbz" },
    );
    defer alloc.free(cbz_path);

    // 1. Indexed .store full read + max_bytes partial read
    const idx_store = try decompressCbzMediaEntry(alloc, io, .{
        .archive_path = cbz_path,
        .entry_name = "store.bin",
        .seek_info = .{
            .indexed = .{
                .header_zip_offset = 0,
                .file_offset = store_off,
                .uncompressed_size = stored_payload.len,
                .compression_method = .store,
            },
        },
    }, null);
    defer alloc.free(idx_store.bytes);
    try std.testing.expectEqualStrings(stored_payload, idx_store.bytes);

    const idx_store_cap = try decompressCbzMediaEntry(alloc, io, .{
        .archive_path = cbz_path,
        .entry_name = "store.bin",
        .seek_info = .{
            .indexed = .{
                .header_zip_offset = 0,
                .file_offset = store_off,
                .uncompressed_size = stored_payload.len,
                .compression_method = .store,
            },
        },
    }, 5);
    defer alloc.free(idx_store_cap.bytes);
    try std.testing.expectEqualStrings("HELLO", idx_store_cap.bytes);

    // 2. Indexed .deflate full read + max_bytes partial read
    const idx_def = try decompressCbzMediaEntry(alloc, io, .{
        .archive_path = cbz_path,
        .entry_name = "deflate.bin",
        .seek_info = .{
            .indexed = .{
                .header_zip_offset = 0,
                .file_offset = deflate_off,
                .uncompressed_size = deflated_expected.len,
                .compression_method = .deflate,
            },
        },
    }, null);
    defer alloc.free(idx_def.bytes);
    try std.testing.expectEqualStrings(deflated_expected, idx_def.bytes);

    const idx_def_cap = try decompressCbzMediaEntry(alloc, io, .{
        .archive_path = cbz_path,
        .entry_name = "deflate.bin",
        .seek_info = .{
            .indexed = .{
                .header_zip_offset = 0,
                .file_offset = deflate_off,
                .uncompressed_size = deflated_expected.len,
                .compression_method = .deflate,
            },
        },
    }, 5);
    defer alloc.free(idx_def_cap.bytes);
    try std.testing.expectEqualStrings("DEFLA", idx_def_cap.bytes);

    // 3. Unindexed scan for .store and .deflate
    const unidx_store = try decompressCbzMediaEntry(alloc, io, .{
        .archive_path = cbz_path,
        .entry_name = "store.bin",
        .seek_info = .unindexed,
    }, null);
    defer alloc.free(unidx_store.bytes);
    try std.testing.expectEqualStrings(stored_payload, unidx_store.bytes);

    const unidx_def = try decompressCbzMediaEntry(alloc, io, .{
        .archive_path = cbz_path,
        .entry_name = "deflate.bin",
        .seek_info = .unindexed,
    }, 5);
    defer alloc.free(unidx_def.bytes);
    try std.testing.expectEqualStrings("DEFLA", unidx_def.bytes);

    // 4. Error paths: bad offset, missing entry, oversize, unsupported method
    try std.testing.expectError(
        error.ZipBadFileOffset,
        decompressCbzMediaEntry(alloc, io, .{
            .archive_path = cbz_path,
            .entry_name = "store.bin",
            .seek_info = .{
                .indexed = .{
                    .header_zip_offset = 0,
                    .file_offset = store_off + 2,
                    .uncompressed_size = stored_payload.len,
                    .compression_method = .store,
                },
            },
        }, null),
    );
    try std.testing.expectError(
        error.FileNotFound,
        decompressCbzMediaEntry(alloc, io, .{
            .archive_path = cbz_path,
            .entry_name = "missing.jpg",
            .seek_info = .unindexed,
        }, null),
    );
    try std.testing.expectError(
        error.FileTooBig,
        decompressCbzMediaEntry(alloc, io, .{
            .archive_path = cbz_path,
            .entry_name = "store.bin",
            .seek_info = .{
                .indexed = .{
                    .header_zip_offset = 0,
                    .file_offset = store_off,
                    .uncompressed_size = max_cbz_entry_bytes + 1,
                    .compression_method = .store,
                },
            },
        }, null),
    );
    try std.testing.expectError(
        error.UnsupportedCompressionMethod,
        decompressCbzMediaEntry(alloc, io, .{
            .archive_path = cbz_path,
            .entry_name = "bzip.bin",
            .seek_info = .{
                .indexed = .{
                    .header_zip_offset = 0,
                    .file_offset = bzip_off,
                    .uncompressed_size = 4,
                    .compression_method = @fromBackingInt(12),
                },
            },
        }, null),
    );
}
