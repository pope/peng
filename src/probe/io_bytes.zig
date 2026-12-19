//! Positional File & Header-Slice Byte Extraction
//! Provides zero-copy header slicing and cooperatively cancellable
//! positional file reads for embedded thumbnails and previews.

const std = @import("std");

/// Byte offset and length of an embedded JPEG thumbnail inside an image file.
pub const ThumbnailLocation = struct {
    file_offset: u64,
    length: u32,

    /// Returns `buf[file_offset .. file_offset + length]` when the range
    /// is non-empty and fits within `buf`, or `null` otherwise.
    pub inline fn sliceInBounds(
        self: ThumbnailLocation,
        buf: []const u8,
    ) ?[]const u8 {
        if (self.length == 0) return null;
        if (self.file_offset +| self.length > buf.len) return null;
        const start: usize = @intCast(self.file_offset);
        const end: usize = @intCast(self.file_offset + self.length);
        return buf[start..end];
    }

    /// Returns `true` when `length > 0`, `file_offset + length <= file_size`,
    /// and `length` does not exceed `max_bytes` (when specified).
    pub inline fn isValid(
        self: ThumbnailLocation,
        file_size: u64,
        max_bytes: ?u32,
    ) bool {
        if (self.length == 0) return false;
        if (max_bytes) |limit| {
            if (self.length > limit) return false;
        }
        const end = std.math.add(u64, self.file_offset, self.length) catch
            return false;
        return end <= file_size;
    }
};

/// Minimal cancellation token that never cancels, used when synchronous
/// or non-cancellable positional reads are executed.
pub const NoCancel = struct {
    /// Always returns `false`.
    pub inline fn isCanceled(_: NoCancel) bool {
        return false;
    }
};

/// Storage backing for `LocationBytes`: either a zero-copy borrow from the
/// initial header slice or an owned heap allocation.
pub const LocationStorage = union(enum) {
    borrowed: []const u8,
    owned: []u8,
};

/// Holds an extracted byte slice for a thumbnail or preview location, either
/// borrowed from the header buffer or owned by a heap buffer.
pub const LocationBytes = struct {
    storage: LocationStorage,
    read_time_ms: f64 = 0.0,

    /// Returns the extracted byte slice regardless of storage backing.
    pub inline fn slice(self: LocationBytes) []const u8 {
        return switch (self.storage) {
            .borrowed => |b| b,
            .owned => |o| o,
        };
    }

    /// Frees heap-allocated buffer if present.
    // ziglint-ignore: Z030
    pub fn deinit(self: *LocationBytes, allocator: std.mem.Allocator) void {
        switch (self.storage) {
            .owned => |buf| {
                allocator.free(buf);
                self.storage = .{ .borrowed = &.{} };
            },
            .borrowed => {},
        }
    }

    /// Returns `true` when satisfied zero-copy from the initial header buffer.
    pub inline fn isFromHeader(self: LocationBytes) bool {
        return self.storage == .borrowed;
    }
};

/// Sequentially fills `dest` by reading at `start_offset` using positional I/O,
/// periodically verifying cooperative cancellation between chunks.
pub fn readRangePositional(
    file: std.Io.File,
    io: std.Io,
    cancel: anytype,
    dest: []u8,
    start_offset: u64,
) !usize {
    var total_read: usize = 0;
    while (total_read < dest.len) {
        if (cancel.isCanceled()) return error.Canceled;
        var slices = [_][]u8{dest[total_read..]};
        const n = try file.readPositional(
            io,
            &slices,
            start_offset + total_read,
        );
        if (n == 0) break;
        total_read += n;
    }
    return total_read;
}

/// Reads the full file into a `LocationBytes` view, reusing `header_slice`
/// with zero allocation when `file_size <= header_slice.len` and otherwise
/// allocating `file_size` bytes and streaming the remainder positionally.
pub fn readFileBytesWithHeader(
    allocator: std.mem.Allocator,
    file: std.Io.File,
    io: std.Io,
    cancel: anytype,
    header_slice: []const u8,
    file_size: u64,
    max_file_bytes: u64,
) !LocationBytes {
    if (file_size > max_file_bytes) return error.FileTooLarge;
    const file_usize = std.math.cast(usize, file_size) orelse
        return error.FileTooLarge;
    if (file_usize <= header_slice.len) {
        return .{ .storage = .{ .borrowed = header_slice[0..file_usize] } };
    }

    const buf = try allocator.alloc(u8, file_usize);
    errdefer allocator.free(buf);
    @memcpy(buf[0..header_slice.len], header_slice);
    const rem_n = try readRangePositional(
        file,
        io,
        cancel,
        buf[header_slice.len..],
        header_slice.len,
    );
    if (header_slice.len + rem_n != file_usize) return error.UnexpectedEof;
    return .{ .storage = .{ .owned = buf } };
}

/// Reads bytes for `loc` either directly by slicing `header_slice` (if within
/// bounds) or by reading from `file` via `readRangePositional`.
/// Validates `loc` against `file_size` and optional `max_bytes`.
pub fn readLocationBytes(
    allocator: std.mem.Allocator,
    file: std.Io.File,
    io: std.Io,
    cancel: anytype,
    header_slice: []const u8,
    file_size: u64,
    loc: ThumbnailLocation,
    max_bytes: ?u32,
) !?LocationBytes {
    if (!loc.isValid(file_size, max_bytes)) return null;
    if (loc.sliceInBounds(header_slice)) |header_bytes| {
        return .{ .storage = .{ .borrowed = header_bytes } };
    }
    const t_len: usize = @intCast(loc.length);
    const buf = try allocator.alloc(u8, t_len);
    errdefer allocator.free(buf);
    const start_time = std.Io.Clock.awake.now(io);
    const bytes_read = try readRangePositional(
        file,
        io,
        cancel,
        buf,
        loc.file_offset,
    );
    const elapsed_ns = start_time.untilNow(io, .awake).nanoseconds;
    if (bytes_read != t_len) {
        allocator.free(buf);
        return null;
    }
    const read_time_ms =
        @as(f64, @floatFromInt(@max(0, elapsed_ns))) / 1_000_000.0;
    return .{
        .storage = .{ .owned = buf },
        .read_time_ms = read_time_ms,
    };
}

test "readLocationBytes - in-bounds header slice vs positional read" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    const TestCancel = struct {
        const Self = @This();
        exiting: *const std.atomic.Value(bool),
        pub inline fn isCanceled(self: Self) bool {
            return self.exiting.load(.acquire);
        }
    };

    var exiting = std.atomic.Value(bool).init(false);
    const token: TestCancel = .{ .exiting = &exiting };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const file_data =
        "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
    var mock_file = try tmp.dir.createFile(io, "mock_loc.bin", .{
        .read = true,
    });
    var wr_slices = [_][]const u8{file_data};
    _ = try mock_file.writePositional(io, &wr_slices, 0);

    const header = file_data[0..20];
    const file_size: u64 = file_data.len;

    // Case 1: In-bounds header slice (no allocation)
    const in_loc: ThumbnailLocation = .{ .file_offset = 5, .length = 5 };
    var res1 = try readLocationBytes(
        allocator,
        mock_file,
        io,
        token,
        header,
        file_size,
        in_loc,
        null,
    );
    try std.testing.expect(res1 != null);
    try std.testing.expectEqualStrings("56789", res1.?.slice());
    try std.testing.expect(res1.?.isFromHeader());
    try std.testing.expectEqual(@as(f64, 0.0), res1.?.read_time_ms);
    res1.?.deinit(allocator);

    // Case 2: Out-of-bounds header slice reads from file
    const out_loc: ThumbnailLocation = .{ .file_offset = 20, .length = 6 };
    var res2 = try readLocationBytes(
        allocator,
        mock_file,
        io,
        token,
        header,
        file_size,
        out_loc,
        null,
    );
    try std.testing.expect(res2 != null);
    try std.testing.expectEqualStrings("KLMNOP", res2.?.slice());
    try std.testing.expect(!res2.?.isFromHeader());
    res2.?.deinit(allocator);

    // Case 3: Invalid location returns null
    const inv_loc: ThumbnailLocation = .{ .file_offset = 50, .length = 20 };
    const res3 = try readLocationBytes(
        allocator,
        mock_file,
        io,
        token,
        header,
        file_size,
        inv_loc,
        null,
    );
    try std.testing.expectEqual(@as(?LocationBytes, null), res3);

    // Case 4: Canceled token aborts read
    exiting.store(true, .release);
    const err = readLocationBytes(
        allocator,
        mock_file,
        io,
        token,
        header,
        file_size,
        out_loc,
        null,
    );
    try std.testing.expectError(error.Canceled, err);

    mock_file.close(io);
}
