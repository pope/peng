//! Generic Parallel Range Partitioning (`std.Io.Group`)
//!
//! Splits `[0, total_items)` into contiguous slices across up to `max_workers`
//! tasks using Zig 0.17 `std.Io.Group`, running slice `0` inline on the
//! calling thread to avoid idle wait overhead and short-circuiting inline
//! when `total_items <= min_chunk` or `max_workers <= 1`.

const std = @import("std");

/// Upper bound on concurrent workers per intra-frame parallel fan-out.
pub const default_max_workers: usize = 8;

/// Returns a capped worker count suitable for intra-frame data-parallel
/// encoding (`1..=default_max_workers`).
pub fn workerCount() usize {
    const cpus = std.Thread.getCpuCount() catch 1;
    return @max(@as(usize, 1), @min(cpus, default_max_workers));
}

/// Executes `workFn(ctx, worker_idx, start, end)` across contiguous sub-ranges
/// covering `[0, total_items)`.
///
/// Runs inline on the calling thread when `total_items <= min_chunk` or
/// `max_workers <= 1`. Otherwise dispatches workers `1..n` via `std.Io.Group`
/// and runs worker `0` on the calling thread before awaiting completion.
pub fn parallelRanges(
    io: std.Io,
    total_items: usize,
    min_chunk: usize,
    max_workers: usize,
    ctx: anytype,
    comptime workFn: fn (@TypeOf(ctx), usize, usize, usize) void,
) void {
    if (total_items == 0) return;
    const min_c = @max(@as(usize, 1), min_chunk);
    const max_w = @max(@as(usize, 1), max_workers);

    if (max_w == 1 or total_items <= min_c) {
        workFn(ctx, 0, 0, total_items);
        return;
    }

    const num_workers = @min(max_w, @divCeil(total_items, min_c));
    if (num_workers <= 1) {
        workFn(ctx, 0, 0, total_items);
        return;
    }

    const base_chunk = total_items / num_workers;
    const remainder = total_items % num_workers;

    var group: std.Io.Group = .init;
    const first_end = base_chunk + @as(usize, @intFromBool(0 < remainder));
    var start = first_end;
    for (1..num_workers) |worker_idx| {
        const len = base_chunk +
            @as(usize, @intFromBool(worker_idx < remainder));
        const end = start + len;
        group.async(io, workFn, .{ ctx, worker_idx, start, end });
        start = end;
    }

    // Run slice 0 on the calling thread while workers 1..num_workers execute.
    workFn(ctx, 0, 0, first_end);
    group.await(io) catch |err| switch (err) {
        error.Canceled => io.recancel(),
    };
}

test "parallelRanges covers all indices exactly once for inline and fan-out" {
    const io = std.testing.io;
    const Ctx = struct {
        out: []u32,
        fn fill(
            self: @This(),
            worker_idx: usize,
            start: usize,
            end: usize,
        ) void {
            for (start..end) |i| {
                self.out[i] = @intCast(i * 10 + worker_idx);
            }
        }
    };

    // Inline path (total_items <= min_chunk).
    var small: [8]u32 = @splat(0);
    parallelRanges(io, small.len, 16, 4, Ctx{ .out = &small }, Ctx.fill);
    for (small, 0..) |v, i| {
        try std.testing.expectEqual(@as(u32, @intCast(i * 10)), v);
    }

    // Parallel fan-out with uneven remainder (103 items across 4 workers).
    var big: [103]u32 = @splat(0xFFFF_FFFF);
    parallelRanges(io, big.len, 10, 4, Ctx{ .out = &big }, Ctx.fill);
    for (big, 0..) |v, i| {
        try std.testing.expectEqual(@as(u32, @intCast(i)), v / 10);
        try std.testing.expect(v % 10 < 4);
    }

    // Zero items is a safe no-op.
    var empty: [0]u32 = .{};
    parallelRanges(io, 0, 1, 4, Ctx{ .out = &empty }, Ctx.fill);
}
