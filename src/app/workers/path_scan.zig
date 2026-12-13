const context = @import("context.zig");
const events = @import("events.zig");
const manager = @import("manager.zig");
const state_pkg = @import("state");
const std = @import("std");
const vfs = @import("vfs");

const CancelCheck = vfs.CancelCheck;
const MediaEntry = vfs.MediaEntry;
const scanDirectoryMediaEntries = vfs.scanDirectoryMediaEntries;
const scanTargetMediaEntries = vfs.scanTargetMediaEntries;
const WorkerManager = manager.WorkerManager;

/// Arguments for spawning a background file path or directory scanner worker
/// thread.
pub const PathScanArgs = struct {
    workers: *WorkerManager,
    allocator: std.mem.Allocator,
    io: std.Io,
    target_path: []const u8,
    is_dir: bool,
    active_file_scans: *std.atomic.Value(usize),
    stack_raw_jpeg: bool = true,
    generation: usize = 0,
    current_generation: ?*const std.atomic.Value(usize) = null,

    /// Builds a cooperative cancellation token for this path scan task.
    pub inline fn cancelToken(
        self: *const PathScanArgs,
    ) context.CancellationToken {
        return .{
            .exiting = &self.workers.exiting,
            .generation = self.generation,
            .current_generation = self.current_generation,
        };
    }
};

/// Thread-safely duplicates a path string and pushes a `.path_discovered`
/// event onto the worker event queue.
pub fn appendPathThreadSafe(
    workers: *WorkerManager,
    gpa: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
) void {
    if (workers.exiting.load(.acquire)) return;
    const dup = gpa.dupe(u8, path) catch |err| {
        std.log.err("Failed to duplicate path '{s}': {}", .{ path, err });
        return;
    };
    workers.event_queue.push(gpa, io, .{
        .path_discovered = .{
            .entry = .{ .filesystem = .{ .path = dup } },
        },
    }) catch |err| {
        std.log.err("Failed to push path_discovered event for '{s}': {}", .{ path, err });
        gpa.free(dup);
        return;
    };
    workers.wakeMainThread();
}

/// Scans image files within `dir_path`, sorts them alphabetically
/// (case-insensitive), and pushes discovery events.
pub fn scanDirectoryThreadSafe(
    workers: *WorkerManager,
    gpa: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    stack_raw_jpeg: bool,
) void {
    if (workers.exiting.load(.acquire)) return;

    var scratch_arena = std.heap.ArenaAllocator.init(gpa);
    defer scratch_arena.deinit();
    const scratch_alloc = scratch_arena.allocator();

    var dir_entries: std.ArrayList(MediaEntry) = .empty;

    const cancel: CancelCheck = .{
        .ctx = &workers.exiting,
        .is_canceled_fn = struct {
            fn check(ctx: ?*const anyopaque) bool {
                const exiting: *const std.atomic.Value(bool) =
                    @ptrCast(@alignCast(ctx.?));
                return exiting.load(.acquire);
            }
        }.check,
    };

    scanDirectoryMediaEntries(
        scratch_alloc,
        io,
        dir_path,
        &dir_entries,
        stack_raw_jpeg,
        cancel,
    ) catch |err| {
        if (err != error.Canceled) {
            std.log.warn(
                "scanDirectoryThreadSafe: scan failed for '{s}': {any}",
                .{ dir_path, err },
            );
        }
        return;
    };

    if (workers.exiting.load(.acquire)) return;

    var pushed_any = false;
    for (dir_entries.items) |item| {
        if (workers.exiting.load(.acquire)) break;
        const dup_entry = item.dupe(gpa) catch |err| {
            std.log.err("Failed to duplicate item: {}", .{err});
            continue;
        };
        workers.event_queue.push(gpa, io, .{
            .path_discovered = .{ .entry = dup_entry },
        }) catch |err| {
            std.log.err("Failed to push path_discovered event: {}", .{err});
            dup_entry.deinit(gpa);
            continue;
        };
        pushed_any = true;
    }
    if (pushed_any) {
        workers.wakeMainThread();
    }
}

/// Background thread entry point executing full path scan (directory or
/// archive) and notifying completion.
pub fn pathScanWorker(args: *PathScanArgs) void {
    const workers = args.workers;
    const io = args.io;
    const gpa = args.allocator;
    const target_path = args.target_path;
    const is_dir = args.is_dir;

    defer {
        _ = args.active_file_scans.fetchSub(1, .release);
        gpa.free(target_path);
        gpa.destroy(args);
        _ = workers.active_threads.fetchSub(1, .release);
        workers.wakeMainThread();
    }

    const cancel = args.cancelToken();
    if (cancel.isCanceled()) return;

    var scan_arena = std.heap.ArenaAllocator.init(gpa);
    var owns_scan_arena = true;
    defer if (owns_scan_arena) scan_arena.deinit();
    const scan_alloc = scan_arena.allocator();

    var dir_entries: std.ArrayList(MediaEntry) = .empty;

    const cancel_check: CancelCheck = .{
        .ctx = &cancel,
        .is_canceled_fn = struct {
            fn check(ctx: ?*const anyopaque) bool {
                const tok: *const context.CancellationToken =
                    @ptrCast(@alignCast(ctx.?));
                return tok.isCanceled();
            }
        }.check,
    };

    scanTargetMediaEntries(
        scan_alloc,
        io,
        target_path,
        is_dir,
        &dir_entries,
        args.stack_raw_jpeg,
        cancel_check,
    ) catch |err| {
        if (err != error.Canceled) {
            std.log.err(
                "pathScanWorker: failed to scan '{s}': {}",
                .{ target_path, err },
            );
        }
        return;
    };

    if (cancel.isCanceled()) return;

    const dup_target = scan_alloc.dupe(u8, target_path) catch return;
    const paths_slice = dir_entries.toOwnedSlice(scan_alloc) catch return;

    workers.event_queue.push(gpa, io, .{
        .directory_scan_result = cancel.wrap(events.DirectoryScanResultPayload{
            .arena = scan_arena,
            .target_path = dup_target,
            .is_dir = is_dir,
            .paths = paths_slice,
        }),
    }) catch |err| {
        std.log.err("Failed to push directory_scan_result event: {}", .{err});
        return;
    };
    owns_scan_arena = false;
}

test "scanDirectoryThreadSafe - discovers and sorts images, ignores non-images" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    var workers = WorkerManager{};
    defer workers.deinit(allocator, io);

    scanDirectoryThreadSafe(&workers, allocator, io, "testfiles/images", true);

    var batch: std.ArrayList(events.BackgroundEvent) = .empty;
    defer {
        for (batch.items) |*ev| ev.deinit(allocator);
        batch.deinit(allocator);
    }
    workers.event_queue.drain(io, &batch);

    try std.testing.expect(batch.items.len > 0);
    // Verify first event is 000_0_1024x682.jpg
    const first_path = batch.items[0].path_discovered.entry.filesystem.path;
    try std.testing.expect(std.mem.endsWith(u8, first_path, "000_0_1024x682.jpg"));

    // Verify non-image files like CREDITS.txt are never pushed
    for (batch.items) |ev| {
        const p = ev.path_discovered.entry.filesystem.path;
        try std.testing.expect(!std.mem.endsWith(u8, p, "CREDITS.txt"));
    }
}

test "pathScanWorker - directory scan result event generation" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    var workers = WorkerManager{};
    defer workers.deinit(allocator, io);

    var active_scans = std.atomic.Value(usize).init(1);
    var cur_gen = std.atomic.Value(usize).init(7);
    const target = try allocator.dupe(u8, "testfiles/images");
    const args = try allocator.create(PathScanArgs);
    args.* = .{
        .workers = &workers,
        .allocator = allocator,
        .io = io,
        .target_path = target,
        .is_dir = true,
        .active_file_scans = &active_scans,
        .generation = 7,
        .current_generation = &cur_gen,
    };

    _ = workers.active_threads.fetchAdd(1, .monotonic);
    pathScanWorker(args);

    try std.testing.expectEqual(@as(usize, 0), active_scans.load(.acquire));

    var batch: std.ArrayList(events.BackgroundEvent) = .empty;
    defer {
        for (batch.items) |*ev| ev.deinit(allocator);
        batch.deinit(allocator);
    }
    workers.event_queue.drain(io, &batch);

    try std.testing.expectEqual(@as(usize, 1), batch.items.len);
    switch (batch.items[0]) {
        .directory_scan_result => |res| {
            try std.testing.expectEqual(@as(usize, 7), res.generation);
            const payload = res.resolve(&cur_gen).?;
            try std.testing.expect(payload.is_dir);
            try std.testing.expectEqualStrings(
                "testfiles/images",
                payload.target_path,
            );
            try std.testing.expect(payload.paths.len > 0);
            try std.testing.expectEqualStrings(
                "000_0_1024x682.jpg",
                payload.paths[0].getBasename(),
            );
        },
        .exif_orientation_parsed,
        .dimensions_probed,
        .thumb_decoded,
        .image_decoded,
        .decode_failed,
        .path_discovered,
        .palette_dir_loaded,
        .palette_folder_count,
        .precache_completed,
        .ipc_command,
        => return error.ExpectedDirectoryScanResult,
    }

    // Stale generation scan aborts without pushing directory_scan_result
    for (batch.items) |*ev| ev.deinit(allocator);
    batch.clearRetainingCapacity();
    active_scans.store(1, .release);
    cur_gen.store(8, .release);
    const stale_target = try allocator.dupe(u8, "testfiles/images");
    const stale_args = try allocator.create(PathScanArgs);
    stale_args.* = .{
        .workers = &workers,
        .allocator = allocator,
        .io = io,
        .target_path = stale_target,
        .is_dir = true,
        .active_file_scans = &active_scans,
        .generation = 7,
        .current_generation = &cur_gen,
    };
    _ = workers.active_threads.fetchAdd(1, .monotonic);
    pathScanWorker(stale_args);
    try std.testing.expectEqual(@as(usize, 0), active_scans.load(.acquire));
    workers.event_queue.drain(io, &batch);
    try std.testing.expectEqual(@as(usize, 0), batch.items.len);
}

const CancellingAllocator = struct {
    backing: std.mem.Allocator,
    cancel_gen: *std.atomic.Value(usize),
    trigger_after_allocs: usize = 3,
    alloc_count: usize = 0,

    /// Returns an Allocator interface wrapping this CancellingAllocator.
    pub fn allocator(self: *CancellingAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn alloc(
        ctx: *anyopaque,
        len: usize,
        alignment: std.mem.Alignment,
        ra: usize,
    ) ?[*]u8 {
        const self: *CancellingAllocator = @ptrCast(@alignCast(ctx));
        const res = self.backing.rawAlloc(
            len,
            alignment,
            ra,
        ) orelse return null;
        self.alloc_count += 1;
        if (self.alloc_count >= self.trigger_after_allocs) {
            self.cancel_gen.store(self.cancel_gen.load(.acquire) + 1, .release);
        }
        return res;
    }

    fn resize(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ra: usize,
    ) bool {
        const self: *CancellingAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawResize(memory, alignment, new_len, ra);
    }

    fn remap(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ra: usize,
    ) ?[*]u8 {
        const self: *CancellingAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawRemap(memory, alignment, new_len, ra);
    }

    fn free(
        ctx: *anyopaque,
        old_mem: []u8,
        alignment: std.mem.Alignment,
        ra: usize,
    ) void {
        const self: *CancellingAllocator = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(old_mem, alignment, ra);
    }
};

test "pathScanWorker cooperative cancellation cleans up scan_arena" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    var workers = WorkerManager{};
    defer workers.deinit(allocator, io);

    var cur_gen = std.atomic.Value(usize).init(10);
    var active_scans = std.atomic.Value(usize).init(1);

    var batch: std.ArrayList(events.BackgroundEvent) = .empty;
    defer {
        for (batch.items) |*ev| ev.deinit(allocator);
        batch.deinit(allocator);
    }

    // 1. Directory scan mid-scan cooperative cancellation:
    // CancellingAllocator triggers generation increment after scan_arena
    // genuinely allocates heap memory for discovered entries.
    var dir_canceller = CancellingAllocator{
        .backing = allocator,
        .cancel_gen = &cur_gen,
        .trigger_after_allocs = 3,
    };
    const dir_gpa = dir_canceller.allocator();
    const dir_target = try dir_gpa.dupe(u8, "testfiles/images");
    const dir_args = try dir_gpa.create(PathScanArgs);
    dir_args.* = .{
        .workers = &workers,
        .allocator = dir_gpa,
        .io = io,
        .target_path = dir_target,
        .is_dir = true,
        .active_file_scans = &active_scans,
        .generation = 10,
        .current_generation = &cur_gen,
    };

    _ = workers.active_threads.fetchAdd(1, .monotonic);
    pathScanWorker(dir_args);

    try std.testing.expectEqual(@as(usize, 0), active_scans.load(.acquire));
    try std.testing.expect(dir_canceller.alloc_count >= 3);
    workers.event_queue.drain(io, &batch);
    try std.testing.expectEqual(@as(usize, 0), batch.items.len);

    // 2. CBZ archive scan mid-scan cooperative cancellation:
    // CancellingAllocator triggers generation increment while
    // scanCbzImageEntries is allocating entries in scan_arena.
    cur_gen.store(20, .release);
    active_scans.store(1, .release);
    var cbz_canceller = CancellingAllocator{
        .backing = allocator,
        .cancel_gen = &cur_gen,
        .trigger_after_allocs = 3,
    };
    const cbz_gpa = cbz_canceller.allocator();
    const cbz_target = try cbz_gpa.dupe(u8, "testfiles/sample.cbz");
    const cbz_args = try cbz_gpa.create(PathScanArgs);
    cbz_args.* = .{
        .workers = &workers,
        .allocator = cbz_gpa,
        .io = io,
        .target_path = cbz_target,
        .is_dir = false,
        .active_file_scans = &active_scans,
        .generation = 20,
        .current_generation = &cur_gen,
    };

    _ = workers.active_threads.fetchAdd(1, .monotonic);
    pathScanWorker(cbz_args);

    try std.testing.expectEqual(@as(usize, 0), active_scans.load(.acquire));
    try std.testing.expect(cbz_canceller.alloc_count >= 3);
    workers.event_queue.drain(io, &batch);
    try std.testing.expectEqual(@as(usize, 0), batch.items.len);
}
