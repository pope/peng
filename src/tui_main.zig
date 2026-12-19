//! GPU-Accelerated Terminal Image Viewer (`peng-tui`)
//!
//! Combines `libvaxis` terminal lifecycle/input/UI with Peng's headless SDL3
//! GPU image-processing pipeline and `termgfx` graphics protocol encoders.

const app = @import("app");
const cache = @import("cache");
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
const FrameEncoder = tui.encoder.FrameEncoder;
const ImageCacheKey = cache.ImageCacheKey;
const ImageCellCrop = tui.canvas.ImageCellCrop;
const InfobarPosition = tui.canvas.InfobarPosition;
const InputAccumulator = tui.input.InputAccumulator;
const KittyPixelOffset = tui.encoder.KittyPixelOffset;
const KittyTransferMode = termgfx.KittyTransferMode;
const LogicalDims = geom.LogicalDims;
const MappedReadback = gpu.readback.MappedReadback;
const NativeCodecs = termgfx.NativeCodecs;
const PacketBuildContext = gpu.pass.PacketBuildContext;
const PhysicalDims = geom.PhysicalDims;
const PngFilterType = gpu.readback.PngFilterType;
const PositiveDimsU32 = geom.PositiveDimsU32;
const PresentFence = tui.fence.PresentFence;
const PresentationState = tui.present.PresentationState;
const Quality = tui.quality.Quality;
const QualityStats = tui.quality.QualityStats;
const ReadbackPayloadFormat = tui.encoder.ReadbackPayloadFormat;
const ReadbackRegion = gpu.readback.ReadbackRegion;
const RenderPacket = gpu.pass.RenderPacket;
const RenderResources = gpu.graphics.RenderResources;
const ResolvedTarget = termgfx.ResolvedTarget;
const RgbaView = termgfx.RgbaView;
const TermReadbackMode = gpu.pass.TermReadbackMode;
const TextureRef = gpu.TextureRef;
const TextureUploadId = state_pkg.TextureUploadId;
const TuiCliArgs = tui.cli.TuiCliArgs;
const UiImageState = tui.present.UiImageState;
const UvRect = geom.UvRect;
const ViewportLayout = tui.canvas.ViewportLayout;
const ViewportParams = state_pkg.ViewportParams;
const commitEncodedFrame = tui.present.commitEncodedFrame;
const emitKittyDeleteFallback = tui.present.emitKittyDeleteFallback;
const writePostRenderSync = tui.present.writePostRenderSync;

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
        const write_err: ?anyerror = blk: {
            const io = tui_log_io.?;
            tui_log_mutex.lockUncancelable(io);
            defer tui_log_mutex.unlock(io);
            const file = tui_log_file orelse break :blk null;
            var buf: [2048]u8 = undefined;
            var w = file.writerStreaming(io, &buf);
            const lvl = comptime message_level.asText();
            const prefix = if (scope == .default)
                lvl ++ ": "
            else
                lvl ++ "(" ++ @tagName(scope) ++ "): ";
            w.interface.print(prefix ++ format ++ "\n", args) catch |err| {
                break :blk w.err orelse err;
            };
            w.interface.flush() catch |err| break :blk w.err orelse err;
            return;
        };
        if (write_err) |err| {
            if (!tui_log_muted.load(.acquire)) {
                std.log.defaultLog(
                    .err,
                    .default,
                    "Failed to write to log file: {}",
                    .{err},
                );
            }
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
                postTuiEvent(loop, .terminate_signal);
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
        self.* = undefined;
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
    fn deinit(self: *TermSignalGuard, _: std.Io) void {
        self.* = undefined;
    }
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

fn postTuiEvent(loop: *vaxis.Loop(TuiEvent), event: TuiEvent) void {
    _ = loop.tryPostEvent(event) catch |err| {
        std.log.debug("Failed to post {s} TUI event: {}", .{
            @tagName(event),
            err,
        });
        return;
    };
}

fn wakeVaxisLoop(ptr: *anyopaque) void {
    const loop: *vaxis.Loop(TuiEvent) = @ptrCast(@alignCast(ptr));
    postTuiEvent(loop, .worker_ready);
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
        self.* = undefined;
    }

    fn renderTermReadback(
        self: *GpuOffscreenRenderer,
        gpa: std.mem.Allocator,
        frame_allocator: std.mem.Allocator,
        quad: ImageQuadContext,
        dims: PositiveDimsU32,
        readback_region: ?ReadbackRegion,
        mode: TermReadbackMode,
    ) !gpu.pass.OffscreenTermReadbackResult {
        return gpu.pass.executeOffscreenTermReadback(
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
            mode,
            quad,
            buildSingleImagePacket,
        );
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
        for (vp.edits.values) |v| geom.hashF32(&edits_hasher, v);

        var quad_hasher = std.hash.Wyhash.init(0);
        quad.rect.hash(&quad_hasher);
        quad.uv.hash(&quad_hasher);
        return .{
            .tex_id = tex_id,
            .image_row = layout.image_row,
            .render_crop = render_crop,
            .present_crop = present_crop,
            .mode = vp.mode,
            .fit_mode = vp.fit_mode,
            .zoom_bits = geom.canonicalF32Bits(vp.zoom_factor.get()),
            .pan_x_bits = geom.canonicalF32Bits(vp.pan_x),
            .pan_y_bits = geom.canonicalF32Bits(vp.pan_y),
            .rot_bits = geom.canonicalF32Bits(vp.rotation_angle),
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
        for (vp.edits.values) |v| geom.hashF32(&edits_hasher, v);
        return .{
            .tex_id = tex_id,
            .mode = vp.mode,
            .fit_mode = vp.fit_mode,
            .zoom_bits = geom.canonicalF32Bits(vp.zoom_factor.get()),
            .pan_x_bits = geom.canonicalF32Bits(vp.pan_x),
            .pan_y_bits = geom.canonicalF32Bits(vp.pan_y),
            .rot_bits = geom.canonicalF32Bits(vp.rotation_angle),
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
    const draw_dims = state_pkg.view_transform.computeDrawDims(
        auth,
        entry.isThumbnailOnlyLoading(),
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
                .texture = TextureRef.uploaded(g.gpu_texture, g.upload_id),
                .view_params = vp,
                .uv = .{
                    .rotation_angle = vp.rotation_angle,
                    .source_dims = auth,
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
                    .texture = TextureRef.uploaded(
                        thumb.texture,
                        thumb.upload_id,
                    ),
                    .view_params = vp,
                    .uv = uv,
                },
            };
        },
        .none, .pending, .staged_cpu, .not_available, .unloaded => return null,
    }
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
        geom.hashF32(hasher, m.zoom_factor);
        hashEnum(hasher, m.fit_mode);
        hashBool(hasher, m.is_manual_zoom);
        hashEnum(hasher, m.scale_filter);
        geom.hashF32(hasher, m.rotation_deg);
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

const ReadbackPlan = struct {
    region: ?ReadbackRegion = null,
    crop: ImageCellCrop,
    pixel_offset: ?KittyPixelOffset = null,
};

/// Computes the GPU download sub-rect and placement crop for one offscreen
/// frame so the GPU only reads back visible pixels (trimming letterbox margins
/// and sub-cell transparent padding for Kitty/iTerm2 full-res frames). When
/// `stabilize_full_crop` is `true`, keeps the full `target_crop` dimensions
/// stable during active pan/zoom/rotate so terminal GPU texture pools hit.
/// When `align_w4` is `true`, trims width down symmetrically by `0..3` pixels
/// to a multiple of 4 so packed RGB24 (`f=24`) rows stay 4-byte aligned.
fn planGpuReadback(
    active: ActiveImageQuad,
    target_crop: ImageCellCrop,
    cell_px: termgfx.CellPixelSize,
    protocol: termgfx.ResolvedProtocol,
    pre_cropped_target: bool,
    stabilize_full_crop: bool,
    align_w4: bool,
) ReadbackPlan {
    if (pre_cropped_target) return .{ .crop = target_crop };
    const sub_opt: ?ImageCellCrop.ReadbackSubRect = if (stabilize_full_crop)
        ImageCellCrop.cellAlignedSubRect(
            active.render_crop,
            target_crop,
            cell_px,
        )
    else switch (protocol) {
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
    const raw_sub = sub_opt orelse return .{ .crop = active.render_crop };
    const sub = if (align_w4)
        raw_sub.alignWidthDown4(active.render_crop, cell_px)
    else
        raw_sub;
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

fn alignWidthDown4U32(w: u32) u32 {
    return if (w >= 4) w & ~@as(u32, 3) else w;
}

/// Writes a mapped GPU `.rgb24` or `.rgba` readback directly to local Kitty
/// POSIX shared memory (`t=s`) or a temp file (`t=t`), skipping the
/// intermediate CPU staging copy used for CPU-heavy background encoders.
/// Returns `null` when the target requires background encoding or if local
/// transfer creation fails (letting the caller fall back to `FrameEncoder`).
fn tryWriteDirectKittyLocal(
    io: std.Io,
    target: ResolvedTarget,
    compress: CompressionMode,
    vaxis_kitty_direct: bool,
    payload: gpu.pass.TermReadbackPayload,
) ?termgfx.KittyTransferResult {
    if (!vaxis_kitty_direct) return null;
    const kitty_cfg = target.kittyConfig() orelse return null;
    const eff = termgfx.resolveKittyTransfer(
        kitty_cfg,
        target.is_remote,
        compress,
    );
    const method: termgfx.KittyLocalMethod = switch (eff) {
        .shm => .shm,
        .temp_file => .temp_file,
        .auto => if (target.is_remote) return null else .auto,
        .direct, .direct_rgba => return null,
    };
    const max_u16: u32 = std.math.maxInt(u16);
    switch (payload) {
        .rgb24 => |rb| {
            if (rb.dims.w > max_u16 or rb.dims.h > max_u16) return null;
            const pitch: usize = @as(usize, rb.dims.w) * 3;
            return termgfx.writePixelsKitty(
                io,
                rb.rgb_pixels,
                pitch,
                rb.dims,
                .rgb,
                method,
            ) catch null;
        },
        .rgba => |rb| {
            if (rb.dims.w > max_u16 or rb.dims.h > max_u16) return null;
            return termgfx.writePixelsKitty(
                io,
                rb.pixels,
                rb.pitch,
                rb.dims,
                .rgba,
                method,
            ) catch null;
        },
        .png_filtered, .sixel_keys => return null,
    }
}

fn encodeRgbaJpegViaSdl(
    gpa: std.mem.Allocator,
    rgba: RgbaView,
    quality: u8,
) !?[]u8 {
    const w_i32 = std.math.cast(i32, rgba.dims.w) orelse
        return error.InvalidDimensions;
    const h_i32 = std.math.cast(i32, rgba.dims.h) orelse
        return error.InvalidDimensions;
    const pitch_i32 = std.math.cast(i32, rgba.pitch) orelse
        return error.InvalidPitch;
    const surf = sdl.Surface.createFrom(
        w_i32,
        h_i32,
        sdl.PixelFormat.rgba32,
        @constCast(rgba.pixels.ptr),
        pitch_i32,
    ) orelse return error.SurfaceCreationFailed;
    defer surf.destroy();
    return surf.encodeJpegAlloc(gpa, quality);
}

const tui_native_codecs: NativeCodecs = .{
    .png_zlib = if (deflate.available) .{
        .compress_zlib = deflate.zlibCompressAlloc,
        .crc32_chunk = deflate.crc32Chunk,
        .level = 1,
    } else null,
    .encode_jpeg = encodeRgbaJpegViaSdl,
};

fn notifyFrameEncoded(ctx: *anyopaque) void {
    const loop: *vaxis.Loop(TuiEvent) = @ptrCast(@alignCast(ctx));
    postTuiEvent(loop, .frame_encoded);
}

fn wantsGpuRgb24Pack(
    target: ResolvedTarget,
    compress: CompressionMode,
    vaxis_kitty_direct: bool,
    is_axis_aligned: bool,
    dims: PositiveDimsU32,
) bool {
    if (!is_axis_aligned) return false;
    return switch (target.protocol) {
        .kitty => |kitty_cfg| blk: {
            const eff = termgfx.resolveKittyTransfer(
                kitty_cfg,
                target.is_remote,
                compress,
            );
            const fits_vaxis = vaxis_kitty_direct and
                dims.w <= std.math.maxInt(u16) and
                dims.h <= std.math.maxInt(u16);
            break :blk switch (eff) {
                .direct_rgba => true,
                .shm, .temp_file => fits_vaxis,
                .auto => !target.is_remote,
                .direct => false,
            };
        },
        .sixel, .iterm2, .halfblocks => false,
    };
}

fn wantsGpuPngFilter(
    target: ResolvedTarget,
    compress: CompressionMode,
) ?PngFilterType {
    const compressed = compress.isCompressed(target.is_remote);
    // On the GPU, Paeth is virtually the same speed as Sub while producing
    // 5-12% smaller PNGs, so use Paeth for all GPU-filtered PNGs.
    return switch (target.protocol) {
        .kitty => |kitty_cfg| switch (termgfx.resolveKittyTransfer(
            kitty_cfg,
            target.is_remote,
            compress,
        )) {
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
        .protocol_label = termgfx.protocolDisplayLabel(target, compress),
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
    postTuiEvent(loop, .timer_tick);
}

/// Entry point for the `peng-tui` GPU-accelerated terminal image viewer.
pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var parsed_cli = parseProcessArgs(init) catch |err| {
        switch (err) {
            error.MissingArgument,
            error.UnexpectedFlagValue,
            error.UnknownFlag,
            error.InvalidProtocol,
            error.InvalidCompressMode,
            error.InvalidInfobar,
            error.InvalidScale,
            error.InvalidFilter,
            error.InvalidSlideshowInterval,
            error.InvalidThumbCacheMode,
            error.InvalidLogFile,
            => {},
            else => std.log.err(
                "Failed to parse arguments ({s}).",
                .{@errorName(err)},
            ),
        }
        std.process.exit(1);
    };
    defer parsed_cli.deinit(gpa);

    const cli = switch (parsed_cli) {
        .help => {
            tui.cli.printHelp(io, init.environ_map);
            return;
        },
        .run => |r| r,
    };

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
                out_w.interface.writeAll(tsv) catch |err| {
                    std.log.warn("Failed to write selections TSV: {}", .{err});
                };
                out_w.interface.flush() catch |err| {
                    std.log.warn("Failed to flush selections TSV: {}", .{err});
                };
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

fn runTuiSession(init: std.process.Init, cli: TuiCliArgs.Run) !SessionExit {
    const gpa = init.gpa;
    const io = init.io;

    var target = cli.protocol.resolve(init.environ_map);

    try gpu.graphics.initSdlCore(true);
    defer gpu.graphics.quitSdlCore();

    var renderer = try GpuOffscreenRenderer.init(io);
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
        .gpu = .{ .ready = renderer.device },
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

    const winsize: vaxis.Winsize = tty.getWinsize() catch .{
        .cols = 80,
        .rows = 24,
        .x_pixel = 0,
        .y_pixel = 0,
    };
    try vx.resize(gpa, tty.writer(), winsize);

    const infobar_pos = cli.infobar;
    const last_visible_infobar: InfobarPosition = switch (infobar_pos) {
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
    var pres: PresentationState(RenderKey, UiRenderKey) = .{};
    defer pres.deinit(gpa, io, &vx, tty.writer());
    const use_async_encoder = switch (target.protocol) {
        .kitty, .sixel, .iterm2 => true,
        .halfblocks => false,
    };
    const kitty_in_place_reuse = if (target.kittyConfig()) |k|
        k.in_place_reuse
    else
        false;
    var encoder: FrameEncoder(RenderKey) = .{
        .gpa = gpa,
        .io = io,
        .codecs = tui_native_codecs,
        .on_complete = notifyFrameEncoded,
        .on_complete_ctx = @ptrCast(&loop),
    };
    if (use_async_encoder) {
        try encoder.start();
    }
    defer encoder.deinit();
    var frame_arena = std.heap.ArenaAllocator.init(gpa);
    defer frame_arena.deinit();

    var session = TuiSession.init(
        gpa,
        io,
        cli,
        target,
        &renderer,
        &tty,
        &vx,
        &loop,
        &term_sig,
        &app_state,
        &pres,
        &encoder,
        winsize,
        infobar_pos,
        last_visible_infobar,
        initial_pinned,
        use_async_encoder,
        kitty_in_place_reuse,
        start_ms,
    );
    try session.run(&frame_arena);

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

const ImageFrameUpdate = struct {
    image_changed: bool = false,
    pending_reuse_transfer: ?termgfx.KittyTransferResult = null,
    frame_work_start: ?std.Io.Timestamp = null,
    frame_extra_host_ms: f64 = 0.0,
    rendered_quality: Quality = .full,

    fn cleanupPendingTransfer(self: *ImageFrameUpdate, io: std.Io) void {
        if (self.pending_reuse_transfer) |tr| {
            self.pending_reuse_transfer = null;
            tr.cleanup(io);
        }
    }
};

const TuiSession = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    cli: TuiCliArgs.Run,
    target: ResolvedTarget,
    renderer: *GpuOffscreenRenderer,
    tty: *vaxis.Tty,
    vx: *vaxis.Vaxis,
    loop: *vaxis.Loop(TuiEvent),
    term_sig: *TermSignalGuard,
    app_state: *AppState,
    pres: *PresentationState(RenderKey, UiRenderKey),
    encoder: *FrameEncoder(RenderKey),

    winsize: vaxis.Winsize,
    infobar_pos: InfobarPosition,
    last_visible_infobar: InfobarPosition,
    prev_title_pinned: bool,
    last_gpu_pass_ms: f64 = 0.0,
    last_term_encode_ms: f64 = 0.0,
    use_async_encoder: bool,
    kitty_in_place_reuse: bool,
    fence: PresentFence,
    adaptive_quality: AdaptiveQuality = .{},
    last_vp_sig: ?ViewportMotionSig = null,
    pending_full_frame_host_ms: ?f64 = null,
    last_rendered_quality: Quality = .full,
    adaptive_supported: bool,
    last_frame_ms: u64,
    mouse_left_down: bool = false,
    last_mouse_x: f32 = 0.0,
    last_mouse_y: f32 = 0.0,
    directional_held: state_pkg.DirectionFlags = .{},
    prev_overlay_shape: OverlayShape = .none,
    unpack_warmed: bool = false,

    fn init(
        gpa: std.mem.Allocator,
        io: std.Io,
        cli: TuiCliArgs.Run,
        target: ResolvedTarget,
        renderer: *GpuOffscreenRenderer,
        tty: *vaxis.Tty,
        vx: *vaxis.Vaxis,
        loop: *vaxis.Loop(TuiEvent),
        term_sig: *TermSignalGuard,
        app_state: *AppState,
        pres: *PresentationState(RenderKey, UiRenderKey),
        encoder: *FrameEncoder(RenderKey),
        winsize: vaxis.Winsize,
        infobar_pos: InfobarPosition,
        last_visible_infobar: InfobarPosition,
        initial_pinned: bool,
        use_async_encoder: bool,
        kitty_in_place_reuse: bool,
        start_ms: u64,
    ) TuiSession {
        return .{
            .gpa = gpa,
            .io = io,
            .cli = cli,
            .target = target,
            .renderer = renderer,
            .tty = tty,
            .vx = vx,
            .loop = loop,
            .term_sig = term_sig,
            .app_state = app_state,
            .pres = pres,
            .encoder = encoder,
            .winsize = winsize,
            .infobar_pos = infobar_pos,
            .last_visible_infobar = last_visible_infobar,
            .prev_title_pinned = initial_pinned,
            .use_async_encoder = use_async_encoder,
            .kitty_in_place_reuse = kitty_in_place_reuse,
            .fence = PresentFence.initForTarget(target),
            .adaptive_supported = switch (target.protocol) {
                .kitty, .iterm2 => true,
                .sixel, .halfblocks => false,
            },
            .last_frame_ms = start_ms,
        };
    }

    fn run(
        self: *TuiSession,
        frame_arena: *std.heap.ArenaAllocator,
    ) !void {
        while (self.app_state.viewer.running and !self.term_sig.received()) {
            _ = frame_arena.reset(.{ .retain_with_limit = 8 * 1024 * 1024 });
            if (!try self.stepFrame(frame_arena.allocator())) break;
        }
    }

    fn stepFrame(self: *TuiSession, frame_alloc: std.mem.Allocator) !bool {
        const now_ms = state_pkg.timestampToMs(
            std.Io.Clock.awake.now(self.io),
        );
        const bg_processed = app.drainWorkerEvents(self.app_state, now_ms);
        const layout = ViewportLayout.compute(self.winsize, self.infobar_pos);
        const wait_strategy = self.app_state.computeFrameWaitStrategy(
            @floatFromInt(layout.image_px.w),
            @floatFromInt(layout.image_px.h),
            bg_processed,
            false,
            now_ms,
        );

        const text_capture = self.app_state.viewer.ui.palette
            .isAcceptingInput();
        if (text_capture) {
            self.directional_held = .{};
        }
        var acc = InputAccumulator.init(
            frame_alloc,
            self.mouse_left_down,
            self.last_mouse_x,
            self.last_mouse_y,
        ).withDirectionalHeld(
            self.directional_held,
            self.vx.caps.kitty_keyboard,
        );
        defer acc.deinit();

        const resized = (try self.waitAndDrainEvents(
            &acc,
            layout,
            wait_strategy,
            text_capture,
            now_ms,
        )) orelse return false;

        try self.applyInputSideEffects(&acc, resized);

        const post_ms = state_pkg.timestampToMs(
            std.Io.Clock.awake.now(self.io),
        );
        _ = app.drainWorkerEvents(self.app_state, post_ms);

        const active_layout = ViewportLayout.compute(
            self.winsize,
            self.infobar_pos,
        );
        const dt_ms: f32 = @floatFromInt(post_ms -| self.last_frame_ms);
        self.last_frame_ms = post_ms;

        const frame_input = acc.toFrameInput(
            @floatFromInt(active_layout.image_px.w),
            @floatFromInt(active_layout.image_px.h),
            dt_ms,
            post_ms,
        );
        self.app_state.viewer.last_win_dims = frame_input.logicalWinDims();
        self.app_state.viewer.mouse_inside = frame_input.mouse_inside;

        _ = try app.systems.runUpdatePhase(
            self.app_state,
            frame_input,
            frame_alloc,
            false,
        );
        if (!self.app_state.viewer.running) return false;

        self.syncInfobarWithTitle();
        if (self.winsize.cols == 0 or self.winsize.rows == 0) {
            self.handleZeroSizeTerminal();
            return true;
        }

        const render_layout = ViewportLayout.compute(
            self.winsize,
            self.infobar_pos,
        );
        self.app_state.viewer.last_win_dims = .{
            .w = @floatFromInt(render_layout.image_px.w),
            .h = @floatFromInt(render_layout.image_px.h),
        };

        const fence_busy = self.checkFenceBusy(post_ms);
        const active_quad = resolveActiveImageQuad(
            self.app_state,
            render_layout,
        );
        var img_update = try self.updateImagePipeline(
            frame_alloc,
            render_layout,
            active_quad,
            fence_busy,
            post_ms,
        );
        errdefer img_update.cleanupPendingTransfer(self.io);

        const active_overlay = self.resolveOverlayAndSyncShape(render_layout);
        const frame_presented = try self.presentUiAndFrame(
            frame_alloc,
            render_layout,
            active_quad != null,
            active_overlay,
            resized,
            fence_busy,
            &img_update,
        );
        try self.recordPresentationAndWarmup(frame_presented, img_update);
        return true;
    }

    /// Blocks if the engine can idle, drains all queued terminal/worker
    /// events into `acc`, and returns whether a resize occurred (`null` when
    /// the session loop should terminate).
    fn waitAndDrainEvents(
        self: *TuiSession,
        acc: *InputAccumulator,
        layout: ViewportLayout,
        wait_strategy: anytype,
        text_capture: bool,
        now_ms: u64,
    ) !?bool {
        var first_event = self.loop.tryEvent() catch |err| switch (err) {
            error.Closed => return null,
            else => return err,
        };
        if (first_event == null) {
            const fence_action = self.fence.waitAction(
                now_ms,
                self.pres.needs_retransmit,
            );
            const fence_saturated = switch (fence_action) {
                .cap_timeout_ms => !self.use_async_encoder or
                    self.encoder.hasWork(),
                .normal, .retry_now => false,
            };
            var effective_wait: @TypeOf(wait_strategy) = switch (fence_action) {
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
            if (!fence_saturated) {
                if (self.adaptive_quality.settleTimeoutMs(now_ms)) |settle_ms| {
                    if (settle_ms == 0) {
                        effective_wait = .poll;
                    } else {
                        effective_wait = switch (effective_wait) {
                            .poll => .poll,
                            .wait_indefinite => .{
                                .wait_timeout_ms = settle_ms,
                            },
                            .wait_timeout_ms => |ms| .{
                                .wait_timeout_ms = @min(ms, settle_ms),
                            },
                        };
                    }
                }
            }
            switch (effective_wait) {
                .poll => {},
                .wait_indefinite => {
                    first_event = self.loop.nextEvent() catch |err|
                        switch (err) {
                            error.Closed => return null,
                            else => return err,
                        };
                },
                .wait_timeout_ms => |ms| {
                    if (ms > 0) {
                        var timer = try self.io.concurrent(
                            timerWakeTask,
                            .{ self.io, self.loop, ms },
                        );
                        defer timer.cancel(self.io);
                        first_event = self.loop.nextEvent() catch |err|
                            switch (err) {
                                error.Closed => return null,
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
                    self.winsize = ws;
                    resized = true;
                },
                .cursor_position => {
                    const ack_ms = state_pkg.timestampToMs(
                        std.Io.Clock.awake.now(self.io),
                    );
                    if (self.fence.onAck(ack_ms)) |rtt_ms| {
                        if (self.pending_full_frame_host_ms) |host_ms| {
                            self.adaptive_quality.recordFullFrameMs(
                                host_ms + @as(f64, @floatFromInt(rtt_ms)),
                            );
                            self.pending_full_frame_host_ms = null;
                        }
                    }
                },
                .focus_out => acc.clearHeld(),
                .focus_in, .worker_ready, .frame_encoded, .timer_tick => {},
                .terminate_signal => {
                    self.app_state.viewer.running = false;
                    break;
                },
            }
            ev_opt = self.loop.tryEvent() catch |err| switch (err) {
                error.Closed => break,
                else => return err,
            };
        }
        if (!self.app_state.viewer.running or self.term_sig.received()) {
            return null;
        }
        return resized;
    }

    fn applyInputSideEffects(
        self: *TuiSession,
        acc: *const InputAccumulator,
        resized: bool,
    ) !void {
        if (resized) {
            try self.vx.resize(self.gpa, self.tty.writer(), self.winsize);
            if (self.use_async_encoder) self.encoder.invalidate();
            self.pres.markPostRenderDirty();
        }
        if (acc.local_actions.cycle_infobar) {
            self.infobar_pos = self.infobar_pos.next();
            switch (self.infobar_pos) {
                .bottom, .top => {
                    self.last_visible_infobar = self.infobar_pos;
                    self.app_state.viewer.ui.overlays.title_display = .pinned;
                    self.prev_title_pinned = true;
                },
                .none => {
                    self.app_state.viewer.ui.overlays.title_display = .hidden;
                    self.prev_title_pinned = false;
                },
            }
            if (self.use_async_encoder) self.encoder.invalidate();
            self.pres.markPostRenderDirty();
        }
        if (acc.local_actions.open_file_search) {
            try self.app_state.pushIntent(
                .{ .set_palette = .{ .mode = .files } },
            );
        }

        self.mouse_left_down = acc.mouse_left_down;
        self.last_mouse_x = acc.mouse_x;
        self.last_mouse_y = acc.mouse_y;
        self.directional_held = acc.directional_held;
    }

    /// Syncs `toggle_title` / `set_title` intents with the TUI infobar.
    fn syncInfobarWithTitle(self: *TuiSession) void {
        const now_title_pinned =
            self.app_state.viewer.ui.overlays.title_display.isPinned();
        if (now_title_pinned == self.prev_title_pinned) return;

        self.prev_title_pinned = now_title_pinned;
        if (now_title_pinned) {
            self.infobar_pos = self.last_visible_infobar;
        } else {
            switch (self.infobar_pos) {
                .bottom, .top => self.last_visible_infobar = self.infobar_pos,
                .none => {},
            }
            self.infobar_pos = .none;
        }
        if (self.use_async_encoder) self.encoder.invalidate();
        self.pres.markPostRenderDirty();
    }

    fn handleZeroSizeTerminal(self: *TuiSession) void {
        if (self.use_async_encoder) {
            self.encoder.invalidate();
        }
        if (self.pres.last_key != null or self.pres.hasActiveContent()) {
            self.pres.clearImage(
                self.gpa,
                self.io,
                self.vx,
                self.tty.writer(),
            );
            self.tty.writer().flush() catch |err| {
                std.log.warn("Failed to flush TTY writer: {}", .{err});
            };
        }
        self.pres.last_ui_key = null;
        self.last_vp_sig = null;
        self.last_rendered_quality = .full;
        self.pending_full_frame_host_ms = null;
        self.adaptive_quality.onImageChanged();
    }

    fn checkFenceBusy(self: *TuiSession, post_ms: u64) bool {
        const fence_busy = switch (self.fence.checkBusy(post_ms)) {
            .busy => true,
            .ready => false,
            .timed_out => |verified_timeout_ms| blk: {
                if (self.pending_full_frame_host_ms) |host_ms| {
                    if (verified_timeout_ms) |t_ms| {
                        self.adaptive_quality.recordFullFrameMs(
                            host_ms + @as(f64, @floatFromInt(t_ms)),
                        );
                    }
                    self.pending_full_frame_host_ms = null;
                }
                break :blk false;
            },
        };
        if (!fence_busy) {
            self.pres.needs_retransmit = false;
        }
        return fence_busy;
    }

    fn updateImagePipeline(
        self: *TuiSession,
        frame_alloc: std.mem.Allocator,
        render_layout: ViewportLayout,
        active_quad: ?ActiveImageQuad,
        fence_busy: bool,
        post_ms: u64,
    ) !ImageFrameUpdate {
        var out: ImageFrameUpdate = .{};
        errdefer out.cleanupPendingTransfer(self.io);

        const active = active_quad orelse {
            if (self.use_async_encoder) {
                self.encoder.invalidate();
            }
            if (self.pres.last_key != null or self.pres.hasActiveContent()) {
                self.pres.clearImage(
                    self.gpa,
                    self.io,
                    self.vx,
                    self.tty.writer(),
                );
                self.last_vp_sig = null;
                self.last_rendered_quality = .full;
                self.adaptive_quality.onImageChanged();
                out.image_changed = true;
            }
            return out;
        };

        try self.drainCompletedEncoderFrame(frame_alloc, fence_busy, &out);

        const cur_vp_sig = ViewportMotionSig.init(
            active.tex_id,
            active.quad.view_params,
        );
        if (self.last_vp_sig) |prev_sig| {
            if (!std.meta.eql(prev_sig.tex_id, cur_vp_sig.tex_id)) {
                self.adaptive_quality.onImageChanged();
            } else if (!std.meta.eql(prev_sig, cur_vp_sig)) {
                self.adaptive_quality.onViewportChanged(post_ms);
            }
        } else {
            self.adaptive_quality.onImageChanged();
        }
        self.last_vp_sig = cur_vp_sig;

        const frame_quality = if (self.adaptive_supported)
            self.adaptive_quality.currentQuality(post_ms)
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
        const dirty = self.pres.last_key == null or
            !self.pres.last_key.?.eql(key);
        const should_render = if (self.use_async_encoder)
            dirty and !self.encoder.hasKey(key) and
                !(fence_busy and self.encoder.hasWork())
        else
            dirty and !fence_busy;
        if (dirty and fence_busy and !should_render) {
            self.fence.markDeferred();
        }
        if (should_render) {
            try self.renderAndDispatchImage(
                frame_alloc,
                render_layout,
                active,
                key,
                frame_quality,
                fence_busy,
                &out,
            );
        }
        return out;
    }

    fn drainCompletedEncoderFrame(
        self: *TuiSession,
        frame_alloc: std.mem.Allocator,
        fence_busy: bool,
        out: *ImageFrameUpdate,
    ) !void {
        if (!self.use_async_encoder) return;
        if (fence_busy) {
            if (self.encoder.hasCompleted()) self.fence.markDeferred();
            return;
        }
        const completed_val = self.encoder.takeCompleted() orelse return;
        var completed = completed_val;
        defer self.encoder.recycleCompletedFrame(&completed);

        out.frame_work_start = std.Io.Clock.awake.now(self.io);
        out.frame_extra_host_ms = completed.gpu_pass_ms + completed.encode_ms;
        var handled_reuse = false;
        if (self.kitty_in_place_reuse) {
            switch (completed.payload) {
                .vaxis_kitty_transfer => |*t| {
                    if (t.transfer) |tr| {
                        t.transfer = null;
                        self.pres.setKittyReuse(
                            self.gpa,
                            self.io,
                            self.vx,
                            self.tty.writer(),
                            completed.crop,
                            completed.half_res,
                            completed.pixel_offset,
                        );
                        out.pending_reuse_transfer = tr;
                    }
                    handled_reuse = true;
                },
                .vaxis_kitty_pre_encoded, .post_render => {},
            }
        }
        if (!handled_reuse) {
            try commitEncodedFrame(
                RenderKey,
                UiRenderKey,
                self.gpa,
                frame_alloc,
                self.io,
                self.vx,
                self.tty.writer(),
                self.pres,
                &completed,
            );
            out.image_changed = true;
        }
        self.last_term_encode_ms = completed.encode_ms;
        self.pres.last_key = completed.key;
        out.rendered_quality = completed.quality;
        self.last_rendered_quality = completed.quality;
        self.adaptive_quality.markRendered(completed.quality);
    }

    fn renderAndDispatchImage(
        self: *TuiSession,
        frame_alloc: std.mem.Allocator,
        render_layout: ViewportLayout,
        active: ActiveImageQuad,
        key: RenderKey,
        frame_quality: Quality,
        fence_busy: bool,
        out: *ImageFrameUpdate,
    ) !void {
        const gpu_start = std.Io.Clock.awake.now(self.io);
        const half_res = switch (frame_quality) {
            .full => false,
            .interactive => switch (self.target.protocol) {
                .kitty, .iterm2 => active.present_crop.px.w >= 2 and
                    active.present_crop.px.h >= 2,
                .sixel, .halfblocks => false,
            },
        };
        const is_viewport_moving = self.adaptive_quality.isMoving();
        const stabilize_motion_dims = self.target.kittyConfig() != null and
            !self.target.is_remote and
            (half_res or is_viewport_moving);
        const target_crop = if (stabilize_motion_dims)
            active.render_crop
        else
            active.present_crop;
        const rot_angle = active.quad.uv.rotation_angle orelse
            active.quad.view_params.rotation_angle;
        const is_axis_aligned = @abs(@mod(rot_angle, 90.0)) < 1e-3;
        const vaxis_kitty_direct = self.vx.caps.kitty_graphics and
            self.target.transport == .direct;
        const wants_rgb24_align =
            wantsGpuPngFilter(self.target, self.cli.compress) == null and
            (stabilize_motion_dims or
                (self.use_async_encoder and wantsGpuRgb24Pack(
                    self.target,
                    self.cli.compress,
                    vaxis_kitty_direct,
                    is_axis_aligned,
                    target_crop.px,
                )));
        const scaled_target_px: ?PositiveDimsU32 = if (half_res) blk: {
            const raw_w = @max(1, target_crop.px.w / 2);
            break :blk .{
                .w = if (wants_rgb24_align)
                    alignWidthDown4U32(raw_w)
                else
                    raw_w,
                .h = @max(1, target_crop.px.h / 2),
            };
        } else switch (self.target.protocol) {
            .halfblocks => blk: {
                // Render half-blocks directly at `cols x (rows * 2)` on the GPU
                // (shrinking PCIe readback ~50-150x and skipping CPU
                // box-averaging) whenever the target grid is axis-aligned or
                // isotropic (1:2 cell aspect).
                const cell_px = render_layout.cell_px;
                const isotropic = cell_px.w * 2 == cell_px.h;
                if (!is_axis_aligned and !isotropic) break :blk null;
                const tw: u32 = @max(1, target_crop.cols);
                const th: u32 = @max(1, @as(u32, target_crop.rows) * 2);
                if (tw >= target_crop.px.w and th >= target_crop.px.h) {
                    break :blk null;
                }
                break :blk .{ .w = tw, .h = th };
            },
            .kitty, .sixel, .iterm2 => null,
        };

        var render_quad = active.quad;
        const render_dims: PositiveDimsU32 =
            if (scaled_target_px) |target_px| blk: {
                const dx = target_crop.pxOffsetX(render_layout.cell_px) -
                    active.render_crop.pxOffsetX(render_layout.cell_px);
                const dy = target_crop.pxOffsetY(render_layout.cell_px) -
                    active.render_crop.pxOffsetY(render_layout.cell_px);
                const sx = @as(f32, @floatFromInt(target_px.w)) /
                    @as(f32, @floatFromInt(target_crop.px.w));
                const sy = @as(f32, @floatFromInt(target_px.h)) /
                    @as(f32, @floatFromInt(target_crop.px.h));
                render_quad.rect.x = (render_quad.rect.x - dx) * sx;
                render_quad.rect.y = (render_quad.rect.y - dy) * sy;
                render_quad.rect.w *= sx;
                render_quad.rect.h *= sy;
                render_quad.uv.override_pan = .{
                    .x = active.quad.view_params.pan_x * sx,
                    .y = active.quad.view_params.pan_y * sy,
                };
                const is_rot90 =
                    state_pkg.view_transform.isAngle90or270(rot_angle);
                if (render_quad.uv.source_dims) |sd| {
                    render_quad.uv.source_dims = .{
                        .w = sd.w * (if (is_rot90) sy else sx),
                        .h = sd.h * (if (is_rot90) sx else sy),
                    };
                }
                break :blk target_px;
            } else active.render_crop.px;

        const readback_plan = planGpuReadback(
            active,
            target_crop,
            render_layout.cell_px,
            self.target.protocol,
            scaled_target_px != null,
            stabilize_motion_dims and !half_res,
            wants_rgb24_align,
        );
        const readback_dims: PositiveDimsU32 =
            if (readback_plan.region) |reg|
                .{ .w = reg.w, .h = reg.h }
            else
                render_dims;
        const readback_opaque = if (half_res or stabilize_motion_dims)
            target_crop.isCoveredBy(active.visible_rect, render_layout.cell_px)
        else
            true;
        const readback_mode: TermReadbackMode = if (!self.use_async_encoder)
            .rgba
        else if (wantsGpuPngFilter(self.target, self.cli.compress)) |pf| .{
            .png_filter = .{
                .filter = pf,
                .prefer_rgba = !is_axis_aligned,
            },
        } else if (readback_opaque and wantsGpuRgb24Pack(
            self.target,
            self.cli.compress,
            vaxis_kitty_direct,
            is_axis_aligned,
            readback_dims,
        ))
            .pack_rgb24
        else switch (self.target.protocol) {
            .sixel => .sixel_keys,
            .kitty, .iterm2, .halfblocks => .rgba,
        };

        const term_res = try self.renderer.renderTermReadback(
            self.gpa,
            frame_alloc,
            render_quad,
            render_dims,
            readback_plan.region,
            readback_mode,
        );
        defer term_res.payload.deinit();
        self.last_gpu_pass_ms = term_res.timings.total_pass_ms;

        if (!self.use_async_encoder) {
            try self.blitHalfblocksSync(
                term_res.payload,
                readback_plan.crop,
                key,
                frame_quality,
                gpu_start,
                out,
            );
            return;
        }

        const direct_start = std.Io.Clock.awake.now(self.io);
        if (tryWriteDirectKittyLocal(
            self.io,
            self.target,
            self.cli.compress,
            vaxis_kitty_direct,
            term_res.payload,
        )) |transfer| {
            const direct_end = std.Io.Clock.awake.now(self.io);
            const enc_ms: f64 = @as(f64, @floatFromInt(
                @max(0, direct_start.durationTo(direct_end).nanoseconds),
            )) / 1_000_000.0;
            try self.dispatchDirectKittyLocal(
                frame_alloc,
                transfer,
                readback_plan,
                key,
                frame_quality,
                half_res,
                enc_ms,
                term_res.timings.total_pass_ms,
                gpu_start,
                fence_busy,
                out,
            );
        } else {
            try self.submitToAsyncEncoder(
                term_res,
                readback_plan,
                render_layout,
                key,
                frame_quality,
                half_res,
                vaxis_kitty_direct,
                fence_busy,
            );
        }
    }

    fn dispatchDirectKittyLocal(
        self: *TuiSession,
        frame_alloc: std.mem.Allocator,
        transfer: termgfx.KittyTransferResult,
        readback_plan: ReadbackPlan,
        key: RenderKey,
        frame_quality: Quality,
        half_res: bool,
        enc_ms: f64,
        gpu_pass_ms: f64,
        gpu_start: std.Io.Timestamp,
        fence_busy: bool,
        out: *ImageFrameUpdate,
    ) !void {
        if (!fence_busy and !out.image_changed and
            out.pending_reuse_transfer == null)
        {
            if (self.encoder.hasWork()) {
                self.encoder.invalidate();
            }
            out.frame_work_start = gpu_start;
            if (self.kitty_in_place_reuse) {
                self.pres.setKittyReuse(
                    self.gpa,
                    self.io,
                    self.vx,
                    self.tty.writer(),
                    readback_plan.crop,
                    half_res,
                    readback_plan.pixel_offset,
                );
                out.pending_reuse_transfer = transfer;
            } else {
                var direct_frame: FrameEncoder(RenderKey).Frame = .{
                    .payload = .{
                        .vaxis_kitty_transfer = .{
                            .transfer = transfer,
                            .w = @intCast(transfer.dims.w),
                            .h = @intCast(transfer.dims.h),
                        },
                    },
                    .crop = readback_plan.crop,
                    .key = key,
                    .quality = frame_quality,
                    .half_res = half_res,
                    .pixel_offset = readback_plan.pixel_offset,
                    .generation = 0,
                    .encode_ms = enc_ms,
                    .gpu_pass_ms = gpu_pass_ms,
                };
                defer direct_frame.deinit(self.gpa, self.io);
                try commitEncodedFrame(
                    RenderKey,
                    UiRenderKey,
                    self.gpa,
                    frame_alloc,
                    self.io,
                    self.vx,
                    self.tty.writer(),
                    self.pres,
                    &direct_frame,
                );
                out.image_changed = true;
            }
            self.last_term_encode_ms = enc_ms;
            self.pres.last_key = key;
            out.rendered_quality = frame_quality;
            self.last_rendered_quality = frame_quality;
            self.adaptive_quality.markRendered(frame_quality);
        } else {
            self.encoder.publishCompleted(.{
                .payload = .{
                    .vaxis_kitty_transfer = .{
                        .transfer = transfer,
                        .w = @intCast(transfer.dims.w),
                        .h = @intCast(transfer.dims.h),
                    },
                },
                .crop = readback_plan.crop,
                .key = key,
                .quality = frame_quality,
                .half_res = half_res,
                .pixel_offset = readback_plan.pixel_offset,
                .generation = 0,
                .encode_ms = enc_ms,
                .gpu_pass_ms = gpu_pass_ms,
            });
            self.fence.markDeferred();
        }
    }

    fn submitToAsyncEncoder(
        self: *TuiSession,
        term_res: gpu.pass.OffscreenTermReadbackResult,
        readback_plan: ReadbackPlan,
        render_layout: ViewportLayout,
        key: RenderKey,
        frame_quality: Quality,
        half_res: bool,
        vaxis_kitty_direct: bool,
        fence_busy: bool,
    ) !void {
        const staged: struct {
            buf: []u8,
            len: usize,
            pitch: u32,
            dims: PositiveDimsU32,
            format: ReadbackPayloadFormat,
        } = switch (term_res.payload) {
            .png_filtered => |pf| blk: {
                const n = pf.filtered.len;
                const buf = try self.encoder.acquireStagingBuf(n);
                @memcpy(buf[0..n], pf.filtered);
                break :blk .{
                    .buf = buf,
                    .len = n,
                    .pitch = 0,
                    .dims = pf.dims,
                    .format = .{ .png_filtered = pf.opaque_rgb24 },
                };
            },
            .sixel_keys => |sk| blk: {
                const kn = sk.keys_le_bytes.len;
                const hn = sk.hist_le_bytes.len;
                const total = kn + hn;
                const buf = try self.encoder.acquireStagingBuf(total);
                @memcpy(buf[0..kn], sk.keys_le_bytes);
                @memcpy(buf[kn..total], sk.hist_le_bytes);
                break :blk .{
                    .buf = buf,
                    .len = total,
                    .pitch = 0,
                    .dims = sk.dims,
                    .format = .sixel_keys,
                };
            },
            .rgb24 => |rb| blk: {
                const n = rb.rgb_pixels.len;
                const buf = try self.encoder.acquireStagingBuf(n);
                @memcpy(buf[0..n], rb.rgb_pixels);
                break :blk .{
                    .buf = buf,
                    .len = n,
                    .pitch = rb.dims.w * 3,
                    .dims = rb.dims,
                    .format = .rgb24,
                };
            },
            .rgba => |rb| blk: {
                const row_bytes: usize = @as(usize, rb.dims.w) * 4;
                const tight = row_bytes * @as(usize, rb.dims.h);
                const buf = try self.encoder.acquireStagingBuf(tight);
                const copied = copyReadbackTightly(buf, rb);
                break :blk .{
                    .buf = buf,
                    .len = copied,
                    .pitch = @intCast(row_bytes),
                    .dims = rb.dims,
                    .format = .rgba,
                };
            },
        };
        self.encoder.submit(.{
            .pixels_buf = staged.buf,
            .pixels_len = staged.len,
            .pitch = staged.pitch,
            .dims = staged.dims,
            .format = staged.format,
            .crop = readback_plan.crop,
            .pixel_offset = readback_plan.pixel_offset,
            .layout = render_layout,
            .key = key,
            .quality = frame_quality,
            .half_res = half_res,
            .target = self.target,
            .compress = self.cli.compress,
            .vaxis_kitty_direct = vaxis_kitty_direct,
            .gpu_pass_ms = term_res.timings.total_pass_ms,
        });
        if (fence_busy) {
            self.fence.markDeferred();
        }
    }

    fn blitHalfblocksSync(
        self: *TuiSession,
        payload: gpu.pass.TermReadbackPayload,
        crop: ImageCellCrop,
        key: RenderKey,
        frame_quality: Quality,
        gpu_start: std.Io.Timestamp,
        out: *ImageFrameUpdate,
    ) !void {
        const rb = switch (payload) {
            .rgba => |r| r,
            .rgb24, .png_filtered, .sixel_keys => unreachable,
        };
        out.frame_work_start = gpu_start;
        const hb = self.pres.ensureHalfblocks(
            self.gpa,
            self.io,
            self.vx,
            self.tty.writer(),
        );
        const blit_start = std.Io.Clock.awake.now(self.io);
        try hb.update(
            self.gpa,
            .{
                .pixels = rb.pixels,
                .pitch = rb.pitch,
                .dims = rb.dims,
            },
            crop,
        );
        const blit_end = std.Io.Clock.awake.now(self.io);
        self.last_term_encode_ms = state_pkg.durationToMs(
            blit_start.durationTo(blit_end),
        );
        self.pres.last_key = key;
        out.rendered_quality = frame_quality;
        self.last_rendered_quality = frame_quality;
        self.adaptive_quality.markRendered(frame_quality);
        out.image_changed = true;
    }

    fn resolveOverlayAndSyncShape(
        self: *TuiSession,
        render_layout: ViewportLayout,
    ) ActiveOverlay {
        const active_overlay: ActiveOverlay =
            if (self.app_state.viewer.ui.palette.isAcceptingInput())
                .palette
            else if (self.app_state.viewer.ui.overlays.stats_panel.visible)
                .{
                    .stats = buildStatsModel(
                        self.app_state,
                        self.target,
                        self.cli.compress,
                        render_layout,
                        self.last_gpu_pass_ms,
                        self.last_term_encode_ms,
                        self.adaptive_quality.statsSnapshot(
                            self.last_rendered_quality,
                            self.adaptive_supported,
                        ),
                    ),
                }
            else if (self.app_state.viewer.ui.overlays.info_panel.visible)
                .{ .details = buildDetailsModel(self.app_state) }
            else
                .none;

        const overlay_shape = active_overlay.shape(self.app_state);
        if (self.prev_overlay_shape == .none and overlay_shape != .none) {
            // Only Kitty fallback (`a=T` at z=0) draws above text cells
            // and requires clearing before opening a modal. iTerm2 and
            // Sixel cells outside the modal rect stay visible when vaxis
            // diffs only the modal cells over them.
            switch (self.pres.content) {
                .post_render => |pr| {
                    if (pr.kitty_fallback) |tr| {
                        emitKittyDeleteFallback(self.tty.writer(), tr);
                        self.vx.queueRefresh();
                    }
                },
                .none, .kitty_vaxis, .kitty_reuse, .halfblocks => {},
            }
        } else if (self.prev_overlay_shape != .none and
            self.prev_overlay_shape != overlay_shape)
        {
            // Closing a modal or transitioning to a differently sized modal
            // uncovers cells that need the underlying Sixel/iTerm2 image
            // repainted.
            self.pres.markPostRenderDirty();
        }
        self.prev_overlay_shape = overlay_shape;
        return active_overlay;
    }

    fn presentUiAndFrame(
        self: *TuiSession,
        frame_alloc: std.mem.Allocator,
        render_layout: ViewportLayout,
        has_active_quad: bool,
        active_overlay: ActiveOverlay,
        resized: bool,
        fence_busy: bool,
        img_update: *ImageFrameUpdate,
    ) !bool {
        const overlay_open = active_overlay.isOpen();
        const ui_image = self.pres.uiImageState(has_active_quad);
        const infobar_model = buildInfobarModel(self.app_state);
        const ui_key = UiRenderKey.init(
            render_layout,
            self.infobar_pos,
            ui_image,
            infobar_model,
            self.app_state,
            active_overlay,
        );
        // Do not fuse `tmux_passthrough` inside tmux's DEC 2026 block:
        // tmux forwards passthrough directly while deferring pane cell
        // clears until `sync_reset`, which would overwrite the image.
        const transport_allows_fuse = switch (self.target.transport) {
            .direct, .tmux_unicode_placeholders => true,
            .tmux_passthrough => false,
        };
        const wants_overlay_post_render = overlay_open and
            transport_allows_fuse and switch (self.pres.content) {
            .post_render => |pr| pr.kitty_fallback == null and
                pr.payload.dirty and pr.payload.bytes.items.len > 0,
            .none, .kitty_vaxis, .kitty_reuse, .halfblocks => false,
        };
        if (wants_overlay_post_render and fence_busy) {
            self.fence.markDeferred();
        }
        const overlay_post_render = wants_overlay_post_render and !fence_busy;
        const ui_dirty = resized or img_update.image_changed or
            overlay_post_render or
            self.pres.last_ui_key == null or
            !self.pres.last_ui_key.?.eql(ui_key);

        var frame_presented = false;
        if (ui_dirty) {
            const root_win = self.vx.window();
            root_win.clear();
            const image_win = render_layout.imageWindow(root_win);

            if (has_active_quad) switch (self.pres.content) {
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
                .halfblocks => |*hb| {
                    hb.blitToWindow(hb.crop.subWindow(image_win));
                },
                .none, .kitty_reuse, .post_render => {},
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
                try self.vx.render(&pre_buf.writer);

                renderActiveOverlay(
                    image_win,
                    active_overlay,
                    self.app_state,
                    frame_alloc,
                );
                var post_buf: std.Io.Writer.Allocating = .init(frame_alloc);
                defer post_buf.deinit();
                try self.vx.render(&post_buf.writer);

                switch (self.pres.content) {
                    .post_render => |*pr| {
                        try writePostRenderSync(
                            self.tty.writer(),
                            pre_buf.written(),
                            render_layout.image_row,
                            pr.crop,
                            pr.payload.bytes.items,
                            post_buf.written(),
                        );
                        pr.payload.markDelivered();
                        frame_presented = true;
                    },
                    .none,
                    .kitty_vaxis,
                    .kitty_reuse,
                    .halfblocks,
                    => unreachable,
                }
            } else {
                renderActiveOverlay(
                    image_win,
                    active_overlay,
                    self.app_state,
                    frame_alloc,
                );

                const fuse_post_render = !fence_busy and
                    transport_allows_fuse and switch (self.pres.content) {
                    .post_render => |pr| !overlay_open and
                        pr.payload.dirty and pr.payload.bytes.items.len > 0,
                    .none, .kitty_vaxis, .kitty_reuse, .halfblocks => false,
                };
                if (fuse_post_render) {
                    var ui_buf: std.Io.Writer.Allocating = .init(frame_alloc);
                    defer ui_buf.deinit();
                    try self.vx.render(&ui_buf.writer);
                    switch (self.pres.content) {
                        .post_render => |*pr| {
                            try writePostRenderSync(
                                self.tty.writer(),
                                ui_buf.written(),
                                render_layout.image_row,
                                pr.crop,
                                pr.payload.bytes.items,
                                "",
                            );
                            pr.payload.markDelivered();
                            frame_presented = true;
                        },
                        .none,
                        .kitty_vaxis,
                        .kitty_reuse,
                        .halfblocks,
                        => unreachable,
                    }
                } else switch (self.pres.content) {
                    .kitty_reuse => |kr| if (has_active_quad) {
                        // Fuse vaxis UI cells (which emit `a=d` clearing Kitty
                        // placements) with our `a=T` (new frame) or `a=p`
                        // (UI-only redraw) inside one atomic BSU..ESU block so
                        // the image never flashes under infobar/stats updates.
                        var ui_buf: std.Io.Writer.Allocating = .init(
                            frame_alloc,
                        );
                        defer ui_buf.deinit();
                        try self.vx.render(&ui_buf.writer);
                        const ui_written = ui_buf.written();
                        const tr_opt = img_update.pending_reuse_transfer;
                        img_update.pending_reuse_transfer = null;
                        if (ui_written.len > 0 or tr_opt != null) {
                            try tui.present.writeKittyReuseSync(
                                self.io,
                                self.tty.writer(),
                                ui_written,
                                render_layout.image_row,
                                kr.crop,
                                kr.half_res,
                                kr.pixel_offset,
                                tr_opt,
                            );
                            if (tr_opt != null) frame_presented = true;
                        }
                    } else {
                        try self.vx.render(self.tty.writer());
                    },
                    .none, .kitty_vaxis, .halfblocks, .post_render => {
                        try self.vx.render(self.tty.writer());
                        self.pres.flushPendingKittyFree(
                            self.vx,
                            self.tty.writer(),
                        );
                        if (img_update.image_changed and has_active_quad) {
                            switch (self.pres.content) {
                                .kitty_vaxis, .halfblocks => {
                                    frame_presented = true;
                                },
                                .none, .kitty_reuse, .post_render => {},
                            }
                        }
                    },
                }
            }
            self.pres.last_ui_key = ui_key;
        }

        if (img_update.pending_reuse_transfer) |tr| {
            img_update.pending_reuse_transfer = null;
            switch (self.pres.content) {
                .kitty_reuse => |kr| {
                    try tui.present.writeKittyReuseSync(
                        self.io,
                        self.tty.writer(),
                        "",
                        render_layout.image_row,
                        kr.crop,
                        kr.half_res,
                        kr.pixel_offset,
                        tr,
                    );
                    frame_presented = true;
                },
                .none, .kitty_vaxis, .halfblocks, .post_render => {
                    tr.cleanup(self.io);
                },
            }
        }

        switch (self.pres.content) {
            .post_render => |*pr| {
                if (!overlay_open and pr.payload.dirty and
                    pr.payload.bytes.items.len > 0)
                {
                    if (fence_busy) {
                        self.fence.markDeferred();
                    } else {
                        try writePostRenderSync(
                            self.tty.writer(),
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
            .none, .kitty_vaxis, .kitty_reuse, .halfblocks => {},
        }
        return frame_presented;
    }

    fn recordPresentationAndWarmup(
        self: *TuiSession,
        frame_presented: bool,
        img_update: ImageFrameUpdate,
    ) !void {
        if (frame_presented) {
            const frame_work_end = std.Io.Clock.awake.now(self.io);
            const host_ms: ?f64 = if (img_update.frame_work_start) |start_ts|
                img_update.frame_extra_host_ms +
                    state_pkg.durationToMs(start_ts.durationTo(frame_work_end))
            else
                null;
            var fence_armed = false;
            if (self.fence.shouldSend()) {
                const fence_sent = blk: {
                    self.vx.queryCursorPosition(self.tty.writer()) catch |err|
                        switch (err) {
                            error.TerminalQueriesPending => break :blk false,
                            error.WriteFailed => return err,
                        };
                    break :blk true;
                };
                if (fence_sent) {
                    const sent_ms = state_pkg.timestampToMs(
                        std.Io.Clock.awake.now(self.io),
                    );
                    self.fence.markSent(sent_ms);
                    fence_armed = true;
                }
            }
            if (self.use_async_encoder and self.encoder.hasCompleted()) {
                if (fence_armed) {
                    self.fence.markDeferred();
                } else {
                    notifyFrameEncoded(@ptrCast(self.loop));
                }
            }
            switch (img_update.rendered_quality) {
                .full => if (host_ms) |hms| {
                    if (fence_armed) {
                        self.pending_full_frame_host_ms = hms;
                    } else {
                        self.adaptive_quality.recordFullFrameMs(hms);
                        self.pending_full_frame_host_ms = null;
                    }
                } else {
                    self.pending_full_frame_host_ms = null;
                },
                .interactive => self.pending_full_frame_host_ms = null,
            }
        }

        // Lazily warm the RGB24 compute unpack pipeline after the first image
        // is presented so cold-start time-to-first-pixel is never blocked.
        if (!self.unpack_warmed and
            (frame_presented or img_update.image_changed))
        {
            self.unpack_warmed = true;
            self.app_state.gpu_state.setUnpackPipeline(
                self.renderer.resources.ensureUnpackComputePipeline(),
            );
        }
    }
};
