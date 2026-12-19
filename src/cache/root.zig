const builtin = @import("builtin");
const geom = @import("geom");
const probe = @import("probe");
const sdl = @import("sdl");
const state_pkg = @import("state");
const std = @import("std");
const triage = @import("triage");
const vfs = @import("vfs");

const DecodeTelemetry = state_pkg.DecodeTelemetry;
const IngestTelemetry = state_pkg.IngestTelemetry;
const MediaId = vfs.MediaId;
const Orientation = probe.Orientation;
const PairStreamTarget = vfs.PairStreamTarget;
const PhysicalDims = geom.PhysicalDims;
const RawMetadata = probe.RawMetadata;
const TextureUploadId = state_pkg.TextureUploadId;
const ThumbnailInfo = state_pkg.ThumbnailInfo;
const UvRect = geom.UvRect;
const VisibleNeighbors = triage.VisibleNeighbors;

/// Decoded CPU software surface stored in host RAM.
pub const CpuSurfaceComponent = struct {
    surface: sdl.Surface,
    w: f32,
    h: f32,
    size_bytes: u64,
    mime_type: []const u8 = "",
    decode: DecodeTelemetry = .{},
};

/// Metadata for scheduling a Freedesktop thumbnail cache write after GPU
/// upload.
pub const DeferredThumbWrite = struct {
    source_mtime_sec: i64,
};

/// Decoded CPU image surface paired with an optional deferred thumbnail
/// cache write.
pub const CpuAsset = struct {
    cpu: CpuSurfaceComponent,
    thumb_write: ?DeferredThumbWrite = null,

    /// Destroys the underlying CPU surface.
    pub fn deinit(self: *CpuAsset) void {
        self.cpu.surface.destroy();
        self.* = undefined;
    }
};

/// Decoded thumbnail CPU surface staged on a cache slot until Phase 2 upload.
pub const PendingThumbSurface = struct {
    surface: sdl.Surface,
    dct_snapped: bool = false,
    source: state_pkg.ThumbnailSource = .embedded_header,

    /// Extracts `ThumbnailInfo` dimensions and metadata for `.unloaded`
    /// retention before destroying a superseded CPU surface.
    pub fn toUnloadedInfo(self: PendingThumbSurface) ThumbnailInfo {
        return .{
            .w = @floatFromInt(@max(0, self.surface.w())),
            .h = @floatFromInt(@max(0, self.surface.h())),
            .upload_time_ms = 0.0,
            .dct_snapped = self.dct_snapped,
            .source = self.source,
        };
    }

    /// Destroys the staged thumbnail SDL surface.
    pub fn deinit(self: *PendingThumbSurface) void {
        self.surface.destroy();
        self.* = undefined;
    }
};

/// Resident GPU texture allocation and VRAM memory footprint metadata.
pub const GpuTextureComponent = struct {
    gpu_texture: sdl.gpu.Texture,
    upload_id: TextureUploadId,
    w: f32,
    h: f32,
    size_bytes: u64,
    mime_type: []const u8 = "",
    decode: DecodeTelemetry = .{},
    ingest: IngestTelemetry = .{},
};

/// Active GPU texture kept on screen while a newly decoded CPU asset awaits
/// upload.
pub const PromotingGpuComponent = struct {
    active: GpuTextureComponent,
    staged: CpuAsset,
};

/// Tier-0 probed metadata populated during initial header inspection.
pub const CacheMetadata = struct {
    full_dims: ?PhysicalDims = null,
    orientation: Orientation = .normal,
    raw_metadata: RawMetadata = .none,
};

/// Drawable primary surface or GPU texture resident in host RAM or VRAM.
pub const ResidentAsset = union(enum) {
    none,
    loaded_cpu: CpuAsset,
    loaded_gpu: GpuTextureComponent,
    promoting_gpu: PromotingGpuComponent,
    failed,

    /// Returns `true` when an active GPU texture is resident (`.loaded_gpu` or
    /// `.promoting_gpu`).
    pub inline fn hasGpuTexture(self: ResidentAsset) bool {
        return switch (self) {
            .loaded_gpu, .promoting_gpu => true,
            .none, .loaded_cpu, .failed => false,
        };
    }

    /// Returns `true` when a decoded CPU surface is awaiting GPU upload
    /// (`.loaded_cpu` or `.promoting_gpu`).
    pub inline fn hasPendingCpuUpload(self: ResidentAsset) bool {
        return switch (self) {
            .loaded_cpu, .promoting_gpu => true,
            .none, .loaded_gpu, .failed => false,
        };
    }

    /// Returns `true` when any decoded image asset is present (`.loaded_cpu`,
    /// `.loaded_gpu`, or `.promoting_gpu`).
    pub inline fn isLoaded(self: ResidentAsset) bool {
        return switch (self) {
            .loaded_cpu, .loaded_gpu, .promoting_gpu => true,
            .none, .failed => false,
        };
    }

    /// Returns `true` when the primary asset is in the `.failed` state.
    pub inline fn isFailed(self: ResidentAsset) bool {
        return switch (self) {
            .failed => true,
            .none, .loaded_cpu, .loaded_gpu, .promoting_gpu => false,
        };
    }

    /// Read-only projection of `ResidentAsset` for display and telemetry
    /// consumers where `.loaded_gpu` and `.promoting_gpu` expose the same
    /// active `GpuTextureComponent` payload.
    pub const DisplayView = union(enum) {
        none,
        cpu: CpuAsset,
        gpu: GpuTextureComponent,
        failed,
    };

    /// Projects this asset into a 4-variant `DisplayView`, unifying
    /// `.loaded_gpu` and `.promoting_gpu` into `.gpu` at the type level.
    pub inline fn displayView(self: ResidentAsset) DisplayView {
        return switch (self) {
            .none => .none,
            .loaded_cpu => |asset| .{ .cpu = asset },
            .loaded_gpu => |gpu| .{ .gpu = gpu },
            .promoting_gpu => |promo| .{ .gpu = promo.active },
            .failed => .failed,
        };
    }

    /// Returns the active GPU texture component when `.loaded_gpu` or
    /// `.promoting_gpu`, or `null` otherwise.
    pub inline fn activeGpu(self: ResidentAsset) ?GpuTextureComponent {
        return switch (self) {
            .loaded_gpu => |gpu| gpu,
            .promoting_gpu => |promo| promo.active,
            .none, .loaded_cpu, .failed => null,
        };
    }

    /// Returns the source file byte size for any decoded resident asset
    /// (`.loaded_cpu`, `.loaded_gpu`, or `.promoting_gpu`), or `null` when
    /// unloaded or failed.
    pub inline fn diskSizeBytes(self: ResidentAsset) ?u64 {
        return switch (self) {
            .loaded_gpu => |gpu| gpu.size_bytes,
            .promoting_gpu => |promo| promo.active.size_bytes,
            .loaded_cpu => |asset| asset.cpu.size_bytes,
            .none, .failed => null,
        };
    }

    /// Returns decode timing telemetry for any decoded resident asset
    /// (`.loaded_cpu`, `.loaded_gpu`, or `.promoting_gpu`), or `null` when
    /// unloaded or failed.
    pub inline fn decodeTelemetry(self: ResidentAsset) ?DecodeTelemetry {
        return switch (self) {
            .loaded_gpu => |gpu| gpu.decode,
            .promoting_gpu => |promo| promo.active.decode,
            .loaded_cpu => |asset| asset.cpu.decode,
            .none, .failed => null,
        };
    }

    /// Releases resident CPU surface or GPU texture resources.
    pub fn deinit( // ziglint-ignore: Z030
        self: *ResidentAsset,
        gpu_device: ?sdl.gpu.Device,
    ) void {
        switch (self.*) {
            .loaded_cpu => |*asset| asset.deinit(),
            .loaded_gpu => |gpu| {
                if (gpu_device) |dev| {
                    dev.releaseTexture(gpu.gpu_texture);
                }
            },
            .promoting_gpu => |*promo| {
                promo.staged.deinit();
                if (gpu_device) |dev| {
                    dev.releaseTexture(promo.active.gpu_texture);
                }
            },
            .none, .failed => {},
        }
        self.* = .none;
    }

    /// Atomically replaces the current GPU texture with a newly uploaded
    /// texture, releasing any old GPU texture and staged CPU surface.
    pub fn replaceGpuTexture(
        self: *ResidentAsset,
        new_gpu: GpuTextureComponent,
        gpu_device: ?sdl.gpu.Device,
    ) void {
        self.deinit(gpu_device);
        self.* = .{ .loaded_gpu = new_gpu };
    }
};

/// All resident visual layers currently uploaded and drawable for a slot.
pub const CacheResident = struct {
    thumbnail: ThumbnailState = .none,
    asset: ResidentAsset = .none,

    /// Releases both thumbnail and resident primary asset resources.
    pub fn deinit( // ziglint-ignore: Z030
        self: *CacheResident,
        gpu_device: ?sdl.gpu.Device,
    ) void {
        self.thumbnail.deinit(gpu_device);
        self.asset.deinit(gpu_device);
    }
};

/// Deferred decode request queued for a cache slot awaiting a worker thread.
pub const QueuedDecode = struct {
    start_time_ms: u64 = 0,
    target: PairStreamTarget = .adaptive,
};

/// Active background worker decode job bound to a pinned cancellation ticket.
pub const ActiveDecode = struct {
    start_time_ms: u64 = 0,
    target: PairStreamTarget = .adaptive,
    ticket: JobTicket,
};

/// Active main-thread GPU texture upload staged from a decoded CPU surface.
pub const ActiveUpload = struct {
    start_time_ms: u64 = 0,
};

/// Mutually exclusive in-flight lifecycle state for a cache slot.
pub const InFlightState = union(enum) {
    idle,
    queued_decode: QueuedDecode,
    decoding: ActiveDecode,
    uploading: ActiveUpload,

    /// Returns `true` when no decode or GPU upload is queued or active.
    pub inline fn isIdle(self: InFlightState) bool {
        return switch (self) {
            .idle => true,
            .queued_decode, .decoding, .uploading => false,
        };
    }

    /// Returns the millisecond timestamp when the queued or active job began,
    /// or `null` when `.idle`.
    pub inline fn startTimeMs(self: InFlightState) ?u64 {
        return switch (self) {
            .idle => null,
            .queued_decode => |q| q.start_time_ms,
            .decoding => |d| d.start_time_ms,
            .uploading => |u| u.start_time_ms,
        };
    }
};

/// State of a cached image's preview thumbnail (none, pending, staged CPU
/// surface, not available, unloaded dimensions, or uploaded GPU texture).
pub const ThumbnailState = union(enum) {
    none,
    pending,
    staged_cpu: PendingThumbSurface,
    not_available,
    unloaded: ThumbnailInfo,
    loaded: struct {
        texture: sdl.gpu.Texture,
        upload_id: TextureUploadId,
        info: ThumbnailInfo,
    },

    /// Releases any staged CPU surface or uploaded GPU thumbnail texture.
    pub fn deinit( // ziglint-ignore: Z030
        self: *ThumbnailState,
        gpu_device: ?sdl.gpu.Device,
    ) void {
        switch (self.*) {
            .staged_cpu => |*st| st.deinit(),
            .loaded => |thumb| {
                if (gpu_device) |dev| {
                    dev.releaseTexture(thumb.texture);
                }
            },
            .none, .pending, .not_available, .unloaded => {},
        }
        self.* = .none;
    }

    /// Extracts the thumbnail dimension and upload duration information if
    /// present.
    pub fn getInfo(self: ThumbnailState) ?ThumbnailInfo {
        return switch (self) {
            .none, .pending, .staged_cpu, .not_available => null,
            .unloaded => |info| info,
            .loaded => |l| l.info,
        };
    }

    /// Returns `true` when a decoded thumbnail surface is staged on CPU
    /// awaiting GPU upload.
    pub inline fn isStagedCpu(self: ThumbnailState) bool {
        return switch (self) {
            .staged_cpu => true,
            .none, .pending, .not_available, .unloaded, .loaded => false,
        };
    }

    /// Transitions unresolved `.none` or `.pending` states to
    /// `.not_available`, preserving `.staged_cpu`, `.loaded`, `.unloaded`,
    /// and `.not_available`.
    pub fn markNotAvailableIfUnresolved(self: *ThumbnailState) void {
        switch (self.*) {
            .none, .pending => self.* = .not_available,
            .staged_cpu, .loaded, .unloaded, .not_available => {},
        }
    }

    /// Transitions `.none`, `.pending`, or `.unloaded` to `.not_available`
    /// when a thumbnail-only worker probe confirms no thumbnail can be loaded.
    pub fn markNotAvailableOnMiss(self: *ThumbnailState) void {
        switch (self.*) {
            .none, .pending, .unloaded => self.* = .not_available,
            .staged_cpu, .loaded, .not_available => {},
        }
    }

    /// Records `.unloaded` metadata when a decoded thumbnail surface is
    /// skipped because the full-resolution image is already resident or queued
    /// in the same event batch, destroying any prior `.staged_cpu` surface.
    pub fn recordSupersededInfo(
        self: *ThumbnailState,
        info: ThumbnailInfo,
    ) void {
        switch (self.*) {
            .staged_cpu => |*st| {
                st.deinit();
                self.* = .{ .unloaded = info };
            },
            .none, .pending => self.* = .{ .unloaded = info },
            .loaded, .unloaded, .not_available => {},
        }
    }

    /// Destroys any `.staged_cpu` surface while retaining its `.unloaded`
    /// metadata, and marks `.none` or `.pending` as `.not_available` when
    /// `mark_unresolved_unavailable` indicates thumbnail probing completed.
    pub fn unloadSuperseded(
        self: *ThumbnailState,
        mark_unresolved_unavailable: bool,
    ) void {
        switch (self.*) {
            .staged_cpu => |*st| {
                const info = st.toUnloadedInfo();
                st.deinit();
                self.* = .{ .unloaded = info };
            },
            .none, .pending => {
                if (mark_unresolved_unavailable) {
                    self.* = .not_available;
                }
            },
            .loaded, .unloaded, .not_available => {},
        }
    }

    /// Destroys any `.staged_cpu` surface and transitions `.none`, `.pending`,
    /// or `.staged_cpu` to `.not_available`.
    pub fn discardStagedAndMarkUnavailable(self: *ThumbnailState) void {
        switch (self.*) {
            .staged_cpu => |*st| {
                st.deinit();
                self.* = .not_available;
            },
            .none, .pending => self.* = .not_available,
            .loaded, .unloaded, .not_available => {},
        }
    }
};

/// Orthogonal cache slot combining Tier-0 metadata, resident visual assets,
/// and active background decode tracking.
pub const CacheEntry = struct {
    metadata: CacheMetadata = .{},
    resident: CacheResident = .{},
    inflight: InFlightState = .idle,

    /// Returns the pixel width of the currently loaded surface or texture,
    /// or null if not loaded.
    pub fn getLoadedWidth(self: CacheEntry) ?f32 {
        return switch (self.resident.asset) {
            .loaded_gpu => |gpu| gpu.w,
            .promoting_gpu => |promo| promo.active.w,
            .loaded_cpu => |asset| @floatFromInt(asset.cpu.surface.w()),
            .none, .failed => null,
        };
    }

    /// Returns the pixel height of the currently loaded surface or texture,
    /// or null if not loaded.
    pub fn getLoadedHeight(self: CacheEntry) ?f32 {
        return switch (self.resident.asset) {
            .loaded_gpu => |gpu| gpu.h,
            .promoting_gpu => |promo| promo.active.h,
            .loaded_cpu => |asset| @floatFromInt(asset.cpu.surface.h()),
            .none, .failed => null,
        };
    }

    /// Monotonically updates the authoritative full-resolution dimensions if
    /// the candidate `dims` has a larger positive finite pixel area.
    pub fn updateFullDims(self: *CacheEntry, dims: PhysicalDims) void {
        const cand = dims.asPositive() orelse return;
        const cur_area = if (self.metadata.full_dims) |cur|
            @as(f64, cur.w) * @as(f64, cur.h)
        else
            0.0;
        const cand_area = @as(f64, cand.w) * @as(f64, cand.h);
        if (cand_area > cur_area) {
            self.metadata.full_dims = cand;
        }
    }

    /// Applies probed or thumbnail metadata, monotonically upgrading
    /// authoritative and RAW sensor dimensions without clearing existing RAW
    /// state when `raw_metadata` is `.none`.
    pub fn applyProbedMetadata(
        self: *CacheEntry,
        dims: ?PhysicalDims,
        orientation: Orientation,
        raw_metadata: RawMetadata,
    ) void {
        if (orientation != .normal or
            self.metadata.orientation == .normal)
        {
            self.metadata.orientation = orientation;
        }
        if (raw_metadata.getSensorDims()) |s_dims| {
            self.updateFullDims(s_dims);
        }
        if (dims) |d| {
            self.updateFullDims(d);
        }
        if (raw_metadata.isRaw() or self.metadata.raw_metadata.isRaw()) {
            if (self.metadata.full_dims) |fd| {
                self.metadata.raw_metadata = RawMetadata.fromDims(fd);
            } else if (raw_metadata.isRaw()) {
                self.metadata.raw_metadata = raw_metadata;
            }
        }
    }

    /// Returns the true physical pixel dimensions of the original image,
    /// irrespective of what downscaled preview or thumbnail is currently
    /// resident.
    pub fn getAuthoritativeDims(self: CacheEntry) PhysicalDims {
        var best: ?PhysicalDims = self.metadata.raw_metadata.getSensorDims();
        if (self.metadata.full_dims) |fd| {
            const cur_area = if (best) |b|
                @as(f64, b.w) * @as(f64, b.h)
            else
                0.0;
            const full_area = @as(f64, fd.w) * @as(f64, fd.h);
            if (full_area >= cur_area) {
                best = fd;
            }
        }
        if (best) |b| return b;

        switch (self.resident.asset) {
            .loaded_gpu => |gpu| {
                if (PhysicalDims.initPositive(gpu.w, gpu.h)) |d| return d;
            },
            .promoting_gpu => |promo| {
                const pw = promo.active.w;
                const ph = promo.active.h;
                if (PhysicalDims.initPositive(pw, ph)) |d| {
                    return d;
                }
            },
            .loaded_cpu => |asset| {
                if (PhysicalDims.initPositive(asset.cpu.w, asset.cpu.h)) |d| {
                    return d;
                }
            },
            .none, .failed => {},
        }

        if (self.resident.thumbnail.getInfo()) |info| {
            if (PhysicalDims.initPositive(info.w, info.h)) |d| {
                if (info.source.isPreOriented() and
                    self.metadata.orientation.isDimensionSwapped())
                {
                    return .{ .w = d.h, .h = d.w };
                }
                return d;
            }
        }
        return .{ .w = 0.0, .h = 0.0 };
    }

    /// Returns `true` when the primary asset is still loading, full/sensor
    /// dimensions are not yet known, and only a thumbnail placeholder exists.
    pub fn isThumbnailOnlyLoading(self: CacheEntry) bool {
        if (self.resident.asset.isLoaded()) return false;
        if (self.metadata.full_dims != null or
            self.metadata.raw_metadata.getSensorDims() != null)
        {
            return false;
        }
        return switch (self.resident.thumbnail) {
            .none => false,
            .pending,
            .staged_cpu,
            .not_available,
            .unloaded,
            .loaded,
            => true,
        };
    }

    /// Computes the GPU UV crop, effective rotation angle, and source
    /// dimensions for rendering `thumb_info` of this entry at
    /// `rotation_angle`, compensating for pre-oriented cached thumbnails.
    pub fn computeThumbnailUvRect(
        self: CacheEntry,
        thumb_info: ThumbnailInfo,
        auth: PhysicalDims,
        rotation_angle: f32,
    ) UvRect {
        const pre_oriented = thumb_info.source.isPreOriented();
        const swapped = pre_oriented and
            self.metadata.orientation.isDimensionSwapped();
        const known_full = self.metadata.full_dims orelse
            self.metadata.raw_metadata.getSensorDims();
        const ref_full: PhysicalDims = if (known_full) |fd|
            (if (swapped) .{ .w = fd.h, .h = fd.w } else fd)
        else
            .{ .w = 0.0, .h = 0.0 };
        var uv = state_pkg.view_transform.computeThumbnailUvCrop(
            ref_full,
            .{ .w = thumb_info.w, .h = thumb_info.h },
            thumb_info.dct_snapped,
        );
        uv.alpha = 1.0;
        uv.rotation_angle = if (pre_oriented)
            @mod(
                rotation_angle - self.metadata.orientation.toDegrees() + 360.0,
                360.0,
            )
        else
            rotation_angle;
        uv.source_dims = .{
            .w = if (swapped) auth.h else auth.w,
            .h = if (swapped) auth.w else auth.h,
        };
        return uv;
    }

    /// Releases resident thumbnail, primary assets, and in-flight state.
    // ziglint-ignore: Z030
    pub fn deinit(self: *CacheEntry, gpu_device: ?sdl.gpu.Device) void {
        self.resident.deinit(gpu_device);
        self.inflight = .idle;
    }
};

/// Unique lookup key identifying a cached image slot by its stable MediaId
/// and cache generation epoch.
pub const ImageCacheKey = struct {
    id: MediaId,
    generation: usize,

    /// Equality predicate comparing MediaId and generation epoch.
    pub inline fn eql(self: ImageCacheKey, other: ImageCacheKey) bool {
        return self.id == other.id and self.generation == other.generation;
    }
};

/// Cache slot structure binding an `ImageCacheKey` to its active `CacheEntry`
/// state.
pub const CacheSlot = struct {
    key: ImageCacheKey,
    entry: CacheEntry,
};

/// Computes cyclic distance between two indices in an array of total_items.
pub fn calcCyclicDistance(
    idx: usize,
    cur: usize,
    total_items: usize,
) usize {
    const linear = if (idx > cur) idx - cur else cur - idx;
    return if (total_items > 0 and linear <= total_items)
        @min(linear, total_items - linear)
    else
        linear;
}

/// Maximum concurrent background decode jobs tracked in the pinned table.
pub const max_decode_jobs: usize = 16;

/// Zero-allocation ticket binding a decode job to a pinned atomic epoch slot.
pub const JobTicket = struct {
    job_id: u4,
    epoch: u32,
};

/// Active VRAM-constrained prefetch radius bound to a specific navigation
/// neighborhood and optional protected outgoing image index.
pub const VramPrefetchCap = struct {
    neighbors: VisibleNeighbors,
    prev_index: ?usize = null,
    max_prefetch_dist: usize = 2,
};

/// Structure-of-Arrays (SoA) associative cache managing decoded image slots,
/// generation epochs, and VRAM memory budgeting.
pub const ImageCache = struct {
    slots: std.MultiArrayList(CacheSlot) = .empty,
    generation: std.atomic.Value(usize) = .init(0),
    vram_cap: ?VramPrefetchCap = null,
    current_image_cache_hit: bool = false,
    /// Monotonic main-thread counter stamping every GPU texture upload
    /// (primary assets and thumbnails) to prevent pointer-reuse ABA bugs.
    next_texture_upload_id: u64 = 1,

    /// Pinned array of atomic job epochs for zero-allocation cancellation.
    job_epochs: [max_decode_jobs]std.atomic.Value(u32) = @splat(.init(1)),
    /// Bitmask tracking active job IDs (0..15).
    job_alloc_mask: u16 = 0,

    /// Allocates a strictly increasing non-`.none` upload ID for a newly
    /// uploaded GPU texture (primary asset or thumbnail). Main-thread only.
    pub fn nextUploadId(self: *ImageCache) TextureUploadId {
        const id = self.next_texture_upload_id;
        const next = id +% 1;
        self.next_texture_upload_id = if (next == 0) 1 else next;
        return @fromBackingInt(id);
    }

    /// Allocates an unused job slot and returns its JobTicket.
    pub fn allocJob(self: *ImageCache) ?JobTicket {
        const free_mask = ~self.job_alloc_mask;
        if (free_mask == 0) return null;
        const job_id: u4 = @intCast(@ctz(free_mask));
        self.job_alloc_mask |= (@as(u16, 1) << job_id);
        const epoch = self.job_epochs[job_id].load(.acquire);
        return .{ .job_id = job_id, .epoch = epoch };
    }

    /// Releases a completed or aborted job ID back to the allocation mask,
    /// advancing its atomic epoch to prevent ABA epoch reuse.
    pub fn releaseJob(self: *ImageCache, job_id: u4) void {
        _ = self.job_epochs[job_id].fetchAdd(1, .release);
        self.job_alloc_mask &= ~(@as(u16, 1) << job_id);
    }

    /// Immediately signals cancellation to the worker running `job_id`
    /// by advancing its atomic epoch counter, then releasing the job slot.
    pub fn cancelJob(self: *ImageCache, job_id: u4) void {
        self.releaseJob(job_id);
    }

    /// Cancels all active in-flight worker jobs and resets the mask.
    pub fn cancelAllJobs(self: *ImageCache) void {
        var mask = self.job_alloc_mask;
        while (mask != 0) {
            const job_id: u4 = @intCast(@ctz(mask));
            _ = self.job_epochs[job_id].fetchAdd(1, .release);
            mask &= ~(@as(u16, 1) << job_id);
        }
        self.job_alloc_mask = 0;
    }

    /// Validates whether a completed job's epoch matches the slot's active
    /// `.decoding` job ticket.
    pub fn validateJobEpoch(
        self: *const ImageCache,
        slot_idx: usize,
        job_epoch: u32,
    ) bool {
        if (slot_idx >= self.slots.len) return false;
        const entry = self.slots.items(.entry)[slot_idx];
        return switch (entry.inflight) {
            .decoding => |dec| dec.ticket.epoch == job_epoch,
            .idle, .queued_decode, .uploading => false,
        };
    }

    /// Atomically increments the cache generation epoch to invalidate
    /// in-flight asynchronous decode tasks.
    pub fn advanceGeneration(self: *ImageCache) usize {
        self.cancelAllJobs();
        self.vram_cap = null;
        self.current_image_cache_hit = false;
        return self.generation.fetchAdd(1, .release) +% 1;
    }

    /// Generates an `ImageCacheKey` combining the specified MediaId and
    /// current generation epoch.
    pub fn activeKey(self: *const ImageCache, id: MediaId) ImageCacheKey {
        return .{
            .id = id,
            .generation = self.generation.load(.acquire),
        };
    }

    /// Returns the count of allocated cache slots.
    pub fn count(self: *const ImageCache) usize {
        return self.slots.len;
    }

    /// Deinitializes all cached GPU textures and releases the multi-array
    /// storage memory.
    pub fn deinit( // ziglint-ignore: Z030
        self: *ImageCache,
        allocator: std.mem.Allocator,
        gpu_device: ?sdl.gpu.Device,
    ) void {
        self.cancelAllJobs();
        const entries = self.slots.items(.entry);
        for (entries) |*entry| {
            entry.deinit(gpu_device);
        }
        self.slots.deinit(allocator);
        self.current_image_cache_hit = false;
    }

    /// Deinitializes all slot resources and clears the cache while retaining
    /// capacity.
    pub fn clear(self: *ImageCache, gpu_device: ?sdl.gpu.Device) void {
        self.cancelAllJobs();
        const entries = self.slots.items(.entry);
        for (entries) |*entry| {
            entry.deinit(gpu_device);
        }
        self.slots.clearRetainingCapacity();
        self.vram_cap = null;
        self.current_image_cache_hit = false;
    }

    /// Finds the dense array index of the slot matching `key`, or null if not
    /// found.
    pub fn getIndex(self: *const ImageCache, key: ImageCacheKey) ?usize {
        const keys = self.slots.items(.key);
        for (keys, 0..) |k, i| {
            if (k.eql(key)) return i;
        }
        return null;
    }

    /// Returns a pointer to the `CacheEntry` corresponding to `key`, or null if
    /// not present.
    pub fn get(self: *ImageCache, key: ImageCacheKey) ?*CacheEntry {
        if (self.getIndex(key)) |i| return &self.slots.items(.entry)[i];
        return null;
    }

    /// Returns a copy of the `CacheEntry` corresponding to `key`, or null if
    /// not present.
    pub fn getEntry(self: *const ImageCache, key: ImageCacheKey) ?CacheEntry {
        if (self.getIndex(key)) |i| return self.slots.items(.entry)[i];
        return null;
    }

    /// Replaces resident asset in cache slot and frees previous resource.
    pub fn setResidentAsset(
        self: *ImageCache,
        key: ImageCacheKey,
        asset: ResidentAsset,
        gpu_device: ?sdl.gpu.Device,
    ) void {
        const idx = self.getIndex(key) orelse return;
        const entry = &self.slots.items(.entry)[idx];
        entry.resident.asset.deinit(gpu_device);
        entry.resident.asset = asset;
    }

    /// Updates or clears the in-flight lifecycle state for a cache slot,
    /// cancelling any superseded `.decoding` job ticket.
    pub fn setInFlight(
        self: *ImageCache,
        key: ImageCacheKey,
        inflight: InFlightState,
    ) void {
        const idx = self.getIndex(key) orelse return;
        const entry = &self.slots.items(.entry)[idx];
        switch (entry.inflight) {
            .decoding => |old_dec| switch (inflight) {
                .decoding => |new_dec| {
                    if (old_dec.ticket.job_id != new_dec.ticket.job_id) {
                        self.cancelJob(old_dec.ticket.job_id);
                    }
                },
                .idle, .queued_decode, .uploading => {
                    self.cancelJob(old_dec.ticket.job_id);
                },
            },
            .idle, .queued_decode, .uploading => {},
        }
        entry.inflight = inflight;
    }

    /// Appends a new slot for media `id` at current generation, returning
    /// its unique `ImageCacheKey`.
    pub fn appendSlot(
        self: *ImageCache,
        allocator: std.mem.Allocator,
        id: MediaId,
        entry: CacheEntry,
    ) !ImageCacheKey {
        const key = self.activeKey(id);
        try self.slots.append(allocator, .{
            .key = key,
            .entry = entry,
        });
        return key;
    }

    /// Removes a slot at `index_in_list` via swap-remove and releases its GPU
    /// texture.
    pub fn removeAndDeinit(
        self: *ImageCache,
        index_in_list: usize,
        gpu_device: ?sdl.gpu.Device,
    ) void {
        var entry = self.slots.items(.entry)[index_in_list];
        switch (entry.inflight) {
            .decoding => |dec| self.cancelJob(dec.ticket.job_id),
            .idle, .queued_decode, .uploading => {},
        }
        self.slots.swapRemove(index_in_list);
        entry.deinit(gpu_device);
    }

    pub const default_max_vram_bytes: usize = 1024 * 1024 * 1024;

    fn entryVramBytes(entry: CacheEntry) usize {
        return switch (entry.resident.asset) {
            .loaded_gpu => |gpu| gpu.ingest.memory_size_bytes,
            .promoting_gpu => |promo| promo.active.ingest.memory_size_bytes,
            .none, .failed, .loaded_cpu => 0,
        };
    }

    /// Computes the total VRAM consumption in bytes across all active GPU
    /// textures (`.loaded_gpu` and `.promoting_gpu`) in the cache.
    pub fn getTotalVramBytes(self: *const ImageCache) usize {
        var total: usize = 0;
        const entries = self.slots.items(.entry);
        for (entries) |entry| {
            total += entryVramBytes(entry);
        }
        return total;
    }

    /// Returns the maximum circular neighbor distance (`0..2`) to prefetch for
    /// `neighbors` without exceeding the VRAM budget.
    pub fn getMaxPrefetchDist(
        self: *const ImageCache,
        neighbors: VisibleNeighbors,
    ) usize {
        if (self.vram_cap) |cap| {
            if (std.meta.eql(cap.neighbors, neighbors)) {
                return cap.max_prefetch_dist;
            }
        }
        return 2;
    }

    /// Enforces maximum VRAM budget by evicting `.loaded_gpu` textures.
    ///
    /// Eviction ordering uses visible neighbor distance from `neighbors`:
    /// 1. Distant or hidden entries (outside the visible ±2 window) are evicted
    ///    furthest first.
    /// 2. If VRAM budget is still exceeded and only visible neighbors
    ///    (step distance <= 2) remain, they are evicted furthest first and
    ///    `max_prefetch_dist` is lowered to prevent re-decode thrashing.
    /// The currently active image and any active outgoing slideshow transition
    /// image (`protected_prev_index`) are strictly protected.
    pub fn enforceVramBudget(
        self: *ImageCache,
        gpu_device: ?sdl.gpu.Device,
        nav: anytype,
        neighbors_opt: ?VisibleNeighbors,
        protected_prev_index: ?usize,
        total_items: usize,
        max_bytes: usize,
    ) void {
        if (neighbors_opt) |neighbors| {
            const matches = if (self.vram_cap) |cap|
                std.meta.eql(cap.neighbors, neighbors) and
                    cap.prev_index == protected_prev_index
            else
                false;
            if (!matches) {
                self.vram_cap = .{
                    .neighbors = neighbors,
                    .prev_index = protected_prev_index,
                    .max_prefetch_dist = 2,
                };
            }
        } else {
            self.vram_cap = null;
        }

        var total_vram = self.getTotalVramBytes();
        while (total_vram > max_bytes) {
            const entries = self.slots.items(.entry);
            const keys = self.slots.items(.key);

            var max_distant_dist: usize = 0;
            var distant_victim: ?usize = null;

            var max_neighbor_dist: usize = 0;
            var neighbor_victim: ?usize = null;

            for (entries, keys, 0..) |entry, key, i| {
                if (!entry.resident.asset.hasGpuTexture()) continue;
                const neighbors = neighbors_opt orelse {
                    distant_victim = i;
                    break;
                };
                const item_pos = nav.posOfId(key.id) orelse {
                    distant_victim = i;
                    break;
                };
                if (item_pos == neighbors.current) continue;
                if (protected_prev_index) |prev| {
                    if (item_pos == prev) continue;
                }
                if (neighbors.stepDistance(item_pos)) |step_dist| {
                    const is_neighbor_victim = neighbor_victim == null or
                        step_dist > max_neighbor_dist;
                    if (is_neighbor_victim) {
                        max_neighbor_dist = step_dist;
                        neighbor_victim = i;
                    }
                } else {
                    const dist = calcCyclicDistance(
                        item_pos,
                        neighbors.current,
                        total_items,
                    );
                    if (distant_victim == null or dist > max_distant_dist) {
                        max_distant_dist = dist;
                        distant_victim = i;
                    }
                }
            }

            if (distant_victim) |v_i| {
                total_vram -|= entryVramBytes(entries[v_i]);
                self.removeAndDeinit(v_i, gpu_device);
            } else if (neighbor_victim) |v_i| {
                if (self.vram_cap) |*cap| {
                    cap.max_prefetch_dist = @min(
                        cap.max_prefetch_dist,
                        max_neighbor_dist -| 1,
                    );
                }
                total_vram -|= entryVramBytes(entries[v_i]);
                self.removeAndDeinit(v_i, gpu_device);
            } else {
                if (self.vram_cap) |*cap| {
                    cap.max_prefetch_dist = 0;
                }
                break;
            }
        }
    }

    /// Checks whether any desired visible prefetch slots (current, ±1, ±2
    /// circularly within the active VRAM prefetch radius) are missing from the
    /// cache or not in a terminal/ready status.
    ///
    /// A slot is considered unready if it is missing, decoding, uploading,
    /// or loaded on CPU when a GPU device is present.
    pub fn hasUnreadyPrefetchSlots(
        self: *const ImageCache,
        nav: anytype,
        neighbors: VisibleNeighbors,
        has_gpu: bool,
    ) bool {
        const max_dist = self.getMaxPrefetchDist(neighbors);
        var desired_buf: [5]usize = undefined;
        const desired = neighbors.collectUnique(
            .forward,
            max_dist,
            &desired_buf,
        );

        for (desired) |d| {
            const id = nav.getIdAt(d) orelse return true;
            const key = self.activeKey(id);
            if (self.getIndex(key)) |i| {
                const entry = self.slots.items(.entry)[i];
                if (!entry.inflight.isIdle()) return true;
                switch (entry.resident.asset) {
                    .loaded_gpu => {
                        const staged = entry.resident.thumbnail.isStagedCpu();
                        if (has_gpu and staged) {
                            return true;
                        }
                    },
                    .failed => {},
                    .loaded_cpu, .promoting_gpu => {
                        if (has_gpu) return true;
                    },
                    .none => return true,
                }
            } else {
                return true;
            }
        }
        return false;
    }

    /// Returns `true` when a GPU device is present and any cache slot holds a
    /// CPU-decoded surface (`.loaded_cpu`, `.promoting_gpu`, or
    /// `ThumbnailState.staged_cpu`) awaiting GPU texture upload.
    pub fn hasPendingCpuUploads(
        self: *const ImageCache,
        has_gpu: bool,
    ) bool {
        if (!has_gpu) return false;
        for (self.slots.items(.entry)) |entry| {
            switch (entry.resident.asset) {
                .loaded_cpu, .promoting_gpu => return true,
                .loaded_gpu, .none => {
                    if (entry.resident.thumbnail.isStagedCpu()) return true;
                },
                .failed => {},
            }
        }
        return false;
    }
};

/// Inspects the decoded thumbnail CPU surface to detect whether letterbox (or
/// pillarbox) black bars have been padded and snapped to 8-pixel DCT block
/// boundaries by in-camera preview encoders (e.g. Fujifilm RAF, Ricoh GR IIIx
/// JPEG).
/// Requires candidate DCT boundary lines to be black AND active image content
/// to begin at the 8px boundary.
/// If candidate boundary lines contain image data (e.g. Sony ARW, standard
/// JPEGs) OR if the scene itself is an extended solid black background (e.g.
/// astrophotography), returns false to use theoretical aspect-ratio padding.
pub fn detectThumbnailDctPadding(
    surf: sdl.Surface,
    full_w: f32,
    full_h: f32,
) bool {
    const sw = surf.w();
    const sh = surf.h();
    if (!std.math.isFinite(full_w) or
        !std.math.isFinite(full_h) or
        full_w <= 0.0 or
        full_h <= 0.0 or
        sw <= 0 or
        sh <= 0)
    {
        return false;
    }

    const thumb_w: f32 = @floatFromInt(sw);
    const thumb_h: f32 = @floatFromInt(sh);
    const ar_full = full_w / full_h;
    const ar_thumb = thumb_w / thumb_h;

    // Matching aspect ratio within epsilon -> no letterboxing or pillarboxing
    if (@abs(ar_full - ar_thumb) <= 0.01) return false;

    // Tolerant to lossy JPEG compression ringing / chroma near boundaries.
    const threshold: u8 = 16;

    if (ar_full > ar_thumb) {
        // Letterboxing: full image is wider than container -> black bars on top
        // and bottom.
        const raw_pad_px = (thumb_h - (thumb_w / ar_full)) / 2.0;
        const nearest_block_px = @round(raw_pad_px / 8.0) * 8.0;

        if (nearest_block_px > 0.0 and
            nearest_block_px * 2.0 < thumb_h and
            @abs(raw_pad_px - nearest_block_px) <= 2.0)
        {
            const test_row_top: i32 = @intFromFloat(nearest_block_px - 1.0);
            const block_px_i32: i32 = @intFromFloat(nearest_block_px);
            const test_row_bot: i32 = sh - block_px_i32;

            // Candidate DCT padding rows must both be black
            if (surf.isRowBlack(test_row_top, threshold) and
                surf.isRowBlack(test_row_bot, threshold))
            {
                // Verify active image content begins at DCT block boundary
                // (step-transition). If both row 8 and row 111 are ALSO black,
                // the photo has an extended black background; treating
                // continuous black backgrounds as theoretical padding prevents
                // false-positive distortion.
                const first_image_row_top: i32 = block_px_i32;
                const last_image_row_bot: i32 = sh - block_px_i32 - 1;

                if (!surf.isRowBlack(first_image_row_top, threshold) or
                    !surf.isRowBlack(last_image_row_bot, threshold))
                {
                    return true;
                }
            }
        }
    } else {
        // Pillarboxing: full image is taller than container -> black bars on
        // left and right.
        const raw_pad_px = (thumb_w - (thumb_h * ar_full)) / 2.0;
        const nearest_block_px = @round(raw_pad_px / 8.0) * 8.0;

        if (nearest_block_px > 0.0 and
            nearest_block_px * 2.0 < thumb_w and
            @abs(raw_pad_px - nearest_block_px) <= 2.0)
        {
            const test_col_left: i32 = @intFromFloat(nearest_block_px - 1.0);
            const block_px_i32: i32 = @intFromFloat(nearest_block_px);
            const test_col_right: i32 = sw - block_px_i32;

            if (surf.isColBlack(test_col_left, threshold) and
                surf.isColBlack(test_col_right, threshold))
            {
                const first_image_col_left: i32 = block_px_i32;
                const last_image_col_right: i32 = sw - block_px_i32 - 1;

                if (!surf.isColBlack(first_image_col_left, threshold) or
                    !surf.isColBlack(last_image_col_right, threshold))
                {
                    return true;
                }
            }
        }
    }

    return false;
}

/// Maximum single-axis dimension for decoded CPU surfaces before fallback
/// scaling. 16384px lets 45-100 MP camera previews (e.g. 9504x6336) decode
/// at full 1:1 via libturbojpeg's SIMD 8/8 IDCT while `gpu/upload.zig` still
/// falls back (8192 -> 4096 -> 2048) on GPUs with smaller texture limits.
/// NOTE: If VRAM usage on >8K cameras becomes excessive, consider switching to
/// progressive loading: cap initial decode at <= 8192px (SIMD 4/8) and promote
/// to full 16384px (8/8) once the user zooms in.
pub const max_surface_dim: u32 = 16384;

/// Return payload containing converted/scaled surface and elapsed time in ms.
pub const ConvertResult = struct {
    surface: ?sdl.Surface,
    conversion_time_ms: f64 = 0.0,
};

/// Scales and converts an image surface on a worker thread to prepare it for
/// GPU upload or CPU display.
pub fn convertAndScaleSurface(
    io: std.Io,
    surface: ?sdl.Surface,
    pix_fmt: u32,
    has_gpu_device: bool,
) ConvertResult {
    var final_surface = surface;
    var conversion_time_ms: f64 = 0.0;
    if (surface) |surf| {
        if (!has_gpu_device and
            pix_fmt != sdl.PixelFormat.unknown and
            surf.format() != pix_fmt)
        {
            const start_convert = std.Io.Clock.awake.now(io);
            if (surf.convert(pix_fmt)) |conv| {
                conversion_time_ms = state_pkg.durationToMs(
                    start_convert.untilNow(io, .awake),
                );
                surf.destroy();
                final_surface = conv;
            } else {
                std.log.err(
                    "SDL_ConvertSurface failed: {s}",
                    .{sdl.getError()},
                );
            }
        } else if (has_gpu_device) {
            // For GPU rendering:
            // - 24-bit RGB/BGR surfaces are left as-is so the GPU compute
            //   unpack shader (`unpack_rgb.comp.glsl`) can unpack them directly
            //   into RGBA32 in VRAM.
            // - Exotic formats (e.g. paletted 8-bit, grayscale) are converted
            //   here on the background worker thread to prevent main-thread
            //   format conversion stalls.
            const cur_fmt = surf.format();
            const is_32bit = switch (cur_fmt) {
                sdl.PixelFormat.rgba32,
                sdl.PixelFormat.bgra32,
                sdl.PixelFormat.xrgb8888,
                sdl.PixelFormat.xbgr8888,
                sdl.PixelFormat.rgbx8888,
                sdl.PixelFormat.bgrx8888,
                => true,
                else => false,
            };
            if (!is_32bit and
                cur_fmt != sdl.PixelFormat.rgb24 and
                cur_fmt != sdl.PixelFormat.bgr24)
            {
                const start_convert = std.Io.Clock.awake.now(io);
                if (surf.convert(sdl.PixelFormat.rgba32)) |conv| {
                    conversion_time_ms = state_pkg.durationToMs(
                        start_convert.untilNow(io, .awake),
                    );
                    surf.destroy();
                    final_surface = conv;
                } else {
                    std.log.err(
                        "SDL_ConvertSurface failed: {s}",
                        .{sdl.getError()},
                    );
                }
            }
        }

        if (final_surface) |f_surf| {
            const max_dim: i32 = @intCast(max_surface_dim);
            if (f_surf.w() > max_dim or f_surf.h() > max_dim) {
                var new_w = f_surf.w();
                var new_h = f_surf.h();
                if (f_surf.w() > f_surf.h()) {
                    new_w = max_dim;
                    new_h = @intCast(@divTrunc(
                        @as(i64, f_surf.h()) * max_dim,
                        f_surf.w(),
                    ));
                } else {
                    new_h = max_dim;
                    new_w = @intCast(@divTrunc(
                        @as(i64, f_surf.w()) * max_dim,
                        f_surf.h(),
                    ));
                }
                new_w = @max(1, new_w);
                new_h = @max(1, new_h);

                const scaled = f_surf.scale(new_w, new_h, .linear);
                if (scaled) |sc| {
                    f_surf.destroy();
                    final_surface = sc;
                } else {
                    std.log.err(
                        "convertAndScaleSurface: SDL_ScaleSurface failed: {s}",
                        .{sdl.getError()},
                    );
                }
            }
        }
    }
    return .{
        .surface = final_surface,
        .conversion_time_ms = conversion_time_ms,
    };
}

const TestGpu = struct {
    dev: sdl.gpu.Device,

    fn isHeadlessDriverSpec(driver_list: []const u8) bool {
        if (driver_list.len == 0) return false;
        var it = std.mem.splitScalar(u8, driver_list, ',');
        while (it.next()) |driver| {
            if (!std.mem.eql(u8, driver, "offscreen") and
                !std.mem.eql(u8, driver, "dummy"))
            {
                return false;
            }
        }
        return true;
    }

    fn init() !TestGpu {
        const overrode_driver = if (builtin.os.tag != .macos and
            builtin.os.tag != .windows)
        blk: {
            if (sdl.hint.get("SDL_VIDEO_DRIVER")) |cur| {
                if (isHeadlessDriverSpec(cur)) break :blk false;
            }
            break :blk sdl.hint.setWithPriority(
                "SDL_VIDEO_DRIVER",
                "offscreen",
                .override,
            );
        } else false;
        errdefer if (overrode_driver) {
            _ = sdl.hint.reset("SDL_VIDEO_DRIVER");
        };

        if (!sdl.init(sdl.init_flags.video | sdl.init_flags.events)) {
            return error.SkipZigTest;
        }
        errdefer sdl.quit();

        const dev = sdl.gpu.Device.create(
            sdl.gpu.ShaderFormat.spirv | sdl.gpu.ShaderFormat.msl,
            false,
        ) orelse return error.SkipZigTest;
        return .{ .dev = dev };
    }

    fn deinit(self: TestGpu) void {
        self.dev.destroy();
        sdl.quit();
    }

    fn createTexture(self: TestGpu) !sdl.gpu.Texture {
        return self.dev.createTexture(&.{
            .width = 1,
            .height = 1,
        }) orelse error.TextureCreationFailed;
    }

    fn createLoadedEntry(
        self: TestGpu,
        full_dims: PhysicalDims,
        thumb_dims: PhysicalDims,
        memory_size_bytes: usize,
    ) !CacheEntry {
        const primary_tex = try self.createTexture();
        errdefer self.dev.releaseTexture(primary_tex);

        const thumb: ThumbnailState = if (thumb_dims.w > 0.0 and
            thumb_dims.h > 0.0)
            .{
                .loaded = .{
                    .texture = try self.createTexture(),
                    .upload_id = .none,
                    .info = .{
                        .w = thumb_dims.w,
                        .h = thumb_dims.h,
                        .dct_snapped = false,
                    },
                },
            }
        else
            .none;

        return .{
            .resident = .{
                .asset = .{
                    .loaded_gpu = .{
                        .gpu_texture = primary_tex,
                        .upload_id = .none,
                        .w = full_dims.w,
                        .h = full_dims.h,
                        .size_bytes = memory_size_bytes,
                        .ingest = .{ .memory_size_bytes = memory_size_bytes },
                    },
                },
                .thumbnail = thumb,
            },
            .metadata = .{
                .full_dims = full_dims,
            },
        };
    }

    fn appendLoadedSlot(
        self: TestGpu,
        cache: *ImageCache,
        allocator: std.mem.Allocator,
        id: MediaId,
        full_dims: PhysicalDims,
        thumb_dims: PhysicalDims,
        memory_size_bytes: usize,
    ) !ImageCacheKey {
        var entry = try self.createLoadedEntry(
            full_dims,
            thumb_dims,
            memory_size_bytes,
        );
        errdefer entry.deinit(self.dev);
        return cache.appendSlot(allocator, id, entry);
    }
};

test "ImageCache.enforceVramBudget evicts distant slots first" {
    const test_gpu = try TestGpu.init();
    defer test_gpu.deinit();

    const allocator = std.testing.allocator;
    var cache: ImageCache = .{};
    defer cache.deinit(allocator, test_gpu.dev);

    const MockNav = struct {
        const Self = @This();
        pub fn posOfId(_: Self, id: MediaId) ?usize {
            if (!id.isValid()) return null;
            return id.toU32() - 1;
        }
        pub fn getIdAt(_: Self, idx: usize) ?MediaId {
            return MediaId.fromU32(@intCast(idx + 1));
        }
    };
    const mock_nav: MockNav = .{};

    const n10 = VisibleNeighbors.fromRawIndex(0, 10);
    const dims: PhysicalDims = .{ .w = 100.0, .h = 100.0 };
    const zero_dims: PhysicalDims = .{ .w = 0.0, .h = 0.0 };

    // total_items = 10, current = 0
    // Slots: 0 (dist 0), 1 (dist 1), 2 (dist 2), 5 (dist 5), 9 (dist 1 wrap)
    for ([_]usize{ 0, 1, 2, 5, 9 }) |idx| {
        _ = try test_gpu.appendLoadedSlot(
            &cache,
            allocator,
            mock_nav.getIdAt(idx).?,
            dims,
            zero_dims,
            100,
        );
    }
    // Total VRAM = 500 bytes

    try std.testing.expectEqual(@as(usize, 500), cache.getTotalVramBytes());

    // 1. Evict down to 400: slot 5 (dist 5) is distant (dist > 2)
    cache.enforceVramBudget(test_gpu.dev, mock_nav, n10, null, 10, 400);
    try std.testing.expectEqual(@as(usize, 400), cache.getTotalVramBytes());
    try std.testing.expect(
        cache.getIndex(cache.activeKey(mock_nav.getIdAt(5).?)) == null,
    );
    try std.testing.expect(
        cache.getIndex(cache.activeKey(mock_nav.getIdAt(0).?)) != null,
    );
    try std.testing.expect(
        cache.getIndex(cache.activeKey(mock_nav.getIdAt(1).?)) != null,
    );
    try std.testing.expect(
        cache.getIndex(cache.activeKey(mock_nav.getIdAt(2).?)) != null,
    );
    try std.testing.expect(
        cache.getIndex(cache.activeKey(mock_nav.getIdAt(9).?)) != null,
    );

    // 2. Evict down to 300: Remaining are 0, 1, 2, 9 (dists: 0, 1, 2, 1).
    // Neighbor protection should evict dist 2 (slot 2) before dist 1.
    cache.enforceVramBudget(test_gpu.dev, mock_nav, n10, null, 10, 300);
    try std.testing.expectEqual(@as(usize, 300), cache.getTotalVramBytes());
    try std.testing.expect(
        cache.getIndex(cache.activeKey(mock_nav.getIdAt(2).?)) == null,
    );
    try std.testing.expect(
        cache.getIndex(cache.activeKey(mock_nav.getIdAt(0).?)) != null,
    );

    // 3. Evict down to 50: Current slot 0 (100 bytes) should NEVER be evicted
    cache.enforceVramBudget(test_gpu.dev, mock_nav, n10, null, 10, 50);
    try std.testing.expectEqual(@as(usize, 100), cache.getTotalVramBytes());
    try std.testing.expect(
        cache.getIndex(cache.activeKey(mock_nav.getIdAt(0).?)) != null,
    );
    try std.testing.expect(
        cache.getIndex(cache.activeKey(mock_nav.getIdAt(1).?)) == null,
    );
    try std.testing.expect(
        cache.getIndex(cache.activeKey(mock_nav.getIdAt(9).?)) == null,
    );

    // 4. Test robustness against linear_dist > total_items
    const n5 = VisibleNeighbors.fromRawIndex(0, 5);
    _ = try test_gpu.appendLoadedSlot(
        &cache,
        allocator,
        mock_nav.getIdAt(99).?,
        dims,
        zero_dims,
        100,
    );
    try std.testing.expectEqual(@as(usize, 200), cache.getTotalVramBytes());
    cache.enforceVramBudget(test_gpu.dev, mock_nav, n5, null, 5, 100);
    try std.testing.expectEqual(@as(usize, 100), cache.getTotalVramBytes());
    try std.testing.expect(
        cache.getIndex(cache.activeKey(mock_nav.getIdAt(99).?)) == null,
    );
    try std.testing.expect(
        cache.getIndex(cache.activeKey(mock_nav.getIdAt(0).?)) != null,
    );

    // 5. Slideshow protected_prev_index guard: both current (slot 0) and
    // protected prev (slot 3) must be retained
    _ = try test_gpu.appendLoadedSlot(
        &cache,
        allocator,
        mock_nav.getIdAt(3).?,
        dims,
        zero_dims,
        100,
    );
    _ = try test_gpu.appendLoadedSlot(
        &cache,
        allocator,
        mock_nav.getIdAt(4).?,
        dims,
        zero_dims,
        100,
    );
    try std.testing.expectEqual(@as(usize, 300), cache.getTotalVramBytes());
    cache.enforceVramBudget(test_gpu.dev, mock_nav, n10, 3, 10, 50);
    try std.testing.expectEqual(@as(usize, 200), cache.getTotalVramBytes());
    try std.testing.expect(
        cache.getIndex(cache.activeKey(mock_nav.getIdAt(0).?)) != null,
    );
    try std.testing.expect(
        cache.getIndex(cache.activeKey(mock_nav.getIdAt(3).?)) != null,
    );
    try std.testing.expect(
        cache.getIndex(cache.activeKey(mock_nav.getIdAt(4).?)) == null,
    );
}

test "hasUnreadyPrefetchSlots" {
    const test_gpu = try TestGpu.init();
    defer test_gpu.deinit();

    const allocator = std.testing.allocator;
    var cache: ImageCache = .{};
    defer cache.deinit(allocator, test_gpu.dev);

    const MockNav = struct {
        const Self = @This();
        fn posOfId(_: Self, id: MediaId) ?usize {
            if (!id.isValid()) return null;
            return id.toU32() - 1;
        }
        fn getIdAt(_: Self, idx: usize) ?MediaId {
            return MediaId.fromU32(@intCast(idx + 1));
        }
    };
    const mock_nav: MockNav = .{};

    const n5 = VisibleNeighbors.fromRawIndex(0, 5);

    // Total 5 items, current 0 -> desired: 0, 1, 2, 4, 3
    // Empty cache -> unready
    try std.testing.expect(cache.hasUnreadyPrefetchSlots(mock_nav, n5, true));

    // Add 0, 1, 2, 3, 4 as loaded_gpu
    for (0..5) |idx| {
        _ = try test_gpu.appendLoadedSlot(
            &cache,
            allocator,
            mock_nav.getIdAt(idx).?,
            .{ .w = 100.0, .h = 100.0 },
            .{ .w = 0.0, .h = 0.0 },
            100,
        );
    }
    try std.testing.expect(!cache.hasUnreadyPrefetchSlots(mock_nav, n5, true));

    // One slot is decoding -> unready
    const ticket = cache.allocJob().?;
    cache.setInFlight(
        cache.activeKey(mock_nav.getIdAt(2).?),
        .{
            .decoding = .{ .ticket = ticket },
        },
    );
    try std.testing.expect(cache.hasUnreadyPrefetchSlots(mock_nav, n5, true));

    // One slot is loaded_cpu: unready if has_gpu=true, ready if has_gpu=false
    cache.setInFlight(cache.activeKey(mock_nav.getIdAt(2).?), .idle);
    try std.testing.expectEqual(@as(u16, 0), cache.job_alloc_mask);
    const surf = sdl.Surface.create(1, 1, sdl.PixelFormat.rgba32) orelse
        return error.SurfaceFailed;
    cache.setResidentAsset(cache.activeKey(mock_nav.getIdAt(2).?), .{
        .loaded_cpu = .{
            .cpu = .{
                .surface = surf,
                .w = 100,
                .h = 100,
                .size_bytes = 100,
            },
        },
    }, test_gpu.dev);
    try std.testing.expect(cache.hasUnreadyPrefetchSlots(mock_nav, n5, true));
    try std.testing.expect(!cache.hasUnreadyPrefetchSlots(mock_nav, n5, false));

    cache.setResidentAsset(
        cache.activeKey(mock_nav.getIdAt(2).?),
        .failed,
        test_gpu.dev,
    );
}

test "ImageCache.setResidentAsset and setInFlight" {
    const allocator = std.testing.allocator;
    var cache: ImageCache = .{};
    defer cache.deinit(allocator, null);

    const id10 = MediaId.fromU32(10);
    const id20 = MediaId.fromU32(20);

    _ = cache.advanceGeneration();
    const ticket10 = cache.allocJob().?;
    const ticket20 = cache.allocJob().?;
    _ = try cache.appendSlot(allocator, id10, .{
        .inflight = .{
            .decoding = .{ .ticket = ticket10 },
        },
    });
    _ = try cache.appendSlot(allocator, id20, .{
        .inflight = .{
            .decoding = .{ .ticket = ticket20 },
        },
    });

    // Test updating resident asset and in-flight status
    const key10: ImageCacheKey = .{ .id = id10, .generation = 1 };
    const key20: ImageCacheKey = .{ .id = id20, .generation = 1 };
    cache.setResidentAsset(key20, .failed, null);
    cache.setInFlight(key20, .idle);

    try std.testing.expectEqual(
        ResidentAsset.failed,
        cache.slots.items(.entry)[1].resident.asset,
    );
    try std.testing.expectEqual(
        InFlightState.idle,
        cache.slots.items(.entry)[1].inflight,
    );
    try std.testing.expectEqual(
        ticket20.epoch + 1,
        cache.job_epochs[ticket20.job_id].load(.acquire),
    );
    const bit10 = @as(u16, 1) << ticket10.job_id;
    try std.testing.expectEqual(bit10, cache.job_alloc_mask);

    // Transitioning .decoding -> .queued_decode also cancels the job ticket
    cache.setInFlight(key10, .{
        .queued_decode = .{ .start_time_ms = 55 },
    });
    try std.testing.expectEqual(@as(u16, 0), cache.job_alloc_mask);
    try std.testing.expectEqual(
        ticket10.epoch + 1,
        cache.job_epochs[ticket10.job_id].load(.acquire),
    );
}

test "ImageCache - atomic generation advance and activeKey" {
    var cache: ImageCache = .{};
    const id0 = MediaId.fromU32(1);
    const id5 = MediaId.fromU32(5);
    try std.testing.expectEqual(@as(usize, 0), cache.activeKey(id0).generation);
    const next_gen = cache.advanceGeneration();
    try std.testing.expectEqual(@as(usize, 1), next_gen);
    try std.testing.expectEqual(@as(usize, 1), cache.activeKey(id0).generation);
    const key = cache.activeKey(id5);
    try std.testing.expectEqual(id5, key.id);
    try std.testing.expectEqual(@as(usize, 1), key.generation);
}

test "detectThumbnailDctPadding - matching aspect ratio returns false" {
    const surf = sdl.Surface.create(160, 120, sdl.PixelFormat.rgb24) orelse
        return error.SurfaceFailed;
    defer surf.destroy();
    try std.testing.expect(!detectThumbnailDctPadding(surf, 1600.0, 1200.0));
}

test "detectThumbnailDctPadding - invalid dimensions return false" {
    const surf = sdl.Surface.create(160, 120, sdl.PixelFormat.rgb24) orelse
        return error.SurfaceFailed;
    defer surf.destroy();
    try std.testing.expect(!detectThumbnailDctPadding(surf, 0.0, 1200.0));
    try std.testing.expect(!detectThumbnailDctPadding(surf, 1600.0, 0.0));
}

test "detectThumbnailDctPadding - detects 8px DCT block snapping" {
    const surf = sdl.Surface.create(160, 120, sdl.PixelFormat.rgb24) orelse
        return error.SurfaceFailed;
    defer surf.destroy();

    // Fill rows 0..7 and 112..119 with black (0), rows 8..111 with bright (200)
    const pitch: usize = @intCast(surf.pitch());
    const px = surf.pixels();
    var y: usize = 0;
    while (y < 120) : (y += 1) {
        const val: u8 = if (y < 8 or y >= 112) 0 else 200;
        const row = px + y * pitch;
        @memset(row[0 .. 160 * 3], val);
    }

    // 3:2 full image (6000x4000) in 4:3 thumb (160x120): pad is 6.67px.
    // Snaps to 8px DCT block; candidate row 7 and row 112 are black, and row 8
    // has image pixels -> returns true
    try std.testing.expect(detectThumbnailDctPadding(surf, 6000.0, 4000.0));
}

test "detectThumbnailDctPadding - false when row 7 has active image pixels" {
    const surf = sdl.Surface.create(160, 120, sdl.PixelFormat.rgb24) orelse
        return error.SurfaceFailed;
    defer surf.destroy();

    // Active image begins at row 7 (e.g. theoretical 6.67px pad in Sony ARW)
    const pitch: usize = @intCast(surf.pitch());
    const px = surf.pixels();
    var y: usize = 0;
    while (y < 120) : (y += 1) {
        const val: u8 = if (y < 7 or y >= 113) 0 else 200;
        const row = px + y * pitch;
        @memset(row[0 .. 160 * 3], val);
    }

    // Row 7 has bright pixels (200 > 16) -> not snapped to 8px DCT boundary
    try std.testing.expect(!detectThumbnailDctPadding(surf, 6000.0, 4000.0));
}

test "detectThumbnailDctPadding - solid black background returns false" {
    const surf = sdl.Surface.create(160, 120, sdl.PixelFormat.rgb24) orelse
        return error.SurfaceFailed;
    defer surf.destroy();

    // Entire surface is pure black (e.g. astrophotography / black backdrop)
    const pitch: usize = @intCast(surf.pitch());
    const px = surf.pixels();
    var y: usize = 0;
    while (y < 120) : (y += 1) {
        const row = px + y * pitch;
        @memset(row[0 .. 160 * 3], 0);
    }

    // Because rows 8 and 111 are also black (no step-transition at row 8),
    // it correctly avoids a false-positive DCT snapping detection.
    try std.testing.expect(!detectThumbnailDctPadding(surf, 6000.0, 4000.0));
}

test "ImageCache - Key lookup by MediaId remains valid after sort shift" {
    const allocator = std.testing.allocator;
    var cache: ImageCache = .{};
    defer cache.deinit(allocator, null);

    const id1 = MediaId.fromU32(1);
    const ticket1 = cache.allocJob().?;
    const key1 = try cache.appendSlot(allocator, id1, .{
        .inflight = .{
            .decoding = .{ .ticket = ticket1 },
        },
    });

    const id2 = MediaId.fromU32(2);
    _ = try cache.appendSlot(allocator, id2, .{
        .resident = .{ .asset = .failed },
    });

    // Verify lookup by id1 succeeds
    try std.testing.expect(cache.getIndex(key1) != null);
    try std.testing.expectEqual(id1, cache.slots.items(.key)[0].id);

    // Remove slot 0 (id1) and verify lookup reflects removal
    cache.removeAndDeinit(0, null);
    try std.testing.expect(cache.getIndex(key1) == null);
    try std.testing.expect(cache.getIndex(cache.activeKey(id2)) != null);
}

test "ImageCache - Job ticket allocation, reuse and epoch incrementing" {
    var cache: ImageCache = .{};

    // Allocate all 16 job tickets
    var tickets: [max_decode_jobs]JobTicket = undefined;
    for (0..max_decode_jobs) |i| {
        tickets[i] = cache.allocJob().?;
        try std.testing.expectEqual(@as(u4, @intCast(i)), tickets[i].job_id);
        try std.testing.expectEqual(@as(u32, 1), tickets[i].epoch);
    }

    // 17th allocation must fail
    try std.testing.expect(cache.allocJob() == null);

    // Cancel job 5: increments epoch and releases slot
    cache.cancelJob(tickets[5].job_id);
    try std.testing.expectEqual(
        @as(u32, 2),
        cache.job_epochs[5].load(.acquire),
    );

    // Re-allocating reuses slot 5 with incremented epoch
    const reused = cache.allocJob().?;
    try std.testing.expectEqual(@as(u4, 5), reused.job_id);
    try std.testing.expectEqual(@as(u32, 2), reused.epoch);

    // Release job 5 and cancel all remaining
    cache.releaseJob(reused.job_id);
    try std.testing.expectEqual(
        @as(u32, 3),
        cache.job_epochs[5].load(.acquire),
    );
    cache.cancelAllJobs();
    try std.testing.expectEqual(@as(u16, 0), cache.job_alloc_mask);
}

test "removeAndDeinit - Cancels active in-flight job on slot eviction" {
    const allocator = std.testing.allocator;
    var cache: ImageCache = .{};
    defer cache.deinit(allocator, null);

    const ticket = cache.allocJob().?;
    const id = MediaId.fromU32(100);
    _ = try cache.appendSlot(allocator, id, .{
        .inflight = .{
            .decoding = .{ .ticket = ticket },
        },
    });

    try std.testing.expectEqual(@as(u32, 1), ticket.epoch);
    try std.testing.expect(cache.job_alloc_mask != 0);

    // Eviction via removeAndDeinit must cancel and release the active job
    cache.removeAndDeinit(0, null);

    try std.testing.expectEqual(
        @as(u32, 2),
        cache.job_epochs[ticket.job_id].load(.acquire),
    );
    try std.testing.expectEqual(@as(u16, 0), cache.job_alloc_mask);
}

test "ImageCache.validateJobEpoch" {
    const allocator = std.testing.allocator;
    var cache: ImageCache = .{};
    defer cache.deinit(allocator, null);

    const id_idle = MediaId.fromU32(1);
    const id_queued = MediaId.fromU32(2);
    const id_uploading = MediaId.fromU32(3);
    const id_decoding = MediaId.fromU32(4);

    _ = try cache.appendSlot(allocator, id_idle, .{});
    _ = try cache.appendSlot(allocator, id_queued, .{
        .inflight = .{ .queued_decode = .{} },
    });
    _ = try cache.appendSlot(allocator, id_uploading, .{
        .inflight = .{ .uploading = .{} },
    });

    const ticket = cache.allocJob().?;
    _ = try cache.appendSlot(allocator, id_decoding, .{
        .inflight = .{
            .decoding = .{ .ticket = ticket },
        },
    });

    try std.testing.expect(!cache.validateJobEpoch(0, 0));
    try std.testing.expect(!cache.validateJobEpoch(0, 1));
    try std.testing.expect(!cache.validateJobEpoch(1, 0));
    try std.testing.expect(!cache.validateJobEpoch(1, 1));
    try std.testing.expect(!cache.validateJobEpoch(2, 0));
    try std.testing.expect(!cache.validateJobEpoch(2, 1));
    try std.testing.expect(cache.validateJobEpoch(3, ticket.epoch));
    try std.testing.expect(!cache.validateJobEpoch(3, ticket.epoch + 1));
    try std.testing.expect(!cache.validateJobEpoch(99, ticket.epoch));
}

test "CacheEntry - updateFullDims and monotonic probed metadata integration" {
    var entry: CacheEntry = .{};
    try std.testing.expectEqual(
        @as(?PhysicalDims, null),
        entry.metadata.full_dims,
    );

    // Initial update sets full_dims
    entry.updateFullDims(.{ .w = 1616.0, .h = 1080.0 });
    try std.testing.expectEqual(
        PhysicalDims{ .w = 1616.0, .h = 1080.0 },
        entry.metadata.full_dims.?,
    );

    // Probing smaller preview does not overwrite larger full_dims
    entry.applyProbedMetadata(
        PhysicalDims.initPositive(800.0, 600.0),
        .rotate_90,
        .none,
    );
    try std.testing.expectEqual(
        PhysicalDims{ .w = 1616.0, .h = 1080.0 },
        entry.metadata.full_dims.?,
    );
    try std.testing.expectEqual(
        Orientation.rotate_90,
        entry.metadata.orientation,
    );

    // Probing larger dimensions upgrades monotonically
    entry.applyProbedMetadata(
        PhysicalDims.initPositive(6000.0, 4000.0),
        .normal,
        RawMetadata.init(6000.0, 4000.0),
    );
    try std.testing.expectEqual(
        PhysicalDims{ .w = 6000.0, .h = 4000.0 },
        entry.metadata.full_dims.?,
    );
    // Preserves non-normal orientation when candidate is .normal
    try std.testing.expectEqual(
        Orientation.rotate_90,
        entry.metadata.orientation,
    );
    try std.testing.expect(entry.metadata.raw_metadata.isRaw());
}

test "CacheEntry - getAuthoritativeDims priority resolution" {
    var entry: CacheEntry = .{};

    // 0. Empty entry -> 0x0
    try std.testing.expectEqual(
        PhysicalDims{ .w = 0.0, .h = 0.0 },
        entry.getAuthoritativeDims(),
    );

    // 1. Thumbnail dimensions
    entry.resident.thumbnail = .{
        .unloaded = .{ .w = 160.0, .h = 120.0 },
    };
    try std.testing.expectEqual(
        PhysicalDims{ .w = 160.0, .h = 120.0 },
        entry.getAuthoritativeDims(),
    );

    // 2. Resident asset takes priority over thumbnail
    const surf = sdl.Surface.create(1, 1, sdl.PixelFormat.rgba32) orelse
        return error.SurfaceFailed;
    defer surf.destroy();
    entry.resident.asset = .{
        .loaded_cpu = .{
            .cpu = .{
                .surface = surf,
                .w = 1920.0,
                .h = 1080.0,
                .size_bytes = 1000,
            },
        },
    };
    try std.testing.expectEqual(
        PhysicalDims{ .w = 1920.0, .h = 1080.0 },
        entry.getAuthoritativeDims(),
    );

    // 3. full_dims takes priority over resident asset
    entry.metadata.full_dims = .{ .w = 4000.0, .h = 3000.0 };
    try std.testing.expectEqual(
        PhysicalDims{ .w = 4000.0, .h = 3000.0 },
        entry.getAuthoritativeDims(),
    );

    // 4. raw_metadata sensor dims takes highest priority if larger
    entry.metadata.raw_metadata = RawMetadata.init(6000.0, 4000.0);
    try std.testing.expectEqual(
        PhysicalDims{ .w = 6000.0, .h = 4000.0 },
        entry.getAuthoritativeDims(),
    );
}

test "CacheResident - deinit destroys loaded_cpu and staged_cpu surfaces" {
    const surf = sdl.Surface.create(1, 1, sdl.PixelFormat.rgba32) orelse
        return error.SurfaceFailed;
    const thumb_surf = sdl.Surface.create(1, 1, sdl.PixelFormat.rgba32) orelse {
        surf.destroy();
        return error.SurfaceFailed;
    };
    var cpu_resident: CacheResident = .{
        .thumbnail = .{ .staged_cpu = .{ .surface = thumb_surf } },
        .asset = .{
            .loaded_cpu = .{
                .cpu = .{
                    .surface = surf,
                    .w = 1.0,
                    .h = 1.0,
                    .size_bytes = 4,
                },
            },
        },
    };
    cpu_resident.deinit(null);
    try std.testing.expectEqual(ThumbnailState.none, cpu_resident.thumbnail);
    try std.testing.expectEqual(ResidentAsset.none, cpu_resident.asset);
}

test "CacheResident - deinit releases both thumbnail and primary GPU textures" {
    const test_gpu = try TestGpu.init();
    defer test_gpu.deinit();

    var resident = (try test_gpu.createLoadedEntry(
        .{ .w = 1920.0, .h = 1080.0 },
        .{ .w = 160.0, .h = 120.0 },
        1920 * 1080 * 4,
    )).resident;
    resident.deinit(test_gpu.dev);
    try std.testing.expectEqual(ThumbnailState.none, resident.thumbnail);
    try std.testing.expectEqual(ResidentAsset.none, resident.asset);
}

test "ImageCache - promoting_gpu and staged_cpu readiness and deinit" {
    const test_gpu = try TestGpu.init();
    defer test_gpu.deinit();

    const allocator = std.testing.allocator;
    var cache: ImageCache = .{};
    defer cache.deinit(allocator, test_gpu.dev);

    const MockNav = struct {
        const Self = @This();
        fn posOfId(_: Self, id: MediaId) ?usize {
            if (!id.isValid()) return null;
            return id.toU32() - 1;
        }
        fn getIdAt(_: Self, idx: usize) ?MediaId {
            return MediaId.fromU32(@intCast(idx + 1));
        }
    };
    const mock_nav: MockNav = .{};
    const n1 = VisibleNeighbors.fromRawIndex(0, 1);

    const id0 = MediaId.fromU32(1);
    const key0 = try test_gpu.appendLoadedSlot(
        &cache,
        allocator,
        id0,
        .{ .w = 100.0, .h = 100.0 },
        .{ .w = 0.0, .h = 0.0 },
        100 * 100 * 4,
    );
    const active_gpu = cache.get(key0).?.resident.asset.activeGpu() orelse
        return error.TestUnexpectedResult;
    try std.testing.expect(!cache.hasPendingCpuUploads(true));
    try std.testing.expect(!cache.hasUnreadyPrefetchSlots(mock_nav, n1, true));

    // Staged .promoting_gpu marks cache as having pending GPU uploads
    const upload_surf = sdl.Surface.create(8, 8, sdl.PixelFormat.rgba32) orelse
        return error.SurfaceFailed;
    cache.get(key0).?.resident.asset = .{
        .promoting_gpu = .{
            .active = active_gpu,
            .staged = .{
                .cpu = .{
                    .surface = upload_surf,
                    .w = 8.0,
                    .h = 8.0,
                    .size_bytes = 256,
                },
            },
        },
    };
    try std.testing.expect(cache.hasPendingCpuUploads(true));
    try std.testing.expect(!cache.hasPendingCpuUploads(false));
    try std.testing.expect(cache.hasUnreadyPrefetchSlots(mock_nav, n1, true));

    // Replacing .promoting_gpu with a fresh .loaded_gpu releases both the old
    // texture and staged CPU surface; staging a thumbnail re-marks pending.
    const next_tex = try test_gpu.createTexture();
    const next_gpu: GpuTextureComponent = .{
        .gpu_texture = next_tex,
        .upload_id = .none,
        .w = 100.0,
        .h = 100.0,
        .size_bytes = 100 * 100 * 4,
        .ingest = .{ .memory_size_bytes = 100 * 100 * 4 },
    };
    cache.setResidentAsset(key0, .{ .loaded_gpu = next_gpu }, test_gpu.dev);
    const thumb_surf = sdl.Surface.create(4, 4, sdl.PixelFormat.rgba32) orelse
        return error.SurfaceFailed;
    cache.get(key0).?.resident.thumbnail = .{
        .staged_cpu = .{
            .surface = thumb_surf,
            .dct_snapped = true,
        },
    };
    try std.testing.expect(cache.hasPendingCpuUploads(true));
    try std.testing.expect(cache.hasUnreadyPrefetchSlots(mock_nav, n1, true));

    // Re-staging .promoting_gpu and clearing cache releases texture + surfaces
    const promo_surf = sdl.Surface.create(16, 16, sdl.PixelFormat.rgba32) orelse
        return error.SurfaceFailed;
    cache.get(key0).?.resident.asset = .{
        .promoting_gpu = .{
            .active = next_gpu,
            .staged = .{
                .cpu = .{
                    .surface = promo_surf,
                    .w = 16.0,
                    .h = 16.0,
                    .size_bytes = 1024,
                },
            },
        },
    };
    cache.clear(test_gpu.dev);
    try std.testing.expect(!cache.hasPendingCpuUploads(true));

    // Failed slot with stranded staged_cpu must not report pending/unready
    {
        const fail_thumb =
            sdl.Surface.create(4, 4, sdl.PixelFormat.rgba32) orelse
            return error.SurfaceFailed;
        errdefer fail_thumb.destroy();
        _ = try cache.appendSlot(allocator, id0, .{
            .resident = .{
                .asset = .failed,
                .thumbnail = .{ .staged_cpu = .{ .surface = fail_thumb } },
            },
        });
    }
    try std.testing.expect(!cache.hasPendingCpuUploads(true));
    try std.testing.expect(!cache.hasUnreadyPrefetchSlots(mock_nav, n1, true));
}

test "ImageCache resets current_image_cache_hit across lifecycle methods" {
    const allocator = std.testing.allocator;
    var cache: ImageCache = .{};
    try std.testing.expect(!cache.current_image_cache_hit);

    cache.current_image_cache_hit = true;
    _ = cache.advanceGeneration();
    try std.testing.expect(!cache.current_image_cache_hit);

    cache.current_image_cache_hit = true;
    cache.clear(null);
    try std.testing.expect(!cache.current_image_cache_hit);

    cache.current_image_cache_hit = true;
    cache.deinit(allocator, null);
    try std.testing.expect(!cache.current_image_cache_hit);
}

test "CacheEntry.computeThumbnailUvRect handles pre-oriented cached thumbs" {
    const entry: CacheEntry = .{
        .metadata = .{
            .full_dims = .{ .w = 6000.0, .h = 4000.0 },
            .orientation = .rotate_90,
        },
    };
    const auth = entry.getAuthoritativeDims();

    // 3:2 full image in 4:3 embedded thumb gets letterbox UV crop; not swapped
    const embedded_uv = entry.computeThumbnailUvRect(
        .{
            .w = 160.0,
            .h = 120.0,
            .source = .embedded_header,
            .dct_snapped = true,
        },
        auth,
        90.0,
    );
    try std.testing.expectEqual(@as(f32, 1.0), embedded_uv.alpha);
    try std.testing.expectEqual(@as(f32, 90.0), embedded_uv.rotation_angle);
    try std.testing.expectEqual(@as(f32, 6000.0), embedded_uv.source_dims.?.w);
    try std.testing.expectEqual(@as(f32, 4000.0), embedded_uv.source_dims.?.h);
    try std.testing.expectApproxEqAbs(
        @as(f32, 8.0 / 120.0),
        embedded_uv.v_min,
        0.001,
    );

    // Pre-oriented cached thumb swaps ref_full (4000x6000) -> no crop, 0 deg
    const cached_uv = entry.computeThumbnailUvRect(
        .{ .w = 170.0, .h = 256.0, .source = .freedesktop_cache },
        auth,
        90.0,
    );
    try std.testing.expectEqual(@as(f32, 1.0), cached_uv.alpha);
    try std.testing.expectEqual(@as(f32, 0.0), cached_uv.rotation_angle);
    try std.testing.expectEqual(@as(f32, 4000.0), cached_uv.source_dims.?.w);
    try std.testing.expectEqual(@as(f32, 6000.0), cached_uv.source_dims.?.h);
    try std.testing.expectEqual(@as(f32, 0.0), cached_uv.u_min);
    try std.testing.expectEqual(@as(f32, 1.0), cached_uv.u_max);
    try std.testing.expectEqual(@as(f32, 0.0), cached_uv.v_min);
    try std.testing.expectEqual(@as(f32, 1.0), cached_uv.v_max);

    // Negative rotation difference wraps cleanly via Euclidean @mod
    const wrapped_uv = entry.computeThumbnailUvRect(
        .{ .w = 170.0, .h = 256.0, .source = .freedesktop_cache },
        auth,
        0.0,
    );
    try std.testing.expectEqual(@as(f32, 270.0), wrapped_uv.rotation_angle);

    // 180-deg pre-oriented thumb compensates angle without swapping dims
    const entry_180: CacheEntry = .{
        .metadata = .{
            .full_dims = .{ .w = 6000.0, .h = 4000.0 },
            .orientation = .rotate_180,
        },
    };
    const uv_180 = entry_180.computeThumbnailUvRect(
        .{ .w = 256.0, .h = 170.0, .source = .freedesktop_cache },
        .{ .w = 6000.0, .h = 4000.0 },
        180.0,
    );
    try std.testing.expectEqual(@as(f32, 0.0), uv_180.rotation_angle);
    try std.testing.expectEqual(@as(f32, 6000.0), uv_180.source_dims.?.w);
    try std.testing.expectEqual(@as(f32, 4000.0), uv_180.source_dims.?.h);

    // Missing full_dims yields uncropped 0..1 UVs while still swapping auth
    const entry_no_full: CacheEntry = .{
        .metadata = .{ .orientation = .rotate_270 },
    };
    const uv_no_full = entry_no_full.computeThumbnailUvRect(
        .{ .w = 170.0, .h = 256.0, .source = .freedesktop_cache },
        .{ .w = 6000.0, .h = 4000.0 },
        0.0,
    );
    try std.testing.expectEqual(@as(f32, 90.0), uv_no_full.rotation_angle);
    try std.testing.expectEqual(@as(f32, 4000.0), uv_no_full.source_dims.?.w);
    try std.testing.expectEqual(@as(f32, 6000.0), uv_no_full.source_dims.?.h);
    try std.testing.expectEqual(@as(f32, 0.0), uv_no_full.u_min);
    try std.testing.expectEqual(@as(f32, 1.0), uv_no_full.v_max);
}

test "ResidentAsset accessors for none, failed, and loaded_cpu" {
    const none_asset: ResidentAsset = .none;
    try std.testing.expectEqual(
        ResidentAsset.DisplayView.none,
        none_asset.displayView(),
    );
    try std.testing.expect(none_asset.activeGpu() == null);
    try std.testing.expect(none_asset.diskSizeBytes() == null);
    try std.testing.expect(none_asset.decodeTelemetry() == null);

    const failed_asset: ResidentAsset = .failed;
    try std.testing.expectEqual(
        ResidentAsset.DisplayView.failed,
        failed_asset.displayView(),
    );
    try std.testing.expect(failed_asset.activeGpu() == null);
    try std.testing.expect(failed_asset.diskSizeBytes() == null);
    try std.testing.expect(failed_asset.decodeTelemetry() == null);

    const surf = sdl.Surface.create(2, 2, sdl.PixelFormat.rgba32) orelse
        return error.OutOfMemory;
    defer surf.destroy();
    const cpu_decode: DecodeTelemetry = .{
        .read_time_ms = 1.5,
        .decode_time_ms = 2.5,
    };
    const cpu_asset: ResidentAsset = .{
        .loaded_cpu = .{
            .cpu = .{
                .surface = surf,
                .w = 2.0,
                .h = 2.0,
                .size_bytes = 1234,
                .decode = cpu_decode,
            },
        },
    };
    switch (cpu_asset.displayView()) {
        .cpu => |c| try std.testing.expectEqual(
            @as(u64, 1234),
            c.cpu.size_bytes,
        ),
        .none, .gpu, .failed => return error.TestUnexpectedResult,
    }
    try std.testing.expect(cpu_asset.activeGpu() == null);
    try std.testing.expectEqual(@as(?u64, 1234), cpu_asset.diskSizeBytes());
    try std.testing.expectEqual(
        @as(?DecodeTelemetry, cpu_decode),
        cpu_asset.decodeTelemetry(),
    );
}

test "ResidentAsset accessors for loaded_gpu and promoting_gpu" {
    const test_gpu = try TestGpu.init();
    defer test_gpu.deinit();

    const tex = try test_gpu.createTexture();
    defer test_gpu.dev.releaseTexture(tex);

    const surf = sdl.Surface.create(2, 2, sdl.PixelFormat.rgba32) orelse
        return error.SurfaceFailed;
    defer surf.destroy();

    const gpu_decode: DecodeTelemetry = .{
        .read_time_ms = 3.0,
        .decode_time_ms = 4.0,
    };
    const gpu_comp: GpuTextureComponent = .{
        .gpu_texture = tex,
        .upload_id = .none,
        .w = 100.0,
        .h = 50.0,
        .size_bytes = 5678,
        .decode = gpu_decode,
        .ingest = .{ .upload_time_ms = 0.75, .memory_size_bytes = 20000 },
    };
    const gpu_asset: ResidentAsset = .{ .loaded_gpu = gpu_comp };
    switch (gpu_asset.displayView()) {
        .gpu => |g| try std.testing.expectEqual(tex.ptr, g.gpu_texture.ptr),
        .none, .cpu, .failed => return error.TestUnexpectedResult,
    }
    const active_from_gpu = gpu_asset.activeGpu() orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(tex.ptr, active_from_gpu.gpu_texture.ptr);
    try std.testing.expectEqual(@as(?u64, 5678), gpu_asset.diskSizeBytes());
    try std.testing.expectEqual(
        @as(?DecodeTelemetry, gpu_decode),
        gpu_asset.decodeTelemetry(),
    );

    const promo_asset: ResidentAsset = .{
        .promoting_gpu = .{
            .active = gpu_comp,
            .staged = .{
                .cpu = .{
                    .surface = surf,
                    .w = 2.0,
                    .h = 2.0,
                    .size_bytes = 9999,
                    .decode = .{ .read_time_ms = 9.0, .decode_time_ms = 8.0 },
                },
            },
        },
    };
    switch (promo_asset.displayView()) {
        .gpu => |g| try std.testing.expectEqual(@as(u64, 5678), g.size_bytes),
        .none, .cpu, .failed => return error.TestUnexpectedResult,
    }
    const active_from_promo = promo_asset.activeGpu() orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(tex.ptr, active_from_promo.gpu_texture.ptr);
    try std.testing.expectEqual(@as(?u64, 5678), promo_asset.diskSizeBytes());
    try std.testing.expectEqual(
        @as(?DecodeTelemetry, gpu_decode),
        promo_asset.decodeTelemetry(),
    );
}

test "CacheEntry.isThumbnailOnlyLoading distinguishes placeholder vs full" {
    const surf = sdl.Surface.create(1, 1, sdl.PixelFormat.rgba32) orelse
        return error.SurfaceFailed;
    defer surf.destroy();

    const full_entry: CacheEntry = .{
        .resident = .{
            .asset = .{
                .loaded_cpu = .{
                    .cpu = .{
                        .surface = surf,
                        .w = 1200,
                        .h = 900,
                        .size_bytes = 1000,
                    },
                },
            },
        },
        .metadata = .{ .full_dims = .{ .w = 1200, .h = 900 } },
    };
    try std.testing.expect(!full_entry.isThumbnailOnlyLoading());

    const thumb_only: CacheEntry = .{
        .resident = .{
            .thumbnail = .{
                .unloaded = .{ .w = 160, .h = 120 },
            },
        },
    };
    try std.testing.expect(thumb_only.isThumbnailOnlyLoading());

    const thumb_with_sensor: CacheEntry = .{
        .resident = .{
            .thumbnail = .{
                .unloaded = .{ .w = 160, .h = 120 },
            },
        },
        .metadata = .{
            .raw_metadata = RawMetadata.fromDims(.{ .w = 6000.0, .h = 4000.0 }),
        },
    };
    try std.testing.expect(!thumb_with_sensor.isThumbnailOnlyLoading());
}

test "CacheEntry.computeThumbnailUvRect uses raw sensor_dims fallback" {
    // 3:2 RAW sensor (6000x4000) with 4:3 letterboxed EXIF thumbnail (160x120)
    const entry: CacheEntry = .{
        .metadata = .{
            .raw_metadata = RawMetadata.fromDims(.{ .w = 6000.0, .h = 4000.0 }),
        },
    };
    const info: ThumbnailInfo = .{
        .w = 160.0,
        .h = 120.0,
        .source = .embedded_header,
    };
    const uv = entry.computeThumbnailUvRect(
        info,
        entry.getAuthoritativeDims(),
        0.0,
    );
    // 4:3 -> 3:2 crops top and bottom bars (v_min > 0, v_max < 1)
    try std.testing.expect(uv.v_min > 0.05);
    try std.testing.expect(uv.v_max < 0.95);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), uv.u_min, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), uv.u_max, 0.001);
}

test "convertAndScaleSurface converts formats and caps dims at 16384px" {
    const io = std.testing.io;

    // 1. Null input returns null with zero conversion time.
    const empty = convertAndScaleSurface(
        io,
        null,
        sdl.PixelFormat.rgba32,
        false,
    );
    try std.testing.expect(empty.surface == null);
    try std.testing.expectEqual(@as(f64, 0.0), empty.conversion_time_ms);

    // 2. CPU mode converts RGB24 to requested RGBA32 preserving RGB values.
    const rgb_cpu = sdl.Surface.create(4, 2, sdl.PixelFormat.rgb24) orelse
        return error.SurfaceFailed;
    const cpu_px = rgb_cpu.pixels();
    cpu_px[0] = 10;
    cpu_px[1] = 20;
    cpu_px[2] = 30;
    const conv_cpu = convertAndScaleSurface(
        io,
        rgb_cpu,
        sdl.PixelFormat.rgba32,
        false,
    );
    const out_cpu = conv_cpu.surface orelse return error.SurfaceFailed;
    defer out_cpu.destroy();
    try std.testing.expectEqual(sdl.PixelFormat.rgba32, out_cpu.format());
    try std.testing.expectEqualSlices(
        u8,
        &[_]u8{ 10, 20, 30, 255 },
        out_cpu.pixels()[0..4],
    );

    // 3. GPU mode preserves RGB24 for compute unpack without CPU conversion.
    const rgb_gpu = sdl.Surface.create(4, 2, sdl.PixelFormat.rgb24) orelse
        return error.SurfaceFailed;
    const conv_gpu = convertAndScaleSurface(
        io,
        rgb_gpu,
        sdl.PixelFormat.rgba32,
        true,
    );
    const out_gpu = conv_gpu.surface orelse return error.SurfaceFailed;
    defer out_gpu.destroy();
    try std.testing.expectEqual(sdl.PixelFormat.rgb24, out_gpu.format());

    // 4. 9504px (>8K, <=16384) passes through unscaled for full 1:1 previews.
    const raw60mp = sdl.Surface.create(9504, 1, sdl.PixelFormat.rgb24) orelse
        return error.SurfaceFailed;
    const raw60mp_res = convertAndScaleSurface(
        io,
        raw60mp,
        sdl.PixelFormat.rgba32,
        true,
    );
    const out_60mp = raw60mp_res.surface orelse return error.SurfaceFailed;
    defer out_60mp.destroy();
    try std.testing.expectEqual(@as(i32, 9504), out_60mp.w());
    try std.testing.expectEqual(@as(i32, 1), out_60mp.h());

    // 5. Oversized landscape (> 16384) and portrait (> 16384) surfaces cap.
    const wide = sdl.Surface.create(17000, 1, sdl.PixelFormat.rgba32) orelse
        return error.SurfaceFailed;
    const wide_res = convertAndScaleSurface(
        io,
        wide,
        sdl.PixelFormat.rgba32,
        true,
    );
    const out_wide = wide_res.surface orelse return error.SurfaceFailed;
    defer out_wide.destroy();
    try std.testing.expectEqual(@as(i32, 16384), out_wide.w());
    try std.testing.expectEqual(@as(i32, 1), out_wide.h());

    const tall = sdl.Surface.create(1, 17000, sdl.PixelFormat.rgba32) orelse
        return error.SurfaceFailed;
    const tall_res = convertAndScaleSurface(
        io,
        tall,
        sdl.PixelFormat.rgba32,
        true,
    );
    const out_tall = tall_res.surface orelse return error.SurfaceFailed;
    defer out_tall.destroy();
    try std.testing.expectEqual(@as(i32, 1), out_tall.w());
    try std.testing.expectEqual(@as(i32, 16384), out_tall.h());
}

test "ThumbnailState transitions across all mutators cleanly" {
    const info: ThumbnailInfo = .{
        .w = 160.0,
        .h = 120.0,
        .dct_snapped = true,
        .source = .freedesktop_cache,
    };

    // 1. markNotAvailableIfUnresolved: .none/.pending -> .not_available,
    // preserves .unloaded and .staged_cpu.
    var st_none: ThumbnailState = .none;
    st_none.markNotAvailableIfUnresolved();
    try std.testing.expectEqual(ThumbnailState.not_available, st_none);

    var st_pend: ThumbnailState = .pending;
    st_pend.markNotAvailableIfUnresolved();
    try std.testing.expectEqual(ThumbnailState.not_available, st_pend);

    var st_unloaded: ThumbnailState = .{ .unloaded = info };
    st_unloaded.markNotAvailableIfUnresolved();
    try std.testing.expectEqual(info, st_unloaded.getInfo().?);

    const s0 = sdl.Surface.create(4, 4, sdl.PixelFormat.rgba32) orelse
        return error.SurfaceFailed;
    var st_staged0: ThumbnailState = .{ .staged_cpu = .{ .surface = s0 } };
    defer st_staged0.deinit(null);
    st_staged0.markNotAvailableIfUnresolved();
    try std.testing.expect(st_staged0.isStagedCpu());

    // 2. markNotAvailableOnMiss transitions .unloaded -> .not_available too.
    st_unloaded.markNotAvailableOnMiss();
    try std.testing.expectEqual(ThumbnailState.not_available, st_unloaded);

    // 3. recordSupersededInfo destroys .staged_cpu and stores .unloaded info.
    const s1 = sdl.Surface.create(8, 6, sdl.PixelFormat.rgba32) orelse
        return error.SurfaceFailed;
    var st_staged: ThumbnailState = .{ .staged_cpu = .{ .surface = s1 } };
    defer st_staged.deinit(null);
    try std.testing.expect(st_staged.isStagedCpu());
    st_staged.recordSupersededInfo(info);
    try std.testing.expect(!st_staged.isStagedCpu());
    try std.testing.expectEqual(info, st_staged.getInfo().?);

    // 4. unloadSuperseded converts .staged_cpu -> .unloaded preserving dims
    // and respects mark_unresolved_unavailable on .none/.pending.
    const s2 = sdl.Surface.create(12, 9, sdl.PixelFormat.rgba32) orelse
        return error.SurfaceFailed;
    var st_staged2: ThumbnailState = .{
        .staged_cpu = .{
            .surface = s2,
            .dct_snapped = true,
            .source = .freedesktop_cache,
        },
    };
    defer st_staged2.deinit(null);
    st_staged2.unloadSuperseded(false);
    const u_info = st_staged2.getInfo() orelse return error.TestUnexpectedNull;
    try std.testing.expectEqual(@as(f32, 12.0), u_info.w);
    try std.testing.expectEqual(@as(f32, 9.0), u_info.h);
    try std.testing.expect(u_info.dct_snapped);

    var st_p2: ThumbnailState = .pending;
    st_p2.unloadSuperseded(false);
    try std.testing.expectEqual(ThumbnailState.pending, st_p2);
    st_p2.unloadSuperseded(true);
    try std.testing.expectEqual(ThumbnailState.not_available, st_p2);

    // 5. discardStagedAndMarkUnavailable destroys .staged_cpu -> .not_available
    const s3 = sdl.Surface.create(4, 4, sdl.PixelFormat.rgba32) orelse
        return error.SurfaceFailed;
    var st_staged3: ThumbnailState = .{ .staged_cpu = .{ .surface = s3 } };
    defer st_staged3.deinit(null);
    st_staged3.discardStagedAndMarkUnavailable();
    try std.testing.expectEqual(ThumbnailState.not_available, st_staged3);
}

test "detectThumbnailDctPadding handles pillarbox bars and dark images" {
    // 160x120 4:3 thumbnail for 2:3 portrait full image (4000x6000):
    // active width = 120 * (2/3) = 80px -> 40px black bars on left/right
    // (cols 0..39 and 120..159), exact 8px DCT block multiple.
    const surf = sdl.Surface.create(160, 120, sdl.PixelFormat.rgb24) orelse
        return error.SurfaceFailed;
    defer surf.destroy();
    const pitch: usize = @intCast(surf.pitch());
    const px = surf.pixels();

    // 1. All-black portrait must NOT trigger false-positive pillarbox snap.
    @memset(px[0 .. pitch * 120], 0);
    try std.testing.expect(!detectThumbnailDctPadding(surf, 4000.0, 6000.0));

    // 2. Bright interior [40..120) with black [0..40) and [120..160) -> true.
    for (0..120) |y| {
        for (40..120) |x| {
            const off = y * pitch + x * 3;
            px[off + 0] = 200;
            px[off + 1] = 180;
            px[off + 2] = 160;
        }
    }
    try std.testing.expect(detectThumbnailDctPadding(surf, 4000.0, 6000.0));

    // 3. Non-black pixel on col 39 (inside padding bar) rejects snap.
    px[60 * pitch + 39 * 3] = 100;
    try std.testing.expect(!detectThumbnailDctPadding(surf, 4000.0, 6000.0));
}

test "ImageCache.nextUploadId wraps past zero and getMaxPrefetchDist resets" {
    var cache: ImageCache = .{};
    const first = cache.nextUploadId();
    const second = cache.nextUploadId();
    try std.testing.expect(first != .none);
    try std.testing.expect(second != .none);
    try std.testing.expect(first != second);

    cache.next_texture_upload_id = std.math.maxInt(u64);
    const max_id = cache.nextUploadId();
    const wrapped_id = cache.nextUploadId();
    try std.testing.expectEqual(
        @as(u64, std.math.maxInt(u64)),
        @backingInt(max_id),
    );
    try std.testing.expectEqual(@as(u64, 1), @backingInt(wrapped_id));
    try std.testing.expect(wrapped_id != .none);

    const n0 = VisibleNeighbors.fromRawIndex(0, 10);
    const n1 = VisibleNeighbors.fromRawIndex(1, 10);
    try std.testing.expectEqual(@as(usize, 2), cache.getMaxPrefetchDist(n0));
    cache.vram_cap = .{ .neighbors = n0, .max_prefetch_dist = 1 };
    try std.testing.expectEqual(@as(usize, 1), cache.getMaxPrefetchDist(n0));
    try std.testing.expectEqual(@as(usize, 2), cache.getMaxPrefetchDist(n1));
}
