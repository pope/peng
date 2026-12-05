//! GPU Offscreen Readback & Compute Post-Processing
//!
//! Downloads rendered offscreen textures (or pixel sub-rectangles) to CPU
//! memory, optionally running GPU compute shaders (`png_filter.comp` for PNG
//! Sub/Paeth row filtering + RGB24 packing, or `sixel_quant.comp` for Sixel
//! Bayer dithering + 15-bit RGB555 key packing) before GPU->CPU transfer.
//! INVARIANT: Code in `src/gpu/readback.zig` MUST NOT depend on `src/ui/`,
//! `src/core/`, or `src/app/`.

const geom = @import("geom");
const graphics = @import("graphics.zig");
const sdl = @import("sdl");
const std = @import("std");

const PositiveDimsU32 = geom.PositiveDimsU32;
const RenderResources = graphics.RenderResources;

/// Pixel sub-rectangle inside a rendered texture to read back from GPU memory.
pub const ReadbackRegion = struct {
    x: u32,
    y: u32,
    w: u32,
    h: u32,
};

/// PNG scanline filter type executed by `png_filter.comp.glsl`.
pub const PngFilterType = enum(u32) {
    sub = 1,
    paeth = 4,
};

/// Mapped CPU-readable view of GPU-filtered PNG scanlines borrowing the
/// caller's `sdl.gpu.TransferBuffer`. Call `deinit` to unmap before issuing
/// another readback on the same buffer or releasing it.
pub const FilteredPngReadback = struct {
    device: sdl.gpu.Device,
    transfer_buf: sdl.gpu.TransferBuffer,
    filtered: []u8,
    dims: PositiveDimsU32,
    opaque_rgb24: bool,

    /// Unmaps the underlying GPU download transfer buffer.
    pub fn deinit(self: FilteredPngReadback) void {
        self.device.unmapTransferBuffer(self.transfer_buf);
    }
};

/// Mapped CPU-readable view of tightly-packed GPU RGB24 pixels (`dims.w *
/// dims.h * 3` bytes, confirmed opaque) borrowing the caller's
/// `sdl.gpu.TransferBuffer`. Call `deinit` to unmap before issuing another
/// readback on the same buffer or releasing it.
pub const Rgb24Readback = struct {
    device: sdl.gpu.Device,
    transfer_buf: sdl.gpu.TransferBuffer,
    rgb_pixels: []u8,
    dims: PositiveDimsU32,

    /// Unmaps the underlying GPU download transfer buffer.
    pub fn deinit(self: Rgb24Readback) void {
        self.device.unmapTransferBuffer(self.transfer_buf);
    }
};

/// Result of `packRgb24OrDownloadRgba`: tightly-packed `.rgb24` when every
/// pixel in the readback region is opaque (`a == 255`), or `.rgba` fallback
/// when any transparent pixel is detected.
pub const PackedRgbOrRgba = union(enum) {
    rgb24: Rgb24Readback,
    rgba: MappedReadback,
};

/// Number of 15-bit RGB555 histogram bins (`2^15`) produced by
/// `sixel_quant.comp`.
pub const sixel_hist_bins: u32 = 32768;

/// Byte length of the little-endian `u32` RGB555 histogram (`128 KiB`).
pub const sixel_hist_bytes: u32 = sixel_hist_bins * @sizeOf(u32);

const sixel_hist_subsample_threshold: u32 = 65536;

/// Mapped CPU-readable view of GPU-quantized little-endian 15-bit RGB555
/// Bayer-dithered Sixel keys (`dims.w * dims.h * 2` bytes) and the companion
/// 32,768-bin little-endian `u32` histogram (`sixel_hist_bytes`) borrowing the
/// caller's `sdl.gpu.TransferBuffer`. Call `deinit` to unmap before issuing
/// another readback on the same buffer or releasing it.
pub const SixelKeysReadback = struct {
    device: sdl.gpu.Device,
    transfer_buf: sdl.gpu.TransferBuffer,
    keys_le_bytes: []u8,
    hist_le_bytes: []u8,
    dims: PositiveDimsU32,

    /// Unmaps the underlying GPU download transfer buffer.
    pub fn deinit(self: SixelKeysReadback) void {
        self.device.unmapTransferBuffer(self.transfer_buf);
    }
};

/// Mapped CPU-readable view of a downloaded GPU texture borrowing the caller's
/// `sdl.gpu.TransferBuffer`. Call `deinit` to unmap before issuing another
/// `downloadTexture` on the same buffer or releasing it.
pub const MappedReadback = struct {
    device: sdl.gpu.Device,
    transfer_buf: sdl.gpu.TransferBuffer,
    pixels: []u8,
    pitch: u32,
    dims: PositiveDimsU32,
    format: sdl.gpu.TextureFormat,

    /// Unmaps the underlying GPU download transfer buffer.
    pub fn deinit(self: MappedReadback) void {
        self.device.unmapTransferBuffer(self.transfer_buf);
    }
};

fn getTextureFormatElementSize(format: sdl.gpu.TextureFormat) u32 {
    return switch (format) {
        .r8_unorm => 1,
        .rgba8_unorm, .bgra8_unorm, .bgra8_unorm_srgb, .rgba8_unorm_srgb => 4,
        .r16g16b16a16_float => 8,
        .r32g32b32a32_float => 16,
        else => 4,
    };
}

fn validateReadbackRegion(
    dims: PositiveDimsU32,
    region: ?ReadbackRegion,
) !ReadbackRegion {
    const r = region orelse return .{
        .x = 0,
        .y = 0,
        .w = dims.w,
        .h = dims.h,
    };
    if (r.w == 0 or r.h == 0) return error.InvalidReadbackRegion;
    const x1 = std.math.add(u32, r.x, r.w) catch
        return error.InvalidReadbackRegion;
    const y1 = std.math.add(u32, r.y, r.h) catch
        return error.InvalidReadbackRegion;
    if (x1 > dims.w or y1 > dims.h) return error.InvalidReadbackRegion;
    return r;
}

fn ensureDownloadTransferBuffer(
    dev: sdl.gpu.Device,
    slot: *sdl.gpu.RetainedTransferBuffer,
    required_size: u32,
) !sdl.gpu.TransferBuffer {
    switch (slot.*) {
        .allocated => |a| {
            if (a.capacity >= required_size) return a.handle;
            dev.releaseTransferBuffer(a.handle);
            slot.* = .unallocated;
        },
        .unallocated => {},
    }
    const tb = dev.createTransferBuffer(&sdl.gpu.TransferBufferCreateInfo{
        .usage = .download,
        .size = required_size,
        .props = 0,
    }) orelse {
        std.log.err(
            "Failed to create download transfer buffer: {s}",
            .{sdl.getError()},
        );
        return error.TransferBufferCreationFailed;
    };
    slot.* = .{
        .allocated = .{
            .handle = tb,
            .capacity = required_size,
        },
    };
    return tb;
}

fn ensureComputeStorageBuffer(
    dev: sdl.gpu.Device,
    slot: *sdl.gpu.RetainedBuffer,
    required_size: u32,
) !sdl.gpu.Buffer {
    switch (slot.*) {
        .allocated => |a| {
            if (a.capacity >= required_size) return a.handle;
            dev.releaseBuffer(a.handle);
            slot.* = .unallocated;
        },
        .unallocated => {},
    }
    const buf = dev.createBuffer(&sdl.gpu.BufferCreateInfo{
        .usage = sdl.gpu.BufferUsage.compute_storage_write,
        .size = required_size,
        .props = 0,
    }) orelse {
        std.log.err(
            "Failed to create compute storage buffer: {s}",
            .{sdl.getError()},
        );
        return error.StorageBufferCreationFailed;
    };
    slot.* = .{
        .allocated = .{
            .handle = buf,
            .capacity = required_size,
        },
    };
    return buf;
}

fn ensureZeroUploadBuffer(
    dev: sdl.gpu.Device,
    slot: *?sdl.gpu.TransferBuffer,
    size: u32,
) !sdl.gpu.TransferBuffer {
    if (slot.*) |tb| return tb;
    const tb = dev.createTransferBuffer(&sdl.gpu.TransferBufferCreateInfo{
        .usage = .upload,
        .size = size,
        .props = 0,
    }) orelse {
        std.log.err(
            "Failed to create zero upload buffer: {s}",
            .{sdl.getError()},
        );
        return error.TransferBufferCreationFailed;
    };
    errdefer dev.releaseTransferBuffer(tb);
    const ptr = dev.mapTransferBuffer(tb, false) orelse
        return error.MapBufferFailed;
    @memset(ptr[0..size], 0);
    dev.unmapTransferBuffer(tb);
    slot.* = tb;
    return tb;
}

fn ensurePngFilterZeroUpload(
    dev: sdl.gpu.Device,
    slot: *?sdl.gpu.TransferBuffer,
) !sdl.gpu.TransferBuffer {
    return ensureZeroUploadBuffer(dev, slot, 4);
}

/// Records a GPU-to-CPU copy of `texture` (or optional pixel `region` inside
/// it) into `download_buf` (growing it if needed), submits `cmd`, waits on the
/// fence, and returns a tightly-packed `MappedReadback` view of the downloaded
/// pixels. Consumes `cmd` (submits or cancels on error).
pub fn downloadTexture(
    dev: sdl.gpu.Device,
    cmd: sdl.gpu.CommandBuffer,
    download_buf: *sdl.gpu.RetainedTransferBuffer,
    texture: sdl.gpu.Texture,
    dims: PositiveDimsU32,
    texture_format: sdl.gpu.TextureFormat,
    region: ?ReadbackRegion,
) !MappedReadback {
    var cmd_consumed = false;
    errdefer if (!cmd_consumed) {
        _ = cmd.cancel();
    };

    const reg = try validateReadbackRegion(dims, region);
    const bpp = getTextureFormatElementSize(texture_format);
    const pitch = std.math.mul(u32, reg.w, bpp) catch
        return error.ReadbackSizeOverflow;
    const size = std.math.mul(u32, pitch, reg.h) catch
        return error.ReadbackSizeOverflow;

    const transfer_buf = try ensureDownloadTransferBuffer(
        dev,
        download_buf,
        size,
    );

    const copy_pass = cmd.beginCopyPass() orelse {
        std.log.err(
            "SDL GPU beginCopyPass failed for texture readback: {s}",
            .{sdl.getError()},
        );
        return error.CopyPassCreationFailed;
    };
    copy_pass.downloadFromTexture(&sdl.gpu.TextureRegion{
        .texture = texture,
        .mip_level = 0,
        .layer = 0,
        .x = reg.x,
        .y = reg.y,
        .z = 0,
        .w = reg.w,
        .h = reg.h,
        .d = 1,
    }, &sdl.gpu.TextureTransferInfo{
        .transfer_buffer = transfer_buf,
        .offset = 0,
        .pixels_per_row = reg.w,
        .rows_per_layer = reg.h,
    });
    copy_pass.end();

    cmd_consumed = true;
    const fence = cmd.submitAndAcquireFence() orelse {
        std.log.err(
            "Failed to acquire GPU fence for texture readback: {s}",
            .{sdl.getError()},
        );
        return error.FenceAcquisitionFailed;
    };
    defer dev.releaseFence(fence);
    if (!dev.waitForFence(fence)) {
        std.log.err(
            "SDL GPU waitForFence failed for texture readback: {s}",
            .{sdl.getError()},
        );
        return error.FenceWaitFailed;
    }

    const data_ptr = dev.mapTransferBuffer(transfer_buf, false) orelse {
        std.log.err(
            "SDL GPU mapTransferBuffer failed for texture readback: {s}",
            .{sdl.getError()},
        );
        return error.MapBufferFailed;
    };

    return .{
        .device = dev,
        .transfer_buf = transfer_buf,
        .pixels = data_ptr[0..size],
        .pitch = pitch,
        .dims = .{ .w = reg.w, .h = reg.h },
        .format = texture_format,
    };
}

const PngFilterParams = extern struct {
    reg_x: u32,
    reg_y: u32,
    width: u32,
    height: u32,
    bpp: u32,
    filter_type: u32,
    row_stride: u32,
    total_bytes: u32,
    flag_word: u32,
    _pad0: u32 = 0,
    _pad1: u32 = 0,
    _pad2: u32 = 0,
};

const PngFilterDispatchResult = struct {
    transfer_buf: sdl.gpu.TransferBuffer,
    data_ptr: [*]u8,
    total_bytes: u32,
    has_alpha: bool,
};

fn runPngFilterDispatch(
    gpu_res: *RenderResources,
    cmd: sdl.gpu.CommandBuffer,
    pipe: sdl.gpu.ComputePipeline,
    texture: sdl.gpu.Texture,
    reg: ReadbackRegion,
    filter: PngFilterType,
    rgb24: bool,
) !PngFilterDispatchResult {
    var cmd_consumed = false;
    errdefer if (!cmd_consumed) {
        _ = cmd.cancel();
    };

    const dev = gpu_res.device;
    const bpp: u32 = if (rgb24) 3 else 4;
    const pix_row = std.math.mul(u32, reg.w, bpp) catch
        return error.ReadbackSizeOverflow;
    const row_stride = std.math.add(u32, pix_row, 1) catch
        return error.ReadbackSizeOverflow;
    const total_bytes = std.math.mul(u32, row_stride, reg.h) catch
        return error.ReadbackSizeOverflow;
    const padded = std.math.add(u32, total_bytes, 3) catch
        return error.ReadbackSizeOverflow;
    const num_words = padded / 4;
    const total_words = std.math.add(
        u32,
        num_words,
        if (rgb24) 1 else 0,
    ) catch return error.ReadbackSizeOverflow;
    const buf_bytes = std.math.mul(u32, total_words, 4) catch
        return error.ReadbackSizeOverflow;
    const groups_x = std.math.divCeil(u32, num_words, 256) catch
        return error.ReadbackSizeOverflow;

    const storage_buf = try ensureComputeStorageBuffer(
        dev,
        &gpu_res.compute_readback_buffer,
        buf_bytes,
    );
    const transfer_buf = try ensureDownloadTransferBuffer(
        dev,
        &gpu_res.download_buffer,
        buf_bytes,
    );

    if (rgb24) {
        const zero_tb = try ensurePngFilterZeroUpload(
            dev,
            &gpu_res.png_filter_zero_upload,
        );
        const zero_copy = cmd.beginCopyPass() orelse
            return error.CopyPassCreationFailed;
        zero_copy.uploadToBuffer(
            &.{ .transfer_buffer = zero_tb, .offset = 0 },
            &.{
                .buffer = storage_buf,
                .offset = num_words * 4,
                .size = 4,
            },
            false,
        );
        zero_copy.end();
    }

    const compute_pass = cmd.beginComputePass(
        null,
        &[_]sdl.gpu.StorageBufferReadWriteBinding{
            .{ .buffer = storage_buf, .cycle = !rgb24 },
        },
    ) orelse return error.ComputePassCreationFailed;
    compute_pass.bindPipeline(pipe);
    compute_pass.bindStorageTextures(0, &[_]sdl.gpu.Texture{texture});
    const params = PngFilterParams{
        .reg_x = reg.x,
        .reg_y = reg.y,
        .width = reg.w,
        .height = reg.h,
        .bpp = bpp,
        .filter_type = @backingInt(filter),
        .row_stride = row_stride,
        .total_bytes = total_bytes,
        .flag_word = if (rgb24) num_words else 0xFFFFFFFF,
    };
    cmd.pushComputeUniform(0, std.mem.asBytes(&params));
    compute_pass.dispatch(groups_x, 1, 1);
    compute_pass.end();

    const copy_pass = cmd.beginCopyPass() orelse
        return error.CopyPassCreationFailed;
    copy_pass.downloadFromBuffer(
        &.{ .buffer = storage_buf, .offset = 0, .size = buf_bytes },
        &.{ .transfer_buffer = transfer_buf, .offset = 0 },
    );
    copy_pass.end();

    cmd_consumed = true;
    const fence = cmd.submitAndAcquireFence() orelse
        return error.FenceAcquisitionFailed;
    defer dev.releaseFence(fence);
    if (!dev.waitForFence(fence)) return error.FenceWaitFailed;

    const data_ptr = dev.mapTransferBuffer(transfer_buf, false) orelse
        return error.MapBufferFailed;
    const has_alpha = if (rgb24) blk: {
        const flag_bytes = data_ptr[num_words * 4 ..][0..4];
        break :blk std.mem.readInt(u32, flag_bytes, .little) != 0;
    } else true;

    return .{
        .transfer_buf = transfer_buf,
        .data_ptr = data_ptr,
        .total_bytes = total_bytes,
        .has_alpha = has_alpha,
    };
}

/// Runs `png_filter.comp` on `texture` (or optional pixel `region` inside it),
/// downloads the pre-filtered PNG scanlines into `gpu_res.download_buffer`,
/// and returns a `FilteredPngReadback`. When `prefer_rgba` is `false`, runs
/// speculative RGB24 (25% smaller readback) with a GPU `has_alpha` check and
/// automatically retries RGBA32 on the same texture if any pixel has
/// `alpha < 255`. Consumes `cmd` (submits or cancels on error).
pub fn filterAndDownloadTexture(
    gpu_res: *RenderResources,
    cmd: sdl.gpu.CommandBuffer,
    texture: sdl.gpu.Texture,
    dims: PositiveDimsU32,
    region: ?ReadbackRegion,
    filter: PngFilterType,
    prefer_rgba: bool,
) !FilteredPngReadback {
    const reg = validateReadbackRegion(dims, region) catch |err| {
        _ = cmd.cancel();
        return err;
    };

    const pipe = gpu_res.ensurePngFilterComputePipeline() orelse {
        _ = cmd.cancel();
        return error.ComputePipelineUnavailable;
    };

    const dev = gpu_res.device;
    const first = try runPngFilterDispatch(
        gpu_res,
        cmd,
        pipe,
        texture,
        reg,
        filter,
        !prefer_rgba,
    );
    if (prefer_rgba or !first.has_alpha) {
        return .{
            .device = dev,
            .transfer_buf = first.transfer_buf,
            .filtered = first.data_ptr[0..first.total_bytes],
            .dims = .{ .w = reg.w, .h = reg.h },
            .opaque_rgb24 = !prefer_rgba,
        };
    }

    // Transparent pixel detected during speculative RGB24 pass: unmap and
    // re-filter the already-rendered offscreen texture in RGBA32 mode.
    dev.unmapTransferBuffer(first.transfer_buf);
    const cmd2 = dev.acquireCommandBuffer() orelse
        return error.CommandBufferAcquisitionFailed;
    const second = try runPngFilterDispatch(
        gpu_res,
        cmd2,
        pipe,
        texture,
        reg,
        filter,
        false,
    );
    return .{
        .device = dev,
        .transfer_buf = second.transfer_buf,
        .filtered = second.data_ptr[0..second.total_bytes],
        .dims = .{ .w = reg.w, .h = reg.h },
        .opaque_rgb24 = false,
    };
}

const PackRgb24Params = extern struct {
    reg_x: u32,
    reg_y: u32,
    width: u32,
    total_pixels: u32,
    flag_word: u32,
    _pad0: u32 = 0,
    _pad1: u32 = 0,
    _pad2: u32 = 0,
};

/// Runs `pack_rgb24.comp` speculatively on `texture` (or optional pixel
/// `region` inside it), downloading tightly-packed RGB24 bytes (`3 * w * h`,
/// 25% smaller than RGBA32) plus a trailing opacity flag. When all pixels are
/// opaque (`a == 255`), returns `.rgb24`; if any pixel has `a < 255`, unmaps
/// and falls back to `downloadTexture` returning `.rgba`. Consumes `cmd`.
pub fn packRgb24OrDownloadRgba(
    gpu_res: *RenderResources,
    cmd: sdl.gpu.CommandBuffer,
    texture: sdl.gpu.Texture,
    dims: PositiveDimsU32,
    format: sdl.gpu.TextureFormat,
    region: ?ReadbackRegion,
) !PackedRgbOrRgba {
    var cmd_consumed = false;
    errdefer if (!cmd_consumed) {
        _ = cmd.cancel();
    };

    const reg = try validateReadbackRegion(dims, region);
    const pipe = gpu_res.ensurePackRgb24ComputePipeline() orelse
        return error.ComputePipelineUnavailable;

    const total_pixels = std.math.mul(u32, reg.w, reg.h) catch
        return error.ReadbackSizeOverflow;
    const total_bytes = std.math.mul(u32, total_pixels, 3) catch
        return error.ReadbackSizeOverflow;
    const flag_word = std.math.divCeil(u32, total_bytes, 4) catch
        return error.ReadbackSizeOverflow;
    const total_words = std.math.add(u32, flag_word, 1) catch
        return error.ReadbackSizeOverflow;
    const buf_bytes = std.math.mul(u32, total_words, 4) catch
        return error.ReadbackSizeOverflow;
    const num_groups4 = std.math.divCeil(u32, total_pixels, 4) catch
        return error.ReadbackSizeOverflow;
    const groups_x = std.math.divCeil(u32, num_groups4, 256) catch
        return error.ReadbackSizeOverflow;

    const dev = gpu_res.device;
    const storage_buf = try ensureComputeStorageBuffer(
        dev,
        &gpu_res.compute_readback_buffer,
        buf_bytes,
    );
    const transfer_buf = try ensureDownloadTransferBuffer(
        dev,
        &gpu_res.download_buffer,
        buf_bytes,
    );

    const zero_tb = try ensurePngFilterZeroUpload(
        dev,
        &gpu_res.png_filter_zero_upload,
    );
    const zero_copy = cmd.beginCopyPass() orelse
        return error.CopyPassCreationFailed;
    zero_copy.uploadToBuffer(
        &.{ .transfer_buffer = zero_tb, .offset = 0 },
        &.{ .buffer = storage_buf, .offset = flag_word * 4, .size = 4 },
        false,
    );
    zero_copy.end();

    const compute_pass = cmd.beginComputePass(
        null,
        &[_]sdl.gpu.StorageBufferReadWriteBinding{
            .{ .buffer = storage_buf, .cycle = false },
        },
    ) orelse return error.ComputePassCreationFailed;
    compute_pass.bindPipeline(pipe);
    compute_pass.bindStorageTextures(0, &[_]sdl.gpu.Texture{texture});
    const params = PackRgb24Params{
        .reg_x = reg.x,
        .reg_y = reg.y,
        .width = reg.w,
        .total_pixels = total_pixels,
        .flag_word = flag_word,
    };
    cmd.pushComputeUniform(0, std.mem.asBytes(&params));
    compute_pass.dispatch(groups_x, 1, 1);
    compute_pass.end();

    const copy_pass = cmd.beginCopyPass() orelse
        return error.CopyPassCreationFailed;
    copy_pass.downloadFromBuffer(
        &.{ .buffer = storage_buf, .offset = 0, .size = buf_bytes },
        &.{ .transfer_buffer = transfer_buf, .offset = 0 },
    );
    copy_pass.end();

    cmd_consumed = true;
    const fence = cmd.submitAndAcquireFence() orelse
        return error.FenceAcquisitionFailed;
    defer dev.releaseFence(fence);
    if (!dev.waitForFence(fence)) return error.FenceWaitFailed;

    const data_ptr = dev.mapTransferBuffer(transfer_buf, false) orelse
        return error.MapBufferFailed;
    const has_alpha = std.mem.readInt(
        u32,
        data_ptr[flag_word * 4 ..][0..4],
        .little,
    );
    if (has_alpha == 0) {
        return .{
            .rgb24 = .{
                .device = dev,
                .transfer_buf = transfer_buf,
                .rgb_pixels = data_ptr[0..total_bytes],
                .dims = .{ .w = reg.w, .h = reg.h },
            },
        };
    }

    dev.unmapTransferBuffer(transfer_buf);
    const retry_cmd = dev.acquireCommandBuffer() orelse
        return error.CommandBufferAcquisitionFailed;
    return .{
        .rgba = try downloadTexture(
            dev,
            retry_cmd,
            &gpu_res.download_buffer,
            texture,
            dims,
            format,
            region,
        ),
    };
}

const SixelQuantParams = extern struct {
    reg_x: u32,
    reg_y: u32,
    width: u32,
    total_pixels: u32,
    hist_offset: u32,
    subsample: u32,
    _pad0: u32 = 0,
    _pad1: u32 = 0,
};

/// Runs `sixel_quant.comp` on `texture` (or optional pixel `region` inside it),
/// downloads little-endian 15-bit RGB555 Bayer-dithered keys (`2 * w * h`
/// bytes) plus the GPU-accumulated 32,768-bin histogram (`128 KiB`) into
/// `gpu_res.download_buffer`, and returns a `SixelKeysReadback`. Consumes
/// `cmd` (submits or cancels on error).
pub fn quantizeSixelAndDownloadTexture(
    gpu_res: *RenderResources,
    cmd: sdl.gpu.CommandBuffer,
    texture: sdl.gpu.Texture,
    dims: PositiveDimsU32,
    region: ?ReadbackRegion,
) !SixelKeysReadback {
    var cmd_consumed = false;
    errdefer if (!cmd_consumed) {
        _ = cmd.cancel();
    };

    const reg = try validateReadbackRegion(dims, region);
    const pipe = gpu_res.ensureSixelQuantComputePipeline() orelse
        return error.ComputePipelineUnavailable;

    const total_pixels = std.math.mul(u32, reg.w, reg.h) catch
        return error.ReadbackSizeOverflow;
    const total_bytes = std.math.mul(u32, total_pixels, 2) catch
        return error.ReadbackSizeOverflow;
    const num_words = std.math.divCeil(u32, total_pixels, 2) catch
        return error.ReadbackSizeOverflow;
    const hist_byte_offset = std.math.mul(u32, num_words, 4) catch
        return error.ReadbackSizeOverflow;
    const buf_bytes = std.math.add(
        u32,
        hist_byte_offset,
        sixel_hist_bytes,
    ) catch return error.ReadbackSizeOverflow;
    const groups_x = std.math.divCeil(u32, num_words, 256) catch
        return error.ReadbackSizeOverflow;

    const dev = gpu_res.device;
    const storage_buf = try ensureComputeStorageBuffer(
        dev,
        &gpu_res.compute_readback_buffer,
        buf_bytes,
    );
    const transfer_buf = try ensureDownloadTransferBuffer(
        dev,
        &gpu_res.download_buffer,
        buf_bytes,
    );

    const zero_tb = try ensureZeroUploadBuffer(
        dev,
        &gpu_res.sixel_hist_zero_upload,
        sixel_hist_bytes,
    );
    const zero_copy = cmd.beginCopyPass() orelse
        return error.CopyPassCreationFailed;
    zero_copy.uploadToBuffer(
        &.{ .transfer_buffer = zero_tb, .offset = 0 },
        &.{
            .buffer = storage_buf,
            .offset = hist_byte_offset,
            .size = sixel_hist_bytes,
        },
        false,
    );
    zero_copy.end();

    const compute_pass = cmd.beginComputePass(
        null,
        &[_]sdl.gpu.StorageBufferReadWriteBinding{
            .{ .buffer = storage_buf, .cycle = false },
        },
    ) orelse return error.ComputePassCreationFailed;
    compute_pass.bindPipeline(pipe);
    compute_pass.bindStorageTextures(0, &[_]sdl.gpu.Texture{texture});
    const params = SixelQuantParams{
        .reg_x = reg.x,
        .reg_y = reg.y,
        .width = reg.w,
        .total_pixels = total_pixels,
        .hist_offset = num_words,
        .subsample = @intFromBool(
            total_pixels >= sixel_hist_subsample_threshold,
        ),
    };
    cmd.pushComputeUniform(0, std.mem.asBytes(&params));
    compute_pass.dispatch(groups_x, 1, 1);
    compute_pass.end();

    const copy_pass = cmd.beginCopyPass() orelse
        return error.CopyPassCreationFailed;
    copy_pass.downloadFromBuffer(
        &.{ .buffer = storage_buf, .offset = 0, .size = buf_bytes },
        &.{ .transfer_buffer = transfer_buf, .offset = 0 },
    );
    copy_pass.end();

    cmd_consumed = true;
    const fence = cmd.submitAndAcquireFence() orelse
        return error.FenceAcquisitionFailed;
    defer dev.releaseFence(fence);
    if (!dev.waitForFence(fence)) return error.FenceWaitFailed;

    const data_ptr = dev.mapTransferBuffer(transfer_buf, false) orelse
        return error.MapBufferFailed;
    return .{
        .device = dev,
        .transfer_buf = transfer_buf,
        .keys_le_bytes = data_ptr[0..total_bytes],
        .hist_le_bytes = data_ptr[hist_byte_offset..][0..sixel_hist_bytes],
        .dims = .{ .w = reg.w, .h = reg.h },
    };
}

/// Encodes a mapped GPU texture `readback` and saves it as a PNG file.
pub fn saveReadbackToPng(
    readback: MappedReadback,
    filename: [:0]const u8,
) !void {
    const pixel_fmt = switch (readback.format) {
        .rgba8_unorm, .rgba8_unorm_srgb => sdl.PixelFormat.rgba32,
        .bgra8_unorm, .bgra8_unorm_srgb => sdl.PixelFormat.bgra32,
        else => return error.UnsupportedReadbackFormat,
    };

    const w_i32 = std.math.cast(i32, readback.dims.w) orelse
        return error.ReadbackSizeOverflow;
    const h_i32 = std.math.cast(i32, readback.dims.h) orelse
        return error.ReadbackSizeOverflow;
    const pitch_i32 = std.math.cast(i32, readback.pitch) orelse
        return error.ReadbackSizeOverflow;

    const surface = sdl.Surface.createFrom(
        w_i32,
        h_i32,
        pixel_fmt,
        readback.pixels.ptr,
        pitch_i32,
    ) orelse {
        std.log.err("SDL_CreateSurfaceFrom failed: {s}", .{sdl.getError()});
        return error.SurfaceCreationFailed;
    };
    defer surface.destroy();

    if (!surface.savePng(filename)) {
        std.log.err("IMG_SavePNG failed: {s}", .{sdl.getError()});
        return error.SavePngFailed;
    }
}

test "OffscreenTarget reuses handle and downloadTexture reads clear color" {
    graphics.initSdlCore(true) catch return;
    defer graphics.quitSdlCore();

    const dev = graphics.createGpuDevice(false) catch return;
    defer dev.destroy();

    var target: graphics.OffscreenTarget = .unallocated;
    defer _ = target.release(dev);

    const dims = PositiveDimsU32{ .w = 4, .h = 2 };
    const tex1 = try target.ensure(dev, dims, .rgba8_unorm);
    const tex2 = try target.ensure(dev, dims, .rgba8_unorm);
    try std.testing.expect(tex1.eql(tex2));

    var download_buf: sdl.gpu.RetainedTransferBuffer = .unallocated;
    defer switch (download_buf) {
        .unallocated => {},
        .allocated => |a| dev.releaseTransferBuffer(a.handle),
    };

    const cmd = dev.acquireCommandBuffer() orelse
        return error.CommandBufferAcquisitionFailed;
    const attachment = sdl.gpu.ColorTargetAttachment{
        .texture = tex1,
        .clear_color = .{ .r = 1.0, .g = 0.0, .b = 0.0, .a = 1.0 },
        .load_op = .clear,
        .store_op = .store,
        .cycle = false,
    };
    const pass = cmd.beginRenderPass(&attachment) orelse {
        _ = cmd.cancel();
        return error.RenderPassFailed;
    };
    pass.end();

    {
        const rb = try downloadTexture(
            dev,
            cmd,
            &download_buf,
            tex1,
            dims,
            .rgba8_unorm,
            null,
        );
        defer rb.deinit();

        try std.testing.expectEqual(@as(u32, 16), rb.pitch);
        try std.testing.expectEqual(@as(usize, 32), rb.pixels.len);
        try std.testing.expectEqualSlices(
            u8,
            &.{ 255, 0, 0, 255 },
            rb.pixels[0..4],
        );
    }

    // Resize reallocates offscreen target and grows download transfer buffer.
    const big_dims = PositiveDimsU32{ .w = 8, .h = 4 };
    const tex3 = try target.ensure(dev, big_dims, .rgba8_unorm);
    const cmd2 = dev.acquireCommandBuffer() orelse
        return error.CommandBufferAcquisitionFailed;
    const attachment2 = sdl.gpu.ColorTargetAttachment{
        .texture = tex3,
        .clear_color = .{ .r = 0.0, .g = 1.0, .b = 0.0, .a = 1.0 },
        .load_op = .clear,
        .store_op = .store,
        .cycle = false,
    };
    const pass2 = cmd2.beginRenderPass(&attachment2) orelse {
        _ = cmd2.cancel();
        return error.RenderPassFailed;
    };
    pass2.end();

    {
        const rb2 = try downloadTexture(
            dev,
            cmd2,
            &download_buf,
            tex3,
            big_dims,
            .rgba8_unorm,
            null,
        );
        defer rb2.deinit();

        try std.testing.expectEqual(@as(u32, 32), rb2.pitch);
        try std.testing.expectEqual(@as(usize, 128), rb2.pixels.len);
        try std.testing.expectEqualSlices(
            u8,
            &.{ 0, 255, 0, 255 },
            rb2.pixels[0..4],
        );
    }

    try std.testing.expect(target.release(dev));
    try std.testing.expect(!target.release(dev));
}
