const app = @import("app");
const decode = @import("decode");
const geom = @import("geom");
const gpu = @import("gpu");
const input_pkg = @import("input");
const state_pkg = @import("state");
const std = @import("std");
const ui = @import("ui");
const window_pkg = @import("window");

const AppState = app.state.AppState;
const FontMeasurer = gpu.text_cache.FontMeasurer;
const FrameTarget = gpu.pass.FrameTarget;
const LogicalDims = geom.LogicalDims;
const MeasureTextUserData = ui.text_utils.MeasureTextUserData;
const PacketBuildContext = gpu.pass.PacketBuildContext;
const RenderPacket = gpu.pass.RenderPacket;
const RenderResources = gpu.graphics.RenderResources;
const SoftwarePresenter = window_pkg.SoftwarePresenter;
const UiViewModel = ui.UiViewModel;
const VisibleState = state_pkg.VisibleState;

fn fontHasPrimary(ctx: *const anyopaque) bool {
    const fm: *const FontMeasurer = @ptrCast(@alignCast(ctx));
    return fm.hasPrimaryFont();
}

fn fontMeasure(
    ctx: *const anyopaque,
    font_id: usize,
    target_size: f32,
    text: []const u8,
) LogicalDims {
    const fm: *const FontMeasurer = @ptrCast(@alignCast(ctx));
    return fm.measure(font_id, target_size, text);
}

fn fontMeasurePrefix(
    ctx: *const anyopaque,
    font_id: usize,
    target_size: f32,
    text: []const u8,
    max_w: f32,
) ?ui.text_utils.MeasuredSpan {
    const fm: *const FontMeasurer = @ptrCast(@alignCast(ctx));
    const m = fm.measurePrefix(font_id, target_size, text, max_w) orelse
        return null;
    return .{ .len = m.len, .w = m.w };
}

fn fontMeasureSuffix(
    ctx: *const anyopaque,
    font_id: usize,
    target_size: f32,
    text: []const u8,
    max_w: f32,
) ?ui.text_utils.MeasuredSpan {
    const fm: *const FontMeasurer = @ptrCast(@alignCast(ctx));
    const m = fm.measureSuffix(font_id, target_size, text, max_w) orelse
        return null;
    return .{ .len = m.len, .w = m.w };
}

fn wrapFontMeasurer(fm: *const FontMeasurer) ui.text_utils.TextMeasurer {
    return .{
        .ctx = fm,
        .has_primary_font = fontHasPrimary,
        .measure = fontMeasure,
        .measure_prefix = fontMeasurePrefix,
        .measure_suffix = fontMeasureSuffix,
    };
}

/// Main frame update function encapsulated within the hot-reloadable
/// viewer library.
pub fn updateFrame(
    app_state: *AppState,
    window: window_pkg.Window,
    resources_opt: ?*RenderResources,
    sw_presenter: ?*SoftwarePresenter,
    parsed_headless: bool,
    parsed_test_mode: bool,
    frame_arena: *std.heap.ArenaAllocator,
    last_time: *u64,
) !void {
    // Phase 1: Background Event & Input Ingestion
    const pre_ingest_start = std.Io.Clock.awake.now(app_state.io);
    const pre_wait_ms = state_pkg.timestampToMs(pre_ingest_start);
    const skip_wait = (parsed_test_mode or parsed_headless) and
        !app_state.display.isHidden();
    if (skip_wait) {
        app_state.viewer.animations.settleAll();
    }
    const bg_events_processed = app.drainWorkerEvents(
        app_state,
        pre_wait_ms,
    );
    const cur_win_size = window.getSize();
    const cur_win_w = @as(f32, @floatFromInt(cur_win_size.w));
    const cur_win_h = @as(f32, @floatFromInt(cur_win_size.h));
    const wait_strategy = app_state.computeFrameWaitStrategy(
        cur_win_w,
        cur_win_h,
        bg_events_processed,
        skip_wait,
        pre_wait_ms,
    );
    const frame_allocator = frame_arena.allocator();
    const pre_ingest_end = std.Io.Clock.awake.now(app_state.io);
    const input = try input_pkg.pollFrameInput(
        frame_allocator,
        app_state.io,
        window,
        last_time,
        app_state.viewer.mouse_inside,
        app_state.viewer.touch_tracker,
        wait_strategy,
    );

    const post_ingest_start = std.Io.Clock.awake.now(app_state.io);
    // Drain any background worker or IPC events that arrived while waiting in
    // pollFrameInput (including the event that triggered wake).
    const post_wait_events = app.drainWorkerEvents(app_state, input.now_ms);
    if ((bg_events_processed or post_wait_events) and skip_wait) {
        app_state.viewer.animations.settleAll();
    }

    app_state.viewer.mouse_inside = input.mouse_inside;
    app_state.viewer.touch_tracker = input.touch_tracker;
    app_state.viewer.last_win_dims = input.logicalWinDims();

    const was_hidden = app_state.display.isHidden();
    if (!was_hidden and !app_state.display.isSuspended()) {
        const is_slider_active =
            app_state.viewer.drag_state.activeSliderParam() != null;

        app_state.viewer.ui.interaction.syncFrameInput(
            input,
            is_slider_active,
        );
    }
    const post_ingest_end = std.Io.Clock.awake.now(app_state.io);
    const pre_ingest_ms = state_pkg.durationToMs(
        pre_ingest_start.durationTo(pre_ingest_end),
    );
    const post_ingest_ms = state_pkg.durationToMs(
        post_ingest_start.durationTo(post_ingest_end),
    );
    const ingest_ms = pre_ingest_ms + post_ingest_ms + input.poll_cpu_ms;

    // Phase 2: Update Phase — Run all systems sequentially
    const update_timings = try app.systems.runUpdatePhase(
        app_state,
        input,
        frame_allocator,
        .{ .settle_animations = parsed_test_mode or parsed_headless },
    );
    app_state.updateServerIdleShutdown(
        input.now_ms,
        bg_events_processed or post_wait_events,
    );

    // Phase 3: Render Phase
    if (app_state.gpu_state.device() == null or resources_opt == null) {
        if (parsed_headless or app_state.screenshot == .capturing) {
            app_state.handleScreenshotPostRender(error.GpuNotInitialized);
            return error.GpuNotInitialized;
        }
        switch (app_state.display) {
            .hidden => return,
            .visible => {},
        }
        if (app_state.display.isSuspended()) return;
        renderSoftwareFrame(app_state, window, sw_presenter);
        return;
    }
    const resources = resources_opt.?;
    switch (app_state.display) {
        .hidden => {
            _ = frame_arena.reset(.free_all);
            app_state.frame_metrics.reset();
            const released_ui = resources.releaseTransientResources(
                app_state.allocator,
            );
            if (!was_hidden or released_ui) {
                if (app_state.gpu_state.device()) |dev| {
                    dev.reclaimMemory();
                }
                decode.reclaimProcessHeap();
            }
            return;
        },
        .visible => {},
    }
    if (app_state.display.isSuspended() and app_state.screenshot == .idle) {
        return;
    }

    const phase3_start = std.Io.Clock.awake.now(app_state.io);
    app_state.frame_metrics.present.settle(input.now_ms);
    const ui_model = buildUiViewModel(app_state, resources, input.now_ms);

    // Draw / Render
    const capture_filename = switch (app_state.screenshot) {
        .idle => null,
        .capturing => |s| s.path,
    };
    const is_screenshot = (capture_filename != null);
    const target_window = if (app_state.display.isSuspended())
        null
    else
        app_state.display.visibleWindow();
    const frame_target: FrameTarget = if (target_window) |win|
        .{ .window = win }
    else
        .{ .headless = input.logicalWinDims().toPhysical(input.dpiScale()) };
    var fm = resources.fontMeasurer();
    fm.dpi_scale = input.dpiScale().x;
    var measure_data: MeasureTextUserData = .{
        .measurer = wrapFontMeasurer(&fm),
    };
    const built = try ui.layout.buildFrame(
        &app_state.viewer.ui.interaction,
        ui_model,
        input,
        frame_allocator,
        &measure_data,
        resources.text_cache.atlas_revision,
    );
    const RenderContext = struct {
        const Self = @This();
        view_params: state_pkg.ViewportParams,
        render_commands: []const state_pkg.draw_list.UiCommand,

        fn buildPacket(
            ctx: Self,
            build_ctx: PacketBuildContext,
        ) anyerror!RenderPacket {
            return gpu.ui_packet.buildRenderPacket(
                ctx.view_params,
                build_ctx,
                ctx.render_commands,
            );
        }
    };
    const force_present = was_hidden or input.window_needs_present;
    const pass_result = gpu.pass.executeFrame(
        resources,
        ui_model.viewport,
        app_state.allocator,
        frame_allocator,
        .{
            .target = frame_target,
            .scale = input.dpiScale(),
            .needs_blur = built.needs_blur,
            .capture_filename = capture_filename,
            .cache_policy = if (force_present)
                .{ .force_and_record = built.frame_hash }
            else
                .{ .skip_if_matching = built.frame_hash },
        },
        RenderContext{
            .view_params = ui_model.viewport,
            .render_commands = built.draw_list.commands.items,
        },
        RenderContext.buildPacket,
    ) catch |err| {
        app_state.handleScreenshotPostRender(err);
        return err;
    };
    const phase3_end = if (is_screenshot) blk: {
        const end_ts = std.Io.Clock.awake.now(app_state.io);
        app_state.handleScreenshotPostRender(null);
        break :blk end_ts;
    } else blk: {
        app_state.handleScreenshotPostRender(null);
        break :blk std.Io.Clock.awake.now(app_state.io);
    };
    switch (pass_result) {
        .skipped => {},
        .rendered => |pass_timings| {
            const phase3_total_ms = state_pkg.durationToMs(
                phase3_start.durationTo(phase3_end),
            );
            const ui_layout_ms = @max(
                0.0,
                phase3_total_ms - pass_timings.total_pass_ms,
            );
            app_state.frame_metrics.record(.{
                .ingest_ms = ingest_ms,
                .intents_ms = update_timings.intents_ms,
                .sync_ms = update_timings.sync_ms,
                .ui_layout_ms = ui_layout_ms,
                .gpu_encode_ms = pass_timings.gpu_encode_ms,
                .swapchain_wait_ms = pass_timings.swapchain_wait_ms,
            }, pass_timings.swapchain_present_ts);
        },
    }

    // Lazily warm the RGB24 compute unpack pipeline after Frame 0 has been
    // presented so cold-start time-to-first-pixel is never blocked on it.
    if (resources.frame_index == 1 and
        resources.unpack_compute_pipeline == .uninitialized)
    {
        app_state.gpu_state.setUnpackPipeline(
            if (resources.ensureUnpackComputePipeline()) |p|
                .fromSdl(p)
            else
                null,
        );
    }
}

/// Software-first presentation fallback used during cold-start while
/// `SDL_CreateGPUDevice` initializes asynchronously on a background thread.
fn renderSoftwareFrame(
    app_state: *const AppState,
    window: window_pkg.Window,
    sw_presenter: ?*SoftwarePresenter,
) void {
    const presenter = sw_presenter orelse return;
    const view_angle = app_state.viewer.viewport.rotation_angle;
    var scene: window_pkg.SoftwareScene = .{
        .auth_dims = .{ .w = 0.0, .h = 0.0 },
        .rotation_angle = view_angle,
        .fit_mode = app_state.viewer.viewport.fit_mode,
        .media_id = if (app_state.viewer.navigation.getCurrentMediaId()) |id|
            @backingInt(id)
        else
            0,
    };
    if (app_state.getCurrentEntry()) |entry| {
        const auth = entry.getAuthoritativeDims();
        scene.auth_dims = auth;
        scene.is_thumb_only = entry.isThumbnailOnlyLoading();
        scene.orientation_id = @backingInt(entry.metadata.orientation);
        scene.source = switch (entry.resident.asset) {
            .loaded_cpu => |cpu| .{ .full = cpu.cpu.surface },
            .promoting_gpu => |p| .{ .full = p.staged.cpu.surface },
            .none, .loaded_gpu, .failed => switch (entry.resident.thumbnail) {
                .staged_cpu => |t| .{
                    .thumb = .{
                        .surface = t.surface,
                        .uv = entry.computeThumbnailUvRect(
                            t.toUnloadedInfo(),
                            auth,
                            view_angle,
                        ),
                    },
                },
                .none,
                .pending,
                .loaded,
                .not_available,
                .unloaded,
                => .empty,
            },
        };
    }
    presenter.render(window, scene);
}

/// Projects a cache entry into a read-only UI image snapshot with no owning
/// CPU surfaces or cache slot internals.
fn projectImageSnapshot(
    entry: anytype,
    rotation_angle: f32,
) ui.UiImageSnapshot {
    const auth = entry.getAuthoritativeDims();
    const asset: ui.UiAssetView = switch (entry.resident.asset.displayView()) {
        .none => .{
            .none = .{ .start_time_ms = entry.inflight.startTimeMs() },
        },
        .cpu => |a| .{ .cpu = .{
            .w = a.cpu.w,
            .h = a.cpu.h,
            .mime_type = a.cpu.mime_type,
            .size_bytes = a.cpu.size_bytes,
            .decode = a.cpu.decode,
        } },
        .gpu => |g| .{ .gpu = .{
            .texture = gpu.TextureRef.uploaded(
                g.gpu_texture,
                g.upload_id,
            ).toHandle(),
            .w = g.w,
            .h = g.h,
            .mime_type = g.mime_type,
            .size_bytes = g.size_bytes,
            .decode = g.decode,
            .ingest = g.ingest,
        } },
        .failed => .failed,
    };
    const thumbnail: ?ui.UiThumbnailSnapshot =
        switch (entry.resident.thumbnail) {
            .loaded => |thumb| .{
                .texture = gpu.TextureRef.uploaded(
                    thumb.texture,
                    thumb.upload_id,
                ).toHandle(),
                .uv = entry.computeThumbnailUvRect(
                    thumb.info,
                    auth,
                    rotation_angle,
                ),
                .info = thumb.info,
            },
            .none, .pending, .staged_cpu, .not_available, .unloaded => null,
        };
    return .{
        .auth_dims = auth,
        .is_thumb_only_loading = entry.isThumbnailOnlyLoading(),
        .is_raw = entry.metadata.raw_metadata.isRaw(),
        .sensor_dims = entry.metadata.raw_metadata.getSensorDims(),
        .full_dims = entry.metadata.full_dims,
        .asset = asset,
        .thumbnail = thumbnail,
        .thumbnail_info = entry.resident.thumbnail.getInfo(),
    };
}

/// Constructs a read-only snapshot view-model consumed by the UI layout
/// and rendering subsystems for the current frame.
fn buildUiViewModel(
    app_state: *const AppState,
    resources: *const RenderResources,
    now_ms: u64,
) UiViewModel {
    const nav = &app_state.viewer.navigation;
    const nav_slice = nav.items.slice();
    const visible_cnt = nav.getVisibleCount();
    const visible_pos = nav.getVisiblePosition();
    const visible_st: VisibleState = blk: {
        if (nav_slice.len == 0) {
            break :blk .empty_directory;
        } else if (visible_cnt == 0) {
            break :blk .{ .filtered_empty = .{
                .mode = nav.getViewMode(),
                .total_count = nav_slice.len,
            } };
        } else if (nav.current_index) |idx| {
            break :blk .{ .selected = .{
                .raw_index = idx,
                .visible_index = visible_pos orelse 1,
                .visible_count = visible_cnt,
                .total_count = nav_slice.len,
                .classification = nav.getCurrentClassification(),
            } };
        } else {
            break :blk .empty_directory;
        }
    };

    const overlays = &app_state.viewer.ui.overlays;
    const cur_entry = app_state.getCurrentEntry();
    const rot_angle = app_state.viewer.viewport.rotation_angle;
    const transition: ui.CanvasTransition = blk: {
        const dissolve_progress = app_state.viewer.animations.get(
            .image_crossfade,
        );
        const cur_failed = if (cur_entry) |cur|
            cur.resident.asset.isFailed()
        else
            false;
        if (dissolve_progress < 0.999 and !cur_failed) {
            switch (app_state.viewer.image_transition) {
                .none => {},
                .pending_upload, .dissolving => |t| {
                    if (app_state.getTransitionPrevEntry()) |prev| {
                        if (prev.resident.asset.hasGpuTexture()) {
                            break :blk .{ .image_dissolve = .{
                                .prev_entry = projectImageSnapshot(
                                    prev,
                                    t.prev_rotation,
                                ),
                                .prev_rotation = t.prev_rotation,
                                .prev_zoom = t.prev_zoom,
                                .prev_pan_x = t.prev_pan_x,
                                .prev_pan_y = t.prev_pan_y,
                            } };
                        }
                    }
                },
            }
        }

        const entry = cur_entry orelse break :blk .none;
        const thumb_loaded = switch (entry.resident.thumbnail) {
            .loaded => true,
            .none,
            .pending,
            .staged_cpu,
            .not_available,
            .unloaded,
            => false,
        };
        const is_dissolve_none = switch (app_state.viewer.image_transition) {
            .none => true,
            .pending_upload, .dissolving => false,
        };
        if (entry.resident.asset.hasGpuTexture() and
            thumb_loaded and
            !overlays.debug_show_thumb and
            !app_state.viewer.isSlideshowActive() and
            is_dissolve_none and
            app_state.viewer.animations.get(.thumb_crossfade) < 0.999)
        {
            break :blk .thumb_crossfade;
        }
        break :blk .none;
    };

    return .{
        .is_fullscreen = app_state.isFullscreen(),
        .items = nav_slice,
        .current_entry = if (cur_entry) |entry|
            projectImageSnapshot(entry, rot_angle)
        else
            null,
        .view_mode = nav.getViewMode(),
        .visible_state = visible_st,
        .is_loading_files = nav.isLoadingFiles(),
        .slideshow = app_state.viewer.navigation.slideshow,
        .manga_mode = app_state.viewer.navigation.manga_mode,
        .overlays = overlays.*,
        .active_slider = app_state.viewer.drag_state.activeSliderParam(),
        .window_title = blk: {
            if (nav.getCurrentImageEntry()) |media| {
                break :blk media.getBasename();
            }
            break :blk "Peng Image Viewer";
        },
        .viewport = app_state.viewer.viewport,
        .palette = &app_state.viewer.ui.palette,
        .snackbar = blk: {
            const reveal = app_state.viewer.animations.get(.snackbar);
            const msg = app_state.viewer.ui.snackbar.getMessage();
            if (reveal > 0.001 and msg.len > 0) {
                break :blk .{ .active = .{
                    .reveal = reveal,
                    .message = msg,
                } };
            }
            break :blk .none;
        },
        .anim_values = app_state.viewer.animations.values,
        .transition = transition,
        .current_time_ms = now_ms,
        .stats = if (overlays.stats_panel.visible)
            app_state.snapshotStats()
        else
            .{},
        .render_metrics = if (overlays.stats_panel.visible or
            overlays.atlas_panel.visible)
            resources.snapshotMetrics()
        else
            .{},
    };
}

//////////////////////////////////////////////////////////////////////////////
// C Exports for Hot Reloading Dynamic Library Boundary

/// C-ABI host frame context passed to `viewerUpdate` across the hot-reload
/// boundary. Must match `LibViewer.HostFrameContext` in `src/main.zig`.
pub const HostFrameContext = extern struct {
    app_state: *AppState,
    window: *window_pkg.Window,
    resources_opt: ?*RenderResources,
    sw_presenter: ?*SoftwarePresenter,
    parsed_headless: bool,
    parsed_test_mode: bool,
    frame_arena: *std.heap.ArenaAllocator,
    last_time: *u64,
};

/// Core exported frame loop entrypoint called per tick by the hot-reloading
/// host.
export fn viewerUpdate(host: *HostFrameContext) callconv(.c) void {
    updateFrame(
        host.app_state,
        host.window.*,
        host.resources_opt,
        host.sw_presenter,
        host.parsed_headless,
        host.parsed_test_mode,
        host.frame_arena,
        host.last_time,
    ) catch |err| {
        std.log.err("Viewer update frame error: {}", .{err});
    };
}
