//! Software-First Startup Presenter and Scene Blitting
//!
//! Wraps `sdl.SoftwarePresenter` and renders Frame 0 during cold-start while
//! the GPU device initializes asynchronously on a background thread.

const decode = @import("decode");
const geom = @import("geom");
const intents = @import("intents");
const sdl = @import("sdl");
const state = @import("state");
const std = @import("std");
const window_root = @import("root.zig");

const CpuSurface = decode.CpuSurface;
const PhysicalDims = geom.PhysicalDims;
const UvRect = geom.UvRect;
const Window = window_root.Window;

/// Source CPU surface for software-first frame presentation.
pub const SoftwareSource = union(enum) {
    empty,
    full: CpuSurface,
    thumb: struct {
        surface: CpuSurface,
        uv: UvRect,
    },
};

/// Pure value description of the active image frame to blit in software mode.
pub const SoftwareScene = struct {
    source: SoftwareSource = .empty,
    auth_dims: PhysicalDims,
    is_thumb_only: bool = false,
    rotation_angle: f32 = 0.0,
    fit_mode: intents.ZoomPreset = .full,
    media_id: u64 = 0,
    orientation_id: u64 = 0,
};

/// Opaque software-first frame presenter wrapping `sdl.SoftwarePresenter`.
pub const SoftwarePresenter = struct {
    raw: sdl.SoftwarePresenter,

    /// Initializes the software presenter bound to `window`.
    pub fn init(window: Window) SoftwarePresenter {
        return .{ .raw = sdl.SoftwarePresenter.init(window.toSdl()) };
    }

    /// Releases presenter backing resources for `window`.
    pub fn deinit(self: *SoftwarePresenter, window: Window) void {
        self.raw.deinit(window.toSdl());
        self.* = undefined;
    }

    /// Returns `true` if at least one frame has been presented.
    pub fn hasPresented(self: SoftwarePresenter) bool {
        return self.raw.hasPresented();
    }

    /// Returns `true` when presenting through the Wayland SHM backend.
    pub fn isWaylandShm(self: SoftwarePresenter) bool {
        return self.raw.isWaylandShm();
    }

    /// Presents `scene` onto `window`, skipping redraws when the scene key
    /// matches the previously presented frame.
    pub fn render(
        self: *SoftwarePresenter,
        window: Window,
        scene: SoftwareScene,
    ) void {
        const frame_key = computeFrameKey(window, scene);
        if (self.raw.isFrameCurrent(frame_key)) return;
        const frame = self.raw.acquireFrame(window.toSdl()) orelse return;
        blitSoftwareScene(window, frame.surface, scene);
        self.raw.presentFrame(window.toSdl(), frame, frame_key);
    }
};

fn computeFrameKey(window: Window, scene: SoftwareScene) u64 {
    const log_sz = window.getSize();
    const pix_sz = window.getSizeInPixels();
    const src_ptr: usize = switch (scene.source) {
        .empty => 0,
        .full => |s| s.raw.id(),
        .thumb => |t| t.surface.raw.id(),
    };
    const angle_i: i32 = @intFromFloat(@round(scene.rotation_angle));
    const key_data = [_]u64{
        src_ptr,
        scene.media_id,
        scene.orientation_id,
        @bitCast(@as(i64, log_sz.w)),
        @bitCast(@as(i64, log_sz.h)),
        @bitCast(@as(i64, pix_sz.w)),
        @bitCast(@as(i64, pix_sz.h)),
        @as(u32, @bitCast(scene.auth_dims.w)),
        @as(u32, @bitCast(scene.auth_dims.h)),
        @bitCast(@as(i64, angle_i)),
        @backingInt(scene.fit_mode),
    };
    return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(&key_data));
}

fn blitSoftwareScene(
    window: Window,
    dst_surf: sdl.Surface,
    scene: SoftwareScene,
) void {
    const win_w = dst_surf.w();
    const win_h = dst_surf.h();
    if (win_w <= 0 or win_h <= 0) return;

    // Fill with Catppuccin Mocha mantle (#181825) to match GPU clear color.
    _ = dst_surf.fillRgb(0x18, 0x18, 0x25);

    const raw_surf: sdl.Surface = switch (scene.source) {
        .empty => return,
        .full => |s| s.raw,
        .thumb => |t| t.surface.raw,
    };
    const raw_w = raw_surf.w();
    const raw_h = raw_surf.h();
    if (raw_w <= 0 or raw_h <= 0) return;

    const view_angle = scene.rotation_angle;
    const log_sz = window.getSize();
    const pix_sz = window.getSizeInPixels();
    const log_w: f32 = @floatFromInt(@max(1, log_sz.w));
    const log_h: f32 = @floatFromInt(@max(1, log_sz.h));
    const dpi_x: f32 = @as(f32, @floatFromInt(@max(1, pix_sz.w))) / log_w;
    const dpi_y: f32 = @as(f32, @floatFromInt(@max(1, pix_sz.h))) / log_h;
    const buf_scale_x: f32 = @as(f32, @floatFromInt(win_w)) / log_w;
    const buf_scale_y: f32 = @as(f32, @floatFromInt(win_h)) / log_h;

    const draw_logical = state.view_transform.computeDrawDims(
        scene.auth_dims,
        scene.is_thumb_only,
        .{ .w = log_w, .h = log_h },
        .{ .x = dpi_x, .y = dpi_y },
        view_angle,
        scene.fit_mode,
    );
    if (draw_logical.w <= 0.0 or draw_logical.h <= 0.0) return;
    const draw_w_px = draw_logical.w * buf_scale_x;
    const draw_h_px = draw_logical.h * buf_scale_y;
    const win_w_f: f32 = @floatFromInt(win_w);
    const win_h_f: f32 = @floatFromInt(win_h);

    // Match Vulkan top-left pixel-center rasterization bounds
    // (pixel center `p + 0.5` covered iff `x1 <= p + 0.5 < x2`).
    const x1 = (win_w_f - draw_w_px) * 0.5;
    const x2 = (win_w_f + draw_w_px) * 0.5;
    const y1 = (win_h_f - draw_h_px) * 0.5;
    const y2 = (win_h_f + draw_h_px) * 0.5;
    const dst_x: i32 = @intFromFloat(@ceil(x1 - 0.5));
    const dst_x2: i32 = @intFromFloat(@ceil(x2 - 0.5));
    const dst_y: i32 = @intFromFloat(@ceil(y1 - 0.5));
    const dst_y2: i32 = @intFromFloat(@ceil(y2 - 0.5));
    const dst_w: i32 = dst_x2 - dst_x;
    const dst_h: i32 = dst_y2 - dst_y;
    if (dst_w <= 0 or dst_h <= 0) return;

    // Avoid huge temporary allocations when fill/1:1 zoom exceeds window.
    const fits_in_window = dst_w <= win_w and dst_h <= win_h;

    switch (scene.source) {
        .empty => {},
        .thumb => |t| {
            const uv = t.uv;
            const eff_angle = uv.rotation_angle orelse view_angle;
            const angle_i: i32 = @intFromFloat(@round(eff_angle));
            const turns: u2 = @intCast(
                @mod(@divFloor(angle_i + 45, 90), 4),
            );
            const odd_turns = (turns & 1) != 0;
            const pre_w = if (odd_turns) dst_h else dst_w;
            const pre_h = if (odd_turns) dst_w else dst_h;
            const cropped_opt = if (fits_in_window)
                t.surface.raw.scaleUvRectRgba32(
                    uv.u_min,
                    uv.v_min,
                    uv.u_max,
                    uv.v_max,
                    pre_w,
                    pre_h,
                )
            else
                null;
            if (cropped_opt) |cropped| {
                defer cropped.destroy();
                const rot_opt = if (turns != 0)
                    cropped.rotateOrthogonal(turns)
                else
                    null;
                defer if (rot_opt) |r| r.destroy();
                const blit_src = rot_opt orelse cropped;
                const blit_mode: sdl.surface.ScaleMode =
                    if (blit_src.w() == dst_w and blit_src.h() == dst_h)
                        .nearest
                    else
                        .linear;
                _ = blit_src.blitScaledTo(
                    dst_surf,
                    dst_x,
                    dst_y,
                    dst_w,
                    dst_h,
                    blit_mode,
                );
            } else {
                const rot_opt = if (turns != 0)
                    t.surface.raw.rotateOrthogonal(turns)
                else
                    null;
                defer if (rot_opt) |r| r.destroy();
                const blit_src = rot_opt orelse t.surface.raw;
                _ = blit_src.blitScaledTo(
                    dst_surf,
                    dst_x,
                    dst_y,
                    dst_w,
                    dst_h,
                    .linear,
                );
            }
        },
        .full => |surf| {
            const angle_i: i32 = @intFromFloat(@round(view_angle));
            const turns: u2 = @intCast(
                @mod(@divFloor(angle_i + 45, 90), 4),
            );
            const odd_turns = (turns & 1) != 0;
            const pre_w = if (odd_turns) dst_h else dst_w;
            const pre_h = if (odd_turns) dst_w else dst_h;

            // Downscale before rotating so orthogonal rotation operates on
            // window-sized pixels rather than full-resolution buffers.
            const is_downscale = fits_in_window and
                (raw_w > pre_w or raw_h > pre_h);
            const smooth_opt = if (is_downscale)
                surf.raw.scaleRgba32Smooth(pre_w, pre_h)
            else
                null;
            defer if (smooth_opt) |s| s.destroy();

            const rot_src = smooth_opt orelse surf.raw;
            const rot_opt = if (turns != 0)
                rot_src.rotateOrthogonal(turns)
            else
                null;
            defer if (rot_opt) |r| r.destroy();
            const blit_src = rot_opt orelse rot_src;
            const blit_mode: sdl.surface.ScaleMode =
                if (smooth_opt != null and
                blit_src.w() == dst_w and
                blit_src.h() == dst_h)
                    .nearest
                else
                    .linear;
            _ = blit_src.blitScaledTo(
                dst_surf,
                dst_x,
                dst_y,
                dst_w,
                dst_h,
                blit_mode,
            );
        },
    }
}
