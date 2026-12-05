//! GPU-Accelerated Terminal Image Viewer (`peng-tui`)
//!
//! Combines `libvaxis` terminal lifecycle/input/UI with Peng's headless SDL3
//! GPU image-processing pipeline and `termgfx` graphics protocol encoders.

const app = @import("app");
const cache = @import("cache");
const core = @import("core");
const deflate = @import("deflate");
const geom = @import("geom");
const gpu = @import("gpu");
const sdl = @import("sdl");
const state_pkg = @import("state");
const std = @import("std");
const termgfx = @import("termgfx");
const tui = @import("tui");
const vaxis = @import("vaxis");

const AdaptiveQuality = tui.quality.AdaptiveQuality;
const AppState = app.state.AppState;
const CompressionMode = termgfx.CompressionMode;
const FRect = geom.FRect;
const ImageCacheKey = cache.ImageCacheKey;
const ImageCellCrop = tui.canvas.ImageCellCrop;
const InfobarPosition = tui.canvas.InfobarPosition;
const InputAccumulator = tui.input.InputAccumulator;
const KittyTransferMode = termgfx.KittyTransferMode;
const LogicalDims = geom.LogicalDims;
const MappedReadback = gpu.graphics.MappedReadback;
const PacketBuildContext = gpu.pass.PacketBuildContext;
const PhysicalDims = geom.PhysicalDims;
const PngFilterType = gpu.graphics.PngFilterType;
const PositiveDimsU32 = geom.PositiveDimsU32;
const PresentFence = tui.fence.PresentFence;
const Quality = tui.quality.Quality;
const QualityStats = tui.quality.QualityStats;
const ReadbackRegion = gpu.graphics.ReadbackRegion;
const RenderPacket = gpu.pass.RenderPacket;
const RenderResources = gpu.graphics.RenderResources;
const ResolvedTarget = termgfx.ResolvedTarget;
const TextureRef = gpu.TextureRef;
const TextureUploadId = cache.TextureUploadId;
const TuiCliArgs = tui.cli.TuiCliArgs;
const UvRect = geom.UvRect;
const ViewportLayout = tui.canvas.ViewportLayout;
const ViewportParams = state_pkg.ViewportParams;

/// Restores terminal state before printing a panic stack trace.
pub const panic = vaxis.Panic;

/// Silences `std.log` output to `stderr` while the TUI alternate screen owns
/// the terminal (or redirects logs to `--log-file` when configured) so `vaxis`
/// and background worker logs never corrupt the UI.
pub const std_options: std.Options = .{
    .logFn = tuiLogFn,
};

var tui_log_muted: std.atomic.Value(bool) = .init(false);
var tui_log_file_enabled: std.atomic.Value(bool) = .init(false);
var tui_log_mutex: std.Io.Mutex = .init;
var tui_log_file: ?std.Io.File = null;
var tui_log_io: ?std.Io = null;

fn tuiLogFn(
    comptime message_level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    if (tui_log_file_enabled.load(.acquire)) {
        const io = tui_log_io.?;
        tui_log_mutex.lockUncancelable(io);
        defer tui_log_mutex.unlock(io);
        if (tui_log_file) |file| {
            var buf: [2048]u8 = undefined;
            var w = file.writerStreaming(io, &buf);
            const lvl = comptime message_level.asText();
            const prefix = if (scope == .default)
                lvl ++ ": "
            else
                lvl ++ "(" ++ @tagName(scope) ++ "): ";
            w.interface.print(prefix ++ format ++ "\n", args) catch {};
            w.interface.flush() catch {};
            return;
        }
    }
    if (tui_log_muted.load(.acquire)) return;
    std.log.defaultLog(message_level, scope, format, args);
}

const TuiEvent = union(enum) {
    key_press: vaxis.Key,
    key_release: vaxis.Key,
    mouse: vaxis.Mouse,
    winsize: vaxis.Winsize,
    cursor_position: vaxis.Screen.Cursor,
    focus_in,
    focus_out,
    worker_ready,
    frame_encoded,
    timer_tick,
    terminate_signal,
};

const has_posix_signals = std.posix.Sigaction != void;

const SessionExit = union(enum) {
    normal: ?[]u8,
    signal: if (has_posix_signals) std.posix.SIG else void,
};

const TermSignalGuard = if (has_posix_signals) struct {
    var received_sig: std.atomic.Value(u32) = .init(0);
    var stopping_flag: std.atomic.Value(bool) = .init(false);
    var write_fd: std.atomic.Value(std.posix.fd_t) = .init(-1);
    var in_handler: std.atomic.Value(u32) = .init(0);

    orig_int: std.posix.Sigaction,
    orig_term: std.posix.Sigaction,
    orig_hup: std.posix.Sigaction,
    hup_installed: bool,
    pipe_read: std.Io.File,
    pipe_write: std.Io.File,
    watcher: std.Io.Future(void),

    fn handleSignal(sig: std.posix.SIG) callconv(.c) void {
        _ = in_handler.fetchAdd(1, .acquire);
        defer _ = in_handler.fetchSub(1, .release);

        const saved_errno = std.c._errno().*;
        defer std.c._errno().* = saved_errno;

        const sig_num: u32 = @intCast(@backingInt(sig));
        const already = received_sig.cmpxchgStrong(
            0,
            sig_num,
            .acq_rel,
            .acquire,
        ) != null;
        if (already) {
            const dfl: std.posix.Sigaction = .{
                .handler = .{ .handler = std.posix.SIG.DFL },
                .mask = std.posix.sigemptyset(),
                .flags = 0,
            };
            std.posix.sigaction(sig, &dfl, null);
            _ = std.c.raise(sig);
            return;
        }
        const fd = write_fd.load(.acquire);
        if (fd >= 0) {
            const byte: [1]u8 = .{1};
            _ = std.posix.system.write(fd, &byte, byte.len);
        }
    }

    fn watchPipe(
        io: std.Io,
        pipe_read: std.Io.File,
        loop: *vaxis.Loop(TuiEvent),
    ) void {
        var buf: [64]u8 = undefined;
        while (true) {
            const n = pipe_read.readStreaming(io, &.{&buf}) catch return;
            if (n == 0 or stopping_flag.load(.acquire)) return;
            if (received_sig.load(.acquire) != 0) {
                _ = loop.tryPostEvent(.terminate_signal) catch {};
                return;
            }
        }
    }

    fn init(
        io: std.Io,
        loop: *vaxis.Loop(TuiEvent),
    ) !TermSignalGuard {
        var fds: [2]std.posix.fd_t = undefined;
        switch (std.posix.errno(std.posix.system.pipe(&fds))) {
            .SUCCESS => {},
            .NFILE => return error.SystemFdQuotaExceeded,
            .MFILE => return error.ProcessFdQuotaExceeded,
            else => |err| return std.posix.unexpectedErrno(err),
        }
        errdefer {
            _ = std.posix.system.close(fds[0]);
            _ = std.posix.system.close(fds[1]);
        }

        for (fds) |fd| {
            const rc = std.posix.system.fcntl(
                fd,
                std.posix.F.SETFD,
                @as(c_int, std.posix.FD_CLOEXEC),
            );
            switch (std.posix.errno(rc)) {
                .SUCCESS => {},
                else => |err| return std.posix.unexpectedErrno(err),
            }
        }
        const cur_fl = std.posix.system.fcntl(fds[1], std.posix.F.GETFL);
        switch (std.posix.errno(cur_fl)) {
            .SUCCESS => {},
            else => |err| return std.posix.unexpectedErrno(err),
        }
        const nonblock: c_int = @intCast(
            @backingInt(std.posix.O{ .NONBLOCK = true }),
        );
        switch (std.posix.errno(
            std.posix.system.fcntl(
                fds[1],
                std.posix.F.SETFL,
                @as(c_int, cur_fl | nonblock),
            ),
        )) {
            .SUCCESS => {},
            else => |err| return std.posix.unexpectedErrno(err),
        }

        const pipe_read: std.Io.File = .{
            .handle = fds[0],
            .flags = .{ .nonblocking = false },
        };
        const pipe_write: std.Io.File = .{
            .handle = fds[1],
            .flags = .{ .nonblocking = true },
        };

        received_sig.store(0, .release);
        stopping_flag.store(false, .release);
        write_fd.store(fds[1], .release);
        errdefer write_fd.store(-1, .release);

        const watcher = try io.concurrent(watchPipe, .{ io, pipe_read, loop });

        const act: std.posix.Sigaction = .{
            .handler = .{ .handler = handleSignal },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        var orig_int: std.posix.Sigaction = undefined;
        var orig_term: std.posix.Sigaction = undefined;
        var orig_hup: std.posix.Sigaction = undefined;
        std.posix.sigaction(.INT, &act, &orig_int);
        std.posix.sigaction(.TERM, &act, &orig_term);
        std.posix.sigaction(.HUP, null, &orig_hup);
        const hup_installed = (orig_hup.flags & std.posix.SA.SIGINFO) != 0 or
            orig_hup.handler.handler != std.posix.SIG.IGN;
        if (hup_installed) {
            std.posix.sigaction(.HUP, &act, &orig_hup);
        }

        return .{
            .orig_int = orig_int,
            .orig_term = orig_term,
            .orig_hup = orig_hup,
            .hup_installed = hup_installed,
            .pipe_read = pipe_read,
            .pipe_write = pipe_write,
            .watcher = watcher,
        };
    }

    fn receivedSignal(_: *const TermSignalGuard) ?std.posix.SIG {
        const sig_num = received_sig.load(.acquire);
        if (sig_num == 0) return null;
        return @fromBackingInt(@as(
            @typeInfo(std.posix.SIG).@"enum".tag_type,
            @intCast(sig_num),
        ));
    }

    fn received(self: *const TermSignalGuard) bool {
        return self.receivedSignal() != null;
    }

    fn deinit(self: *TermSignalGuard, io: std.Io) void {
        std.posix.sigaction(.INT, &self.orig_int, null);
        std.posix.sigaction(.TERM, &self.orig_term, null);
        if (self.hup_installed) {
            std.posix.sigaction(.HUP, &self.orig_hup, null);
        }
        write_fd.store(-1, .release);
        while (in_handler.load(.acquire) != 0) {
            std.atomic.spinLoopHint();
        }
        stopping_flag.store(true, .release);
        const wake: [1]u8 = .{0};
        _ = std.posix.system.write(self.pipe_write.handle, &wake, wake.len);
        self.watcher.await(io);
        self.pipe_read.close(io);
        self.pipe_write.close(io);
    }
} else struct {
    fn init(_: std.Io, _: *vaxis.Loop(TuiEvent)) !TermSignalGuard {
        return .{};
    }
    fn receivedSignal(_: *const TermSignalGuard) ?void {
        return null;
    }
    fn received(_: *const TermSignalGuard) bool {
        return false;
    }
    fn deinit(_: *TermSignalGuard, _: std.Io) void {}
};

fn parseProcessArgs(init: std.process.Init) !TuiCliArgs {
    var iter = try init.minimal.args.iterateAllocator(init.gpa);
    defer iter.deinit();
    _ = iter.next(); // skip argv[0]

    var raw: std.ArrayList([]const u8) = .empty;
    defer raw.deinit(init.gpa);
    while (iter.next()) |arg| {
        try raw.append(init.gpa, arg);
    }
    return tui.cli.parseArgs(init.gpa, raw.items);
}

fn wakeVaxisLoop(ptr: *anyopaque) void {
    const loop: *vaxis.Loop(TuiEvent) = @ptrCast(@alignCast(ptr));
    _ = loop.tryPostEvent(.worker_ready) catch {};
}

const ImageQuadContext = struct {
    rect: FRect,
    texture: TextureRef,
    view_params: ViewportParams,
    uv: UvRect,
};

fn buildSingleImagePacket(
    ctx: ImageQuadContext,
    build_ctx: PacketBuildContext,
) !RenderPacket {
    var packet: RenderPacket = .{};
    errdefer packet.deinit(build_ctx.frame_allocator);

    try gpu.render_image.appendImageCommand(
        &packet.vertices,
        &packet.batches,
        gpu.pass.addBatch,
        build_ctx.frame_allocator,
        ctx.rect,
        ctx.texture,
        ctx.view_params,
        build_ctx.physical_dims,
        null,
        ctx.uv,
    );
    return packet;
}

const GpuOffscreenRenderer = struct {
    device: sdl.gpu.Device,
    resources: RenderResources,

    fn init(io: std.Io) !GpuOffscreenRenderer {
        const dev = try gpu.graphics.createGpuDevice(false);
        errdefer dev.destroy();
        const res = try gpu.graphics.initGpuResources(io, dev, .headless, 1.0);
        return .{
            .device = dev,
            .resources = res,
        };
    }

    fn deinit(self: *GpuOffscreenRenderer, gpa: std.mem.Allocator) void {
        self.resources.deinit(gpa);
        self.device.destroy();
    }

    fn renderImageReadback(
        self: *GpuOffscreenRenderer,
        gpa: std.mem.Allocator,
        frame_allocator: std.mem.Allocator,
        quad: ImageQuadContext,
        dims: PositiveDimsU32,
        readback_region: ?ReadbackRegion,
    ) !gpu.pass.OffscreenFrameResult {
        return gpu.pass.executeOffscreenReadback(
            &self.resources,
            quad.view_params,
            gpa,
            frame_allocator,
            .{
                .w = @floatFromInt(dims.w),
                .h = @floatFromInt(dims.h),
            },
            .{},
            readback_region,
            quad,
            buildSingleImagePacket,
        );
    }

    fn renderImagePngFilterReadback(
        self: *GpuOffscreenRenderer,
        gpa: std.mem.Allocator,
        frame_allocator: std.mem.Allocator,
        quad: ImageQuadContext,
        dims: PositiveDimsU32,
        readback_region: ?ReadbackRegion,
        filter: PngFilterType,
        prefer_rgba: bool,
    ) !gpu.pass.OffscreenPngFilterResult {
        return gpu.pass.executeOffscreenPngFilterReadback(
            &self.resources,
            quad.view_params,
            gpa,
            frame_allocator,
            .{
                .w = @floatFromInt(dims.w),
                .h = @floatFromInt(dims.h),
            },
            .{},
            readback_region,
            filter,
            prefer_rgba,
            quad,
            buildSingleImagePacket,
        );
    }

    fn renderImageSixelKeysReadback(
        self: *GpuOffscreenRenderer,
        gpa: std.mem.Allocator,
        frame_allocator: std.mem.Allocator,
        quad: ImageQuadContext,
        dims: PositiveDimsU32,
        readback_region: ?ReadbackRegion,
    ) !gpu.pass.OffscreenSixelKeysResult {
        return gpu.pass.executeOffscreenSixelKeysReadback(
            &self.resources,
            quad.view_params,
            gpa,
            frame_allocator,
            .{
                .w = @floatFromInt(dims.w),
                .h = @floatFromInt(dims.h),
            },
            .{},
            readback_region,
            quad,
            buildSingleImagePacket,
        );
    }
};

/// Closed tagged union abstracting offscreen image rendering so a future CPU
/// software backend can be added without virtual dispatch or GPU overhead.
const FrameRenderer = union(enum) {
    gpu: GpuOffscreenRenderer,

    fn deinit(self: *FrameRenderer, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .gpu => |*r| r.deinit(gpa),
        }
    }

    fn gpuDevice(self: *const FrameRenderer) ?sdl.gpu.Device {
        return switch (self.*) {
            .gpu => |r| r.device,
        };
    }

    fn ensureUnpackPipeline(self: *FrameRenderer) ?sdl.gpu.ComputePipeline {
        return switch (self.*) {
            .gpu => |*r| r.resources.ensureUnpackComputePipeline(),
        };
    }

    fn renderImageReadback(
        self: *FrameRenderer,
        gpa: std.mem.Allocator,
        frame_allocator: std.mem.Allocator,
        quad: ImageQuadContext,
        dims: PositiveDimsU32,
        readback_region: ?ReadbackRegion,
    ) !gpu.pass.OffscreenFrameResult {
        return switch (self.*) {
            .gpu => |*r| r.renderImageReadback(
                gpa,
                frame_allocator,
                quad,
                dims,
                readback_region,
            ),
        };
    }

    fn renderImagePngFilterReadback(
        self: *FrameRenderer,
        gpa: std.mem.Allocator,
        frame_allocator: std.mem.Allocator,
        quad: ImageQuadContext,
        dims: PositiveDimsU32,
        readback_region: ?ReadbackRegion,
        filter: PngFilterType,
        prefer_rgba: bool,
    ) !gpu.pass.OffscreenPngFilterResult {
        return switch (self.*) {
            .gpu => |*r| r.renderImagePngFilterReadback(
                gpa,
                frame_allocator,
                quad,
                dims,
                readback_region,
                filter,
                prefer_rgba,
            ),
        };
    }

    fn renderImageSixelKeysReadback(
        self: *FrameRenderer,
        gpa: std.mem.Allocator,
        frame_allocator: std.mem.Allocator,
        quad: ImageQuadContext,
        dims: PositiveDimsU32,
        readback_region: ?ReadbackRegion,
    ) !gpu.pass.OffscreenSixelKeysResult {
        return switch (self.*) {
            .gpu => |*r| r.renderImageSixelKeysReadback(
                gpa,
                frame_allocator,
                quad,
                dims,
                readback_region,
            ),
        };
    }
};

const TextureLayer = enum {
    primary,
    thumbnail,
};

const TextureIdentity = struct {
    upload_id: TextureUploadId,
    cache_key: ImageCacheKey,
    tex_ptr: usize,
    layer: TextureLayer,
};

const RenderKey = struct {
    tex_id: TextureIdentity,
    image_row: u16,
    render_crop: ImageCellCrop,
    present_crop: ImageCellCrop,
    mode: @TypeOf(@as(ViewportParams, .{}).mode),
    fit_mode: @TypeOf(@as(ViewportParams, .{}).fit_mode),
    zoom_bits: u32,
    pan_x_bits: u32,
    pan_y_bits: u32,
    rot_bits: u32,
    scale_mode: i32,
    compare_original: bool,
    edits_hash: u64,
    quad_hash: u64,
    quality: Quality,

    fn init(
        tex_id: TextureIdentity,
        layout: ViewportLayout,
        render_crop: ImageCellCrop,
        present_crop: ImageCellCrop,
        quad: ImageQuadContext,
        quality: Quality,
    ) RenderKey {
        const vp = quad.view_params;
        var edits_hasher = std.hash.Wyhash.init(0);
        edits_hasher.update(std.mem.asBytes(&vp.edits));

        var quad_hasher = std.hash.Wyhash.init(0);
        quad_hasher.update(std.mem.asBytes(&quad.rect));
        quad_hasher.update(std.mem.asBytes(&quad.uv));
        return .{
            .tex_id = tex_id,
            .image_row = layout.image_row,
            .render_crop = render_crop,
            .present_crop = present_crop,
            .mode = vp.mode,
            .fit_mode = vp.fit_mode,
            .zoom_bits = @bitCast(vp.zoom_factor.get()),
            .pan_x_bits = @bitCast(vp.pan_x),
            .pan_y_bits = @bitCast(vp.pan_y),
            .rot_bits = @bitCast(vp.rotation_angle),
            .scale_mode = vp.getShaderScaleModeInt(),
            .compare_original = vp.compare_original,
            .edits_hash = edits_hasher.final(),
            .quad_hash = quad_hasher.final(),
            .quality = quality,
        };
    }

    fn eql(a: RenderKey, b: RenderKey) bool {
        return std.meta.eql(a, b);
    }
};

const ViewportMotionSig = struct {
    tex_id: TextureIdentity,
    mode: @TypeOf(@as(ViewportParams, .{}).mode),
    fit_mode: @TypeOf(@as(ViewportParams, .{}).fit_mode),
    zoom_bits: u32,
    pan_x_bits: u32,
    pan_y_bits: u32,
    rot_bits: u32,
    edits_hash: u64,

    fn init(tex_id: TextureIdentity, vp: ViewportParams) ViewportMotionSig {
        var edits_hasher = std.hash.Wyhash.init(0);
        edits_hasher.update(std.mem.asBytes(&vp.edits));
        return .{
            .tex_id = tex_id,
            .mode = vp.mode,
            .fit_mode = vp.fit_mode,
            .zoom_bits = @bitCast(vp.zoom_factor.get()),
            .pan_x_bits = @bitCast(vp.pan_x),
            .pan_y_bits = @bitCast(vp.pan_y),
            .rot_bits = @bitCast(vp.rotation_angle),
            .edits_hash = edits_hasher.final(),
        };
    }
};

const ActiveImageQuad = struct {
    quad: ImageQuadContext,
    tex_id: TextureIdentity,
    render_crop: ImageCellCrop,
    present_crop: ImageCellCrop,
    visible_rect: FRect,
};

fn resolveActiveImageQuad(
    app_state: *const AppState,
    layout: ViewportLayout,
) ?ActiveImageQuad {
    const cur_id = app_state.viewer.navigation.getCurrentMediaId() orelse
        return null;
    const cache_key = app_state.cache.activeKey(cur_id);
    const entry = app_state.cache.getEntry(cache_key) orelse return null;
    const vp = app_state.viewer.viewport;
    const auth = entry.getAuthoritativeDims();
    if (auth.w <= 0.0 or auth.h <= 0.0) return null;

    const view_logical: LogicalDims = .{
        .w = @floatFromInt(layout.image_px.w),
        .h = @floatFromInt(layout.image_px.h),
    };
    const draw_dims = state_pkg.view_transform.computeLogicalDrawDims(
        auth,
        view_logical,
        .{},
        vp.rotation_angle,
        vp.fit_mode,
    );
    const full_rect: FRect = .{
        .x = (view_logical.w - draw_dims.w) * 0.5,
        .y = (view_logical.h - draw_dims.h) * 0.5,
        .w = draw_dims.w,
        .h = draw_dims.h,
    };
    // Crop the GPU offscreen target in unpanned `.fit` mode to avoid reading
    // back empty letterbox margins; keep `fullCrop()` when panned or in
    // `.fill`/`.manual` modes so dragging/zooming never reallocates the
    // offscreen GPU texture per frame.
    const render_crop: ImageCellCrop = switch (vp.mode) {
        .fit => if (vp.pan_x == 0.0 and vp.pan_y == 0.0)
            layout.cropForRect(full_rect)
        else
            layout.fullCrop(),
        .fill, .manual => layout.fullCrop(),
    };
    // Compute the exact visible cell rectangle in all modes so `transmitFrame`
    // can slice the mapped readback in O(1) to exclude empty letterbox margins
    // across Kitty, iTerm2, Sixel, and Halfblocks without GPU reallocations.
    const visible_rect: FRect = switch (vp.mode) {
        .fit, .fill => .{
            .x = full_rect.x + vp.pan_x,
            .y = full_rect.y + vp.pan_y,
            .w = full_rect.w,
            .h = full_rect.h,
        },
        .manual => blk: {
            const z = vp.zoom_factor.get();
            if (!std.math.isFinite(z) or z <= 0.0) break :blk full_rect;
            break :blk ImageCellCrop.rotatedAabb(
                full_rect.x + full_rect.w * 0.5,
                full_rect.y + full_rect.h * 0.5,
                auth.w * z,
                auth.h * z,
                vp.rotation_angle,
                vp.pan_x,
                vp.pan_y,
            );
        },
    };
    const present_crop: ImageCellCrop = switch (vp.mode) {
        .fit => if (vp.pan_x == 0.0 and vp.pan_y == 0.0)
            render_crop
        else
            layout.cropForRect(visible_rect),
        .fill, .manual => layout.cropForRect(visible_rect),
    };
    const canvas_rect: FRect = .{
        .x = full_rect.x - render_crop.pxOffsetX(layout.cell_px),
        .y = full_rect.y - render_crop.pxOffsetY(layout.cell_px),
        .w = full_rect.w,
        .h = full_rect.h,
    };

    const prefer_thumb = app_state.viewer.ui.overlays.debug_show_thumb and
        switch (entry.resident.thumbnail) {
            .loaded => true,
            .none, .pending, .staged_cpu, .not_available, .unloaded => false,
        };

    if (!prefer_thumb) if (entry.resident.asset.activeGpu()) |g| {
        return .{
            .tex_id = .{
                .upload_id = g.upload_id,
                .cache_key = cache_key,
                .tex_ptr = @intFromPtr(g.gpu_texture.ptr),
                .layer = .primary,
            },
            .render_crop = render_crop,
            .present_crop = present_crop,
            .visible_rect = visible_rect,
            .quad = .{
                .rect = canvas_rect,
                .texture = .{ .tex = g.gpu_texture },
                .view_params = vp,
                .uv = .{
                    .rotation_angle = vp.rotation_angle,
                    .source_w = auth.w,
                    .source_h = auth.h,
                },
            },
        };
    };

    switch (entry.resident.thumbnail) {
        .loaded => |thumb| {
            const uv = entry.computeThumbnailUvRect(
                thumb.info,
                auth,
                vp.rotation_angle,
            );
            return .{
                .tex_id = .{
                    .upload_id = thumb.upload_id,
                    .cache_key = cache_key,
                    .tex_ptr = @intFromPtr(thumb.texture.ptr),
                    .layer = .thumbnail,
                },
                .render_crop = render_crop,
                .present_crop = present_crop,
                .visible_rect = visible_rect,
                .quad = .{
                    .rect = canvas_rect,
                    .texture = .{ .tex = thumb.texture },
                    .view_params = vp,
                    .uv = uv,
                },
            };
        },
        .none, .pending, .staged_cpu, .not_available, .unloaded => return null,
    }
}

const CachedHalfblocks = struct {
    pixels: std.ArrayList(u8) = .empty,
    pitch: usize = 0,
    dims: PositiveDimsU32 = .{ .w = 1, .h = 1 },
    crop: ImageCellCrop = .{
        .col_off = 0,
        .row_off = 0,
        .cols = 1,
        .rows = 1,
        .px = .{ .w = 1, .h = 1 },
    },

    fn deinit(self: *CachedHalfblocks, gpa: std.mem.Allocator) void {
        self.pixels.deinit(gpa);
    }

    fn update(
        self: *CachedHalfblocks,
        gpa: std.mem.Allocator,
        readback: MappedReadback,
        crop: ImageCellCrop,
    ) !void {
        try self.pixels.resize(gpa, readback.pixels.len);
        @memcpy(self.pixels.items, readback.pixels);
        self.pitch = readback.pitch;
        self.dims = readback.dims;
        self.crop = crop;
    }
};

const CachedPostRenderPayload = struct {
    bytes: std.ArrayList(u8) = .empty,
    dirty: bool = false,
    is_one_shot: bool = false,
    pending_transfer: ?core.preview.KittyTransferResult = null,

    fn deinit(
        self: *CachedPostRenderPayload,
        gpa: std.mem.Allocator,
        io: std.Io,
    ) void {
        if (self.pending_transfer) |tr| {
            tr.cleanup(io);
            self.pending_transfer = null;
        }
        self.bytes.deinit(gpa);
    }

    fn clear(self: *CachedPostRenderPayload, io: std.Io) void {
        if (self.pending_transfer) |tr| {
            tr.cleanup(io);
            self.pending_transfer = null;
        }
        self.bytes.clearRetainingCapacity();
        self.dirty = false;
        self.is_one_shot = false;
    }

    fn markDelivered(self: *CachedPostRenderPayload) void {
        self.pending_transfer = null;
        self.dirty = false;
        if (self.is_one_shot) {
            self.bytes.clearRetainingCapacity();
        }
    }
};

fn stripSyncWrapper(bytes: []const u8) []const u8 {
    const sync_set = vaxis.ctlseqs.sync_set;
    const sync_reset = vaxis.ctlseqs.sync_reset;
    if (bytes.len >= sync_set.len + sync_reset.len and
        std.mem.startsWith(u8, bytes, sync_set) and
        std.mem.endsWith(u8, bytes, sync_reset))
    {
        return bytes[sync_set.len .. bytes.len - sync_reset.len];
    }
    return bytes;
}

fn writePostRenderSync(
    tty_writer: *std.Io.Writer,
    ui_bytes: []const u8,
    image_row: u16,
    crop: ImageCellCrop,
    payload: []const u8,
    post_ui_bytes: []const u8,
) !void {
    const sync_set = vaxis.ctlseqs.sync_set;
    const sync_reset = vaxis.ctlseqs.sync_reset;
    const pre_body = stripSyncWrapper(ui_bytes);
    const post_body = stripSyncWrapper(post_ui_bytes);

    // Keep vaxis's UI diff (including any full-screen refresh clear), the raw
    // Sixel/iTerm2/Kitty-fallback payload, and any modal cells drawn on top
    // inside one atomic Synchronized Output frame (BSU..ESU) so terminals
    // never paint a blank intermediate frame or partial Sixel bands.
    var sync_open = false;
    errdefer if (sync_open) {
        tty_writer.writeAll(sync_reset) catch {};
        tty_writer.flush() catch {};
    };

    sync_open = true;
    try tty_writer.writeAll(sync_set);
    if (pre_body.len > 0) {
        try tty_writer.writeAll(pre_body);
    }

    // Save/restore cursor via DECSC/DECRC so raw post-render graphics never
    // desync vaxis's tracked cursor state.
    const row_1based: u32 = @as(u32, image_row) + @as(u32, crop.row_off) + 1;
    const col_1based: u32 = @as(u32, crop.col_off) + 1;
    try tty_writer.print(
        "\x1b7\x1b[{d};{d}H",
        .{ row_1based, col_1based },
    );
    try tty_writer.writeAll(payload);
    try tty_writer.writeAll("\x1b8");
    if (post_body.len > 0) {
        try tty_writer.writeAll(post_body);
    }
    try tty_writer.writeAll(sync_reset);
    sync_open = false;
    try tty_writer.flush();
}

fn renderActiveOverlay(
    image_win: vaxis.Window,
    active_overlay: ActiveOverlay,
    app_state: *AppState,
    frame_alloc: std.mem.Allocator,
) void {
    switch (active_overlay) {
        .none => {},
        .palette => {
            const nav_slice = app_state.viewer.navigation.items.slice();
            tui.overlays.renderPalette(
                image_win,
                &app_state.viewer.ui.palette,
                nav_slice.items(.entry),
                nav_slice.items(.classification),
                frame_alloc,
            );
        },
        .stats => |sm| {
            tui.overlays.renderStats(image_win, sm, frame_alloc);
        },
        .details => |dm| {
            tui.overlays.renderDetails(image_win, dm, frame_alloc);
        },
    }
}

fn emitKittyDeleteFallback(
    tty_writer: *std.Io.Writer,
    transport: termgfx.TransportMode,
) void {
    const seq = switch (transport) {
        .direct => "\x1b_Ga=d,d=i,i=1,q=2\x1b\\",
        .tmux_passthrough,
        .tmux_unicode_placeholders,
        => "\x1bPtmux;\x1b\x1b_Ga=d,d=i,i=1,q=2\x1b\x1b\\\x1b\\",
    };
    tty_writer.writeAll(seq) catch {};
    tty_writer.flush() catch {};
}

const OverlayShape = enum {
    none,
    palette_list,
    palette_prompt,
    stats,
    details,
};

const ActiveOverlay = union(enum) {
    none,
    palette,
    stats: tui.overlays.StatsModel,
    details: tui.overlays.DetailsModel,

    fn isOpen(self: ActiveOverlay) bool {
        return switch (self) {
            .none => false,
            .palette, .stats, .details => true,
        };
    }

    fn shape(
        self: ActiveOverlay,
        app_state: *const AppState,
    ) OverlayShape {
        return switch (self) {
            .none => .none,
            .stats => .stats,
            .details => .details,
            .palette => switch (app_state.viewer.ui.palette.lifecycle) {
                .closed, .closing => .none,
                .open => |m| switch (m) {
                    .prompt => .palette_prompt,
                    .files, .actions, .directory_navigator => .palette_list,
                },
            },
        };
    }
};

const UiImageState = union(enum) {
    none,
    kitty: struct {
        id: u32,
        crop: ImageCellCrop,
    },
    other: ImageCellCrop,
};

const UiRenderKey = struct {
    cols: u16,
    rows: u16,
    infobar_pos: InfobarPosition,
    image: UiImageState,
    overlay: std.meta.Tag(ActiveOverlay),
    content_hash: u64,

    fn hashBool(hasher: *std.hash.Wyhash, val: bool) void {
        hasher.update(&.{@intFromBool(val)});
    }

    fn hashEnum(hasher: *std.hash.Wyhash, val: anytype) void {
        const b: u8 = @intCast(@backingInt(val));
        hasher.update(&.{b});
    }

    fn hashOptInt(
        hasher: *std.hash.Wyhash,
        comptime T: type,
        val: ?T,
    ) void {
        if (val) |v| {
            hasher.update(&.{1});
            hasher.update(std.mem.asBytes(&v));
        } else {
            hasher.update(&.{0});
        }
    }

    fn hashInfobar(
        hasher: *std.hash.Wyhash,
        m: tui.infobar.InfobarModel,
    ) void {
        hashOptInt(hasher, usize, m.visible_pos);
        hasher.update(std.mem.asBytes(&m.visible_count));
        hashBool(hasher, m.is_loading);
        hasher.update(m.filename);
        hasher.update(&.{0});
        hashBool(hasher, m.is_raw_jpeg_pair);
        hashEnum(hasher, m.classification);
        hashEnum(hasher, m.view_mode);
        hasher.update(std.mem.asBytes(&m.image_w));
        hasher.update(std.mem.asBytes(&m.image_h));
        hasher.update(std.mem.asBytes(&@as(u32, @bitCast(m.zoom_factor))));
        hashEnum(hasher, m.fit_mode);
        hashBool(hasher, m.is_manual_zoom);
        hashEnum(hasher, m.scale_filter);
        hasher.update(std.mem.asBytes(&@as(u32, @bitCast(m.rotation_deg))));
        hashBool(hasher, m.has_edits);
        hashBool(hasher, m.compare_original);
        hashBool(hasher, m.slideshow_active);
        hashBool(hasher, m.slideshow_paused);
        hasher.update(m.notification);
        hasher.update(&.{0});
    }

    fn init(
        layout: ViewportLayout,
        infobar_pos: InfobarPosition,
        image: UiImageState,
        infobar_model: tui.infobar.InfobarModel,
        app_state: *const AppState,
        active_overlay: ActiveOverlay,
    ) UiRenderKey {
        var hasher = std.hash.Wyhash.init(0);
        hashInfobar(&hasher, infobar_model);

        switch (active_overlay) {
            .none => {},
            .palette => {
                const pal = &app_state.viewer.ui.palette;
                if (pal.visibleMode()) |mode| {
                    hashEnum(&hasher, std.meta.activeTag(mode));
                    switch (mode) {
                        .prompt => |kind| {
                            hashEnum(&hasher, std.meta.activeTag(kind));
                            switch (kind) {
                                .edit_param => |param| hashEnum(&hasher, param),
                                .go_to_image, .slideshow_interval => {},
                            }
                        },
                        .files, .actions, .directory_navigator => {},
                    }
                }
                hasher.update(std.mem.asBytes(&pal.selected_idx));
                hasher.update(pal.query.items);
                hasher.update(&.{0});
                hasher.update(pal.current_nav_dir.items);
                hasher.update(&.{0});
                hasher.update(std.mem.asBytes(&pal.matches.items.len));
                if (pal.matches.items.len <= 32) {
                    hasher.update(std.mem.sliceAsBytes(pal.matches.items));
                } else {
                    const sel = @min(
                        pal.selected_idx,
                        pal.matches.items.len - 1,
                    );
                    const start = sel -| 16;
                    const end = @min(start + 32, pal.matches.items.len);
                    hasher.update(std.mem.sliceAsBytes(
                        pal.matches.items[start..end],
                    ));
                }
                hasher.update(std.mem.asBytes(&pal.dir_items.items.len));
                hasher.update(std.mem.asBytes(&pal.current_dir_image_count));
                const dir_gen = pal.dir_scan_generation.load(.monotonic);
                const dir_scans = pal.active_dir_scans.load(.monotonic);
                hasher.update(std.mem.asBytes(&dir_gen));
                hasher.update(std.mem.asBytes(&dir_scans));
                hasher.update(std.mem.asBytes(
                    &app_state.viewer.navigation.items.len,
                ));
            },
            .stats => |s| {
                hasher.update(s.protocol_label);
                hasher.update(&.{0});
                hashEnum(&hasher, std.meta.activeTag(s.quality_stats));
                switch (s.quality_stats) {
                    .unsupported, .calibrating => {},
                    .full_only, .armed_on_motion, .interactive_active => |ms| {
                        hasher.update(std.mem.asBytes(&@as(
                            u64,
                            @bitCast(ms),
                        )));
                    },
                }
                hasher.update(std.mem.asBytes(&s.viewport_cols));
                hasher.update(std.mem.asBytes(&s.viewport_rows));
                hasher.update(std.mem.asBytes(&s.viewport_px_w));
                hasher.update(std.mem.asBytes(&s.viewport_px_h));
                hasher.update(std.mem.asBytes(&s.cell_px_w));
                hasher.update(std.mem.asBytes(&s.cell_px_h));
                hasher.update(std.mem.asBytes(&@as(
                    u64,
                    @bitCast(s.gpu_pass_ms),
                )));
                hasher.update(std.mem.asBytes(&@as(
                    u64,
                    @bitCast(s.term_encode_ms),
                )));
                hasher.update(std.mem.asBytes(&@as(u64, @bitCast(s.read_ms))));
                hasher.update(std.mem.asBytes(&@as(
                    u64,
                    @bitCast(s.decode_ms),
                )));
                hasher.update(std.mem.asBytes(&@as(
                    u64,
                    @bitCast(s.upload_ms),
                )));
                hasher.update(std.mem.asBytes(&s.vram_bytes));
                hasher.update(std.mem.asBytes(&s.cached_entries));
                hasher.update(std.mem.asBytes(&s.total_images));
                hashBool(&hasher, s.debug_show_thumb);
            },
            .details => |d| {
                hasher.update(d.filename);
                hasher.update(&.{0});
                hasher.update(d.source_path);
                hasher.update(&.{0});
                hasher.update(std.mem.asBytes(&d.width));
                hasher.update(std.mem.asBytes(&d.height));
                hashOptInt(&hasher, u64, d.file_size_bytes);
                hashEnum(&hasher, d.classification);
                hasher.update(std.mem.asBytes(&d.zoom_pct));
                hasher.update(std.mem.asBytes(&d.rotation_deg));
                hasher.update(d.filter_name);
            },
        }

        return .{
            .cols = layout.cols,
            .rows = layout.rows,
            .infobar_pos = infobar_pos,
            .image = image,
            .overlay = std.meta.activeTag(active_overlay),
            .content_hash = hasher.final(),
        };
    }

    fn eql(a: UiRenderKey, b: UiRenderKey) bool {
        return std.meta.eql(a, b);
    }
};

const KittyPixelOffset = struct {
    x: u16,
    y: u16,
};

const KittyVaxisState = struct {
    image: vaxis.Image,
    crop: ImageCellCrop,
    half_res: bool = false,
    pixel_offset: ?KittyPixelOffset = null,
    pending_free_id: ?u32 = null,
};

const PostRenderState = struct {
    payload: CachedPostRenderPayload = .{},
    crop: ImageCellCrop,
    pixel_dims: PositiveDimsU32,
    kitty_fallback: ?termgfx.TransportMode = null,
};

const PresentationContent = union(enum) {
    none,
    kitty_vaxis: KittyVaxisState,
    halfblocks: CachedHalfblocks,
    post_render: PostRenderState,
};

const PresentationState = struct {
    last_key: ?RenderKey = null,
    last_ui_key: ?UiRenderKey = null,
    content: PresentationContent = .none,
    warned_local_kitty_fallback: bool = false,
    needs_retransmit: bool = false,

    fn deinit(
        self: *PresentationState,
        gpa: std.mem.Allocator,
        io: std.Io,
        vx: *vaxis.Vaxis,
        tty_writer: *std.Io.Writer,
    ) void {
        self.clearImage(gpa, io, vx, tty_writer);
    }

    fn flushPendingKittyFree(
        self: *PresentationState,
        vx: *vaxis.Vaxis,
        tty_writer: *std.Io.Writer,
    ) void {
        switch (self.content) {
            .kitty_vaxis => |*kv| {
                if (kv.pending_free_id) |old_id| {
                    vx.freeImage(tty_writer, old_id);
                    kv.pending_free_id = null;
                }
            },
            .none, .halfblocks, .post_render => {},
        }
    }

    fn clearContent(
        self: *PresentationState,
        gpa: std.mem.Allocator,
        io: std.Io,
        vx: *vaxis.Vaxis,
        tty_writer: *std.Io.Writer,
    ) void {
        switch (self.content) {
            .none => {},
            .kitty_vaxis => |*kv| {
                if (kv.pending_free_id) |old_id| {
                    vx.freeImage(tty_writer, old_id);
                }
                vx.freeImage(tty_writer, kv.image.id);
            },
            .halfblocks => |*hb| hb.deinit(gpa),
            .post_render => |*pr| {
                if (pr.kitty_fallback) |tr| {
                    emitKittyDeleteFallback(tty_writer, tr);
                }
                pr.payload.deinit(gpa, io);
            },
        }
        self.content = .none;
    }

    fn clearImage(
        self: *PresentationState,
        gpa: std.mem.Allocator,
        io: std.Io,
        vx: *vaxis.Vaxis,
        tty_writer: *std.Io.Writer,
    ) void {
        self.last_key = null;
        self.needs_retransmit = false;
        self.clearContent(gpa, io, vx, tty_writer);
    }

    fn hasActiveContent(self: *const PresentationState) bool {
        return switch (self.content) {
            .none => false,
            .kitty_vaxis, .halfblocks, .post_render => true,
        };
    }

    fn uiImageState(
        self: *const PresentationState,
        has_quad: bool,
    ) UiImageState {
        if (!has_quad) return .none;
        return switch (self.content) {
            .none => .none,
            .kitty_vaxis => |kv| .{
                .kitty = .{ .id = kv.image.id, .crop = kv.crop },
            },
            .halfblocks => |hb| .{ .other = hb.crop },
            .post_render => |pr| .{ .other = pr.crop },
        };
    }

    fn markPostRenderDirty(self: *PresentationState) void {
        switch (self.content) {
            .post_render => |*pr| {
                if (pr.payload.is_one_shot and
                    pr.payload.bytes.items.len == 0)
                {
                    self.last_key = null;
                    self.needs_retransmit = true;
                } else {
                    pr.payload.dirty = true;
                }
            },
            .none, .kitty_vaxis, .halfblocks => {},
        }
    }

    fn ensureHalfblocks(
        self: *PresentationState,
        gpa: std.mem.Allocator,
        io: std.Io,
        vx: *vaxis.Vaxis,
        tty_writer: *std.Io.Writer,
    ) *CachedHalfblocks {
        switch (self.content) {
            .halfblocks => |*hb| return hb,
            .none, .kitty_vaxis, .post_render => {
                self.clearContent(gpa, io, vx, tty_writer);
                self.content = .{ .halfblocks = .{} };
                return &self.content.halfblocks;
            },
        }
    }

    fn ensurePostRender(
        self: *PresentationState,
        gpa: std.mem.Allocator,
        io: std.Io,
        vx: *vaxis.Vaxis,
        tty_writer: *std.Io.Writer,
        crop: ImageCellCrop,
        pixel_dims: PositiveDimsU32,
        kitty_fallback: ?termgfx.TransportMode,
    ) *CachedPostRenderPayload {
        switch (self.content) {
            .post_render => |*pr| {
                const shrunk = pixel_dims.w < pr.pixel_dims.w or
                    pixel_dims.h < pr.pixel_dims.h;
                if (!pr.crop.eql(crop) or shrunk) {
                    // Wipe stale Sixel/iTerm2/Kitty-fallback margins when the
                    // cropped cell rectangle shifts or pixel extents shrink.
                    if (pr.kitty_fallback) |tr| {
                        emitKittyDeleteFallback(tty_writer, tr);
                    }
                    vx.queueRefresh();
                }
                pr.crop = crop;
                pr.pixel_dims = pixel_dims;
                pr.kitty_fallback = kitty_fallback;
                pr.payload.clear(io);
                return &pr.payload;
            },
            .none, .kitty_vaxis, .halfblocks => {
                self.clearContent(gpa, io, vx, tty_writer);
                self.content = .{
                    .post_render = .{
                        .crop = crop,
                        .pixel_dims = pixel_dims,
                        .kitty_fallback = kitty_fallback,
                    },
                };
                return &self.content.post_render.payload;
            },
        }
    }

    fn setKittyImage(
        self: *PresentationState,
        gpa: std.mem.Allocator,
        io: std.Io,
        vx: *vaxis.Vaxis,
        tty_writer: *std.Io.Writer,
        new_img: vaxis.Image,
        crop: ImageCellCrop,
        half_res: bool,
        pixel_offset: ?KittyPixelOffset,
    ) void {
        switch (self.content) {
            .kitty_vaxis => |*kv| {
                // Defer freeing the previous Kitty image until after
                // `vx.render()` places `new_img` inside Synchronized Output,
                // preventing a black flash between `a=d` and `a=p`.
                if (kv.pending_free_id) |old_id| {
                    vx.freeImage(tty_writer, old_id);
                }
                kv.pending_free_id = kv.image.id;
                kv.image = new_img;
                kv.crop = crop;
                kv.half_res = half_res;
                kv.pixel_offset = pixel_offset;
            },
            .none, .halfblocks, .post_render => {
                self.clearContent(gpa, io, vx, tty_writer);
                self.content = .{
                    .kitty_vaxis = .{
                        .image = new_img,
                        .crop = crop,
                        .half_res = half_res,
                        .pixel_offset = pixel_offset,
                    },
                };
            },
        }
    }
};

const ReadbackPlan = struct {
    region: ?ReadbackRegion = null,
    crop: ImageCellCrop,
    pixel_offset: ?KittyPixelOffset = null,
};

/// Computes the GPU download sub-rect and placement crop for one offscreen
/// frame so the GPU only reads back visible pixels (trimming letterbox margins
/// and sub-cell transparent padding for Kitty/iTerm2 full-res frames).
fn planGpuReadback(
    active: ActiveImageQuad,
    cell_px: termgfx.CellPixelSize,
    protocol: termgfx.Protocol,
    half_res: bool,
) ReadbackPlan {
    if (half_res) return .{ .crop = active.present_crop };
    const sub_opt: ?ImageCellCrop.ReadbackSubRect = switch (protocol) {
        .kitty, .iterm2 => ImageCellCrop.visiblePixelSubRect(
            active.render_crop,
            active.visible_rect,
            cell_px,
        ) orelse ImageCellCrop.cellAlignedSubRect(
            active.render_crop,
            active.present_crop,
            cell_px,
        ),
        .sixel, .halfblocks => if (active.render_crop.eql(
            active.present_crop,
        ))
            null
        else
            ImageCellCrop.cellAlignedSubRect(
                active.render_crop,
                active.present_crop,
                cell_px,
            ),
    };
    const sub = sub_opt orelse return .{ .crop = active.render_crop };
    const is_full_tex = sub.x == 0 and sub.y == 0 and
        sub.dims.w == active.render_crop.px.w and
        sub.dims.h == active.render_crop.px.h;
    const px_off: ?KittyPixelOffset = if (sub.x_off > 0 or sub.y_off > 0) .{
        .x = std.math.lossyCast(u16, sub.x_off),
        .y = std.math.lossyCast(u16, sub.y_off),
    } else null;
    return .{
        .region = if (is_full_tex) null else .{
            .x = sub.x,
            .y = sub.y,
            .w = sub.dims.w,
            .h = sub.dims.h,
        },
        .crop = sub.crop,
        .pixel_offset = px_off,
    };
}

const ReadbackPayloadFormat = union(enum) {
    rgba,
    png_filtered: bool,
    sixel_keys,
};

/// Pure CPU pixel view passed to off-thread terminal protocol encoders (zero
/// GPU handle fields). `format` distinguishes raw RGBA32 pixels, GPU-filtered
/// PNG scanlines (`png_filtered`), and GPU-quantized Sixel 15-bit RGB555 keys
/// (`sixel_keys`).
const CpuReadback = struct {
    pixels: []const u8,
    pitch: usize,
    dims: PositiveDimsU32,
    format: ReadbackPayloadFormat = .rgba,
};

fn wrapReadbackSurface(readback: CpuReadback) !sdl.Surface {
    const w_i32 = std.math.cast(i32, readback.dims.w) orelse
        return error.InvalidDimensions;
    const h_i32 = std.math.cast(i32, readback.dims.h) orelse
        return error.InvalidDimensions;
    const pitch_i32 = std.math.cast(i32, readback.pitch) orelse
        return error.InvalidPitch;
    return sdl.Surface.createFrom(
        w_i32,
        h_i32,
        sdl.PixelFormat.rgba32,
        @constCast(readback.pixels.ptr),
        pitch_i32,
    ) orelse return error.SurfaceCreationFailed;
}

const libdeflate_png_backend: ?termgfx.PngZlibBackend =
    if (deflate.available) .{
        .compress_zlib = deflate.zlibCompressAlloc,
        .crc32_chunk = deflate.crc32Chunk,
        .level = 1,
    } else null;

fn encodeReadbackPng(
    gpa: std.mem.Allocator,
    io: std.Io,
    readback: CpuReadback,
    quality: Quality,
    compressed: bool,
) ![]u8 {
    const mode: termgfx.FastPngMode = if (compressed)
        .level_1
    else switch (quality) {
        .full => .level_1,
        .interactive => .huffman,
    };
    switch (readback.format) {
        .png_filtered => |opaque_rgb24| return termgfx
            .encodeFilteredPngParallelAlloc(
            gpa,
            io,
            readback.pixels,
            readback.dims,
            opaque_rgb24,
            mode,
            libdeflate_png_backend,
        ),
        .rgba => {},
        .sixel_keys => unreachable,
    }
    const is_opaque = termgfx.isRgbaOpaque(
        readback.pixels,
        readback.pitch,
        readback.dims,
    );
    const filter: termgfx.PngFilter = if (compressed) .paeth else .sub;
    return termgfx.encodeFastPngParallelAlloc(
        gpa,
        io,
        readback.pixels,
        readback.pitch,
        readback.dims,
        is_opaque,
        mode,
        filter,
        libdeflate_png_backend,
    );
}

fn wantsGpuPngFilter(
    target: ResolvedTarget,
    compress: CompressionMode,
) ?PngFilterType {
    const compressed = compress.isCompressed(target.is_remote);
    // On the GPU, Paeth is virtually the same speed as Sub while producing
    // 5-12% smaller PNGs, so use Paeth for all GPU-filtered PNGs.
    return switch (target.protocol) {
        .kitty => switch (resolveKittyTransfer(target, compress)) {
            .direct => .paeth,
            .auto => if (target.is_remote) .paeth else null,
            .direct_rgba, .shm, .temp_file => null,
        },
        // Local/uncompressed iTerm2 always encodes PNG; compressed/SSH iTerm2
        // prefers JPEG for opaque photos and falls back to PNG only on alpha.
        .iterm2 => if (!compressed) .paeth else null,
        .sixel, .halfblocks => null,
    };
}

fn resolveKittyTransfer(
    target: ResolvedTarget,
    compress: CompressionMode,
) KittyTransferMode {
    return switch (target.kitty_transfer) {
        .shm, .temp_file => target.kitty_transfer,
        .auto => switch (compress) {
            .auto => .auto,
            .always => .direct,
            .never => if (target.is_remote) .direct_rgba else .auto,
        },
        .direct, .direct_rgba => switch (compress) {
            .auto => target.kitty_transfer,
            .always => .direct,
            .never => .direct_rgba,
        },
    };
}

fn encodeVaxisKittyPngPayload(
    encode_alloc: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    readback: CpuReadback,
    quality: Quality,
    compressed: bool,
    w_u16: u16,
    h_u16: u16,
) !EncodedPayload {
    const png = try encodeReadbackPng(
        encode_alloc,
        io,
        readback,
        quality,
        compressed,
    );
    defer encode_alloc.free(png);
    const b64 = try gpa.alloc(u8, termgfx.base64.calcSize(png.len));
    errdefer gpa.free(b64);
    _ = termgfx.base64.encodeParallel(io, b64, png);
    return .{
        .vaxis_kitty_pre_encoded = .{
            .b64 = b64,
            .w = w_u16,
            .h = h_u16,
            .format = .png,
        },
    };
}

fn encodeVaxisKittyRawPayload(
    encode_alloc: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    readback: CpuReadback,
    w_u16: u16,
    h_u16: u16,
) !EncodedPayload {
    if (w_u16 == 0 or h_u16 == 0) return error.InvalidDimensions;
    const row_bytes: usize = @as(usize, w_u16) * 4;
    if (readback.pitch < row_bytes) return error.InvalidPitch;
    const h_usize: usize = @as(usize, h_u16);
    const required_bytes: u64 =
        @as(u64, h_usize - 1) *| @as(u64, readback.pitch) +|
        @as(u64, row_bytes);
    if (required_bytes > readback.pixels.len) return error.BufferTooSmall;

    const is_opaque = termgfx.isRgbaOpaque(
        readback.pixels,
        readback.pitch,
        readback.dims,
    );
    if (is_opaque) {
        const rgb_row_bytes: usize = @as(usize, w_u16) * 3;
        const rgb_bytes = std.math.mul(usize, rgb_row_bytes, h_usize) catch
            return error.DimensionsTooLarge;
        const packed_rgb = try encode_alloc.alloc(u8, rgb_bytes);
        defer encode_alloc.free(packed_rgb);
        const rgb = termgfx.packRgbaToRgb24(
            packed_rgb,
            readback.pixels,
            readback.pitch,
            readback.dims,
        );
        const b64 = try gpa.alloc(u8, termgfx.base64.calcSize(rgb.len));
        errdefer gpa.free(b64);
        _ = termgfx.base64.encodeParallel(io, b64, rgb);
        return .{
            .vaxis_kitty_pre_encoded = .{
                .b64 = b64,
                .w = w_u16,
                .h = h_u16,
                .format = .rgb,
            },
        };
    }

    const total_bytes = std.math.mul(usize, row_bytes, h_usize) catch
        return error.DimensionsTooLarge;
    const b64 = try gpa.alloc(u8, termgfx.base64.calcSize(total_bytes));
    errdefer gpa.free(b64);
    if (readback.pitch == row_bytes) {
        _ = termgfx.base64.encodeParallel(
            io,
            b64,
            readback.pixels[0..total_bytes],
        );
    } else {
        const packed_rgba = try encode_alloc.alloc(u8, total_bytes);
        defer encode_alloc.free(packed_rgba);
        for (0..h_usize) |row| {
            const src_start = row * readback.pitch;
            const dst_start = row * row_bytes;
            @memcpy(
                packed_rgba[dst_start .. dst_start + row_bytes],
                readback.pixels[src_start .. src_start + row_bytes],
            );
        }
        _ = termgfx.base64.encodeParallel(io, b64, packed_rgba);
    }
    return .{
        .vaxis_kitty_pre_encoded = .{
            .b64 = b64,
            .w = w_u16,
            .h = h_u16,
            .format = .rgba,
        },
    };
}

fn transmitVaxisKittyTransfer(
    frame_allocator: std.mem.Allocator,
    io: std.Io,
    vx: *vaxis.Vaxis,
    tty_writer: *std.Io.Writer,
    transfer: core.preview.KittyTransferResult,
    w_u16: u16,
    h_u16: u16,
) !vaxis.Image {
    errdefer transfer.cleanup(io);
    const med: vaxis.Image.TransmitMedium = switch (transfer.kind) {
        .shared_memory => .shared_mem,
        .temp_file => .temp_file,
    };
    return vx.transmitLocalImagePath(
        frame_allocator,
        tty_writer,
        transfer.name(),
        w_u16,
        h_u16,
        med,
        .rgba,
    );
}

fn encodeReadbackIterm2(
    gpa: std.mem.Allocator,
    io: std.Io,
    readback: CpuReadback,
    quality: Quality,
    use_jpeg: bool,
) ![]u8 {
    const mode: termgfx.FastPngMode = if (use_jpeg)
        .level_1
    else switch (quality) {
        .full => .level_1,
        .interactive => .huffman,
    };
    switch (readback.format) {
        .png_filtered => |opaque_rgb24| return termgfx
            .encodeFilteredPngParallelAlloc(
            gpa,
            io,
            readback.pixels,
            readback.dims,
            opaque_rgb24,
            mode,
            libdeflate_png_backend,
        ),
        .rgba => {},
        .sixel_keys => unreachable,
    }
    const is_opaque = termgfx.isRgbaOpaque(
        readback.pixels,
        readback.pitch,
        readback.dims,
    );
    if (use_jpeg and is_opaque) {
        const jpeg_quality: u8 = switch (quality) {
            .full => 85,
            .interactive => 70,
        };
        const surf = try wrapReadbackSurface(readback);
        defer surf.destroy();
        if (try surf.encodeJpegAlloc(gpa, jpeg_quality)) |jpeg| {
            return jpeg;
        }
    }
    const filter: termgfx.PngFilter = if (use_jpeg) .paeth else .sub;
    return termgfx.encodeFastPngParallelAlloc(
        gpa,
        io,
        readback.pixels,
        readback.pitch,
        readback.dims,
        is_opaque,
        mode,
        filter,
        libdeflate_png_backend,
    );
}

fn writePostRenderKittyRaw(
    frame_allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    readback: CpuReadback,
    opts: termgfx.PreviewOptions,
) !void {
    if (termgfx.isRgbaOpaque(readback.pixels, readback.pitch, readback.dims)) {
        const w: usize = @intCast(readback.dims.w);
        const h: usize = @intCast(readback.dims.h);
        const rgb_row = w * 3;
        const rgb_buf = try frame_allocator.alloc(u8, rgb_row * h);
        defer frame_allocator.free(rgb_buf);
        const rgb = termgfx.packRgbaToRgb24(
            rgb_buf,
            readback.pixels,
            readback.pitch,
            readback.dims,
        );
        try termgfx.writePreview(writer, .{
            .kitty = .{
                .medium = .{
                    .direct_rgb = .{
                        .rgb_pixels = rgb,
                        .pitch = rgb_row,
                    },
                },
                .dims = readback.dims,
                .image_id = 1,
            },
        }, opts);
    } else {
        try termgfx.writePreview(writer, .{
            .kitty = .{
                .medium = .{
                    .direct_rgba = .{
                        .rgba_pixels = readback.pixels,
                        .pitch = readback.pitch,
                    },
                },
                .dims = readback.dims,
                .image_id = 1,
            },
        }, opts);
    }
}

const EncodeJob = struct {
    pixels_buf: []u8,
    pixels_len: usize,
    pitch: u32,
    dims: PositiveDimsU32,
    format: ReadbackPayloadFormat = .rgba,
    crop: ImageCellCrop,
    pixel_offset: ?KittyPixelOffset = null,
    layout: ViewportLayout,
    key: RenderKey,
    quality: Quality,
    half_res: bool,
    target: ResolvedTarget,
    compress: CompressionMode,
    vaxis_kitty_direct: bool,
    generation: u64 = 0,
    gpu_pass_ms: f64,

    fn readback(self: *const EncodeJob) CpuReadback {
        return .{
            .pixels = self.pixels_buf[0..self.pixels_len],
            .pitch = self.pitch,
            .dims = self.dims,
            .format = self.format,
        };
    }

    fn deinit(self: *EncodeJob, gpa: std.mem.Allocator) void {
        gpa.free(self.pixels_buf);
        self.pixels_buf = &.{};
        self.pixels_len = 0;
    }
};

const EncodedPayload = union(enum) {
    vaxis_kitty_pre_encoded: struct {
        b64: []u8,
        w: u16,
        h: u16,
        format: vaxis.Image.TransmitFormat,
    },
    vaxis_kitty_transfer: struct {
        transfer: ?core.preview.KittyTransferResult,
        w: u16,
        h: u16,
    },
    post_render: struct {
        bytes: std.ArrayList(u8),
        display_dims: PositiveDimsU32,
        kitty_fallback: ?termgfx.TransportMode,
        pending_transfer: ?core.preview.KittyTransferResult = null,
        is_one_shot: bool = false,
    },

    fn deinit(self: *EncodedPayload, gpa: std.mem.Allocator, io: std.Io) void {
        switch (self.*) {
            .vaxis_kitty_pre_encoded => |*k| {
                gpa.free(k.b64);
                k.b64 = &.{};
            },
            .vaxis_kitty_transfer => |*t| {
                if (t.transfer) |tr| {
                    tr.cleanup(io);
                    t.transfer = null;
                }
            },
            .post_render => |*pr| {
                if (pr.pending_transfer) |tr| {
                    tr.cleanup(io);
                    pr.pending_transfer = null;
                }
                pr.bytes.deinit(gpa);
            },
        }
    }
};

const EncodedFrame = struct {
    payload: EncodedPayload,
    crop: ImageCellCrop,
    key: RenderKey,
    quality: Quality,
    half_res: bool,
    pixel_offset: ?KittyPixelOffset = null,
    generation: u64,
    encode_ms: f64,
    gpu_pass_ms: f64,
    local_kitty_fallback_err: ?anyerror = null,

    fn deinit(self: *EncodedFrame, gpa: std.mem.Allocator, io: std.Io) void {
        self.payload.deinit(gpa, io);
    }
};

fn encodeJobOffThread(
    gpa: std.mem.Allocator,
    encode_alloc: std.mem.Allocator,
    io: std.Io,
    job: *const EncodeJob,
) !EncodedFrame {
    const enc_start = std.Io.Clock.awake.now(io);
    const readback = job.readback();
    const compressed = job.compress.isCompressed(job.target.is_remote);
    var fallback_err: ?anyerror = null;

    const payload: EncodedPayload = switch (job.target.protocol) {
        .halfblocks => unreachable,
        .kitty => blk: {
            const eff_transfer = resolveKittyTransfer(
                job.target,
                job.compress,
            );
            if (job.vaxis_kitty_direct and
                readback.dims.w <= std.math.maxInt(u16) and
                readback.dims.h <= std.math.maxInt(u16))
            {
                const w_u16: u16 = @intCast(readback.dims.w);
                const h_u16: u16 = @intCast(readback.dims.h);
                break :blk switch (eff_transfer) {
                    .direct_rgba => try encodeVaxisKittyRawPayload(
                        encode_alloc,
                        gpa,
                        io,
                        readback,
                        w_u16,
                        h_u16,
                    ),
                    .direct => try encodeVaxisKittyPngPayload(
                        encode_alloc,
                        gpa,
                        io,
                        readback,
                        job.quality,
                        compressed,
                        w_u16,
                        h_u16,
                    ),
                    .shm => shm_blk: {
                        const surf = try wrapReadbackSurface(readback);
                        defer surf.destroy();
                        const transfer = try core.preview.writeSurfaceKittyShm(
                            io,
                            surf,
                            readback.dims,
                        );
                        break :shm_blk .{
                            .vaxis_kitty_transfer = .{
                                .transfer = transfer,
                                .w = w_u16,
                                .h = h_u16,
                            },
                        };
                    },
                    .temp_file => tmp_blk: {
                        const surf = try wrapReadbackSurface(readback);
                        defer surf.destroy();
                        const transfer =
                            try core.preview.writeSurfaceKittyTempFile(
                                io,
                                surf,
                                readback.dims,
                            );
                        break :tmp_blk .{
                            .vaxis_kitty_transfer = .{
                                .transfer = transfer,
                                .w = w_u16,
                                .h = h_u16,
                            },
                        };
                    },
                    .auto => auto_blk: {
                        if (job.target.is_remote) {
                            break :auto_blk try encodeVaxisKittyPngPayload(
                                encode_alloc,
                                gpa,
                                io,
                                readback,
                                job.quality,
                                compressed,
                                w_u16,
                                h_u16,
                            );
                        }
                        const surf = try wrapReadbackSurface(readback);
                        defer surf.destroy();
                        if (core.preview.writeSurfaceKittyLocal(
                            io,
                            surf,
                            readback.dims,
                        )) |transfer| {
                            break :auto_blk .{
                                .vaxis_kitty_transfer = .{
                                    .transfer = transfer,
                                    .w = w_u16,
                                    .h = h_u16,
                                },
                            };
                        } else |err| {
                            fallback_err = err;
                            break :auto_blk switch (job.compress) {
                                .never => try encodeVaxisKittyRawPayload(
                                    encode_alloc,
                                    gpa,
                                    io,
                                    readback,
                                    w_u16,
                                    h_u16,
                                ),
                                .auto,
                                .always,
                                => try encodeVaxisKittyPngPayload(
                                    encode_alloc,
                                    gpa,
                                    io,
                                    readback,
                                    job.quality,
                                    compressed,
                                    w_u16,
                                    h_u16,
                                ),
                            };
                        }
                    },
                };
            }

            const display_dims = if (job.half_res)
                job.crop.px
            else
                readback.dims;
            var aw = std.Io.Writer.Allocating.init(gpa);
            errdefer aw.deinit();
            var pending_transfer: ?core.preview.KittyTransferResult = null;
            errdefer if (pending_transfer) |tr| tr.cleanup(io);
            var is_one_shot = false;

            const opts: termgfx.PreviewOptions = .{
                .transport = job.target.transport,
                .cell_dims = .{
                    .cols = job.crop.cols,
                    .rows = job.crop.rows,
                },
                .cell_px = job.layout.cell_px,
            };
            switch (eff_transfer) {
                .direct => {
                    const png = try encodeReadbackPng(
                        encode_alloc,
                        io,
                        readback,
                        job.quality,
                        compressed,
                    );
                    defer encode_alloc.free(png);
                    try termgfx.writePreview(&aw.writer, .{
                        .kitty = .{
                            .medium = .{ .direct_png = png },
                            .dims = readback.dims,
                            .image_id = 1,
                        },
                    }, opts);
                },
                .direct_rgba => try writePostRenderKittyRaw(
                    encode_alloc,
                    &aw.writer,
                    readback,
                    opts,
                ),
                .shm => {
                    const surf = try wrapReadbackSurface(readback);
                    defer surf.destroy();
                    const transfer = try core.preview.writeSurfaceKittyShm(
                        io,
                        surf,
                        readback.dims,
                    );
                    pending_transfer = transfer;
                    is_one_shot = true;
                    try termgfx.writePreview(&aw.writer, .{
                        .kitty = .{
                            .medium = .{ .shared_memory = transfer.name() },
                            .dims = readback.dims,
                            .image_id = 1,
                        },
                    }, opts);
                },
                .temp_file => {
                    const surf = try wrapReadbackSurface(readback);
                    defer surf.destroy();
                    const transfer =
                        try core.preview.writeSurfaceKittyTempFile(
                            io,
                            surf,
                            readback.dims,
                        );
                    pending_transfer = transfer;
                    is_one_shot = true;
                    try termgfx.writePreview(&aw.writer, .{
                        .kitty = .{
                            .medium = .{ .temp_file = transfer.name() },
                            .dims = readback.dims,
                            .image_id = 1,
                        },
                    }, opts);
                },
                .auto => if (job.target.is_remote) {
                    const png = try encodeReadbackPng(
                        encode_alloc,
                        io,
                        readback,
                        job.quality,
                        compressed,
                    );
                    defer encode_alloc.free(png);
                    try termgfx.writePreview(&aw.writer, .{
                        .kitty = .{
                            .medium = .{ .direct_png = png },
                            .dims = readback.dims,
                            .image_id = 1,
                        },
                    }, opts);
                } else {
                    try writePostRenderKittyRaw(
                        encode_alloc,
                        &aw.writer,
                        readback,
                        opts,
                    );
                },
            }
            try aw.writer.flush();
            break :blk .{
                .post_render = .{
                    .bytes = aw.toArrayList(),
                    .display_dims = display_dims,
                    .kitty_fallback = job.target.transport,
                    .pending_transfer = pending_transfer,
                    .is_one_shot = is_one_shot,
                },
            };
        },
        .sixel => blk: {
            var aw = std.Io.Writer.Allocating.init(gpa);
            errdefer aw.deinit();
            const sixel_payload: termgfx.SixelPixelsPayload =
                switch (readback.format) {
                    .sixel_keys => .{
                        .allocator = encode_alloc,
                        .io = io,
                        .dims = readback.dims,
                        .pre_quantized_keys = readback.pixels,
                    },
                    .rgba => .{
                        .allocator = encode_alloc,
                        .io = io,
                        .rgba_pixels = readback.pixels,
                        .pitch = readback.pitch,
                        .dims = readback.dims,
                    },
                    .png_filtered => unreachable,
                };
            try termgfx.writePreview(
                &aw.writer,
                .{ .sixel = sixel_payload },
                .{ .transport = job.target.transport },
            );
            try aw.writer.flush();
            break :blk .{
                .post_render = .{
                    .bytes = aw.toArrayList(),
                    .display_dims = readback.dims,
                    .kitty_fallback = null,
                },
            };
        },
        .iterm2 => blk: {
            const display_dims = if (job.half_res)
                job.crop.px
            else
                readback.dims;
            const use_jpeg = job.compress.isCompressed(job.target.is_remote);
            const img_bytes = try encodeReadbackIterm2(
                encode_alloc,
                io,
                readback,
                job.quality,
                use_jpeg,
            );
            defer encode_alloc.free(img_bytes);
            var aw = std.Io.Writer.Allocating.init(gpa);
            errdefer aw.deinit();
            try termgfx.writePreview(
                &aw.writer,
                .{
                    .iterm2 = .{
                        .image_bytes = img_bytes,
                        .dims = display_dims,
                    },
                },
                .{ .transport = job.target.transport },
            );
            try aw.writer.flush();
            break :blk .{
                .post_render = .{
                    .bytes = aw.toArrayList(),
                    .display_dims = display_dims,
                    .kitty_fallback = null,
                },
            };
        },
    };

    const enc_end = std.Io.Clock.awake.now(io);
    return .{
        .payload = payload,
        .crop = job.crop,
        .key = job.key,
        .quality = job.quality,
        .half_res = job.half_res,
        .pixel_offset = job.pixel_offset,
        .generation = job.generation,
        .encode_ms = state_pkg.durationToMs(enc_start.durationTo(enc_end)),
        .gpu_pass_ms = job.gpu_pass_ms,
        .local_kitty_fallback_err = fallback_err,
    };
}

fn commitEncodedFrame(
    gpa: std.mem.Allocator,
    frame_allocator: std.mem.Allocator,
    io: std.Io,
    vx: *vaxis.Vaxis,
    tty_writer: *std.Io.Writer,
    pres: *PresentationState,
    frame: *EncodedFrame,
) !void {
    if (frame.local_kitty_fallback_err) |err| {
        if (!pres.warned_local_kitty_fallback) {
            pres.warned_local_kitty_fallback = true;
            std.log.warn(
                "Local Kitty transfer unavailable ({s}); falling back to " ++
                    "direct",
                .{@errorName(err)},
            );
        }
    }
    switch (frame.payload) {
        .vaxis_kitty_pre_encoded => |k| {
            const img = try vx.transmitPreEncodedImage(
                tty_writer,
                k.b64,
                k.w,
                k.h,
                k.format,
            );
            pres.setKittyImage(
                gpa,
                io,
                vx,
                tty_writer,
                img,
                frame.crop,
                frame.half_res,
                frame.pixel_offset,
            );
        },
        .vaxis_kitty_transfer => |*t| {
            const transfer = t.transfer orelse return;
            // Ownership transfers to `transmitVaxisKittyTransfer` (cleans up
            // on error; terminal unlinks on success) before the call so
            // `frame.deinit` never double-cleans or unlinks `""`.
            t.transfer = null;
            const img = try transmitVaxisKittyTransfer(
                frame_allocator,
                io,
                vx,
                tty_writer,
                transfer,
                t.w,
                t.h,
            );
            pres.setKittyImage(
                gpa,
                io,
                vx,
                tty_writer,
                img,
                frame.crop,
                frame.half_res,
                frame.pixel_offset,
            );
        },
        .post_render => |*pr| {
            const payload = pres.ensurePostRender(
                gpa,
                io,
                vx,
                tty_writer,
                frame.crop,
                pr.display_dims,
                pr.kitty_fallback,
            );
            payload.bytes.deinit(gpa);
            payload.bytes = pr.bytes;
            pr.bytes = .empty;
            payload.pending_transfer = pr.pending_transfer;
            pr.pending_transfer = null;
            payload.is_one_shot = pr.is_one_shot;
            payload.dirty = true;
        },
    }
}

/// Dedicated 1-deep latest-wins background encoder pipeline for `peng-tui`.
///
/// Decouples CPU-heavy terminal protocol encoding (PNG, JPEG, Sixel, Base64)
/// from the main event/GPU loop and pipelines encoding of frame `N+1` while
/// `PresentFence` waits for frame `N`'s terminal acknowledgement.
const FrameEncoder = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    loop: *vaxis.Loop(TuiEvent),
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    pending: ?EncodeJob = null,
    completed: ?EncodedFrame = null,
    in_flight_key: ?RenderKey = null,
    recycle_buf: ?[]u8 = null,
    generation: u64 = 0,
    stopping: bool = false,
    worker: ?std.Io.Future(void) = null,

    fn start(self: *FrameEncoder) !void {
        self.worker = try self.io.concurrent(workerMain, .{self});
    }

    fn deinit(self: *FrameEncoder) void {
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        if (self.pending) |*p| {
            p.deinit(self.gpa);
            self.pending = null;
        }
        if (self.completed) |*c| {
            c.deinit(self.gpa, self.io);
            self.completed = null;
        }
        self.in_flight_key = null;
        self.cond.signal(self.io);
        self.mutex.unlock(self.io);

        if (self.worker) |*w| {
            w.await(self.io);
            self.worker = null;
        }

        // Safe after worker join: release any remaining recycled/completed
        // buffers.
        if (self.completed) |*c| {
            c.deinit(self.gpa, self.io);
            self.completed = null;
        }
        if (self.recycle_buf) |buf| {
            self.gpa.free(buf);
            self.recycle_buf = null;
        }
    }

    fn invalidate(self: *FrameEncoder) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.generation +%= 1;
        if (self.pending) |*p| {
            self.recyclePixelsLocked(p.pixels_buf);
            self.pending = null;
        }
        if (self.completed) |*c| {
            c.deinit(self.gpa, self.io);
            self.completed = null;
        }
        self.in_flight_key = null;
    }

    fn hasKey(self: *FrameEncoder, key: RenderKey) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.pending) |p| {
            if (p.key.eql(key)) return true;
        }
        if (self.in_flight_key) |k| {
            if (k.eql(key)) return true;
        }
        if (self.completed) |c| {
            if (c.key.eql(key)) return true;
        }
        return false;
    }

    fn hasCompleted(self: *FrameEncoder) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.completed != null;
    }

    fn takeCompleted(self: *FrameEncoder) ?EncodedFrame {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const frame = self.completed;
        self.completed = null;
        return frame;
    }

    fn acquireStagingBuf(self: *FrameEncoder, min_len: usize) ![]u8 {
        self.mutex.lockUncancelable(self.io);
        const reused = self.recycle_buf;
        self.recycle_buf = null;
        self.mutex.unlock(self.io);

        if (reused) |buf| {
            if (buf.len >= min_len) return buf;
            self.gpa.free(buf);
        }
        return self.gpa.alloc(u8, min_len);
    }

    fn submit(self: *FrameEncoder, job_in: EncodeJob) void {
        var job = job_in;
        self.mutex.lockUncancelable(self.io);
        job.generation = self.generation;
        if (self.pending) |*old| {
            self.recyclePixelsLocked(old.pixels_buf);
        }
        self.pending = job;
        self.cond.signal(self.io);
        self.mutex.unlock(self.io);
    }

    fn recyclePixelsLocked(self: *FrameEncoder, buf: []u8) void {
        if (self.recycle_buf) |existing| {
            if (buf.len > existing.len) {
                self.gpa.free(existing);
                self.recycle_buf = buf;
            } else {
                self.gpa.free(buf);
            }
        } else {
            self.recycle_buf = buf;
        }
    }

    fn workerMain(self: *FrameEncoder) void {
        var encode_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer encode_arena.deinit();

        while (true) {
            self.mutex.lockUncancelable(self.io);
            while (self.pending == null and !self.stopping) {
                self.cond.waitUncancelable(self.io, &self.mutex);
            }
            if (self.stopping) {
                self.mutex.unlock(self.io);
                return;
            }
            const job = self.pending.?;
            self.pending = null;
            self.in_flight_key = job.key;
            self.mutex.unlock(self.io);

            _ = encode_arena.reset(.{ .retain_with_limit = 8 * 1024 * 1024 });
            const encoded_opt: ?EncodedFrame = encodeJobOffThread(
                self.gpa,
                encode_arena.allocator(),
                self.io,
                &job,
            ) catch |err| blk: {
                std.log.warn("Off-thread frame encode failed: {s}", .{
                    @errorName(err),
                });
                break :blk null;
            };

            var should_notify = false;
            self.mutex.lockUncancelable(self.io);
            self.recyclePixelsLocked(job.pixels_buf);
            if (self.in_flight_key) |k| {
                if (k.eql(job.key)) self.in_flight_key = null;
            }
            if (encoded_opt) |enc_val| {
                var enc = enc_val;
                if (!self.stopping and enc.generation == self.generation) {
                    if (self.completed) |*old| {
                        old.deinit(self.gpa, self.io);
                    }
                    self.completed = enc;
                    should_notify = true;
                } else {
                    enc.deinit(self.gpa, self.io);
                }
            }
            self.mutex.unlock(self.io);

            if (should_notify) {
                _ = self.loop.tryPostEvent(.frame_encoded) catch {};
            }
        }
    }
};

fn copyReadbackTightly(
    dst: []u8,
    readback: MappedReadback,
) usize {
    const row_bytes: usize = @as(usize, readback.dims.w) * 4;
    const h: usize = @intCast(readback.dims.h);
    const total = row_bytes * h;
    if (readback.pitch == row_bytes) {
        @memcpy(dst[0..total], readback.pixels[0..total]);
    } else {
        for (0..h) |y| {
            @memcpy(
                dst[y * row_bytes ..][0..row_bytes],
                readback.pixels[y * readback.pitch ..][0..row_bytes],
            );
        }
    }
    return total;
}

fn buildInfobarModel(app_state: *const AppState) tui.infobar.InfobarModel {
    const nav = &app_state.viewer.navigation;
    const vp = app_state.viewer.viewport;
    const entry_opt = nav.getCurrentImageEntry();
    const cache_opt = app_state.getCurrentEntry();
    const auth = if (cache_opt) |c|
        c.getAuthoritativeDims()
    else
        PhysicalDims{ .w = 0.0, .h = 0.0 };

    const is_pair = if (entry_opt) |e| switch (e) {
        .pair => true,
        .filesystem, .archive_entry => false,
    } else false;

    const ss_state: struct { active: bool, paused: bool } =
        switch (nav.slideshow) {
            .inactive => .{ .active = false, .paused = false },
            .active => |data| .{
                .active = true,
                .paused = switch (data.clock) {
                    .paused => true,
                    .unarmed, .running => false,
                },
            },
        };

    return .{
        .visible_pos = nav.getVisiblePosition(),
        .visible_count = nav.getVisibleCount(),
        .is_loading = nav.isLoadingFiles(),
        .filename = if (entry_opt) |e| e.getBasename() else "",
        .is_raw_jpeg_pair = is_pair,
        .classification = nav.getCurrentClassification(),
        .view_mode = nav.getViewMode(),
        .image_w = if (std.math.isFinite(auth.w) and auth.w > 0.0)
            std.math.lossyCast(u32, @round(auth.w))
        else
            0,
        .image_h = if (std.math.isFinite(auth.h) and auth.h > 0.0)
            std.math.lossyCast(u32, @round(auth.h))
        else
            0,
        .zoom_factor = vp.zoom_factor.get(),
        .fit_mode = vp.fit_mode,
        .is_manual_zoom = switch (vp.mode) {
            .manual => true,
            .fit, .fill => false,
        },
        .scale_filter = vp.scale_filter,
        .rotation_deg = vp.rotation_angle,
        .has_edits = vp.edits.hasEdits(),
        .compare_original = vp.compare_original,
        .slideshow_active = ss_state.active,
        .slideshow_paused = ss_state.paused,
        .notification = if (app_state.viewer.animations.get(.snackbar) > 0.001)
            app_state.viewer.ui.snackbar.getMessage()
        else
            "",
    };
}

fn buildDetailsModel(app_state: *const AppState) tui.overlays.DetailsModel {
    const nav = &app_state.viewer.navigation;
    const vp = app_state.viewer.viewport;
    const entry_opt = nav.getCurrentImageEntry();
    const cache_opt = app_state.getCurrentEntry();
    const auth = if (cache_opt) |c|
        c.getAuthoritativeDims()
    else
        PhysicalDims{ .w = 0.0, .h = 0.0 };

    const src_path: []const u8 = if (entry_opt) |e| switch (e) {
        .filesystem => |f| f.path,
        .archive_entry => |a| a.archive_path,
        .pair => |p| p.raw_path,
    } else "";

    const filter_name = vp.scale_filter.shortLabel();

    const zoom_pct: u32 = if (std.math.isFinite(vp.zoom_factor.get()) and
        vp.zoom_factor.get() > 0.0)
        @intFromFloat(@min(@round(vp.zoom_factor.get() * 100.0), 99999.0))
    else
        100;
    const rot_deg: i32 = if (std.math.isFinite(vp.rotation_angle))
        @intFromFloat(@mod(@round(vp.rotation_angle), 360.0))
    else
        0;

    const size_bytes: ?u64 = if (cache_opt) |c|
        c.resident.asset.diskSizeBytes()
    else
        null;

    return .{
        .filename = if (entry_opt) |e| e.getBasename() else "",
        .source_path = src_path,
        .width = if (std.math.isFinite(auth.w) and auth.w > 0.0)
            std.math.lossyCast(u32, @round(auth.w))
        else
            0,
        .height = if (std.math.isFinite(auth.h) and auth.h > 0.0)
            std.math.lossyCast(u32, @round(auth.h))
        else
            0,
        .file_size_bytes = size_bytes,
        .classification = nav.getCurrentClassification(),
        .zoom_pct = zoom_pct,
        .rotation_deg = rot_deg,
        .filter_name = filter_name,
    };
}

fn protocolDisplayLabel(
    target: ResolvedTarget,
    compress: CompressionMode,
) []const u8 {
    const compressed = compress.isCompressed(target.is_remote);
    return switch (target.protocol) {
        .kitty => switch (resolveKittyTransfer(target, compress)) {
            .shm => "Kitty (shm)",
            .temp_file => "Kitty (temp)",
            .direct => "Kitty (PNG Paeth)",
            .direct_rgba => "Kitty (direct raw)",
            .auto => switch (target.transport) {
                .direct => if (target.is_remote)
                    "Kitty (SSH PNG Paeth)"
                else
                    "Kitty (local)",
                .tmux_passthrough,
                .tmux_unicode_placeholders,
                => if (target.is_remote)
                    "Kitty (tmux PNG Paeth)"
                else
                    "Kitty (tmux)",
            },
        },
        .sixel => "Sixel",
        .iterm2 => if (compressed)
            "iTerm2 (JPEG)"
        else
            "iTerm2 (PNG Paeth)",
        .halfblocks => "Halfblocks (SIMD)",
    };
}

fn buildStatsModel(
    app_state: *const AppState,
    target: ResolvedTarget,
    compress: CompressionMode,
    layout: ViewportLayout,
    last_gpu_pass_ms: f64,
    last_term_encode_ms: f64,
    quality_stats: QualityStats,
) tui.overlays.StatsModel {
    const cache_opt = app_state.getCurrentEntry();
    var read_ms: f64 = 0.0;
    var decode_ms: f64 = 0.0;
    var upload_ms: f64 = 0.0;
    var vram_bytes: u64 = 0;

    if (cache_opt) |c| {
        if (c.resident.asset.decodeTelemetry()) |d| {
            read_ms = d.read_time_ms;
            decode_ms = d.decode_time_ms;
        }
        if (c.resident.asset.activeGpu()) |g| {
            upload_ms = g.ingest.upload_time_ms;
            vram_bytes = g.ingest.memory_size_bytes;
        }
    }

    return .{
        .protocol_label = protocolDisplayLabel(target, compress),
        .viewport_cols = layout.image_cols,
        .viewport_rows = layout.image_rows,
        .viewport_px_w = layout.image_px.w,
        .viewport_px_h = layout.image_px.h,
        .cell_px_w = layout.cell_px.w,
        .cell_px_h = layout.cell_px.h,
        .gpu_pass_ms = last_gpu_pass_ms,
        .term_encode_ms = last_term_encode_ms,
        .read_ms = read_ms,
        .decode_ms = decode_ms,
        .upload_ms = upload_ms,
        .vram_bytes = vram_bytes,
        .cached_entries = app_state.cache.slots.len,
        .total_images = app_state.viewer.navigation.items.len,
        .debug_show_thumb = app_state.viewer.ui.overlays.debug_show_thumb,
        .quality_stats = quality_stats,
    };
}

fn timerWakeTask(
    io: std.Io,
    loop: *vaxis.Loop(TuiEvent),
    delay_ms: i32,
) void {
    io.sleep(.fromMilliseconds(@intCast(delay_ms)), .awake) catch return;
    _ = loop.tryPostEvent(.timer_tick) catch {};
}

/// Entry point for the `peng-tui` GPU-accelerated terminal image viewer.
pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var cli = parseProcessArgs(init) catch |err| {
        std.log.err("Invalid arguments ({s}). Use --help for usage.", .{
            @errorName(err),
        });
        std.process.exit(1);
    };
    defer cli.deinit(gpa);

    if (cli.help) {
        tui.cli.printHelp(io, init.environ_map);
        return;
    }

    if (cli.protocol.resolve(init.environ_map).unsupportedKittyReason()) |msg| {
        std.log.err("{s}", .{msg});
        std.process.exit(1);
    }

    const session_exit = blk: {
        if (cli.log_file) |log_path| {
            const f = std.Io.Dir.cwd().createFile(io, log_path, .{
                .truncate = true,
            }) catch |err| {
                std.log.err("Failed to open log file '{s}': {s}", .{
                    log_path,
                    @errorName(err),
                });
                std.process.exit(1);
            };
            tui_log_io = io;
            tui_log_mutex.lockUncancelable(io);
            tui_log_file = f;
            tui_log_mutex.unlock(io);
            tui_log_file_enabled.store(true, .release);
        }
        defer if (tui_log_file_enabled.swap(false, .acq_rel)) {
            const log_io = tui_log_io.?;
            tui_log_mutex.lockUncancelable(log_io);
            const f_opt = tui_log_file;
            tui_log_file = null;
            tui_log_mutex.unlock(log_io);
            if (f_opt) |f| f.close(log_io);
        };

        break :blk try runTuiSession(init, cli);
    };

    switch (session_exit) {
        .normal => |selections_tsv| {
            defer if (selections_tsv) |tsv| gpa.free(tsv);

            // Emit TSV classifications to stdout strictly after alt-screen
            // teardown so piped shell workflows receive clean
            // `PICK\t<path>` / `REJECT\t<path>`.
            if (selections_tsv) |tsv| {
                var out_buf: [4096]u8 = undefined;
                var out_w = std.Io.File.stdout().writerStreaming(io, &out_buf);
                out_w.interface.writeAll(tsv) catch {};
                out_w.interface.flush() catch {};
            }
        },
        .signal => |sig| {
            if (comptime has_posix_signals) {
                const dfl: std.posix.Sigaction = .{
                    .handler = .{ .handler = std.posix.SIG.DFL },
                    .mask = std.posix.sigemptyset(),
                    .flags = 0,
                };
                std.posix.sigaction(sig, &dfl, null);
                _ = std.c.raise(sig);
            }
        },
    }
}

fn runTuiSession(init: std.process.Init, cli: TuiCliArgs) !SessionExit {
    const gpa = init.gpa;
    const io = init.io;

    var target = cli.protocol.resolve(init.environ_map);

    try gpu.graphics.initSdlCore(true);
    defer gpu.graphics.quitSdlCore();

    var renderer: FrameRenderer = .{
        .gpu = try GpuOffscreenRenderer.init(io),
    };
    defer renderer.deinit(gpa);

    var tty_buf: [64 * 1024]u8 = undefined;
    var tty = try vaxis.Tty.init(io, &tty_buf);
    defer tty.deinit();

    // Unmute logs strictly after `vx.deinit` exits the alternate screen so
    // teardown warnings from `app_state`, `loop`, or `vx` never corrupt it.
    defer tui_log_muted.store(false, .release);

    var vx = try vaxis.init(io, gpa, init.environ_map, .{
        .kitty_keyboard_flags = .{ .report_events = true },
    });
    defer vx.deinit(gpa, tty.writer());

    var loop: vaxis.Loop(TuiEvent) = .init(io, &tty, &vx);
    try loop.installResizeHandler();
    defer loop.uninstallResizeHandler();
    try loop.start();
    defer loop.stop();

    var term_sig = try TermSignalGuard.init(io, &loop);
    defer term_sig.deinit(io);
    if (sdl.events.consumeTerminateSignal()) {
        return if (comptime has_posix_signals)
            .{ .signal = .TERM }
        else
            .{ .normal = null };
    }

    try vx.enterAltScreen(tty.writer());
    tui_log_muted.store(true, .release);
    const query_timeout_ms: i64 = if (target.is_remote) 1000 else 250;
    try vx.queryTerminal(tty.writer(), .fromMilliseconds(query_timeout_ms));
    target = target.reconcileKittyCapability(
        cli.protocol,
        vx.caps.kitty_graphics,
    );
    try vx.setMouseMode(tty.writer(), true);

    var app_state: AppState = undefined;
    try app_state.initInPlace(gpa, io, .{
        .defaults = .{
            .default_scale = cli.default_scale,
            .animations = .disabled,
            .snackbar_enabled = true,
            .auto_title = false,
            .stack_raw_jpeg = cli.stack_raw_jpeg,
        },
        .visibility = .visible,
        .gpu = if (renderer.gpuDevice()) |dev|
            .{ .ready = dev }
        else
            .disabled,
        .waker = .{
            .callback = .{
                .ctx = &loop,
                .wake_fn = wakeVaxisLoop,
            },
        },
    });
    defer {
        app_state.workers.exiting.store(true, .release);
        app_state.deinit();
    }
    app_state.viewer.ui.palette.hide_gui_only_actions = true;
    app_state.viewer.viewport.scale_filter = cli.scale_filter;
    if (cli.slideshow_interval_s) |secs| {
        app_state.viewer.navigation.slideshow = .{
            .active = .{ .interval_s = secs },
        };
    }
    app_state.initThumbCache(init.environ_map, cli.thumb_cache, .normal);

    const start_ms = state_pkg.timestampToMs(std.Io.Clock.awake.now(io));
    try app_state.openInitialTarget(cli.path, start_ms);

    var winsize: vaxis.Winsize = tty.getWinsize() catch .{
        .cols = 80,
        .rows = 24,
        .x_pixel = 0,
        .y_pixel = 0,
    };
    try vx.resize(gpa, tty.writer(), winsize);

    var infobar_pos = cli.infobar;
    var last_visible_infobar: InfobarPosition = switch (infobar_pos) {
        .bottom, .top => infobar_pos,
        .none => .bottom,
    };
    const initial_pinned = switch (infobar_pos) {
        .bottom, .top => true,
        .none => false,
    };
    app_state.viewer.ui.overlays.title_display = if (initial_pinned)
        .pinned
    else
        .hidden;
    var prev_title_pinned = initial_pinned;
    var last_gpu_pass_ms: f64 = 0.0;
    var last_term_encode_ms: f64 = 0.0;
    var pres: PresentationState = .{};
    defer pres.deinit(gpa, io, &vx, tty.writer());
    const use_async_encoder = switch (target.protocol) {
        .kitty, .sixel, .iterm2 => true,
        .halfblocks => false,
    };
    var encoder: FrameEncoder = .{
        .gpa = gpa,
        .io = io,
        .loop = &loop,
    };
    if (use_async_encoder) {
        try encoder.start();
    }
    defer encoder.deinit();
    var fence = PresentFence.initForTarget(target);
    var adaptive_quality: AdaptiveQuality = .{};
    var last_vp_sig: ?ViewportMotionSig = null;
    var pending_full_frame_host_ms: ?f64 = null;
    var last_rendered_quality: Quality = .full;
    const adaptive_supported = switch (target.protocol) {
        .kitty, .iterm2 => true,
        .sixel, .halfblocks => false,
    };

    var frame_arena = std.heap.ArenaAllocator.init(gpa);
    defer frame_arena.deinit();

    var last_frame_ms = start_ms;
    var mouse_left_down = false;
    var last_mouse_x: f32 = 0.0;
    var last_mouse_y: f32 = 0.0;
    var directional_held: state_pkg.DirectionFlags = .{};
    var prev_overlay_shape: OverlayShape = .none;
    var unpack_warmed = false;

    while (app_state.viewer.running and !term_sig.received()) {
        _ = frame_arena.reset(.{ .retain_with_limit = 8 * 1024 * 1024 });
        const frame_alloc = frame_arena.allocator();

        const now_ms = state_pkg.timestampToMs(std.Io.Clock.awake.now(io));
        const bg_processed = app.drainWorkerEvents(&app_state, now_ms);
        const layout = ViewportLayout.compute(winsize, infobar_pos);

        const wait_strategy = app_state.computeFrameWaitStrategy(
            @floatFromInt(layout.image_px.w),
            @floatFromInt(layout.image_px.h),
            bg_processed,
            false,
            now_ms,
        );

        const text_capture = app_state.viewer.ui.palette.isAcceptingInput();
        if (text_capture) {
            directional_held = .{};
        }
        var acc = InputAccumulator.init(
            frame_alloc,
            mouse_left_down,
            last_mouse_x,
            last_mouse_y,
        ).withDirectionalHeld(directional_held, vx.caps.kitty_keyboard);
        defer acc.deinit();

        // Block only when no events are queued and engine says we can idle.
        var first_event = loop.tryEvent() catch |err| switch (err) {
            error.Closed => break,
            else => return err,
        };
        if (first_event == null) {
            var effective_wait: @TypeOf(wait_strategy) =
                switch (fence.waitAction(now_ms, pres.needs_retransmit)) {
                    .normal => wait_strategy,
                    .retry_now => .poll,
                    .cap_timeout_ms => |rem_ms| switch (wait_strategy) {
                        .poll => .poll,
                        .wait_indefinite => .{ .wait_timeout_ms = rem_ms },
                        .wait_timeout_ms => |ms| .{
                            .wait_timeout_ms = @min(ms, rem_ms),
                        },
                    },
                };
            if (adaptive_quality.settleTimeoutMs(now_ms)) |settle_ms| {
                if (settle_ms == 0) {
                    effective_wait = .poll;
                } else {
                    effective_wait = switch (effective_wait) {
                        .poll => .poll,
                        .wait_indefinite => .{ .wait_timeout_ms = settle_ms },
                        .wait_timeout_ms => |ms| .{
                            .wait_timeout_ms = @min(ms, settle_ms),
                        },
                    };
                }
            }
            switch (effective_wait) {
                .poll => {},
                .wait_indefinite => {
                    first_event = loop.nextEvent() catch |err| switch (err) {
                        error.Closed => break,
                        else => return err,
                    };
                },
                .wait_timeout_ms => |ms| {
                    if (ms > 0) {
                        var timer = try io.concurrent(
                            timerWakeTask,
                            .{ io, &loop, ms },
                        );
                        defer timer.cancel(io);
                        first_event = loop.nextEvent() catch |err|
                            switch (err) {
                                error.Closed => break,
                                else => return err,
                            };
                    }
                },
            }
        }

        const cell_w_f: f32 = @floatFromInt(layout.cell_px.w);
        const cell_h_f: f32 = @floatFromInt(layout.cell_px.h);
        var resized = false;

        var ev_opt = first_event;
        while (ev_opt) |ev| {
            switch (ev) {
                .key_press => |k| try acc.handleKeyPress(k, text_capture),
                .key_release => |k| acc.handleKeyRelease(k),
                .mouse => |m| acc.handleMouse(m, cell_w_f, cell_h_f),
                .winsize => |ws| {
                    winsize = ws;
                    resized = true;
                },
                .cursor_position => {
                    const ack_ms = state_pkg.timestampToMs(
                        std.Io.Clock.awake.now(io),
                    );
                    if (fence.onAck(ack_ms)) |rtt_ms| {
                        if (pending_full_frame_host_ms) |host_ms| {
                            adaptive_quality.recordFullFrameMs(
                                host_ms + @as(f64, @floatFromInt(rtt_ms)),
                            );
                            pending_full_frame_host_ms = null;
                        }
                    }
                },
                .focus_out => acc.clearHeld(),
                .focus_in, .worker_ready, .frame_encoded, .timer_tick => {},
                .terminate_signal => {
                    app_state.viewer.running = false;
                    break;
                },
            }
            ev_opt = loop.tryEvent() catch |err| switch (err) {
                error.Closed => break,
                else => return err,
            };
        }
        if (!app_state.viewer.running or term_sig.received()) break;

        if (resized) {
            try vx.resize(gpa, tty.writer(), winsize);
            if (use_async_encoder) encoder.invalidate();
            pres.markPostRenderDirty();
        }
        if (acc.local_actions.cycle_infobar) {
            infobar_pos = infobar_pos.next();
            switch (infobar_pos) {
                .bottom, .top => {
                    last_visible_infobar = infobar_pos;
                    app_state.viewer.ui.overlays.title_display = .pinned;
                    prev_title_pinned = true;
                },
                .none => {
                    app_state.viewer.ui.overlays.title_display = .hidden;
                    prev_title_pinned = false;
                },
            }
            if (use_async_encoder) encoder.invalidate();
            pres.markPostRenderDirty();
        }
        if (acc.local_actions.open_file_search) {
            try app_state.pushIntent(.{ .set_palette = .{ .mode = .files } });
        }

        mouse_left_down = acc.mouse_left_down;
        last_mouse_x = acc.mouse_x;
        last_mouse_y = acc.mouse_y;
        directional_held = acc.directional_held;

        const post_ms = state_pkg.timestampToMs(std.Io.Clock.awake.now(io));
        _ = app.drainWorkerEvents(&app_state, post_ms);

        const active_layout = ViewportLayout.compute(winsize, infobar_pos);
        const dt_ms: f32 = @floatFromInt(post_ms -| last_frame_ms);
        last_frame_ms = post_ms;

        const frame_input = acc.toFrameInput(
            @floatFromInt(active_layout.image_px.w),
            @floatFromInt(active_layout.image_px.h),
            dt_ms,
            post_ms,
        );
        app_state.viewer.last_win_dims = frame_input.logicalWinDims();
        app_state.viewer.mouse_inside = frame_input.mouse_inside;

        _ = try app.systems.runUpdatePhase(
            &app_state,
            frame_input,
            frame_alloc,
            false,
        );
        if (!app_state.viewer.running) break;

        // Sync `toggle_title` / `set_title` intents with the TUI infobar.
        const now_title_pinned =
            app_state.viewer.ui.overlays.title_display.isPinned();
        if (now_title_pinned != prev_title_pinned) {
            prev_title_pinned = now_title_pinned;
            if (now_title_pinned) {
                infobar_pos = last_visible_infobar;
            } else {
                switch (infobar_pos) {
                    .bottom, .top => last_visible_infobar = infobar_pos,
                    .none => {},
                }
                infobar_pos = .none;
            }
            if (use_async_encoder) encoder.invalidate();
            pres.markPostRenderDirty();
        }

        if (winsize.cols == 0 or winsize.rows == 0) {
            if (use_async_encoder) {
                encoder.invalidate();
            }
            if (pres.last_key != null or pres.hasActiveContent()) {
                pres.clearImage(gpa, io, &vx, tty.writer());
                tty.writer().flush() catch {};
            }
            pres.last_ui_key = null;
            last_vp_sig = null;
            last_rendered_quality = .full;
            pending_full_frame_host_ms = null;
            adaptive_quality.onImageChanged();
            continue;
        }

        const render_layout = ViewportLayout.compute(winsize, infobar_pos);
        app_state.viewer.last_win_dims = .{
            .w = @floatFromInt(render_layout.image_px.w),
            .h = @floatFromInt(render_layout.image_px.h),
        };

        const fence_busy = switch (fence.checkBusy(post_ms)) {
            .busy => true,
            .ready => false,
            .timed_out => |verified_timeout_ms| blk: {
                if (pending_full_frame_host_ms) |host_ms| {
                    if (verified_timeout_ms) |t_ms| {
                        adaptive_quality.recordFullFrameMs(
                            host_ms + @as(f64, @floatFromInt(t_ms)),
                        );
                    }
                    pending_full_frame_host_ms = null;
                }
                break :blk false;
            },
        };
        if (!fence_busy) {
            pres.needs_retransmit = false;
        }
        var image_changed = false;
        var frame_work_start: ?std.Io.Timestamp = null;
        var frame_extra_host_ms: f64 = 0.0;
        var rendered_quality: Quality = .full;
        const active_quad = resolveActiveImageQuad(&app_state, render_layout);
        if (active_quad) |active| {
            if (use_async_encoder) {
                if (!fence_busy) {
                    if (encoder.takeCompleted()) |completed_val| {
                        var completed = completed_val;
                        defer completed.deinit(gpa, io);
                        frame_work_start = std.Io.Clock.awake.now(io);
                        frame_extra_host_ms = completed.gpu_pass_ms +
                            completed.encode_ms;
                        try commitEncodedFrame(
                            gpa,
                            frame_alloc,
                            io,
                            &vx,
                            tty.writer(),
                            &pres,
                            &completed,
                        );
                        last_term_encode_ms = completed.encode_ms;
                        pres.last_key = completed.key;
                        rendered_quality = completed.quality;
                        last_rendered_quality = completed.quality;
                        adaptive_quality.markRendered(completed.quality);
                        image_changed = true;
                    }
                } else if (encoder.hasCompleted()) {
                    fence.markDeferred();
                }
            }

            const cur_vp_sig = ViewportMotionSig.init(
                active.tex_id,
                active.quad.view_params,
            );
            if (last_vp_sig) |prev_sig| {
                if (!std.meta.eql(prev_sig.tex_id, cur_vp_sig.tex_id)) {
                    adaptive_quality.onImageChanged();
                } else if (!std.meta.eql(prev_sig, cur_vp_sig)) {
                    adaptive_quality.onViewportChanged(post_ms);
                }
            } else {
                adaptive_quality.onImageChanged();
            }
            last_vp_sig = cur_vp_sig;

            const frame_quality = if (adaptive_supported)
                adaptive_quality.currentQuality(post_ms)
            else
                Quality.full;
            const key = RenderKey.init(
                active.tex_id,
                render_layout,
                active.render_crop,
                active.present_crop,
                active.quad,
                frame_quality,
            );
            const dirty = pres.last_key == null or
                !pres.last_key.?.eql(key);
            const should_render = if (use_async_encoder)
                dirty and !encoder.hasKey(key)
            else
                dirty and !fence_busy;
            if (dirty and !use_async_encoder and fence_busy) {
                fence.markDeferred();
            }
            if (should_render) {
                const gpu_start = std.Io.Clock.awake.now(io);
                const half_res = switch (frame_quality) {
                    .full => false,
                    .interactive => switch (target.protocol) {
                        .kitty, .iterm2 => active.present_crop.px.w >= 2 and
                            active.present_crop.px.h >= 2,
                        .sixel, .halfblocks => false,
                    },
                };
                var render_quad = active.quad;
                const render_dims: PositiveDimsU32 = if (half_res) blk: {
                    const dx = active.present_crop.pxOffsetX(
                        render_layout.cell_px,
                    ) - active.render_crop.pxOffsetX(render_layout.cell_px);
                    const dy = active.present_crop.pxOffsetY(
                        render_layout.cell_px,
                    ) - active.render_crop.pxOffsetY(render_layout.cell_px);
                    const target_px: PositiveDimsU32 = .{
                        .w = @max(1, active.present_crop.px.w / 2),
                        .h = @max(1, active.present_crop.px.h / 2),
                    };
                    const sx = @as(f32, @floatFromInt(target_px.w)) /
                        @as(f32, @floatFromInt(active.present_crop.px.w));
                    const sy = @as(f32, @floatFromInt(target_px.h)) /
                        @as(f32, @floatFromInt(active.present_crop.px.h));
                    render_quad.rect.x = (render_quad.rect.x - dx) * sx;
                    render_quad.rect.y = (render_quad.rect.y - dy) * sy;
                    render_quad.rect.w *= sx;
                    render_quad.rect.h *= sy;
                    render_quad.uv.override_pan_x =
                        active.quad.view_params.pan_x * sx;
                    render_quad.uv.override_pan_y =
                        active.quad.view_params.pan_y * sy;
                    const is_rot90 = state_pkg.view_transform.isAngle90or270(
                        active.quad.view_params.rotation_angle,
                    );
                    if (render_quad.uv.source_w) |sw| {
                        render_quad.uv.source_w = sw *
                            (if (is_rot90) sy else sx);
                    }
                    if (render_quad.uv.source_h) |sh| {
                        render_quad.uv.source_h = sh *
                            (if (is_rot90) sx else sy);
                    }
                    break :blk target_px;
                } else active.render_crop.px;

                const readback_plan = planGpuReadback(
                    active,
                    render_layout.cell_px,
                    target.protocol,
                    half_res,
                );
                const gpu_png_filter = if (use_async_encoder)
                    wantsGpuPngFilter(target, cli.compress)
                else
                    null;

                const wants_gpu_sixel = use_async_encoder and
                    switch (target.protocol) {
                        .sixel => true,
                        .kitty, .iterm2, .halfblocks => false,
                    };

                var gpu_compute_submitted = false;
                if (gpu_png_filter) |pf| {
                    const rot = active.quad.view_params.rotation_angle;
                    const is_axis_aligned = @abs(@mod(rot, 90.0)) < 1e-3;
                    if (renderer.renderImagePngFilterReadback(
                        gpa,
                        frame_alloc,
                        render_quad,
                        render_dims,
                        readback_plan.region,
                        pf,
                        !is_axis_aligned,
                    )) |f_res| {
                        defer f_res.readback.deinit();
                        last_gpu_pass_ms = f_res.timings.total_pass_ms;
                        const flen = f_res.readback.filtered.len;
                        const staging = try encoder.acquireStagingBuf(flen);
                        @memcpy(staging[0..flen], f_res.readback.filtered);
                        encoder.submit(.{
                            .pixels_buf = staging,
                            .pixels_len = flen,
                            .pitch = 0,
                            .dims = f_res.readback.dims,
                            .format = .{
                                .png_filtered = f_res.readback.opaque_rgb24,
                            },
                            .crop = readback_plan.crop,
                            .pixel_offset = readback_plan.pixel_offset,
                            .layout = render_layout,
                            .key = key,
                            .quality = frame_quality,
                            .half_res = half_res,
                            .target = target,
                            .compress = cli.compress,
                            .vaxis_kitty_direct = vx.caps.kitty_graphics and
                                target.transport == .direct,
                            .gpu_pass_ms = f_res.timings.total_pass_ms,
                        });
                        if (fence_busy) {
                            fence.markDeferred();
                        }
                        gpu_compute_submitted = true;
                    } else |err| switch (err) {
                        error.ComputePipelineUnavailable => {},
                        else => return err,
                    }
                } else if (wants_gpu_sixel) {
                    if (renderer.renderImageSixelKeysReadback(
                        gpa,
                        frame_alloc,
                        render_quad,
                        render_dims,
                        readback_plan.region,
                    )) |s_res| {
                        defer s_res.readback.deinit();
                        last_gpu_pass_ms = s_res.timings.total_pass_ms;
                        const klen = s_res.readback.keys_le_bytes.len;
                        const staging = try encoder.acquireStagingBuf(klen);
                        @memcpy(
                            staging[0..klen],
                            s_res.readback.keys_le_bytes,
                        );
                        encoder.submit(.{
                            .pixels_buf = staging,
                            .pixels_len = klen,
                            .pitch = 0,
                            .dims = s_res.readback.dims,
                            .format = .sixel_keys,
                            .crop = readback_plan.crop,
                            .pixel_offset = readback_plan.pixel_offset,
                            .layout = render_layout,
                            .key = key,
                            .quality = frame_quality,
                            .half_res = half_res,
                            .target = target,
                            .compress = cli.compress,
                            .vaxis_kitty_direct = false,
                            .gpu_pass_ms = s_res.timings.total_pass_ms,
                        });
                        if (fence_busy) {
                            fence.markDeferred();
                        }
                        gpu_compute_submitted = true;
                    } else |err| switch (err) {
                        error.ComputePipelineUnavailable => {},
                        else => return err,
                    }
                }

                if (!gpu_compute_submitted) {
                    const frame_res = try renderer.renderImageReadback(
                        gpa,
                        frame_alloc,
                        render_quad,
                        render_dims,
                        readback_plan.region,
                    );
                    defer frame_res.readback.deinit();
                    last_gpu_pass_ms = frame_res.timings.total_pass_ms;

                    if (use_async_encoder) {
                        const row_bytes: usize =
                            @as(usize, frame_res.readback.dims.w) * 4;
                        const tight_bytes = row_bytes *
                            @as(usize, frame_res.readback.dims.h);
                        const staging = try encoder.acquireStagingBuf(
                            tight_bytes,
                        );
                        const copied = copyReadbackTightly(
                            staging,
                            frame_res.readback,
                        );
                        encoder.submit(.{
                            .pixels_buf = staging,
                            .pixels_len = copied,
                            .pitch = @intCast(row_bytes),
                            .dims = frame_res.readback.dims,
                            .crop = readback_plan.crop,
                            .pixel_offset = readback_plan.pixel_offset,
                            .layout = render_layout,
                            .key = key,
                            .quality = frame_quality,
                            .half_res = half_res,
                            .target = target,
                            .compress = cli.compress,
                            .vaxis_kitty_direct = vx.caps.kitty_graphics and
                                target.transport == .direct,
                            .gpu_pass_ms = frame_res.timings.total_pass_ms,
                        });
                        if (fence_busy) {
                            fence.markDeferred();
                        }
                    } else {
                        frame_work_start = gpu_start;
                        const hb = pres.ensureHalfblocks(
                            gpa,
                            io,
                            &vx,
                            tty.writer(),
                        );
                        try hb.update(
                            gpa,
                            frame_res.readback,
                            readback_plan.crop,
                        );
                        pres.last_key = key;
                        rendered_quality = frame_quality;
                        last_rendered_quality = frame_quality;
                        adaptive_quality.markRendered(frame_quality);
                        image_changed = true;
                    }
                }
            }
        } else {
            if (use_async_encoder) {
                encoder.invalidate();
            }
            if (pres.last_key != null or pres.hasActiveContent()) {
                pres.clearImage(gpa, io, &vx, tty.writer());
                last_vp_sig = null;
                last_rendered_quality = .full;
                adaptive_quality.onImageChanged();
                image_changed = true;
            }
        }

        var active_overlay: ActiveOverlay = if (app_state.viewer.ui.palette
            .isAcceptingInput())
            .palette
        else if (app_state.viewer.ui.overlays.stats_panel.visible)
            .{
                .stats = buildStatsModel(
                    &app_state,
                    target,
                    cli.compress,
                    render_layout,
                    last_gpu_pass_ms,
                    last_term_encode_ms,
                    adaptive_quality.statsSnapshot(
                        last_rendered_quality,
                        adaptive_supported,
                    ),
                ),
            }
        else if (app_state.viewer.ui.overlays.info_panel.visible)
            .{ .details = buildDetailsModel(&app_state) }
        else
            .none;
        const overlay_open = active_overlay.isOpen();
        const overlay_shape = active_overlay.shape(&app_state);
        if (prev_overlay_shape == .none and overlay_shape != .none) {
            // Only Kitty fallback (`a=T` at z=0) draws above text cells
            // and requires clearing before opening a modal. iTerm2 and
            // Sixel cells outside the modal rect stay visible when vaxis
            // diffs only the modal cells over them.
            switch (pres.content) {
                .post_render => |pr| {
                    if (pr.kitty_fallback) |tr| {
                        emitKittyDeleteFallback(tty.writer(), tr);
                        vx.queueRefresh();
                    }
                },
                .none, .kitty_vaxis, .halfblocks => {},
            }
        } else if (prev_overlay_shape != .none and
            prev_overlay_shape != overlay_shape)
        {
            // Closing a modal or transitioning to a differently sized modal
            // uncovers cells that need the underlying Sixel/iTerm2 image
            // repainted.
            pres.markPostRenderDirty();
        }
        prev_overlay_shape = overlay_shape;

        const ui_image = pres.uiImageState(active_quad != null);

        const infobar_model = buildInfobarModel(&app_state);
        const ui_key = UiRenderKey.init(
            render_layout,
            infobar_pos,
            ui_image,
            infobar_model,
            &app_state,
            active_overlay,
        );
        // Do not fuse `tmux_passthrough` inside tmux's DEC 2026 block:
        // tmux forwards passthrough directly while deferring pane cell
        // clears until `sync_reset`, which would overwrite the image.
        const transport_allows_fuse = switch (target.transport) {
            .direct, .tmux_unicode_placeholders => true,
            .tmux_passthrough => false,
        };
        const wants_overlay_post_render = overlay_open and
            transport_allows_fuse and switch (pres.content) {
            .post_render => |pr| pr.kitty_fallback == null and
                pr.payload.dirty and pr.payload.bytes.items.len > 0,
            .none, .kitty_vaxis, .halfblocks => false,
        };
        if (wants_overlay_post_render and fence_busy) {
            fence.markDeferred();
        }
        const overlay_post_render = wants_overlay_post_render and !fence_busy;
        const ui_dirty = resized or image_changed or overlay_post_render or
            pres.last_ui_key == null or
            !pres.last_ui_key.?.eql(ui_key);

        var frame_presented = false;
        if (ui_dirty) {
            const root_win = vx.window();
            root_win.clear();
            const image_win = render_layout.imageWindow(root_win);

            if (active_quad != null) switch (pres.content) {
                .kitty_vaxis => |kv| {
                    // z < -1_073_741_824 places the image beneath both text
                    // and non-default cell backgrounds (Kitty spec), so modals
                    // with explicit RGB backgrounds render opaque while
                    // `.default` viewport cells let the image show through.
                    try kv.image.draw(kv.crop.subWindow(image_win), .{
                        .pixel_offset = if (kv.pixel_offset) |off| .{
                            .x = off.x,
                            .y = off.y,
                        } else null,
                        .z_index = -1_073_741_825,
                        .size = if (kv.half_res) .{
                            .cols = kv.crop.cols,
                            .rows = kv.crop.rows,
                        } else null,
                    });
                },
                .halfblocks => |hb| {
                    if (hb.pixels.items.len > 0) {
                        const blit_start = std.Io.Clock.awake.now(io);
                        tui.canvas.blitHalfblocksToWindow(
                            hb.crop.subWindow(image_win),
                            hb.pixels.items,
                            hb.pitch,
                            hb.dims,
                        );
                        const blit_end = std.Io.Clock.awake.now(io);
                        last_term_encode_ms = state_pkg.durationToMs(
                            blit_start.durationTo(blit_end),
                        );
                        switch (active_overlay) {
                            .stats => |*sm| {
                                sm.term_encode_ms = last_term_encode_ms;
                            },
                            .none, .palette, .details => {},
                        }
                    }
                },
                .none, .post_render => {},
            };

            if (render_layout.infobarWindow(root_win)) |bar| {
                tui.infobar.render(bar, infobar_model, frame_alloc);
            }

            if (overlay_post_render) {
                // Render clear/infobar first (leaving modal cells blank in
                // `screen_last`), emit the Sixel/iTerm2 image, then diff ONLY
                // the modal cells on top inside one atomic DEC 2026 block.
                var pre_buf: std.Io.Writer.Allocating = .init(frame_alloc);
                defer pre_buf.deinit();
                try vx.render(&pre_buf.writer);

                renderActiveOverlay(
                    image_win,
                    active_overlay,
                    &app_state,
                    frame_alloc,
                );
                var post_buf: std.Io.Writer.Allocating = .init(frame_alloc);
                defer post_buf.deinit();
                try vx.render(&post_buf.writer);

                switch (pres.content) {
                    .post_render => |*pr| {
                        try writePostRenderSync(
                            tty.writer(),
                            pre_buf.written(),
                            render_layout.image_row,
                            pr.crop,
                            pr.payload.bytes.items,
                            post_buf.written(),
                        );
                        pr.payload.markDelivered();
                        frame_presented = true;
                    },
                    .none, .kitty_vaxis, .halfblocks => unreachable,
                }
            } else {
                renderActiveOverlay(
                    image_win,
                    active_overlay,
                    &app_state,
                    frame_alloc,
                );

                const fuse_post_render = !fence_busy and
                    transport_allows_fuse and switch (pres.content) {
                    .post_render => |pr| !overlay_open and
                        pr.payload.dirty and pr.payload.bytes.items.len > 0,
                    .none, .kitty_vaxis, .halfblocks => false,
                };
                if (fuse_post_render) {
                    var ui_buf: std.Io.Writer.Allocating = .init(frame_alloc);
                    defer ui_buf.deinit();
                    try vx.render(&ui_buf.writer);
                    switch (pres.content) {
                        .post_render => |*pr| {
                            try writePostRenderSync(
                                tty.writer(),
                                ui_buf.written(),
                                render_layout.image_row,
                                pr.crop,
                                pr.payload.bytes.items,
                                "",
                            );
                            pr.payload.markDelivered();
                            frame_presented = true;
                        },
                        .none, .kitty_vaxis, .halfblocks => unreachable,
                    }
                } else {
                    try vx.render(tty.writer());
                    pres.flushPendingKittyFree(&vx, tty.writer());
                    if (image_changed and active_quad != null) {
                        switch (pres.content) {
                            .kitty_vaxis, .halfblocks => {
                                frame_presented = true;
                            },
                            .none, .post_render => {},
                        }
                    }
                }
            }
            pres.last_ui_key = ui_key;
        }

        switch (pres.content) {
            .post_render => |*pr| {
                if (!overlay_open and pr.payload.dirty and
                    pr.payload.bytes.items.len > 0)
                {
                    if (fence_busy) {
                        fence.markDeferred();
                    } else {
                        try writePostRenderSync(
                            tty.writer(),
                            "",
                            render_layout.image_row,
                            pr.crop,
                            pr.payload.bytes.items,
                            "",
                        );
                        pr.payload.markDelivered();
                        frame_presented = true;
                    }
                }
            },
            .none, .kitty_vaxis, .halfblocks => {},
        }

        if (frame_presented) {
            const frame_work_end = std.Io.Clock.awake.now(io);
            const host_ms: ?f64 = if (frame_work_start) |start_ts|
                frame_extra_host_ms +
                    state_pkg.durationToMs(start_ts.durationTo(frame_work_end))
            else
                null;
            var fence_armed = false;
            if (fence.shouldSend()) {
                const fence_sent = blk: {
                    vx.queryCursorPosition(tty.writer()) catch |err|
                        switch (err) {
                            error.TerminalQueriesPending => break :blk false,
                            error.WriteFailed => return err,
                        };
                    break :blk true;
                };
                if (fence_sent) {
                    const sent_ms = state_pkg.timestampToMs(
                        std.Io.Clock.awake.now(io),
                    );
                    fence.markSent(sent_ms);
                    fence_armed = true;
                }
            }
            switch (rendered_quality) {
                .full => if (host_ms) |hms| {
                    if (fence_armed) {
                        pending_full_frame_host_ms = hms;
                    } else {
                        adaptive_quality.recordFullFrameMs(hms);
                        pending_full_frame_host_ms = null;
                    }
                } else {
                    pending_full_frame_host_ms = null;
                },
                .interactive => pending_full_frame_host_ms = null,
            }
        }

        // Lazily warm the RGB24 compute unpack pipeline after the first image
        // is presented so cold-start time-to-first-pixel is never blocked.
        if (!unpack_warmed and image_changed) {
            unpack_warmed = true;
            app_state.unpack_compute_pipeline = renderer.ensureUnpackPipeline();
        }
    }

    if (term_sig.receivedSignal()) |sig| return .{ .signal = sig };
    if (!app_state.viewer.navigation.triage.hasAnySelections()) {
        return .{ .normal = null };
    }
    var tsv: std.Io.Writer.Allocating = .init(gpa);
    errdefer tsv.deinit();
    try app_state.viewer.navigation.writeSelectionsTsv(&tsv.writer);
    try tsv.writer.flush();
    return .{ .normal = try tsv.toOwnedSlice() };
}
