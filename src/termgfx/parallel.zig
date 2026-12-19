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
    // ziglint-ignore: Z023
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
        const Self = @This();
        hits: []std.atomic.Value(u32),
        worker_hits: []std.atomic.Value(u32),
        fn fill(
            self: Self,
            worker_idx: usize,
            start: usize,
            end: usize,
        ) void {
            _ = self.worker_hits[worker_idx].fetchAdd(1, .monotonic);
            for (start..end) |i| {
                _ = self.hits[i].fetchAdd(1, .monotonic);
            }
        }
    };

    // Inline path (total_items <= min_chunk): only worker 0 executes.
    var small_hits: [8]std.atomic.Value(u32) = @splat(.init(0));
    var small_workers: [4]std.atomic.Value(u32) = @splat(.init(0));
    parallelRanges(
        io,
        small_hits.len,
        16,
        4,
        Ctx{ .hits = &small_hits, .worker_hits = &small_workers },
        Ctx.fill,
    );
    for (&small_hits) |*h| {
        try std.testing.expectEqual(@as(u32, 1), h.load(.monotonic));
    }
    try std.testing.expectEqual(@as(u32, 1), small_workers[0].load(.monotonic));
    for (small_workers[1..]) |*w| {
        try std.testing.expectEqual(@as(u32, 0), w.load(.monotonic));
    }

    // Parallel fan-out with uneven remainder (103 items across 4 workers).
    var big_hits: [103]std.atomic.Value(u32) = @splat(.init(0));
    var big_workers: [4]std.atomic.Value(u32) = @splat(.init(0));
    parallelRanges(
        io,
        big_hits.len,
        10,
        4,
        Ctx{ .hits = &big_hits, .worker_hits = &big_workers },
        Ctx.fill,
    );
    for (&big_hits) |*h| {
        try std.testing.expectEqual(@as(u32, 1), h.load(.monotonic));
    }
    for (&big_workers) |*w| {
        try std.testing.expectEqual(@as(u32, 1), w.load(.monotonic));
    }

    // Zero items is a safe no-op.
    var empty_hits: [0]std.atomic.Value(u32) = .{};
    var empty_workers: [4]std.atomic.Value(u32) = @splat(.init(0));
    parallelRanges(
        io,
        0,
        1,
        4,
        Ctx{ .hits = &empty_hits, .worker_hits = &empty_workers },
        Ctx.fill,
    );
    for (&empty_workers) |*w| {
        try std.testing.expectEqual(@as(u32, 0), w.load(.monotonic));
    }
}
