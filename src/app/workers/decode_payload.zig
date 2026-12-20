const cache = @import("cache");
const context = @import("context.zig");
const decode = @import("decode");
const thumbencode = @import("thumbencode");
const geom = @import("geom");
const manager = @import("manager.zig");
const probe = @import("probe");
const state_pkg = @import("state");
const std = @import("std");
const thumbcache = @import("thumbcache");
const vfs = @import("vfs");

const ArchiveMediaEntry = vfs.ArchiveMediaEntry;
const convertAndScaleSurface = decode.convertAndScaleSurface;
const decompressCbzMediaEntry = vfs.decompressCbzMediaEntry;
const hasValidTargetTierThumbnail = thumbcache.hasValidTargetTierThumbnail;
const header_probe_limit = context.header_probe_limit;
const ImageCacheKey = cache.ImageCacheKey;
const loadCachedThumbnail = thumbencode.loadCachedThumbnail;
const MediaEntry = vfs.MediaEntry;
const PairStreamTarget = vfs.PairStreamTarget;
const PhysicalDims = geom.PhysicalDims;
const RawMetadata = probe.RawMetadata;
const readLocationBytes = probe.readLocationBytes;
const readRangePositional = probe.readRangePositional;
const ThumbCacheConfig = thumbcache.ThumbCacheConfig;
const ThumbDigest = thumbcache.ThumbDigest;
const ThumbnailSource = state_pkg.ThumbnailSource;
const WorkerManager = manager.WorkerManager;

/// Controls how far a background `decodeWorker` job proceeds during a single
/// open-file pass.
pub const DecodeMode = enum {
    full,
    active_fast_scroll,
    speculative_thumb,
};

/// Outcome of attempting to decode a RAW file directly before deciding
/// whether a RAW+JPEG pair should fall back to its companion JPEG.
pub const RawDecodeOutcome = enum {
    handled,
    fallback_to_companion,
};

/// Contextual arguments and configuration passed to background image decoding
/// worker threads.
pub const DecodeArgs = struct {
    workers: *WorkerManager,
    allocator: std.mem.Allocator,
    io: std.Io,
    key: ImageCacheKey,
    job_epoch: u32 = 0,
    current_job_epoch: ?*const std.atomic.Value(u32) = null,
    entry: MediaEntry,
    has_gpu_device: bool,
    pixel_format: u32,
    mode: DecodeMode = .full,
    pair_target: PairStreamTarget = .adaptive,
    current_generation: *const std.atomic.Value(usize),

    /// Builds a cooperative cancellation token for this decode task.
    pub inline fn cancelToken(
        self: *const DecodeArgs,
    ) context.CancellationToken {
        return .{
            .exiting = &self.workers.exiting,
            .generation = self.key.generation,
            .current_generation = self.current_generation,
            .job_epoch = self.job_epoch,
            .current_job_epoch = self.current_job_epoch,
        };
    }

    /// Returns whether this decode job should attempt Stage-1 thumbnail
    /// extraction or Freedesktop cache lookup before full decode.
    pub inline fn shouldTryThumb(self: *const DecodeArgs) bool {
        return switch (self.mode) {
            .full => self.has_gpu_device and self.pair_target == .adaptive,
            .active_fast_scroll, .speculative_thumb => true,
        };
    }
};

/// Freedesktop thumbnail cache lookup outcome recorded during Stage 1.
pub const CacheProbeOutcome = enum {
    not_probed,
    excluded_path,
    target_tier_missing,
    target_tier_valid,
};

/// Decoded Stage-1 thumbnail surface paired with its source and cache state.
pub const LoadedThumbnail = struct {
    surface: decode.CpuSurface,
    source: ThumbnailSource,
    probe_outcome: CacheProbeOutcome = .not_probed,
    source_dims: ?PhysicalDims = null,
};

/// Result of attempting to load a Stage-1 placeholder thumbnail.
pub const ThumbLoadResult = union(enum) {
    hit: LoadedThumbnail,
    miss: CacheProbeOutcome,
};

/// Result of Stage-1 placeholder/dimension emission deciding whether to stop,
/// fall back to a companion JPEG, or proceed to Stage-2 full decode.
pub const PlaceholderOutcome = union(enum) {
    done,
    fallback_to_companion,
    continue_decode: struct {
        had_embedded_thumb: bool,
        probe_outcome: CacheProbeOutcome,
    },
};

/// Parameters describing Stage-1 placeholder emission behavior.
pub const PlaceholderEmitSpec = struct {
    tried_thumb: bool,
    initial_had_embedded_thumb: bool,
    thumb_res: ThumbLoadResult,
    probed_dims: ?PhysicalDims,
    raw_sensor_dims: ?PhysicalDims,
    orientation: probe.Orientation,
    is_raw: bool,
    fallback_on_speculative_miss: bool,
};

/// Parameters describing Stage-2 surface decode, conversion, and publication.
pub const SurfacePublishSpec = struct {
    path: []const u8,
    bytes_to_decode: []const u8,
    size_bytes: u64,
    mtime_sec: ?i64,
    mime_type: []const u8,
    orientation: probe.Orientation,
    probed_dims: ?PhysicalDims,
    raw_sensor_dims: ?PhysicalDims,
    is_raw: bool,
    read_time_ms: f64,
    archive: state_pkg.ArchiveTelemetry,
    had_embedded_thumb: bool,
    probe_outcome: CacheProbeOutcome,
    thumb_probed: bool,
    fail_on_error: bool,
    load_error_label: []const u8,
};

/// Logs an error, emits `.decode_failed`, and wakes the main thread.
pub fn failDecodeWorker(
    workers: *WorkerManager,
    alloc: std.mem.Allocator,
    io: std.Io,
    key: ImageCacheKey,
    job_epoch: u32,
    comptime fmt: []const u8, // ziglint-ignore: Z023
    fmt_args: anytype,
) void {
    std.log.err(fmt, fmt_args);
    workers.event_queue.push(alloc, io, .{
        .decode_failed = .init(key, job_epoch, .{}),
    }) catch |e| std.log.err("Failed to push decode_failed event: {}", .{e});
    workers.wakeMainThread();
}

/// Emits `.exif_orientation_parsed` when `orientation` is non-normal.
pub fn pushExifOrientation(
    workers: *WorkerManager,
    alloc: std.mem.Allocator,
    io: std.Io,
    key: ImageCacheKey,
    job_epoch: u32,
    orientation: probe.Orientation,
) void {
    if (orientation == .normal) return;
    workers.event_queue.push(alloc, io, .{
        .exif_orientation_parsed = .init(
            key,
            job_epoch,
            .{ .orientation = orientation },
        ),
    }) catch |err| {
        std.log.err("Failed to push EXIF orientation event: {}", .{err});
    };
    workers.wakeMainThread();
}

/// Emits `.thumb_decoded`, taking ownership of `surface` (or destroying it on
/// queue push failure).
fn pushThumbDecoded(
    workers: *WorkerManager,
    alloc: std.mem.Allocator,
    io: std.Io,
    key: ImageCacheKey,
    job_epoch: u32,
    surface: decode.CpuSurface,
    source_dims: ?PhysicalDims,
    orientation: probe.Orientation,
    thumb_only: bool,
    source: ThumbnailSource,
    raw_metadata: RawMetadata,
) void {
    const dct_snapped = if (source == .freedesktop_cache)
        false
    else if (source_dims) |sd|
        decode.detectThumbnailDctPadding(surface, sd.w, sd.h)
    else
        false;

    workers.event_queue.push(alloc, io, .{
        .thumb_decoded = .init(key, job_epoch, .{
            .surface = surface,
            .w = @floatFromInt(surface.width()),
            .h = @floatFromInt(surface.height()),
            .source_dims = source_dims,
            .orientation = orientation,
            .thumb_only = thumb_only,
            .raw_metadata = raw_metadata,
            .dct_snapped = dct_snapped,
            .source = source,
        }),
    }) catch |err| {
        std.log.err("Failed to push thumbnail decode event: {}", .{err});
        surface.destroy();
    };
    workers.wakeMainThread();
}

/// Emits `.dimensions_probed` when a speculative thumbnail job has no
/// placeholder pixels to upload.
fn pushDimensionsProbed(
    workers: *WorkerManager,
    alloc: std.mem.Allocator,
    io: std.Io,
    key: ImageCacheKey,
    job_epoch: u32,
    source_dims: ?PhysicalDims,
    orientation: probe.Orientation,
    thumb_only: bool,
    raw_metadata: RawMetadata,
) void {
    workers.event_queue.push(alloc, io, .{
        .dimensions_probed = .init(key, job_epoch, .{
            .source_dims = source_dims,
            .orientation = orientation,
            .thumb_only = thumb_only,
            .raw_metadata = raw_metadata,
        }),
    }) catch |err| {
        std.log.err("Failed to push dimensions probed event: {}", .{err});
    };
    workers.wakeMainThread();
}

/// Looks up a cached Freedesktop thumbnail for `path` and updates worker hit
/// and miss counters.
pub fn probeFreedesktopThumbCache(
    workers: *WorkerManager,
    alloc: std.mem.Allocator,
    io: std.Io,
    cancel: context.CancellationToken,
    path: []const u8,
    source_mtime_sec: ?i64,
    had_embedded_candidate: bool,
) error{Canceled}!ThumbLoadResult {
    const mtime_sec = source_mtime_sec orelse {
        if (had_embedded_candidate) {
            _ = workers.thumb_misses.fetchAdd(1, .monotonic);
        }
        return .{ .miss = .not_probed };
    };
    switch (workers.thumb_cache_config) {
        .disabled => {
            if (had_embedded_candidate) {
                _ = workers.thumb_misses.fetchAdd(1, .monotonic);
            }
            return .{ .miss = .not_probed };
        },
        .enabled => |cfg| {
            const digest = ThumbDigest.fromFilePath(
                io,
                path,
                cfg.cache_dir,
            ) orelse {
                if (had_embedded_candidate) {
                    _ = workers.thumb_misses.fetchAdd(1, .monotonic);
                }
                return .{ .miss = .excluded_path };
            };
            if (loadCachedThumbnail(
                alloc,
                io,
                cfg,
                digest,
                mtime_sec,
                0,
            )) |cached| {
                if (cancel.isCanceled()) {
                    cached.surface.destroy();
                    return error.Canceled;
                }
                _ = workers.thumb_cache_hits.fetchAdd(1, .monotonic);
                const outcome: CacheProbeOutcome =
                    if (cached.tier == cfg.write_tier)
                        .target_tier_valid
                    else
                        .not_probed;
                return .{
                    .hit = .{
                        .surface = cached.surface,
                        .source = .freedesktop_cache,
                        .probe_outcome = outcome,
                        .source_dims = cached.source_dims,
                    },
                };
            } else {
                _ = workers.thumb_misses.fetchAdd(1, .monotonic);
                return .{ .miss = .target_tier_missing };
            }
        },
    }
}

/// Determines whether the decoded image should schedule a Freedesktop
/// thumbnail cache write and returns its source mtime if so.
fn resolveThumbWriteMtime(
    io: std.Io,
    cfg_state: ThumbCacheConfig,
    path: []const u8,
    source_mtime_sec: ?i64,
    had_embedded_thumb: bool,
    probe_outcome: CacheProbeOutcome,
) ?i64 {
    const mtime_sec = source_mtime_sec orelse return null;
    return switch (cfg_state) {
        .disabled => null,
        .enabled => |cfg| blk: {
            const had_target_valid = (probe_outcome == .target_tier_valid);
            if (!cfg.write_policy.shouldWrite(
                had_embedded_thumb,
                had_target_valid,
            )) {
                break :blk null;
            }
            switch (probe_outcome) {
                .target_tier_valid, .excluded_path => break :blk null,
                .target_tier_missing => break :blk mtime_sec,
                .not_probed => {
                    const digest = ThumbDigest.fromFilePath(
                        io,
                        path,
                        cfg.cache_dir,
                    ) orelse break :blk null;
                    break :blk if (!hasValidTargetTierThumbnail(
                        io,
                        cfg,
                        digest,
                        mtime_sec,
                    ))
                        mtime_sec
                    else
                        null;
                },
            }
        },
    };
}

fn resolveRawMetadata(
    is_raw: bool,
    raw_sensor_dims: ?PhysicalDims,
    source_dims: ?PhysicalDims,
) RawMetadata {
    if (!is_raw) return .none;
    if (raw_sensor_dims) |d| return RawMetadata.fromDims(d);
    if (source_dims) |sd| return RawMetadata.fromDims(sd);
    return .none;
}

/// Publishes a Stage-1 placeholder thumbnail or speculative dimensions probe
/// and decides whether the caller should stop, fall back, or continue.
pub fn tryEmitPlaceholderOrDims(
    args: *DecodeArgs,
    spec: PlaceholderEmitSpec,
) PlaceholderOutcome {
    const cancel = args.cancelToken();
    const emit_thumb_only = switch (args.mode) {
        .full => false,
        .active_fast_scroll, .speculative_thumb => true,
    };

    switch (spec.thumb_res) {
        .hit => |loaded_thumb| {
            const t_surf = loaded_thumb.surface;
            if (cancel.isCanceled()) {
                t_surf.destroy();
                return .done;
            }
            const source_dims = spec.probed_dims orelse
                loaded_thumb.source_dims;
            const raw_meta = resolveRawMetadata(
                spec.is_raw,
                spec.raw_sensor_dims,
                source_dims,
            );
            pushThumbDecoded(
                args.workers,
                args.allocator,
                args.io,
                args.key,
                args.job_epoch,
                t_surf,
                source_dims,
                spec.orientation,
                emit_thumb_only,
                loaded_thumb.source,
                raw_meta,
            );
            const had_embedded = loaded_thumb.source != .freedesktop_cache;
            return switch (args.mode) {
                .active_fast_scroll, .speculative_thumb => .done,
                .full => .{
                    .continue_decode = .{
                        .had_embedded_thumb = had_embedded,
                        .probe_outcome = loaded_thumb.probe_outcome,
                    },
                },
            };
        },
        .miss => |outcome| {
            switch (args.mode) {
                .speculative_thumb => {
                    if (spec.fallback_on_speculative_miss) {
                        return .fallback_to_companion;
                    }
                    if (cancel.isCanceled()) return .done;
                    const raw_meta = resolveRawMetadata(
                        spec.is_raw,
                        spec.raw_sensor_dims,
                        spec.probed_dims,
                    );
                    pushDimensionsProbed(
                        args.workers,
                        args.allocator,
                        args.io,
                        args.key,
                        args.job_epoch,
                        spec.probed_dims,
                        spec.orientation,
                        true,
                        raw_meta,
                    );
                    return .done;
                },
                .full, .active_fast_scroll => {},
            }
            return .{
                .continue_decode = .{
                    .had_embedded_thumb = if (spec.tried_thumb)
                        false
                    else
                        spec.initial_had_embedded_thumb,
                    .probe_outcome = outcome,
                },
            };
        },
    }
}

/// Decodes `spec.bytes_to_decode` into a capped CPU surface, converts/scales
/// it for the active backend, and publishes `.image_decoded` or
/// `.decode_failed`.
pub fn decodeAndPublishSurface(
    args: *DecodeArgs,
    spec: SurfacePublishSpec,
) RawDecodeOutcome {
    const workers = args.workers;
    const alloc = args.allocator;
    const io = args.io;
    const key = args.key;
    const cancel = args.cancelToken();

    const start_dec = std.Io.Clock.awake.now(io);
    // Decode up to `decode.max_surface_dim` (16384px) so 45-100 MP previews use
    // full-res SIMD 8/8 IDCT without downscaling.
    // NOTE: If VRAM usage on >8K cameras becomes excessive, consider switching
    // to progressive loading (initial <= 8K SIMD 4/8 cap, promoting to full
    // 16384px 8/8 once the user zooms in).
    const dec_opt = decode.CpuSurface.loadFromMemoryCapped(
        spec.bytes_to_decode,
        decode.max_surface_dim,
    );
    const decode_time_ms = state_pkg.durationToMs(
        start_dec.untilNow(io, .awake),
    );

    const dec = dec_opt orelse {
        if (!spec.fail_on_error) return .fallback_to_companion;
        failDecodeWorker(
            workers,
            alloc,
            io,
            key,
            args.job_epoch,
            "decodeWorker: failed to load {s} '{s}': {s}",
            .{ spec.load_error_label, spec.path, decode.lastError() },
        );
        return .handled;
    };

    if (cancel.isCanceled()) {
        dec.surface.destroy();
        return .handled;
    }

    const unscaled_w: f32 = @floatFromInt(dec.source_w);
    const unscaled_h: f32 = @floatFromInt(dec.source_h);
    const conv_res = convertAndScaleSurface(
        io,
        dec.surface,
        args.pixel_format,
        args.has_gpu_device,
    );
    const final_surface = conv_res.surface;
    const conversion_time_ms = conv_res.conversion_time_ms;

    if (cancel.isCanceled()) {
        if (final_surface) |surf| surf.destroy();
        return .handled;
    }

    if (final_surface) |f_surf| {
        const orig_w: f32 = @floatFromInt(f_surf.width());
        const orig_h: f32 = @floatFromInt(f_surf.height());
        const source_dims = spec.probed_dims orelse
            PhysicalDims.initPositive(unscaled_w, unscaled_h);
        const raw_metadata = resolveRawMetadata(
            spec.is_raw,
            spec.raw_sensor_dims,
            source_dims,
        );
        const thumb_write_mtime_sec = resolveThumbWriteMtime(
            io,
            workers.thumb_cache_config,
            spec.path,
            spec.mtime_sec,
            spec.had_embedded_thumb,
            spec.probe_outcome,
        );

        workers.event_queue.push(alloc, io, .{
            .image_decoded = .init(key, args.job_epoch, .{
                .surface = f_surf,
                .w = orig_w,
                .h = orig_h,
                .source_dims = source_dims,
                .mime_type = spec.mime_type,
                .size_bytes = spec.size_bytes,
                .orientation = spec.orientation,
                .raw_metadata = raw_metadata,
                .decode = .{
                    .read_time_ms = spec.read_time_ms,
                    .decode_time_ms = decode_time_ms,
                    .conversion_time_ms = conversion_time_ms,
                    .archive = spec.archive,
                },
                .thumb_write_mtime_sec = thumb_write_mtime_sec,
                .thumb_probed = spec.thumb_probed,
            }),
        }) catch |err| {
            std.log.err("Failed to push image decode event: {}", .{err});
            f_surf.destroy();
        };
        workers.wakeMainThread();
        return .handled;
    }

    if (!spec.fail_on_error) return .fallback_to_companion;
    workers.event_queue.push(alloc, io, .{
        .decode_failed = .init(key, args.job_epoch, .{}),
    }) catch |err| {
        std.log.err("Failed to push image decode event: {}", .{err});
    };
    workers.wakeMainThread();
    return .handled;
}

/// Encapsulates the two-stage payload lifecycle for `decodeWorker`:
/// - Stage 1 (`openStagedFile`): reads only up to `header_probe_limit`
///   (256 KB) so EXIF orientation, dimensions, and embedded JPEG thumbnails
///   can be extracted and pushed to the main thread first.
/// - Stage 2 (`readRemaining`): reads any remaining file bytes and closes the
///   `std.Io.File` handle before CPU surface decompression begins.
pub const DecodePayload = struct {
    const Stage = union(enum) {
        staged_file: std.Io.File,
        complete,
    };

    path: []const u8,
    log_prefix: []const u8 = "",
    bytes: []u8,
    read_n: usize,
    size_bytes: u64,
    mtime_sec: ?i64 = null,
    read_time_ms: f64,
    archive: state_pkg.ArchiveTelemetry = .none,
    stage: Stage,

    /// Decompresses a CBZ archive entry (bounded to `header_probe_limit` in
    /// `.speculative_thumb` mode) into a complete `DecodePayload`.
    pub fn fromArchiveEntry(
        args: *DecodeArgs,
        arch: ArchiveMediaEntry,
    ) ?DecodePayload {
        const max_bytes: ?usize = switch (args.mode) {
            .speculative_thumb => header_probe_limit,
            .full, .active_fast_scroll => null,
        };
        const dec_res = decompressCbzMediaEntry(
            args.allocator,
            args.io,
            arch,
            max_bytes,
        ) catch |err| {
            if (err == error.Canceled or args.cancelToken().isCanceled()) {
                return null;
            }
            failDecodeWorker(
                args.workers,
                args.allocator,
                args.io,
                args.key,
                args.job_epoch,
                "decodeWorker: failed to decompress CBZ entry '{s}' " ++
                    "from '{s}': {}",
                .{ arch.entry_name, arch.archive_path, err },
            );
            return null;
        };

        return .{
            .path = arch.entry_name,
            .bytes = dec_res.bytes,
            .read_n = dec_res.bytes.len,
            .size_bytes = dec_res.bytes.len,
            .read_time_ms = dec_res.read_time_ms,
            .archive = state_pkg.ArchiveTelemetry.init(
                dec_res.decompress_time_ms,
                std.math.cast(
                    usize,
                    dec_res.compressed_size,
                ) orelse std.math.maxInt(usize),
            ),
            .stage = .complete,
        };
    }

    /// Opens `file_path` and reads its Stage-1 header prefix (up to
    /// `header_probe_limit`), deferring full-file allocation in fast-scroll
    /// and speculative modes.
    pub fn openStagedFile(
        args: *DecodeArgs,
        file_path: []const u8,
        log_prefix: []const u8,
    ) ?DecodePayload {
        const workers = args.workers;
        const alloc = args.allocator;
        const io = args.io;
        const key = args.key;
        const cancel = args.cancelToken();

        const s = std.Io.Dir.statFile(
            std.Io.Dir.cwd(),
            io,
            file_path,
            .{},
        ) catch |err| {
            if (err == error.Canceled or cancel.isCanceled()) return null;
            failDecodeWorker(
                workers,
                alloc,
                io,
                key,
                args.job_epoch,
                "decodeWorker: statFile failed for {s}'{s}': {}",
                .{ log_prefix, file_path, err },
            );
            return null;
        };

        const file_size = std.math.cast(usize, s.size) orelse {
            failDecodeWorker(
                workers,
                alloc,
                io,
                key,
                args.job_epoch,
                "decodeWorker: file too large for {s}'{s}': {}",
                .{ log_prefix, file_path, s.size },
            );
            return null;
        };

        const start_read = std.Io.Clock.awake.now(io);
        const file = std.Io.Dir.openFile(
            std.Io.Dir.cwd(),
            io,
            file_path,
            .{},
        ) catch |err| {
            if (err == error.Canceled or cancel.isCanceled()) return null;
            failDecodeWorker(
                workers,
                alloc,
                io,
                key,
                args.job_epoch,
                "decodeWorker: openFile failed for {s}'{s}': {}",
                .{ log_prefix, file_path, err },
            );
            return null;
        };

        const stage1_target = @min(file_size, header_probe_limit);
        const target_read_size: usize = switch (args.mode) {
            .speculative_thumb, .active_fast_scroll => stage1_target,
            .full => file_size,
        };

        const bytes = alloc.alloc(u8, target_read_size) catch |err| {
            file.close(io);
            failDecodeWorker(
                workers,
                alloc,
                io,
                key,
                args.job_epoch,
                "decodeWorker: alloc failed for {s}'{s}': {}",
                .{ log_prefix, file_path, err },
            );
            return null;
        };

        const read_n = readRangePositional(
            file,
            io,
            cancel,
            bytes[0..stage1_target],
            0,
        ) catch |err| {
            alloc.free(bytes);
            file.close(io);
            if (err == error.Canceled or cancel.isCanceled()) return null;
            failDecodeWorker(
                workers,
                alloc,
                io,
                key,
                args.job_epoch,
                "decodeWorker: readPositional failed for {s}'{s}': {}",
                .{ log_prefix, file_path, err },
            );
            return null;
        };

        const read_time_ms = state_pkg.durationToMs(
            start_read.untilNow(io, .awake),
        );

        const has_more_on_disk =
            (read_n == stage1_target) and (read_n < file_size);
        const stage: Stage = if (has_more_on_disk)
            .{ .staged_file = file }
        else blk: {
            file.close(io);
            break :blk .complete;
        };

        return .{
            .path = file_path,
            .log_prefix = log_prefix,
            .bytes = bytes,
            .read_n = read_n,
            .size_bytes = s.size,
            .mtime_sec = s.mtime.toSeconds(),
            .read_time_ms = read_time_ms,
            .stage = stage,
        };
    }

    /// Closes any open staged file handle and frees the payload byte buffer.
    pub fn deinit(
        self: *DecodePayload,
        alloc: std.mem.Allocator,
        io: std.Io,
    ) void {
        switch (self.stage) {
            .staged_file => |file| {
                file.close(io);
                self.stage = .complete;
            },
            .complete => {},
        }
        alloc.free(self.bytes);
        self.* = undefined;
    }

    /// Returns the loaded header prefix slice (capped to `header_probe_limit`).
    pub fn headerSlice(self: *const DecodePayload) []const u8 {
        return self.bytes[0..@min(self.read_n, header_probe_limit)];
    }

    /// Completes reading any remaining staged bytes from disk and closes the
    /// underlying file handle, returning the complete payload bytes.
    pub fn readRemaining(self: *DecodePayload, args: *DecodeArgs) ?[]const u8 {
        switch (self.stage) {
            .complete => return self.bytes[0..self.read_n],
            .staged_file => |file| {
                defer {
                    file.close(args.io);
                    self.stage = .complete;
                }
                const target_size: usize = std.math.cast(
                    usize,
                    self.size_bytes,
                ) orelse self.bytes.len;
                if (self.bytes.len < target_size) {
                    const grown = args.allocator.realloc(
                        self.bytes,
                        target_size,
                    ) catch |err| {
                        failDecodeWorker(
                            args.workers,
                            args.allocator,
                            args.io,
                            args.key,
                            args.job_epoch,
                            "decodeWorker: realloc failed for {s}'{s}': {}",
                            .{ self.log_prefix, self.path, err },
                        );
                        return null;
                    };
                    self.bytes = grown;
                }
                if (self.read_n < self.bytes.len) {
                    const cancel = args.cancelToken();
                    const start_read = std.Io.Clock.awake.now(args.io);
                    const rem_n = readRangePositional(
                        file,
                        args.io,
                        cancel,
                        self.bytes[self.read_n..],
                        self.read_n,
                    ) catch |err| {
                        if (err == error.Canceled or cancel.isCanceled()) {
                            return null;
                        }
                        failDecodeWorker(
                            args.workers,
                            args.allocator,
                            args.io,
                            args.key,
                            args.job_epoch,
                            "decodeWorker: readPositional failed for " ++
                                "{s}'{s}': {}",
                            .{ self.log_prefix, self.path, err },
                        );
                        return null;
                    };
                    self.read_time_ms += state_pkg.durationToMs(
                        start_read.untilNow(args.io, .awake),
                    );
                    self.read_n += rem_n;
                }
                return self.bytes[0..self.read_n];
            },
        }
    }

    /// Attempts to decode a Stage-1 embedded EXIF thumbnail (from header or
    /// positional read) and falls back to the Freedesktop thumbnail cache.
    pub fn loadThumbnailSurface(
        self: *const DecodePayload,
        args: *DecodeArgs,
        valid_jpeg_thumb_loc: ?probe.ThumbnailLocation,
    ) error{Canceled}!ThumbLoadResult {
        const cancel = args.cancelToken();

        if (valid_jpeg_thumb_loc) |loc| {
            if (loc.sliceInBounds(self.bytes[0..self.read_n])) |slice| {
                if (cancel.isCanceled()) return error.Canceled;
                if (decode.CpuSurface.loadFromMemory(slice)) |surf| {
                    _ = args.workers.thumb_header_hits.fetchAdd(
                        1,
                        .monotonic,
                    );
                    return .{
                        .hit = .{
                            .surface = surf,
                            .source = .embedded_header,
                        },
                    };
                }
            } else if (self.stage == .staged_file) {
                const file = self.stage.staged_file;
                var loc_bytes = readLocationBytes(
                    args.allocator,
                    file,
                    args.io,
                    cancel,
                    self.bytes[0..self.read_n],
                    self.size_bytes,
                    loc,
                    null,
                ) catch |err| blk: {
                    if (err == error.Canceled or cancel.isCanceled()) {
                        return error.Canceled;
                    }
                    break :blk null;
                };
                if (loc_bytes) |*lb| {
                    defer lb.deinit(args.allocator);
                    if (cancel.isCanceled()) return error.Canceled;
                    if (decode.CpuSurface.loadFromMemory(lb.slice())) |surf| {
                        _ = args.workers.thumb_positional_hits
                            .fetchAdd(1, .monotonic);
                        return .{
                            .hit = .{
                                .surface = surf,
                                .source = .embedded_positional,
                            },
                        };
                    }
                }
            }
        }

        return probeFreedesktopThumbCache(
            args.workers,
            args.allocator,
            args.io,
            cancel,
            self.path,
            self.mtime_sec,
            valid_jpeg_thumb_loc != null,
        );
    }
};
