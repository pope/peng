//! GPU Pipeline Module
//! Provides pure-Zig GPU pipeline components, texture upload helpers, and
//! persistent staging buffers for host-to-device transfers.
//! INVARIANT: Code in `src/gpu/` MUST NOT depend on `src/ui/` or `src/app/`
//! (zero imports of UI layout/renderer, AppState, or systems).

/// 2D vertex generation, color packing, and rounded rectangle tessellation.
pub const geometry = @import("geometry.zig");

/// Lazy UI/font atlas creation, font-size pages, and glyph raster uploads.
pub const glyph_upload = @import("glyph_upload.zig");

/// SDL GPU device lifecycle, pipeline creation, and offscreen render targets.
pub const graphics = @import("graphics.zig");

/// GPU render pass execution and frame target submission lifecycle.
pub const pass = @import("pass.zig");

/// GPU offscreen texture readback and compute post-processing (PNG filter,
/// Sixel Bayer quantization).
pub const readback = @import("readback.zig");

/// Image viewer vertex emission and viewport batch commands.
pub const render_image = @import("render_image.zig");

/// Hash-based glyph and text texture caching with LRU eviction.
pub const text_cache = @import("text_cache.zig");

/// Headless GPU test fixture (gated by `builtin.is_test`).
pub const testing = @import("test_gpu.zig");

/// Pass 1 translator from pure-Zig `state.draw_list` commands to
/// `RenderPacket` batches and vertices.
pub const ui_packet = @import("ui_packet.zig");

/// Submodule handling texture staging, compute unpack, and GPU uploads.
pub const upload = @import("upload.zig");

/// Opaque GPU device handle.
pub const Device = graphics.Device;

/// Opaque GPU texture handle.
pub const Texture = graphics.Texture;

/// Opaque GPU compute pipeline handle.
pub const ComputePipeline = graphics.ComputePipeline;

/// Options for creating a GPU device.
pub const DeviceOptions = graphics.DeviceOptions;

/// Result payload containing the created GPU texture, dimensions, and
/// ingestion telemetry.
pub const GpuUploadResult = upload.GpuUploadResult;

/// Non-null GPU texture handle passed across module boundaries without
/// exposing `sdl` types to pure presentation modules.
pub const TextureRef = render_image.TextureRef;

/// Reusable GPU staging buffers for texture uploads, retaining buffers up to
/// 96 MiB warm across frames and decaying oversized buffers after 30s idle.
pub const UploadStagingBuffer = upload.UploadStagingBuffer;

/// Uploads a CPU surface into an SDL GPU texture with automatic mipmap pyramid
/// generation, using an optional compute pipeline for fast RGB24/BGR24 unpack
/// and optional staging buffer reuse.
pub const uploadSurfaceToGpu = upload.uploadSurfaceToGpu;

/// Ownership contract for the source `decode.CpuSurface` during async staging.
pub const SurfaceOwnership = upload.SurfaceOwnership;

/// Pure-CPU staging copy job executed on a background worker thread.
pub const StagedTransferJob = upload.StagedTransferJob;

/// Main-thread GPU state retained while a background worker populates the
/// mapped staging transfer buffer.
pub const PreparedGpuUpload = upload.PreparedGpuUpload;

/// Paired main-thread GPU state and pure-CPU worker copy job.
pub const BeginAsyncUploadResult = upload.BeginAsyncUploadResult;

/// Begins a 2-phase async GPU texture upload on the main thread.
pub const beginAsyncUpload = upload.beginAsyncUpload;

/// Completes a 2-phase async GPU texture upload on the main thread.
pub const finishAsyncUpload = upload.finishAsyncUpload;

/// Cancels an in-flight async GPU texture upload after worker join.
pub const cancelAsyncUpload = upload.cancelAsyncUpload;

test {
    _ = geometry;
    _ = glyph_upload;
    _ = graphics;
    _ = pass;
    _ = readback;
    _ = render_image;
    _ = text_cache;
    _ = ui_packet;
    _ = upload;
}
