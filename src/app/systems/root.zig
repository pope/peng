const state_mod = @import("../state.zig");
const state_pkg = @import("state");
const std = @import("std");

const AppState = state_mod.AppState;
const FrameInput = state_pkg.FrameInput;

const animation = @import("animation.zig");
const asset_upload = @import("asset_upload.zig");
const cache = @import("cache.zig");
const context = @import("context.zig");
const input = @import("input.zig");
const intents = @import("intents.zig");
const ipc = @import("ipc.zig");
const palette_input = @import("palette_input.zig");
const slideshow = @import("slideshow.zig");
const ui_interactions = @import("ui_interactions.zig");
const viewport = @import("viewport.zig");
const window = @import("window.zig");

/// Per-frame context passed to each system in `runUpdatePhase`.
pub const FrameContext = context.FrameContext;
const sysExecuteIntents = intents.sysExecuteIntents;
const sysExecuteIpcCommands = ipc.sysExecuteIpcCommands;
const sysProcessAssetUploads = asset_upload.sysProcessAssetUploads;
const sysProcessInput = input.sysProcessInput;
const sysProcessPaletteInput = palette_input.sysProcessPaletteInput;
const sysProcessUiInteractions = ui_interactions.sysProcessUiInteractions;
const sysSyncWindow = window.sysSyncWindow;
const sysSyncWindowVisibility = window.sysSyncWindowVisibility;
const sysUpdateAnimations = animation.sysUpdateAnimations;
const sysUpdateCache = cache.sysUpdateCache;
const sysUpdateSlideshow = slideshow.sysUpdateSlideshow;
const sysUpdateViewport = viewport.sysUpdateViewport;

/// Behavioral options controlling one invocation of `runUpdatePhase`.
pub const UpdateOptions = struct {
    /// When true, settles active animations and resets zoom tap state after
    /// Phase 2b sync (used in headless and test runs).
    settle_animations: bool = false,
};

/// Active CPU timings in milliseconds for Phase 2a (intent reduction) and
/// Phase 2b (window sync, GPU asset uploads, cache management, and settle).
pub const UpdatePhaseTimings = struct {
    intents_ms: f64 = 0.0,
    sync_ms: f64 = 0.0,
};

/// Sequential execution of all systems during the Update Phase of the frame.
/// Guaranteed: All systems run in deterministic order, use frame_allocator,
/// and do not call each other directly.
pub fn runUpdatePhase(
    app_state: *AppState,
    input_frame: FrameInput,
    frame_allocator: std.mem.Allocator,
    options: UpdateOptions,
) !UpdatePhaseTimings {
    const ctx: FrameContext = .{
        .state = app_state,
        .frame_allocator = frame_allocator,
        .input = input_frame,
        .delta_time_ms = input_frame.delta_time_ms,
        .now_ms = input_frame.now_ms,
    };

    const intents_start = std.Io.Clock.awake.now(app_state.io);

    // Synchronize window minimize/occlude state before animation and
    // slideshow passes
    sysSyncWindowVisibility(ctx);

    // Data-Oriented Animation System (ticks active SoA animation channels)
    sysUpdateAnimations(ctx);

    // Socket Command Ingestion System (parses IPC commands -> pending_intents)
    sysExecuteIpcCommands(ctx);

    const is_visible = !app_state.display.isHidden() and
        !app_state.display.isSuspended();

    // Command Palette Input System (typing query updates, selection, clicks)
    const palette_closed_this_frame =
        if (is_visible and input_frame.quit_request == .none)
            try sysProcessPaletteInput(ctx)
        else
            false;

    // Keyboard & File Drop Input System (maps keypresses -> pending_intents)
    try sysProcessInput(ctx, palette_closed_this_frame);

    if (is_visible and input_frame.quit_request == .none) {
        // UI Discrete Interactions (overlay close buttons)
        try sysProcessUiInteractions(ctx, palette_closed_this_frame);

        // Viewport & Motion Systems (mouse drag/zoom & slideshow timer)
        sysUpdateViewport(ctx, palette_closed_this_frame);
        try sysUpdateSlideshow(ctx);
    }

    // Execute All Ingested & Generated Intents
    try sysExecuteIntents(ctx);

    // When animations are disabled (e.g., terminal viewer or reduced-motion
    // mode), settle UI transitions and discrete zoom/pan taps immediately
    // before cache/upload sync so downstream systems see final viewport state
    // in a single frame without intermediate interpolation ticks.
    if (!app_state.viewer.defaults.animations.isEnabled()) {
        app_state.viewer.animations.settleAll();
        if (app_state.viewer.pan_controller.settleTap()) |pan| {
            app_state.viewer.viewport.panBy(pan.dx, pan.dy);
        }
        if (app_state.viewer.zoom_controller.settleTap()) |z_ratio| {
            app_state.viewer.viewport.zoomBy(z_ratio);
        }
        switch (app_state.viewer.ui.palette.lifecycle) {
            .closing => app_state.viewer.ui.palette.reset(),
            .open, .closed => {},
        }
    }

    const sync_start = std.Io.Clock.awake.now(app_state.io);

    // Window Management System (synchronizes window title and display)
    sysSyncWindow(ctx);

    // Asset Upload & Texture Pipeline System
    sysProcessAssetUploads(ctx);

    // Cache Slot Management System (evicts slots & spawns prefetch workers)
    sysUpdateCache(ctx) catch |err| {
        std.log.err("Failed to update cache: {}", .{err});
    };

    const is_suspended = app_state.display.isSuspended();
    if (is_suspended) {
        app_state.viewer.settleSuspendedMotion();
        switch (app_state.viewer.ui.palette.lifecycle) {
            .closing => app_state.viewer.ui.palette.reset(),
            .closed, .open => {},
        }
        switch (app_state.viewer.ui.overlays.title_display) {
            .transient => {
                app_state.viewer.ui.overlays.title_display = .hidden;
                app_state.viewer.animations.setImmediate(.title_overlay, 0.0);
            },
            .hidden, .pinned => {},
        }
        switch (app_state.viewer.ui.snackbar.notification) {
            .active => |active| {
                const should_clear = switch (active.phase) {
                    .visible => true,
                    .fading_out => app_state.viewer.animations.get(.snackbar) <=
                        0.001,
                };
                if (should_clear) {
                    app_state.viewer.ui.snackbar.clear();
                    app_state.viewer.animations.setImmediate(.snackbar, 0.0);
                }
            },
            .none => {},
        }
    } else if (options.settle_animations) {
        app_state.viewer.animations.settleAll();
        app_state.viewer.zoom_controller.reset();
    }
    app_state.viewer.navigation.slideshow.syncClock(
        ctx.now_ms,
        !app_state.isSlideshowPaused(),
    );

    // Clamp pan offsets to final image bounds after uploads, EXIF rotation
    // sync, and animation settling (covers resize and edit panel toggling)
    app_state.clampViewportPan(
        app_state.getInputViewportPixelDims(input_frame),
    );

    const sync_end = std.Io.Clock.awake.now(app_state.io);
    return .{
        .intents_ms = state_pkg.durationToMs(
            intents_start.durationTo(sync_start),
        ),
        .sync_ms = state_pkg.durationToMs(
            sync_start.durationTo(sync_end),
        ),
    };
}

test {
    _ = animation;
    _ = asset_upload;
    _ = cache;
    _ = context;
    _ = input;
    _ = intents;
    _ = ipc;
    _ = palette_input;
    _ = slideshow;
    _ = ui_interactions;
    _ = viewport;
    _ = window;
}
