const context = @import("context.zig");
const decode = @import("decode");
const decode_payload = @import("decode_payload.zig");
const probe = @import("probe");
const state_pkg = @import("state");
const std = @import("std");

const decodeAndPublishSurface = decode_payload.decodeAndPublishSurface;
const DecodeArgs = decode_payload.DecodeArgs;
const failDecodeWorker = decode_payload.failDecodeWorker;
const header_probe_limit = context.header_probe_limit;
const probeFreedesktopThumbCache = decode_payload.probeFreedesktopThumbCache;
const pushExifOrientation = decode_payload.pushExifOrientation;
const RawDecodeOutcome = decode_payload.RawDecodeOutcome;
const readLocationBytes = probe.readLocationBytes;
const readRangePositional = probe.readRangePositional;
const ThumbLoadResult = decode_payload.ThumbLoadResult;
const tryEmitPlaceholderOrDims = decode_payload.tryEmitPlaceholderOrDims;

/// Decodes a standalone RAW file or the RAW half of a RAW+JPEG pair via
/// positional header probing, Stage-1 placeholder/cache loading, and Stage-2
/// embedded preview extraction.
pub fn decodeRawFile(
    args: *DecodeArgs,
    path: []const u8,
    is_pair: bool,
) RawDecodeOutcome {
    const workers = args.workers;
    const alloc = args.allocator;
    const io = args.io;
    const key = args.key;
    const cancel = args.cancelToken();

    if (cancel.isCanceled()) return .handled;

    const s = std.Io.Dir.statFile(std.Io.Dir.cwd(), io, path, .{}) catch |err| {
        if (err == error.Canceled or cancel.isCanceled()) return .handled;
        if (is_pair) return .fallback_to_companion;
        failDecodeWorker(
            workers,
            alloc,
            io,
            key,
            args.job_epoch,
            "decodeWorker: statFile failed for '{s}': {}",
            .{ path, err },
        );
        return .handled;
    };
    const file_size: u64 = s.size;
    const source_mtime_sec = s.mtime.toSeconds();

    var file = std.Io.Dir.openFile(
        std.Io.Dir.cwd(),
        io,
        path,
        .{},
    ) catch |err| {
        if (err == error.Canceled or cancel.isCanceled()) return .handled;
        if (is_pair) return .fallback_to_companion;
        failDecodeWorker(
            workers,
            alloc,
            io,
            key,
            args.job_epoch,
            "decodeWorker: openFile failed for '{s}': {}",
            .{ path, err },
        );
        return .handled;
    };
    defer file.close(io);

    // Read initial 256KB header via readPositional without allocating full file
    const header_target: usize = @intCast(@min(file_size, header_probe_limit));
    const header_buf = alloc.alloc(u8, header_target) catch |err| {
        if (is_pair) return .fallback_to_companion;
        failDecodeWorker(
            workers,
            alloc,
            io,
            key,
            args.job_epoch,
            "decodeWorker: alloc failed for '{s}': {}",
            .{ path, err },
        );
        return .handled;
    };
    defer alloc.free(header_buf);
    const start_hdr_read = std.Io.Clock.awake.now(io);
    const header_n = readRangePositional(
        file,
        io,
        cancel,
        header_buf,
        0,
    ) catch |err| {
        if (err == error.Canceled or cancel.isCanceled()) return .handled;
        if (is_pair) return .fallback_to_companion;
        failDecodeWorker(
            workers,
            alloc,
            io,
            key,
            args.job_epoch,
            "decodeWorker: readPositional failed for '{s}': {}",
            .{ path, err },
        );
        return .handled;
    };
    const header_read_time_ms = state_pkg.durationToMs(
        start_hdr_read.untilNow(io, .awake),
    );
    const header_slice = header_buf[0..header_n];

    const mime_type = probe.detectMimeType(header_slice, path);
    const is_fuji = probe.isFujiRafHeader(header_slice, mime_type);

    const raw_probe = probe.probeRawFileHeader(
        io,
        &file,
        file_size,
        header_slice,
        mime_type,
    );
    if (cancel.isCanceled()) return .handled;

    const prev_loc_opt = raw_probe.preview;
    const med_loc_opt = raw_probe.medium;
    const thumb_loc_opt = raw_probe.thumbnail;
    const raw_sensor_dims = raw_probe.sensor_dims;
    var orientation = raw_probe.orientation;

    pushExifOrientation(
        workers,
        alloc,
        io,
        key,
        args.job_epoch,
        orientation,
    );

    const initial_had_embedded_thumb =
        (thumb_loc_opt != null) or (med_loc_opt != null);
    const should_try_thumb = args.shouldTryThumb();
    const thumb_res: ThumbLoadResult = if (should_try_thumb)
        loadRawPlaceholder(
            args,
            file,
            header_slice,
            file_size,
            path,
            source_mtime_sec,
            raw_probe,
        ) catch return .handled
    else
        .{ .miss = .not_probed };

    const stage1 = tryEmitPlaceholderOrDims(args, .{
        .tried_thumb = should_try_thumb,
        .initial_had_embedded_thumb = initial_had_embedded_thumb,
        .thumb_res = thumb_res,
        .probed_dims = raw_sensor_dims,
        .raw_sensor_dims = raw_sensor_dims,
        .orientation = orientation,
        .is_raw = true,
        .fallback_on_speculative_miss = is_pair,
    });
    const carry = switch (stage1) {
        .done => return .handled,
        .fallback_to_companion => return .fallback_to_companion,
        .continue_decode => |c| c,
    };

    if (cancel.isCanceled()) return .handled;

    const prev_loc = prev_loc_opt orelse {
        if (is_pair) return .fallback_to_companion;
        failDecodeWorker(
            workers,
            alloc,
            io,
            key,
            args.job_epoch,
            "decodeWorker: no embedded preview found in RAW file '{s}'",
            .{path},
        );
        return .handled;
    };

    var loc_bytes = readLocationBytes(
        alloc,
        file,
        io,
        cancel,
        header_slice,
        file_size,
        prev_loc,
        null,
    ) catch |err| {
        if (err == error.Canceled or cancel.isCanceled()) return .handled;
        if (is_pair) return .fallback_to_companion;
        failDecodeWorker(
            workers,
            alloc,
            io,
            key,
            args.job_epoch,
            "decodeWorker: readLocationBytes failed for preview in '{s}': {}",
            .{ path, err },
        );
        return .handled;
    };
    if (loc_bytes == null) {
        if (is_pair) return .fallback_to_companion;
        failDecodeWorker(
            workers,
            alloc,
            io,
            key,
            args.job_epoch,
            "decodeWorker: incomplete preview read for '{s}'",
            .{path},
        );
        return .handled;
    }
    defer loc_bytes.?.deinit(alloc);
    const prev_bytes = loc_bytes.?.slice();
    const read_time_ms = header_read_time_ms + loc_bytes.?.read_time_ms;

    if (is_fuji and orientation == .normal) {
        if (probe.parseExifOrientation(prev_bytes)) |o| {
            orientation = o;
            if (orientation != .normal) {
                if (cancel.isCanceled()) return .handled;
                pushExifOrientation(
                    workers,
                    alloc,
                    io,
                    key,
                    args.job_epoch,
                    orientation,
                );
            }
        }
    }

    return decodeAndPublishSurface(args, .{
        .path = path,
        .bytes_to_decode = prev_bytes,
        .size_bytes = file_size,
        .mtime_sec = source_mtime_sec,
        .mime_type = mime_type,
        .orientation = orientation,
        .probed_dims = raw_sensor_dims,
        .raw_sensor_dims = raw_sensor_dims,
        .is_raw = true,
        .read_time_ms = read_time_ms,
        .archive = .none,
        .had_embedded_thumb = carry.had_embedded_thumb,
        .probe_outcome = carry.probe_outcome,
        .thumb_probed = should_try_thumb,
        .fail_on_error = !is_pair,
        .load_error_label = "RAW preview surface",
    });
}

fn loadRawPlaceholder(
    args: *DecodeArgs,
    file: std.Io.File,
    header_slice: []const u8,
    file_size: u64,
    path: []const u8,
    source_mtime_sec: ?i64,
    raw_probe: probe.RawHeaderProbe,
) error{Canceled}!ThumbLoadResult {
    const cancel = args.cancelToken();
    const prefer_small_thumb = switch (args.mode) {
        .full => false,
        .active_fast_scroll, .speculative_thumb => true,
    };
    const target_loc_opt = raw_probe.selectPlaceholder(
        prefer_small_thumb,
        file_size,
    );

    if (target_loc_opt) |tloc| {
        const placeholder_max: u32 = switch (args.mode) {
            .full => 2 * 1024 * 1024,
            .active_fast_scroll, .speculative_thumb => 512 * 1024,
        };
        var loc_bytes = readLocationBytes(
            args.allocator,
            file,
            args.io,
            cancel,
            header_slice,
            file_size,
            tloc,
            placeholder_max,
        ) catch |err| blk: {
            if (err == error.Canceled or cancel.isCanceled()) {
                return error.Canceled;
            }
            break :blk null;
        };
        if (loc_bytes) |*lb| {
            defer lb.deinit(args.allocator);
            if (decode.CpuSurface.loadFromMemory(lb.slice())) |surf| {
                if (lb.isFromHeader()) {
                    _ = args.workers.thumb_header_hits.fetchAdd(1, .monotonic);
                    return .{
                        .hit = .{
                            .surface = surf,
                            .source = .embedded_header,
                        },
                    };
                }
                _ = args.workers.thumb_positional_hits.fetchAdd(1, .monotonic);
                return .{
                    .hit = .{
                        .surface = surf,
                        .source = .embedded_positional,
                    },
                };
            }
        }
    }

    return probeFreedesktopThumbCache(
        args.workers,
        args.allocator,
        args.io,
        cancel,
        path,
        source_mtime_sec,
        target_loc_opt != null,
    );
}
