//! Internal headless GPU test fixture for `app` unit tests.

const cache = @import("cache");
const geom = @import("geom");
const gpu = @import("gpu");
const sdl = @import("sdl");
const std = @import("std");
const vfs = @import("vfs");

const CacheEntry = cache.CacheEntry;
const GpuTextureComponent = cache.GpuTextureComponent;
const ImageCache = cache.ImageCache;
const ImageCacheKey = cache.ImageCacheKey;
const MediaId = vfs.MediaId;
const PhysicalDims = geom.PhysicalDims;
const PositiveDimsU32 = geom.PositiveDimsU32;
const ThumbnailState = cache.ThumbnailState;

/// Headless SDL3 + GPU device fixture for `app` unit tests requiring real
/// `sdl.gpu.Texture` handles without forging pointers.
pub const TestGpu = struct {
    dev: sdl.gpu.Device,

    /// Initializes headless SDL core and creates a real GPU device, returning
    /// `error.SkipZigTest` when no GPU backend is available (e.g. `dummy`).
    pub fn init() !TestGpu {
        gpu.graphics.initSdlCore(true) catch return error.SkipZigTest;
        errdefer gpu.graphics.quitSdlCore();

        const dev = gpu.graphics.createGpuDevice(false) catch
            return error.SkipZigTest;
        return .{ .dev = dev.toSdl() };
    }

    /// Destroys the GPU device and shuts down headless SDL core.
    pub fn deinit(self: TestGpu) void {
        self.dev.destroy();
        gpu.graphics.quitSdlCore();
    }

    /// Allocates a real 1x1 sampler GPU texture on this device.
    pub fn createTexture(self: TestGpu) !sdl.gpu.Texture {
        return self.dev.createTexture(&.{
            .width = 1,
            .height = 1,
        }) orelse error.TextureCreationFailed;
    }

    /// Creates a real GPU-resident `GpuTextureComponent` with a freshly
    /// allocated 1x1 GPU texture and the specified logical metadata dimensions.
    pub fn createGpuComponent(
        self: TestGpu,
        dims: PhysicalDims,
        memory_size_bytes: usize,
    ) !GpuTextureComponent {
        const tex = try self.createTexture();
        return .{
            .gpu_texture = tex,
            .upload_id = .none,
            .w = dims.w,
            .h = dims.h,
            .size_bytes = 1000,
            .ingest = .{ .memory_size_bytes = memory_size_bytes },
        };
    }

    fn createLoadedEntry(
        self: TestGpu,
        full_dims: PhysicalDims,
        thumb_dims: PhysicalDims,
    ) !CacheEntry {
        const pos: PositiveDimsU32 = full_dims.toPositiveU32() orelse
            .{ .w = 1, .h = 1 };
        return self.createLoadedEntryWithVram(
            full_dims,
            thumb_dims,
            @as(usize, pos.w) * @as(usize, pos.h) * 4,
        );
    }

    fn createLoadedEntryWithVram(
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
                        .size_bytes = 1000,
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

    /// Appends a freshly allocated GPU-resident slot to `cache_inst`, releasing
    /// the textures on allocation failure.
    pub fn appendLoadedSlot(
        self: TestGpu,
        cache_inst: *ImageCache,
        allocator: std.mem.Allocator,
        id: MediaId,
        full_dims: PhysicalDims,
        thumb_dims: PhysicalDims,
    ) !ImageCacheKey {
        var entry = try self.createLoadedEntry(full_dims, thumb_dims);
        errdefer entry.deinit(self.dev);
        return cache_inst.appendSlot(allocator, id, entry);
    }

    /// Appends a freshly allocated GPU-resident slot with an explicit reported
    /// VRAM byte size to `cache_inst`, releasing textures on failure.
    pub fn appendLoadedSlotWithVram(
        self: TestGpu,
        cache_inst: *ImageCache,
        allocator: std.mem.Allocator,
        id: MediaId,
        full_dims: PhysicalDims,
        memory_size_bytes: usize,
    ) !ImageCacheKey {
        var entry = try self.createLoadedEntryWithVram(
            full_dims,
            .{ .w = 0.0, .h = 0.0 },
            memory_size_bytes,
        );
        errdefer entry.deinit(self.dev);
        return cache_inst.appendSlot(allocator, id, entry);
    }
};
