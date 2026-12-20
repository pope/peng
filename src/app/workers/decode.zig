const builtin = @import("builtin");
const context = @import("context.zig");
const decode = @import("decode");
const decode_payload = @import("decode_payload.zig");
const decode_raw = @import("decode_raw.zig");
const geom = @import("geom");
const manager = @import("manager.zig");
const probe = @import("probe");
const state_pkg = @import("state");
const std = @import("std");
const thumbcache = @import("thumbcache");
const vfs = @import("vfs");

const decodeAndPublishSurface = decode_payload.decodeAndPublishSurface;
const DecodeArgs = decode_payload.DecodeArgs;
const DecodePayload = decode_payload.DecodePayload;
const decodeRawFile = decode_raw.decodeRawFile;
const FilePair = vfs.FilePair;
const header_probe_limit = context.header_probe_limit;
const isRawFile = vfs.isRawFile;
const MediaEntry = vfs.MediaEntry;
const MediaId = vfs.MediaId;
const PhysicalDims = geom.PhysicalDims;
const pushExifOrientation = decode_payload.pushExifOrientation;
const RawDecodeOutcome = decode_payload.RawDecodeOutcome;
const ThumbCacheConfig = thumbcache.ThumbCacheConfig;
const ThumbLoadResult = decode_payload.ThumbLoadResult;
const ThumbnailSource = state_pkg.ThumbnailSource;
const tryEmitPlaceholderOrDims = decode_payload.tryEmitPlaceholderOrDims;
const WorkerManager = manager.WorkerManager;

/// Spawns a background `decodeWorker` task for image file decoding and EXIF
/// thumbnail extraction, tracking active decode and total worker counts.
pub fn spawnDecode(args: *DecodeArgs) !void {
    _ = args.workers.active_decode_threads.fetchAdd(1, .monotonic);
    _ = args.workers.active_threads.fetchAdd(1, .monotonic);
    args.workers.group.async(args.io, decodeWorker, .{args});
}

/// Background worker task that reads image files from disk or CBZ archives,
/// parses metadata, extracts EXIF thumbnails, and decompresses image surfaces
/// into CPU memory.
pub fn decodeWorker(args: *DecodeArgs) void {
    const workers = args.workers;
    const alloc = args.allocator;
    const io = args.io;
    const key = args.key;
    const media_entry = args.entry;
    const cancel = args.cancelToken();
    defer {
        media_entry.deinit(alloc);
        alloc.destroy(args);
        _ = workers.active_decode_threads.fetchSub(1, .release);
        _ = workers.active_threads.fetchSub(1, .release);
        if (cancel.isCanceled()) {
            decode.reclaimProcessHeap();
        }
        workers.wakeMainThread();
    }

    if (cancel.isCanceled()) return;

    var payload: DecodePayload = switch (media_entry) {
        .archive_entry => |arch| DecodePayload.fromArchiveEntry(
            args,
            arch,
        ) orelse return,
        .filesystem => |file_item| blk: {
            if (isRawFile(file_item.path)) {
                _ = decodeRawFile(args, file_item.path, false);
                return;
            }
            break :blk DecodePayload.openStagedFile(
                args,
                file_item.path,
                "",
            ) orelse return;
        },
        .pair => |pair| blk: {
            const allow_raw = args.pair_target != .standalone_jpeg;
            const try_raw = switch (args.mode) {
                .full, .active_fast_scroll => allow_raw,
                .speculative_thumb => true,
            };
            if (try_raw) {
                switch (decodeRawFile(args, pair.raw_path, true)) {
                    .handled => return,
                    .fallback_to_companion => {},
                }
            }
            break :blk DecodePayload.openStagedFile(
                args,
                pair.jpeg_path,
                "companion JPEG ",
            ) orelse return;
        },
    };
    defer payload.deinit(alloc, io);

    const header_buf = payload.headerSlice();
    const path = payload.path;
    const fmt = probe.ImageFormat.detect(header_buf, path);
    const mime_type = fmt.mimeType();

    var raw_preview_slice: ?[]const u8 = null;
    var raw_sensor_dims: ?PhysicalDims = null;
    var orientation: probe.Orientation = .normal;

    if (fmt.isRaw()) {
        const raw_bytes = payload.readRemaining(args) orelse return;
        const raw_probe = probe.probeRawBuffer(raw_bytes, mime_type);
        const target_prev = switch (args.mode) {
            .full, .active_fast_scroll => raw_probe.preview,
            .speculative_thumb => raw_probe.thumbnail orelse
                raw_probe.medium orelse
                raw_probe.preview,
        };
        if (target_prev) |ploc| {
            raw_preview_slice = ploc.sliceInBounds(raw_bytes);
        }
        raw_sensor_dims = raw_probe.sensor_dims;
        orientation = raw_probe.orientation;
    } else {
        orientation = probe.parseExifOrientation(header_buf) orelse .normal;
    }

    if (cancel.isCanceled()) return;
    pushExifOrientation(
        workers,
        alloc,
        io,
        key,
        args.job_epoch,
        orientation,
    );

    const full_dims = probe.parseImageDimensions(
        payload.headerSlice(),
        mime_type,
    );
    const valid_jpeg_thumb_loc = probe.extractValidJpegThumbnailLocation(
        payload.headerSlice(),
        mime_type,
        payload.size_bytes,
        512 * 1024,
    );
    const initial_had_embedded_thumb = (valid_jpeg_thumb_loc != null);
    const can_try_thumb = (valid_jpeg_thumb_loc != null) or
        (workers.thumb_cache_config != .disabled and payload.mtime_sec != null);
    const should_try_thumb = args.shouldTryThumb();
    const tried_thumb = can_try_thumb and should_try_thumb;

    const thumb_res: ThumbLoadResult = if (tried_thumb)
        payload.loadThumbnailSurface(args, valid_jpeg_thumb_loc) catch return
    else
        .{ .miss = .not_probed };

    const stage1 = tryEmitPlaceholderOrDims(args, .{
        .tried_thumb = tried_thumb,
        .initial_had_embedded_thumb = initial_had_embedded_thumb,
        .thumb_res = thumb_res,
        .probed_dims = full_dims,
        .raw_sensor_dims = raw_sensor_dims,
        .orientation = orientation,
        .is_raw = fmt.isRaw(),
        .fallback_on_speculative_miss = false,
    });
    const carry = switch (stage1) {
        .done, .fallback_to_companion => return,
        .continue_decode => |c| c,
    };

    if (cancel.isCanceled()) return;

    const full_bytes = payload.readRemaining(args) orelse return;
    const bytes_to_decode = if (raw_preview_slice) |s| s else full_bytes;
    _ = decodeAndPublishSurface(args, .{
        .path = path,
        .bytes_to_decode = bytes_to_decode,
        .size_bytes = payload.size_bytes,
        .mtime_sec = payload.mtime_sec,
        .mime_type = mime_type,
        .orientation = orientation,
        .probed_dims = full_dims,
        .raw_sensor_dims = raw_sensor_dims,
        .is_raw = fmt.isRaw(),
        .read_time_ms = payload.read_time_ms,
        .archive = payload.archive,
        .had_embedded_thumb = carry.had_embedded_thumb,
        .probe_outcome = carry.probe_outcome,
        .thumb_probed = should_try_thumb,
        .fail_on_error = true,
        .load_error_label = "image",
    });
}

test "decodeWorker - speculative_thumb skips full decompression on JPEG" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    var workers: WorkerManager = .{};
    defer workers.deinit(allocator, io);

    const path = try allocator.dupe(u8, "testfiles/images/000_0_1024x682.jpg");
    const entry: MediaEntry = .{ .filesystem = .{ .path = path } };

    var current_gen: std.atomic.Value(usize) = .init(1);
    const args = try allocator.create(DecodeArgs);
    args.* = .{
        .workers = &workers,
        .allocator = allocator,
        .io = io,
        .key = .{ .id = MediaId.fromU32(1), .generation = 1 },
        .current_generation = &current_gen,
        .entry = entry,
        .has_gpu_device = false,
        .pixel_format = decode.PixelFormat.rgba32.raw(),
        .mode = .speculative_thumb,
    };

    _ = workers.active_decode_threads.fetchAdd(1, .monotonic);
    _ = workers.active_threads.fetchAdd(1, .monotonic);

    decodeWorker(args);

    var dimensions_probed_seen = false;
    var image_decoded_seen = false;

    while (workers.event_queue.pop()) |ev_val| {
        var ev = ev_val;
        defer ev.deinit(allocator);
        switch (ev) {
            .dimensions_probed => |d_evt| {
                const d = d_evt.unwrapForTest();
                dimensions_probed_seen = true;
                try std.testing.expect(d.thumb_only);
                try std.testing.expectEqual(
                    PhysicalDims{ .w = 1024.0, .h = 682.0 },
                    d.source_dims.?,
                );
            },
            .image_decoded => {
                image_decoded_seen = true;
            },
            .exif_orientation_parsed,
            .thumb_decoded,
            .decode_failed,
            .path_discovered,
            .directory_scan_result,
            .palette_dir_loaded,
            .palette_folder_count,
            .precache_completed,
            .ipc_command,
            => {},
        }
    }

    try std.testing.expect(dimensions_probed_seen);
    try std.testing.expect(!image_decoded_seen);
}

test "decodeWorker - speculative_thumb skips full decompression on PNG" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    var workers: WorkerManager = .{};
    defer workers.deinit(allocator, io);

    const path = try allocator.dupe(u8, "testfiles/golden-screenshots/init.png");
    const entry: MediaEntry = .{ .filesystem = .{ .path = path } };

    var current_gen: std.atomic.Value(usize) = .init(1);
    const args = try allocator.create(DecodeArgs);
    args.* = .{
        .workers = &workers,
        .allocator = allocator,
        .io = io,
        .key = .{ .id = MediaId.fromU32(1), .generation = 1 },
        .current_generation = &current_gen,
        .entry = entry,
        .has_gpu_device = true,
        .pixel_format = decode.PixelFormat.rgba32.raw(),
        .mode = .speculative_thumb,
    };

    _ = workers.active_decode_threads.fetchAdd(1, .monotonic);
    _ = workers.active_threads.fetchAdd(1, .monotonic);

    decodeWorker(args);

    var dimensions_probed_seen = false;
    var image_decoded_seen = false;

    while (workers.event_queue.pop()) |ev_val| {
        var ev = ev_val;
        defer ev.deinit(allocator);
        switch (ev) {
            .dimensions_probed => |d_evt| {
                const d = d_evt.unwrapForTest();
                dimensions_probed_seen = true;
                try std.testing.expect(d.thumb_only);
                try std.testing.expect(d.source_dims != null);
            },
            .image_decoded => {
                image_decoded_seen = true;
            },
            .exif_orientation_parsed,
            .thumb_decoded,
            .decode_failed,
            .path_discovered,
            .directory_scan_result,
            .palette_dir_loaded,
            .palette_folder_count,
            .precache_completed,
            .ipc_command,
            => {},
        }
    }

    try std.testing.expect(dimensions_probed_seen);
    try std.testing.expect(!image_decoded_seen);
}

test "decodeWorker - prunes early when current_generation does not match key.generation" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    var workers: WorkerManager = .{};
    defer workers.deinit(allocator, io);

    const path = try allocator.dupe(u8, "testfiles/golden-screenshots/init.png");
    const entry: MediaEntry = .{ .filesystem = .{ .path = path } };

    var current_gen: std.atomic.Value(usize) = .init(2);
    const args = try allocator.create(DecodeArgs);
    args.* = .{
        .workers = &workers,
        .allocator = allocator,
        .io = io,
        .key = .{ .id = MediaId.fromU32(1), .generation = 1 },
        .entry = entry,
        .has_gpu_device = true,
        .pixel_format = decode.PixelFormat.rgba32.raw(),
        .mode = .full,
        .current_generation = &current_gen,
    };

    _ = workers.active_decode_threads.fetchAdd(1, .monotonic);
    _ = workers.active_threads.fetchAdd(1, .monotonic);

    decodeWorker(args);

    var event_seen = false;
    while (workers.event_queue.pop()) |ev_val| {
        var ev = ev_val;
        defer ev.deinit(allocator);
        event_seen = true;
    }

    try std.testing.expect(!event_seen);
}

test "decodeWorker - Sony ARW range reading and preview extraction" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    // Read real JPEG to embed as preview
    const sample_jpg_path = "testfiles/images/000_0_1024x682.jpg";
    var real_jpg = try std.Io.Dir.openFile(
        std.Io.Dir.cwd(),
        io,
        sample_jpg_path,
        .{},
    );
    defer real_jpg.close(io);
    const jpg_stat = try std.Io.Dir.statFile(
        std.Io.Dir.cwd(),
        io,
        sample_jpg_path,
        .{},
    );
    const jpg_bytes = try allocator.alloc(u8, @intCast(jpg_stat.size));
    defer allocator.free(jpg_bytes);
    var j_slices = [_][]u8{jpg_bytes};
    _ = try real_jpg.readPositional(io, &j_slices, 0);

    const tiff_buf = try probe.buildSyntheticSubIfdArwAlloc(
        allocator,
        6000,
        4000,
        6,
        jpg_bytes,
    );
    defer allocator.free(tiff_buf);

    // Write mock file in isolated temp directory
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var mock_file = try tmp.dir.createFile(io, "mock_test.arw", .{});
    var wr_slices = [_][]const u8{tiff_buf};
    _ = try mock_file.writePositional(io, &wr_slices, 0);
    mock_file.close(io);

    var path_buf: [128]u8 = undefined;
    const mock_path = try std.mem.print(
        &path_buf,
        ".zig-cache/tmp/{s}/mock_test.arw",
        .{tmp.sub_path},
    );

    // Test 1: Full decode (.full)
    {
        var workers: WorkerManager = .{};
        defer workers.deinit(allocator, io);

        const p = try allocator.dupe(u8, mock_path);
        const entry: MediaEntry = .{ .filesystem = .{ .path = p } };
        var current_gen: std.atomic.Value(usize) = .init(1);
        const args = try allocator.create(DecodeArgs);
        args.* = .{
            .workers = &workers,
            .allocator = allocator,
            .io = io,
            .key = .{ .id = MediaId.fromU32(1), .generation = 1 },
            .current_generation = &current_gen,
            .entry = entry,
            .has_gpu_device = true,
            .pixel_format = decode.PixelFormat.rgba32.raw(),
            .mode = .full,
        };

        _ = workers.active_decode_threads.fetchAdd(1, .monotonic);
        _ = workers.active_threads.fetchAdd(1, .monotonic);

        decodeWorker(args);

        var image_decoded_seen = false;
        while (workers.event_queue.pop()) |ev_val| {
            var ev = ev_val;
            defer ev.deinit(allocator);
            switch (ev) {
                .image_decoded => |img_evt| {
                    const img_payload = img_evt.unwrapForTest();
                    image_decoded_seen = true;
                    try std.testing.expect(img_payload.raw_metadata.isRaw());
                    const s_dims = img_payload.raw_metadata.getSensorDims().?;
                    try std.testing.expectEqual(@as(f32, 6000.0), s_dims.w);
                    try std.testing.expectEqual(@as(f32, 4000.0), s_dims.h);
                    try std.testing.expectEqual(
                        probe.Orientation.rotate_90,
                        img_payload.orientation,
                    );
                    try std.testing.expect(img_payload.surface != null);
                    try std.testing.expectEqual(@as(f32, 1024.0), img_payload.w);
                    try std.testing.expectEqual(@as(f32, 682.0), img_payload.h);
                },
                else => {},
            }
        }
        try std.testing.expect(image_decoded_seen);
    }

    // Test 2: Speculative thumb decode (.speculative_thumb)
    {
        var workers: WorkerManager = .{};
        defer workers.deinit(allocator, io);

        const p = try allocator.dupe(u8, mock_path);
        const entry: MediaEntry = .{ .filesystem = .{ .path = p } };
        var current_gen: std.atomic.Value(usize) = .init(1);
        const args = try allocator.create(DecodeArgs);
        args.* = .{
            .workers = &workers,
            .allocator = allocator,
            .io = io,
            .key = .{ .id = MediaId.fromU32(1), .generation = 1 },
            .current_generation = &current_gen,
            .entry = entry,
            .has_gpu_device = true,
            .pixel_format = decode.PixelFormat.rgba32.raw(),
            .mode = .speculative_thumb,
        };

        _ = workers.active_decode_threads.fetchAdd(1, .monotonic);
        _ = workers.active_threads.fetchAdd(1, .monotonic);

        decodeWorker(args);

        var thumb_decoded_seen = false;
        while (workers.event_queue.pop()) |ev_val| {
            var ev = ev_val;
            defer ev.deinit(allocator);
            switch (ev) {
                .thumb_decoded => |t_evt| {
                    const t_payload = t_evt.unwrapForTest();
                    thumb_decoded_seen = true;
                    try std.testing.expect(t_payload.raw_metadata.isRaw());
                    try std.testing.expect(t_payload.thumb_only);
                    const ts_dims = t_payload.raw_metadata.getSensorDims().?;
                    try std.testing.expectEqual(@as(f32, 6000.0), ts_dims.w);
                    try std.testing.expectEqual(@as(f32, 4000.0), ts_dims.h);
                    try std.testing.expectEqual(
                        probe.Orientation.rotate_90,
                        t_payload.orientation,
                    );
                },
                else => {},
            }
        }
        try std.testing.expect(thumb_decoded_seen);
    }
}

test "decodeWorker - Fujifilm RAF range reading and preview extraction" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    // Read real JPEG to embed as preview
    const sample_jpg_path = "testfiles/images/000_0_1024x682.jpg";
    var real_jpg = try std.Io.Dir.openFile(
        std.Io.Dir.cwd(),
        io,
        sample_jpg_path,
        .{},
    );
    defer real_jpg.close(io);
    const jpg_stat = try std.Io.Dir.statFile(
        std.Io.Dir.cwd(),
        io,
        sample_jpg_path,
        .{},
    );
    const jpg_bytes = try allocator.alloc(u8, @intCast(jpg_stat.size));
    defer allocator.free(jpg_bytes);
    var j_slices = [_][]u8{jpg_bytes};
    _ = try real_jpg.readPositional(io, &j_slices, 0);

    const raf_buf = try probe.buildSyntheticFujiRafAlloc(
        allocator,
        6240,
        4160,
        jpg_bytes,
    );
    defer allocator.free(raf_buf);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var mock_file = try tmp.dir.createFile(io, "mock_test.raf", .{});
    var wr_slices = [_][]const u8{raf_buf};
    _ = try mock_file.writePositional(io, &wr_slices, 0);
    mock_file.close(io);

    var path_buf: [128]u8 = undefined;
    const mock_path = try std.mem.print(
        &path_buf,
        ".zig-cache/tmp/{s}/mock_test.raf",
        .{tmp.sub_path},
    );

    // Test full decode
    var workers: WorkerManager = .{};
    defer workers.deinit(allocator, io);

    const p = try allocator.dupe(u8, mock_path);
    const entry: MediaEntry = .{ .filesystem = .{ .path = p } };
    var current_gen: std.atomic.Value(usize) = .init(1);
    const args = try allocator.create(DecodeArgs);
    args.* = .{
        .workers = &workers,
        .allocator = allocator,
        .io = io,
        .key = .{ .id = MediaId.fromU32(1), .generation = 1 },
        .current_generation = &current_gen,
        .entry = entry,
        .has_gpu_device = true,
        .pixel_format = decode.PixelFormat.rgba32.raw(),
        .mode = .full,
    };

    _ = workers.active_decode_threads.fetchAdd(1, .monotonic);
    _ = workers.active_threads.fetchAdd(1, .monotonic);

    decodeWorker(args);

    var image_decoded_seen = false;
    while (workers.event_queue.pop()) |ev_val| {
        var ev = ev_val;
        defer ev.deinit(allocator);
        switch (ev) {
            .image_decoded => |img_evt| {
                const img_payload = img_evt.unwrapForTest();
                image_decoded_seen = true;
                try std.testing.expect(img_payload.raw_metadata.isRaw());
                const s_dims = img_payload.raw_metadata.getSensorDims().?;
                try std.testing.expectEqual(@as(f32, 6240.0), s_dims.w);
                try std.testing.expectEqual(@as(f32, 4160.0), s_dims.h);
                try std.testing.expect(img_payload.surface != null);
                try std.testing.expectEqual(@as(f32, 1024.0), img_payload.w);
                try std.testing.expectEqual(@as(f32, 682.0), img_payload.h);
            },
            else => {},
        }
    }
    try std.testing.expect(image_decoded_seen);
}

test "decodeWorker - progressive 3-tier loading for synthetic ARW" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    const thumb_path = "testfiles/images/063_63_1024x576.jpg"; // ~18 KB
    const med_path = "testfiles/images/024_24_1024x380.jpg"; // ~28 KB
    const prev_path = "testfiles/images/000_0_1024x682.jpg"; // ~58 KB

    const readJpeg = struct {
        fn run(
            alloc: std.mem.Allocator,
            io_inst: std.Io,
            path: []const u8,
        ) ![]u8 {
            var f = try std.Io.Dir.openFile(
                std.Io.Dir.cwd(),
                io_inst,
                path,
                .{},
            );
            defer f.close(io_inst);
            const st = try std.Io.Dir.statFile(
                std.Io.Dir.cwd(),
                io_inst,
                path,
                .{},
            );
            const buf = try alloc.alloc(u8, @intCast(st.size));
            errdefer alloc.free(buf);
            var slices = [_][]u8{buf};
            _ = try f.readPositional(io_inst, &slices, 0);
            return buf;
        }
    }.run;

    const thumb_bytes = try readJpeg(allocator, io, thumb_path);
    defer allocator.free(thumb_bytes);
    const med_bytes = try readJpeg(allocator, io, med_path);
    defer allocator.free(med_bytes);
    const prev_bytes = try readJpeg(allocator, io, prev_path);
    defer allocator.free(prev_bytes);

    const tiff_buf = try probe.buildSynthetic3TierArwAlloc(
        allocator,
        6240,
        4160,
        thumb_bytes,
        med_bytes,
        prev_bytes,
    );
    defer allocator.free(tiff_buf);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var mock_file = try tmp.dir.createFile(io, "mock_3tier.arw", .{});
    var wr_slices = [_][]const u8{tiff_buf};
    _ = try mock_file.writePositional(io, &wr_slices, 0);
    mock_file.close(io);

    var path_buf: [128]u8 = undefined;
    const arw_path = try std.mem.print(
        &path_buf,
        ".zig-cache/tmp/{s}/mock_3tier.arw",
        .{tmp.sub_path},
    );

    var workers: WorkerManager = .{};
    defer workers.deinit(allocator, io);

    var current_gen: std.atomic.Value(usize) = .init(1);

    // Case 1: Fast scrubbing (.speculative_thumb) -> receives IFD1 (1024x576)
    {
        const p = try allocator.dupe(u8, arw_path);
        const entry: MediaEntry = .{ .filesystem = .{ .path = p } };
        const args = try allocator.create(DecodeArgs);
        args.* = .{
            .workers = &workers,
            .allocator = allocator,
            .io = io,
            .key = .{ .id = MediaId.fromU32(1), .generation = 1 },
            .current_generation = &current_gen,
            .entry = entry,
            .has_gpu_device = true,
            .pixel_format = decode.PixelFormat.rgba32.raw(),
            .mode = .speculative_thumb,
        };
        _ = workers.active_decode_threads.fetchAdd(1, .monotonic);
        _ = workers.active_threads.fetchAdd(1, .monotonic);

        decodeWorker(args);

        var thumb_seen = false;
        while (workers.event_queue.pop()) |ev_val| {
            var ev = ev_val;
            defer ev.deinit(allocator);
            switch (ev) {
                .thumb_decoded => |t_evt| {
                    const t = t_evt.unwrapForTest();
                    thumb_seen = true;
                    try std.testing.expectEqual(@as(f32, 1024.0), t.w);
                    try std.testing.expectEqual(@as(f32, 576.0), t.h);
                    try std.testing.expectEqual(
                        PhysicalDims{ .w = 6240.0, .h = 4160.0 },
                        t.source_dims.?,
                    );
                },
                else => {},
            }
        }
        try std.testing.expect(thumb_seen);
    }

    // Case 2: Settled viewing (.full) -> receives IFD0 medium
    // placeholder (1024x380), then IFD2 full preview (1024x682)
    {
        const p = try allocator.dupe(u8, arw_path);
        const entry: MediaEntry = .{ .filesystem = .{ .path = p } };
        const args = try allocator.create(DecodeArgs);
        args.* = .{
            .workers = &workers,
            .allocator = allocator,
            .io = io,
            .key = .{ .id = MediaId.fromU32(2), .generation = 1 },
            .current_generation = &current_gen,
            .entry = entry,
            .has_gpu_device = true,
            .pixel_format = decode.PixelFormat.rgba32.raw(),
            .mode = .full,
        };
        _ = workers.active_decode_threads.fetchAdd(1, .monotonic);
        _ = workers.active_threads.fetchAdd(1, .monotonic);

        decodeWorker(args);

        var med_thumb_seen = false;
        var full_image_seen = false;
        while (workers.event_queue.pop()) |ev_val| {
            var ev = ev_val;
            defer ev.deinit(allocator);
            switch (ev) {
                .thumb_decoded => |t_evt| {
                    const t = t_evt.unwrapForTest();
                    med_thumb_seen = true;
                    try std.testing.expectEqual(@as(f32, 1024.0), t.w);
                    try std.testing.expectEqual(@as(f32, 380.0), t.h);
                    try std.testing.expectEqual(
                        PhysicalDims{ .w = 6240.0, .h = 4160.0 },
                        t.source_dims.?,
                    );
                },
                .image_decoded => |img_evt| {
                    const img = img_evt.unwrapForTest();
                    full_image_seen = true;
                    try std.testing.expectEqual(@as(f32, 1024.0), img.w);
                    try std.testing.expectEqual(@as(f32, 682.0), img.h);
                    const s_dims = img.raw_metadata.getSensorDims().?;
                    try std.testing.expectEqual(@as(f32, 6240.0), s_dims.w);
                    try std.testing.expectEqual(@as(f32, 4160.0), s_dims.h);
                },
                else => {},
            }
        }
        try std.testing.expect(med_thumb_seen);
        try std.testing.expect(full_image_seen);
    }
}

test "decodeWorker - progressive pair loading with PairStreamTarget" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    const jpg_file = "testfiles/images/000_0_1024x682.jpg";
    var real_jpg = try std.Io.Dir.openFile(
        std.Io.Dir.cwd(),
        io,
        jpg_file,
        .{},
    );
    defer real_jpg.close(io);
    const s = try std.Io.Dir.statFile(std.Io.Dir.cwd(), io, jpg_file, .{});
    const jpg_bytes = try allocator.alloc(u8, s.size);
    defer allocator.free(jpg_bytes);
    var j_slices = [_][]u8{jpg_bytes};
    _ = try real_jpg.readPositional(io, &j_slices, 0);

    const tiff_buf = try probe.buildSyntheticSubIfdArwAlloc(
        allocator,
        6000,
        4000,
        1,
        jpg_bytes,
    );
    defer allocator.free(tiff_buf);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var mock_file = try tmp.dir.createFile(io, "mock_pair.arw", .{});
    var wr_slices = [_][]const u8{tiff_buf};
    _ = try mock_file.writePositional(io, &wr_slices, 0);
    mock_file.close(io);

    var path_buf: [128]u8 = undefined;
    const raw_file = try std.mem.print(
        &path_buf,
        ".zig-cache/tmp/{s}/mock_pair.arw",
        .{tmp.sub_path},
    );

    var workers: WorkerManager = .{};
    defer workers.deinit(allocator, io);
    var current_gen: std.atomic.Value(usize) = .init(1);

    // 1. active_fast_scroll decodes RAW thumbnail and returns early
    {
        const pair: FilePair = .{
            .raw_path = try allocator.dupe(u8, raw_file),
            .jpeg_path = try allocator.dupe(u8, jpg_file),
        };
        const entry: MediaEntry = .{ .pair = pair };
        const args = try allocator.create(DecodeArgs);
        args.* = .{
            .workers = &workers,
            .allocator = allocator,
            .io = io,
            .key = .{ .id = MediaId.fromU32(1), .generation = 1 },
            .current_generation = &current_gen,
            .entry = entry,
            .has_gpu_device = true,
            .pixel_format = decode.PixelFormat.rgba32.raw(),
            .mode = .active_fast_scroll,
            .pair_target = .adaptive,
        };
        _ = workers.active_decode_threads.fetchAdd(1, .monotonic);
        _ = workers.active_threads.fetchAdd(1, .monotonic);
        decodeWorker(args);

        var thumb_seen = false;
        while (workers.event_queue.pop()) |ev_val| {
            var ev = ev_val;
            defer ev.deinit(allocator);
            if (ev == .thumb_decoded) {
                thumb_seen = true;
                try std.testing.expect(
                    ev.thumb_decoded.unwrapForTest().raw_metadata.isRaw(),
                );
            }
        }
        try std.testing.expect(thumb_seen);
    }

    // 2. pair_target = .standalone_jpeg decodes companion JPEG
    {
        const pair: FilePair = .{
            .raw_path = try allocator.dupe(u8, raw_file),
            .jpeg_path = try allocator.dupe(u8, jpg_file),
        };
        const entry: MediaEntry = .{ .pair = pair };
        const args = try allocator.create(DecodeArgs);
        args.* = .{
            .workers = &workers,
            .allocator = allocator,
            .io = io,
            .key = .{ .id = MediaId.fromU32(2), .generation = 1 },
            .current_generation = &current_gen,
            .entry = entry,
            .has_gpu_device = true,
            .pixel_format = decode.PixelFormat.rgba32.raw(),
            .mode = .full,
            .pair_target = .standalone_jpeg,
        };
        _ = workers.active_decode_threads.fetchAdd(1, .monotonic);
        _ = workers.active_threads.fetchAdd(1, .monotonic);
        decodeWorker(args);

        var jpeg_seen = false;
        while (workers.event_queue.pop()) |ev_val| {
            var ev = ev_val;
            defer ev.deinit(allocator);
            if (ev == .image_decoded) {
                jpeg_seen = true;
                const img = ev.image_decoded.unwrapForTest();
                try std.testing.expect(!img.raw_metadata.isRaw());
                try std.testing.expectEqual(@as(f32, 1024.0), img.w);
                try std.testing.expectEqual(@as(f32, 682.0), img.h);
            }
        }
        try std.testing.expect(jpeg_seen);
    }

    // 3. pair_target = .adaptive settled decodes RAW preview
    {
        const pair: FilePair = .{
            .raw_path = try allocator.dupe(u8, raw_file),
            .jpeg_path = try allocator.dupe(u8, jpg_file),
        };
        const entry: MediaEntry = .{ .pair = pair };
        const args = try allocator.create(DecodeArgs);
        args.* = .{
            .workers = &workers,
            .allocator = allocator,
            .io = io,
            .key = .{ .id = MediaId.fromU32(3), .generation = 1 },
            .current_generation = &current_gen,
            .entry = entry,
            .has_gpu_device = true,
            .pixel_format = decode.PixelFormat.rgba32.raw(),
            .mode = .full,
            .pair_target = .adaptive,
        };
        _ = workers.active_decode_threads.fetchAdd(1, .monotonic);
        _ = workers.active_threads.fetchAdd(1, .monotonic);
        decodeWorker(args);

        var raw_seen = false;
        while (workers.event_queue.pop()) |ev_val| {
            var ev = ev_val;
            defer ev.deinit(allocator);
            if (ev == .image_decoded) {
                raw_seen = true;
                try std.testing.expect(
                    ev.image_decoded.unwrapForTest().raw_metadata.isRaw(),
                );
            }
        }
        try std.testing.expect(raw_seen);
    }
}

test "decodeWorker - canceled RAW pair exits without fallback" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    var workers: WorkerManager = .{};
    defer workers.deinit(allocator, io);

    var current_gen: std.atomic.Value(usize) = .init(2);
    const pair: FilePair = .{
        .raw_path = try allocator.dupe(u8, "nonexistent.raf"),
        .jpeg_path = try allocator.dupe(
            u8,
            "testfiles/images/000_0_1024x682.jpg",
        ),
    };
    const args = try allocator.create(DecodeArgs);
    args.* = .{
        .workers = &workers,
        .allocator = allocator,
        .io = io,
        // Stale generation -> canceled
        .key = .{ .id = MediaId.fromU32(1), .generation = 1 },
        .current_generation = &current_gen,
        .entry = .{ .pair = pair },
        .has_gpu_device = false,
        .pixel_format = decode.PixelFormat.rgba32.raw(),
        .mode = .full,
    };

    try std.testing.expectEqual(
        RawDecodeOutcome.handled,
        decodeRawFile(args, pair.raw_path, true),
    );

    _ = workers.active_decode_threads.fetchAdd(1, .monotonic);
    _ = workers.active_threads.fetchAdd(1, .monotonic);
    decodeWorker(args);

    try std.testing.expectEqual(
        @as(usize, 0),
        workers.active_decode_threads.load(.acquire),
    );
    try std.testing.expectEqual(
        @as(usize, 0),
        workers.active_threads.load(.acquire),
    );
    try std.testing.expect(workers.event_queue.pop() == null);
}

test "decodeWorker - two-stage JPEG read emits header and positional thumbnails before Stage 2" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    const main_jpg_path = "testfiles/images/000_0_1024x682.jpg";
    const thumb_jpg_path = "testfiles/images/063_63_1024x576.jpg";

    const readAll = struct {
        fn run(alloc: std.mem.Allocator, io_inst: std.Io, p: []const u8) ![]u8 {
            var f = try std.Io.Dir.openFile(std.Io.Dir.cwd(), io_inst, p, .{});
            defer f.close(io_inst);
            const st = try std.Io.Dir.statFile(std.Io.Dir.cwd(), io_inst, p, .{});
            const buf = try alloc.alloc(u8, @intCast(st.size));
            errdefer alloc.free(buf);
            var slices = [_][]u8{buf};
            _ = try f.readPositional(io_inst, &slices, 0);
            return buf;
        }
    }.run;

    const main_jpg = try readAll(allocator, io, main_jpg_path);
    defer allocator.free(main_jpg);
    const thumb_jpg = try readAll(allocator, io, thumb_jpg_path);
    defer allocator.free(thumb_jpg);

    // Build a synthetic JPEG > 256 KB where:
    // - SOI (2 bytes) + APP1 EXIF header (72 bytes) with Orientation = 6 (rotate_90)
    //   and IFD1 JPEGInterchangeFormat pointing to `thumb_tiff_rel_off`.
    // - Followed by `main_jpg[2..]` so SOF0/SOS/EOI are valid.
    // - Padded past `header_probe_limit` (256 KB) with `thumb_jpg` placed at `positional_thumb_off`.
    const app1_payload_len: usize = 6 + 64; // "Exif\x00\x00" + 64-byte TIFF header
    const app1_total_len: usize = 4 + app1_payload_len; // 0xFF 0xE1 + len(2) + payload
    const tiff_start_off: usize = 2 + 4 + 6; // offset 12 in file
    const positional_thumb_off: usize = header_probe_limit + 16 * 1024;
    const total_file_len: usize = positional_thumb_off + thumb_jpg.len;

    const file_buf = try allocator.alloc(u8, total_file_len);
    defer allocator.free(file_buf);
    @memset(file_buf, 0);

    // 1. SOI
    file_buf[0] = 0xFF;
    file_buf[1] = 0xD8;

    // 2. APP1 marker at offset 2
    file_buf[2] = 0xFF;
    file_buf[3] = 0xE1;
    std.mem.writeInt(u16, file_buf[4..6], @intCast(2 + app1_payload_len), .big);
    @memcpy(file_buf[6..12], "Exif\x00\x00");

    // 3. Little-endian TIFF header at `tiff_start_off` (12)
    const tiff = file_buf[tiff_start_off .. tiff_start_off + 64];
    tiff[0] = 'I';
    tiff[1] = 'I';
    std.mem.writeInt(u16, tiff[2..4], 0x002A, .little);
    std.mem.writeInt(u32, tiff[4..8], 8, .little); // IFD0 at 8

    // IFD0 at +8: 1 entry (Orientation = 6), next IFD1 at +26
    std.mem.writeInt(u16, tiff[8..10], 1, .little);
    std.mem.writeInt(u16, tiff[10..12], 0x0112, .little);
    std.mem.writeInt(u16, tiff[12..14], 3, .little);
    std.mem.writeInt(u32, tiff[14..18], 1, .little);
    std.mem.writeInt(u16, tiff[18..20], 6, .little);
    std.mem.writeInt(u32, tiff[22..26], 26, .little); // IFD1 offset = 26

    // IFD1 at +26: 2 entries (0x0201 offset, 0x0202 length)
    std.mem.writeInt(u16, tiff[26..28], 2, .little);
    std.mem.writeInt(u16, tiff[28..30], 0x0201, .little);
    std.mem.writeInt(u16, tiff[30..32], 4, .little);
    std.mem.writeInt(u32, tiff[32..36], 1, .little);
    std.mem.writeInt(
        u32,
        tiff[36..40],
        @intCast(positional_thumb_off - tiff_start_off),
        .little,
    );
    std.mem.writeInt(u16, tiff[40..42], 0x0202, .little);
    std.mem.writeInt(u16, tiff[42..44], 4, .little);
    std.mem.writeInt(u32, tiff[44..48], 1, .little);
    std.mem.writeInt(u32, tiff[48..52], @intCast(thumb_jpg.len), .little);
    std.mem.writeInt(u32, tiff[52..56], 0, .little);

    // 4. Copy main JPEG body right after APP1
    const body_start = 2 + app1_total_len;
    @memcpy(file_buf[body_start .. body_start + (main_jpg.len - 2)], main_jpg[2..]);

    // 5. Place thumbnail at `positional_thumb_off` (> 256 KB)
    @memcpy(
        file_buf[positional_thumb_off .. positional_thumb_off + thumb_jpg.len],
        thumb_jpg,
    );

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var mock_file = try tmp.dir.createFile(io, "staged_pos_thumb.jpg", .{});
    var wr_slices = [_][]const u8{file_buf};
    _ = try mock_file.writePositional(io, &wr_slices, 0);
    mock_file.close(io);

    var path_buf: [128]u8 = undefined;
    const mock_path = try std.mem.print(
        &path_buf,
        ".zig-cache/tmp/{s}/staged_pos_thumb.jpg",
        .{tmp.sub_path},
    );

    var workers: WorkerManager = .{};
    defer workers.deinit(allocator, io);
    var current_gen: std.atomic.Value(usize) = .init(1);

    // Case 1: .speculative_thumb with thumbnail past 256 KB succeeds via
    // Stage 1 open file
    {
        const args = try allocator.create(DecodeArgs);
        args.* = .{
            .workers = &workers,
            .allocator = allocator,
            .io = io,
            .key = .{ .id = MediaId.fromU32(1), .generation = 1 },
            .current_generation = &current_gen,
            .entry = .{
                .filesystem = .{ .path = try allocator.dupe(u8, mock_path) },
            },
            .has_gpu_device = true,
            .pixel_format = decode.PixelFormat.rgba32.raw(),
            .mode = .speculative_thumb,
            .pair_target = .adaptive,
        };
        _ = workers.active_decode_threads.fetchAdd(1, .monotonic);
        _ = workers.active_threads.fetchAdd(1, .monotonic);
        decodeWorker(args);

        try std.testing.expectEqual(@as(usize, 0), workers.thumb_header_hits.load(.monotonic));
        try std.testing.expectEqual(@as(usize, 1), workers.thumb_positional_hits.load(.monotonic));
        try std.testing.expectEqual(@as(usize, 0), workers.thumb_misses.load(.monotonic));

        var orient_seen = false;
        var thumb_seen = false;
        while (workers.event_queue.pop()) |ev_val| {
            var ev = ev_val;
            defer ev.deinit(allocator);
            switch (ev) {
                .exif_orientation_parsed => |o_evt| {
                    orient_seen = true;
                    try std.testing.expectEqual(
                        probe.Orientation.rotate_90,
                        o_evt.unwrapForTest().orientation,
                    );
                },
                .thumb_decoded => |t_evt| {
                    const t = t_evt.unwrapForTest();
                    thumb_seen = true;
                    try std.testing.expect(t.thumb_only);
                    try std.testing.expectEqual(@as(f32, 1024.0), t.w);
                    try std.testing.expectEqual(@as(f32, 576.0), t.h);
                    try std.testing.expectEqual(
                        PhysicalDims{ .w = 1024.0, .h = 682.0 },
                        t.source_dims.?,
                    );
                },
                .image_decoded,
                .dimensions_probed,
                .decode_failed,
                .path_discovered,
                .directory_scan_result,
                .palette_dir_loaded,
                .palette_folder_count,
                .precache_completed,
                .ipc_command,
                => {
                    return error.TestUnexpectedResult;
                },
            }
        }
        try std.testing.expect(orient_seen);
        try std.testing.expect(thumb_seen);
    }

    // Case 2: .full emits orientation + thumb in Stage 1, then full image
    // in Stage 2
    {
        const args = try allocator.create(DecodeArgs);
        args.* = .{
            .workers = &workers,
            .allocator = allocator,
            .io = io,
            .key = .{ .id = MediaId.fromU32(2), .generation = 1 },
            .current_generation = &current_gen,
            .entry = .{
                .filesystem = .{ .path = try allocator.dupe(u8, mock_path) },
            },
            .has_gpu_device = true,
            .pixel_format = decode.PixelFormat.rgba32.raw(),
            .mode = .full,
            .pair_target = .adaptive,
        };
        _ = workers.active_decode_threads.fetchAdd(1, .monotonic);
        _ = workers.active_threads.fetchAdd(1, .monotonic);
        decodeWorker(args);

        try std.testing.expectEqual(@as(usize, 2), workers.thumb_positional_hits.load(.monotonic));

        var batch: std.ArrayList(@TypeOf(workers.event_queue.items.items[0])) = .empty;
        defer {
            for (batch.items) |*ev| ev.deinit(allocator);
            batch.deinit(allocator);
        }
        workers.event_queue.drain(io, &batch);
        try std.testing.expectEqual(@as(usize, 3), batch.items.len);

        try std.testing.expect(batch.items[0] == .exif_orientation_parsed);
        try std.testing.expect(batch.items[1] == .thumb_decoded);
        const t = batch.items[1].thumb_decoded.unwrapForTest();
        try std.testing.expect(!t.thumb_only);
        try std.testing.expectEqual(@as(f32, 1024.0), t.w);
        try std.testing.expectEqual(@as(f32, 576.0), t.h);

        try std.testing.expect(batch.items[2] == .image_decoded);
        const img = batch.items[2].image_decoded.unwrapForTest();
        try std.testing.expectEqual(@as(f32, 1024.0), img.w);
        try std.testing.expectEqual(@as(f32, 682.0), img.h);
        try std.testing.expectEqual(@as(u64, total_file_len), img.size_bytes);
    }

    // Case 3: Header-resident thumbnail in > 256 KB JPEG records thumb_header_hits
    {
        const header_thumb_off: usize = 128 * 1024;
        std.mem.writeInt(
            u32,
            file_buf[tiff_start_off + 36 ..][0..4],
            @intCast(header_thumb_off - tiff_start_off),
            .little,
        );
        @memcpy(
            file_buf[header_thumb_off .. header_thumb_off + thumb_jpg.len],
            thumb_jpg,
        );

        var hdr_file = try tmp.dir.createFile(io, "staged_hdr_thumb.jpg", .{});
        var hdr_slices = [_][]const u8{file_buf};
        _ = try hdr_file.writePositional(io, &hdr_slices, 0);
        hdr_file.close(io);

        var hdr_path_buf: [128]u8 = undefined;
        const hdr_path = try std.mem.print(
            &hdr_path_buf,
            ".zig-cache/tmp/{s}/staged_hdr_thumb.jpg",
            .{tmp.sub_path},
        );

        const args = try allocator.create(DecodeArgs);
        args.* = .{
            .workers = &workers,
            .allocator = allocator,
            .io = io,
            .key = .{ .id = MediaId.fromU32(3), .generation = 1 },
            .current_generation = &current_gen,
            .entry = .{ .filesystem = .{ .path = try allocator.dupe(u8, hdr_path) } },
            .has_gpu_device = true,
            .pixel_format = decode.PixelFormat.rgba32.raw(),
            .mode = .full,
            .pair_target = .adaptive,
        };
        _ = workers.active_decode_threads.fetchAdd(1, .monotonic);
        _ = workers.active_threads.fetchAdd(1, .monotonic);
        decodeWorker(args);

        try std.testing.expectEqual(@as(usize, 1), workers.thumb_header_hits.load(.monotonic));
        try std.testing.expectEqual(@as(usize, 2), workers.thumb_positional_hits.load(.monotonic));

        var batch: std.ArrayList(@TypeOf(workers.event_queue.items.items[0])) = .empty;
        defer {
            for (batch.items) |*ev| ev.deinit(allocator);
            batch.deinit(allocator);
        }
        workers.event_queue.drain(io, &batch);
        try std.testing.expectEqual(@as(usize, 3), batch.items.len);
        try std.testing.expect(batch.items[0] == .exif_orientation_parsed);
        try std.testing.expect(batch.items[1] == .thumb_decoded);
        try std.testing.expect(batch.items[2] == .image_decoded);
    }
}

test "decodeWorker and background writer Freedesktop thumbnail roundtrip" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var cache_dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const rel_cache_dir = try std.mem.print(
        &cache_dir_buf,
        ".zig-cache/tmp/{s}/thumbnails",
        .{tmp.sub_path},
    );
    try std.Io.Dir.createDirPath(std.Io.Dir.cwd(), io, rel_cache_dir);

    var real_cache_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const real_cache_len = try std.Io.Dir.realPathFile(
        std.Io.Dir.cwd(),
        io,
        rel_cache_dir,
        &real_cache_buf,
    );
    const abs_cache_dir = real_cache_buf[0..real_cache_len];

    var workers: WorkerManager = .{};
    defer workers.deinit(allocator, io);
    workers.thumb_cache_config = try ThumbCacheConfig.initWithDir(
        allocator,
        abs_cache_dir,
        .large,
        .all_missing,
    );

    const png_path = "testfiles/golden-screenshots/init.png";
    var current_gen: std.atomic.Value(usize) = .init(1);

    // 1. Cold cache: PNG has no embedded thumbnail and no cached thumbnail yet
    {
        const args = try allocator.create(DecodeArgs);
        args.* = .{
            .workers = &workers,
            .allocator = allocator,
            .io = io,
            .key = .{ .id = MediaId.fromU32(1), .generation = 1 },
            .current_generation = &current_gen,
            .entry = .{
                .filesystem = .{ .path = try allocator.dupe(u8, png_path) },
            },
            .has_gpu_device = true,
            .pixel_format = decode.PixelFormat.rgba32.raw(),
            .mode = .full,
            .pair_target = .adaptive,
        };
        _ = workers.active_decode_threads.fetchAdd(1, .monotonic);
        _ = workers.active_threads.fetchAdd(1, .monotonic);
        decodeWorker(args);

        const stats1 = workers.snapshotThumbStats();
        try std.testing.expectEqual(@as(usize, 0), stats1.cache_hits);
        try std.testing.expectEqual(@as(usize, 1), stats1.misses);

        var ev = workers.event_queue.pop() orelse return error.MissingEvent;
        defer ev.deinit(allocator);
        try std.testing.expect(ev == .image_decoded);

        const img = ev.image_decoded.unwrapForTest();
        try std.testing.expect(img.thumb_write_mtime_sec != null);
        try std.testing.expect(img.thumb_write_mtime_sec.? > 0);

        const surf = img.surface orelse return error.MissingSurface;
        // Disown surface from event and enqueue background Freedesktop
        // thumbnail write
        ev.image_decoded.unchecked_payload.surface = null;
        workers.enqueueThumbWrite(allocator, io, .{
            .surface = surf,
            .source_path = try allocator.dupe(u8, png_path),
            .mime_type = img.mime_type,
            .file_size = img.size_bytes,
            .mtime_sec = img.thumb_write_mtime_sec.?,
            .orientation = img.orientation,
            .source_dims = .{ .w = img.w, .h = img.h },
        });

        var wait_iters: usize = 0;
        while (workers.thumb_cache_write_queued.load(.acquire) > 0 or
            workers.active_thumb_writers.load(.acquire) > 0) : (wait_iters += 1)
        {
            if (wait_iters > 400) return error.ThumbWriteTimeout;
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }

        const stats2 = workers.snapshotThumbStats();
        try std.testing.expectEqual(@as(usize, 1), stats2.cache_writes);
        try std.testing.expectEqual(@as(usize, 0), stats2.cache_write_queued);
    }

    // 2. Warm cache: decoding the same PNG now hits the Freedesktop cache in
    // Stage 1 and sets needs_thumb_write = false
    {
        const args = try allocator.create(DecodeArgs);
        args.* = .{
            .workers = &workers,
            .allocator = allocator,
            .io = io,
            .key = .{ .id = MediaId.fromU32(1), .generation = 1 },
            .current_generation = &current_gen,
            .entry = .{
                .filesystem = .{ .path = try allocator.dupe(u8, png_path) },
            },
            .has_gpu_device = true,
            .pixel_format = decode.PixelFormat.rgba32.raw(),
            .mode = .full,
            .pair_target = .adaptive,
        };
        _ = workers.active_decode_threads.fetchAdd(1, .monotonic);
        _ = workers.active_threads.fetchAdd(1, .monotonic);
        decodeWorker(args);

        const stats3 = workers.snapshotThumbStats();
        try std.testing.expectEqual(@as(usize, 1), stats3.cache_hits);
        try std.testing.expectEqual(@as(usize, 1), stats3.misses);

        const EventItem = @TypeOf(workers.event_queue.items.items[0]);
        var batch: std.ArrayList(EventItem) = .empty;
        defer {
            for (batch.items) |*ev| ev.deinit(allocator);
            batch.deinit(allocator);
        }
        workers.event_queue.drain(io, &batch);
        try std.testing.expectEqual(@as(usize, 2), batch.items.len);
        try std.testing.expect(batch.items[0] == .thumb_decoded);
        const thumb = batch.items[0].thumb_decoded.unwrapForTest();
        try std.testing.expectEqual(
            ThumbnailSource.freedesktop_cache,
            thumb.source,
        );
        try std.testing.expect(!thumb.dct_snapped);
        try std.testing.expect(thumb.w <= 256.0 and thumb.h <= 256.0);

        try std.testing.expect(batch.items[1] == .image_decoded);
        const img = batch.items[1].image_decoded.unwrapForTest();
        try std.testing.expect(img.thumb_write_mtime_sec == null);
    }
}

test "decodeWorker - active_fast_scroll thumb hit returns early" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    const main_jpg_path = "testfiles/images/000_0_1024x682.jpg";
    const thumb_jpg_path = "testfiles/images/063_63_1024x576.jpg";

    const readAll = struct {
        fn run(alloc: std.mem.Allocator, io_inst: std.Io, p: []const u8) ![]u8 {
            var f = try std.Io.Dir.openFile(
                std.Io.Dir.cwd(),
                io_inst,
                p,
                .{},
            );
            defer f.close(io_inst);
            const st = try std.Io.Dir.statFile(
                std.Io.Dir.cwd(),
                io_inst,
                p,
                .{},
            );
            const buf = try alloc.alloc(u8, @intCast(st.size));
            errdefer alloc.free(buf);
            var slices = [_][]u8{buf};
            _ = try f.readPositional(io_inst, &slices, 0);
            return buf;
        }
    }.run;

    const main_jpg = try readAll(allocator, io, main_jpg_path);
    defer allocator.free(main_jpg);
    const thumb_jpg = try readAll(allocator, io, thumb_jpg_path);
    defer allocator.free(thumb_jpg);

    const app1_payload_len: usize = 6 + 56 + thumb_jpg.len;
    const app1_total_len: usize = 4 + app1_payload_len;
    const tiff_start_off: usize = 2 + 4 + 6;
    const file_buf = try allocator.alloc(
        u8,
        app1_total_len + main_jpg.len,
    );
    defer allocator.free(file_buf);
    @memset(file_buf, 0);

    file_buf[0] = 0xFF;
    file_buf[1] = 0xD8;
    file_buf[2] = 0xFF;
    file_buf[3] = 0xE1;
    std.mem.writeInt(
        u16,
        file_buf[4..6],
        @intCast(2 + app1_payload_len),
        .big,
    );
    @memcpy(file_buf[6..12], "Exif\x00\x00");

    const tiff = file_buf[tiff_start_off .. tiff_start_off + 56];
    tiff[0] = 'I';
    tiff[1] = 'I';
    std.mem.writeInt(u16, tiff[2..4], 0x002A, .little);
    std.mem.writeInt(u32, tiff[4..8], 8, .little);
    std.mem.writeInt(u16, tiff[8..10], 1, .little);
    std.mem.writeInt(u16, tiff[10..12], 0x0112, .little);
    std.mem.writeInt(u16, tiff[12..14], 3, .little);
    std.mem.writeInt(u32, tiff[14..18], 1, .little);
    std.mem.writeInt(u16, tiff[18..20], 1, .little);
    std.mem.writeInt(u32, tiff[22..26], 26, .little);
    std.mem.writeInt(u16, tiff[26..28], 2, .little);
    std.mem.writeInt(u16, tiff[28..30], 0x0201, .little);
    std.mem.writeInt(u16, tiff[30..32], 4, .little);
    std.mem.writeInt(u32, tiff[32..36], 1, .little);
    std.mem.writeInt(u32, tiff[36..40], 56, .little);
    std.mem.writeInt(u16, tiff[40..42], 0x0202, .little);
    std.mem.writeInt(u16, tiff[42..44], 4, .little);
    std.mem.writeInt(u32, tiff[44..48], 1, .little);
    std.mem.writeInt(u32, tiff[48..52], @intCast(thumb_jpg.len), .little);
    std.mem.writeInt(u32, tiff[52..56], 0, .little);
    @memcpy(
        file_buf[tiff_start_off + 56 .. tiff_start_off + 56 + thumb_jpg.len],
        thumb_jpg,
    );
    @memcpy(
        file_buf[2 + app1_total_len .. 2 + app1_total_len + (main_jpg.len - 2)],
        main_jpg[2..],
    );

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var mock_file = try tmp.dir.createFile(io, "fast_thumb_hit.jpg", .{});
    var wr_slices = [_][]const u8{file_buf};
    _ = try mock_file.writePositional(io, &wr_slices, 0);
    mock_file.close(io);

    var path_buf: [128]u8 = undefined;
    const mock_path = try std.mem.print(
        &path_buf,
        ".zig-cache/tmp/{s}/fast_thumb_hit.jpg",
        .{tmp.sub_path},
    );

    var workers: WorkerManager = .{};
    defer workers.deinit(allocator, io);
    var current_gen: std.atomic.Value(usize) = .init(1);

    const args = try allocator.create(DecodeArgs);
    args.* = .{
        .workers = &workers,
        .allocator = allocator,
        .io = io,
        .key = .{ .id = MediaId.fromU32(1), .generation = 1 },
        .current_generation = &current_gen,
        .entry = .{
            .filesystem = .{ .path = try allocator.dupe(u8, mock_path) },
        },
        .has_gpu_device = true,
        .pixel_format = decode.PixelFormat.rgba32.raw(),
        .mode = .active_fast_scroll,
        .pair_target = .adaptive,
    };
    _ = workers.active_decode_threads.fetchAdd(1, .monotonic);
    _ = workers.active_threads.fetchAdd(1, .monotonic);
    decodeWorker(args);

    var thumb_seen = false;
    var image_seen = false;
    var dims_seen = false;
    while (workers.event_queue.pop()) |ev_val| {
        var ev = ev_val;
        defer ev.deinit(allocator);
        switch (ev) {
            .thumb_decoded => |t_evt| {
                const t = t_evt.unwrapForTest();
                thumb_seen = true;
                try std.testing.expect(t.thumb_only);
                try std.testing.expectEqual(@as(f32, 1024.0), t.w);
                try std.testing.expectEqual(@as(f32, 576.0), t.h);
            },
            .image_decoded => image_seen = true,
            .dimensions_probed => dims_seen = true,
            .exif_orientation_parsed,
            .decode_failed,
            .path_discovered,
            .directory_scan_result,
            .palette_dir_loaded,
            .palette_folder_count,
            .precache_completed,
            .ipc_command,
            => return error.TestUnexpectedResult,
        }
    }
    try std.testing.expect(thumb_seen);
    try std.testing.expect(!image_seen);
    try std.testing.expect(!dims_seen);
}

test "decodeWorker - active_fast_scroll miss falls through to full decode" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    var workers: WorkerManager = .{};
    defer workers.deinit(allocator, io);
    var current_gen: std.atomic.Value(usize) = .init(1);

    // 1. Small PNG without thumbnail falls through directly to full decode
    {
        const path = try allocator.dupe(
            u8,
            "testfiles/golden-screenshots/init.png",
        );
        const args = try allocator.create(DecodeArgs);
        args.* = .{
            .workers = &workers,
            .allocator = allocator,
            .io = io,
            .key = .{ .id = MediaId.fromU32(1), .generation = 1 },
            .current_generation = &current_gen,
            .entry = .{ .filesystem = .{ .path = path } },
            .has_gpu_device = true,
            .pixel_format = decode.PixelFormat.rgba32.raw(),
            .mode = .active_fast_scroll,
            .pair_target = .adaptive,
        };
        _ = workers.active_decode_threads.fetchAdd(1, .monotonic);
        _ = workers.active_threads.fetchAdd(1, .monotonic);
        decodeWorker(args);

        var image_seen = false;
        var thumb_seen = false;
        var dims_seen = false;
        while (workers.event_queue.pop()) |ev_val| {
            var ev = ev_val;
            defer ev.deinit(allocator);
            switch (ev) {
                .image_decoded => |img_evt| {
                    const img = img_evt.unwrapForTest();
                    image_seen = true;
                    try std.testing.expect(img.surface != null);
                    try std.testing.expect(img.w > 0.0 and img.h > 0.0);
                },
                .thumb_decoded => thumb_seen = true,
                .dimensions_probed => dims_seen = true,
                .exif_orientation_parsed,
                .decode_failed,
                .path_discovered,
                .directory_scan_result,
                .palette_dir_loaded,
                .palette_folder_count,
                .precache_completed,
                .ipc_command,
                => return error.TestUnexpectedResult,
            }
        }
        try std.testing.expect(image_seen);
        try std.testing.expect(!thumb_seen);
        try std.testing.expect(!dims_seen);
    }

    // 2. Staged file > 256 KB without thumbnail reads Stage 2 in same pass
    {
        const jpg_path = "testfiles/images/000_0_1024x682.jpg";
        var src = try std.Io.Dir.openFile(
            std.Io.Dir.cwd(),
            io,
            jpg_path,
            .{},
        );
        defer src.close(io);
        const st = try std.Io.Dir.statFile(
            std.Io.Dir.cwd(),
            io,
            jpg_path,
            .{},
        );
        const jpg_bytes = try allocator.alloc(u8, @intCast(st.size));
        defer allocator.free(jpg_bytes);
        var j_slices = [_][]u8{jpg_bytes};
        _ = try src.readPositional(io, &j_slices, 0);

        const total_len = header_probe_limit + 32 * 1024;
        const padded = try allocator.alloc(u8, total_len);
        defer allocator.free(padded);
        @memset(padded, 0);
        @memcpy(padded[0..jpg_bytes.len], jpg_bytes);

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var mock_file = try tmp.dir.createFile(io, "staged_miss.jpg", .{});
        var wr_slices = [_][]const u8{padded};
        _ = try mock_file.writePositional(io, &wr_slices, 0);
        mock_file.close(io);

        var path_buf: [128]u8 = undefined;
        const mock_path = try std.mem.print(
            &path_buf,
            ".zig-cache/tmp/{s}/staged_miss.jpg",
            .{tmp.sub_path},
        );

        const args = try allocator.create(DecodeArgs);
        args.* = .{
            .workers = &workers,
            .allocator = allocator,
            .io = io,
            .key = .{ .id = MediaId.fromU32(2), .generation = 1 },
            .current_generation = &current_gen,
            .entry = .{
                .filesystem = .{ .path = try allocator.dupe(u8, mock_path) },
            },
            .has_gpu_device = true,
            .pixel_format = decode.PixelFormat.rgba32.raw(),
            .mode = .active_fast_scroll,
            .pair_target = .adaptive,
        };
        _ = workers.active_decode_threads.fetchAdd(1, .monotonic);
        _ = workers.active_threads.fetchAdd(1, .monotonic);
        decodeWorker(args);

        var image_seen = false;
        var thumb_seen = false;
        var dims_seen = false;
        while (workers.event_queue.pop()) |ev_val| {
            var ev = ev_val;
            defer ev.deinit(allocator);
            switch (ev) {
                .image_decoded => |img_evt| {
                    const img = img_evt.unwrapForTest();
                    image_seen = true;
                    try std.testing.expectEqual(@as(f32, 1024.0), img.w);
                    try std.testing.expectEqual(@as(f32, 682.0), img.h);
                    try std.testing.expectEqual(
                        @as(u64, total_len),
                        img.size_bytes,
                    );
                },
                .thumb_decoded => thumb_seen = true,
                .dimensions_probed => dims_seen = true,
                .exif_orientation_parsed,
                .decode_failed,
                .path_discovered,
                .directory_scan_result,
                .palette_dir_loaded,
                .palette_folder_count,
                .precache_completed,
                .ipc_command,
                => return error.TestUnexpectedResult,
            }
        }
        try std.testing.expect(image_seen);
        try std.testing.expect(!thumb_seen);
        try std.testing.expect(!dims_seen);
    }
}

test "DecodePayload.openStagedFile - active_fast_scroll defers full alloc" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const total_len: usize = header_probe_limit + 4096;
    const data = try allocator.alloc(u8, total_len);
    defer allocator.free(data);
    for (data, 0..) |*b, idx| {
        b.* = @truncate(idx);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "staged.bin", .data = data });

    var path_buf: [256]u8 = undefined;
    const mock_path = try std.mem.print(
        &path_buf,
        ".zig-cache/tmp/{s}/staged.bin",
        .{tmp.sub_path},
    );

    var workers: WorkerManager = .{};
    defer workers.deinit(allocator, io);
    var current_gen = std.atomic.Value(usize).init(1);
    var args: DecodeArgs = .{
        .workers = &workers,
        .allocator = allocator,
        .io = io,
        .key = .{ .id = MediaId.fromU32(1), .generation = 1 },
        .current_generation = &current_gen,
        .entry = .{ .filesystem = .{ .path = mock_path } },
        .has_gpu_device = true,
        .pixel_format = decode.PixelFormat.rgba32.raw(),
        .mode = .active_fast_scroll,
        .pair_target = .adaptive,
    };

    var payload = DecodePayload.openStagedFile(&args, mock_path, "") orelse
        return error.TestUnexpectedResult;
    defer payload.deinit(allocator, io);

    try std.testing.expectEqual(header_probe_limit, payload.bytes.len);
    try std.testing.expectEqual(header_probe_limit, payload.read_n);
    try std.testing.expect(payload.stage == .staged_file);

    const full_bytes = payload.readRemaining(&args) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(total_len, full_bytes.len);
    try std.testing.expectEqual(total_len, payload.bytes.len);
    try std.testing.expect(payload.stage == .complete);
    try std.testing.expectEqualSlices(u8, data, full_bytes);
}
