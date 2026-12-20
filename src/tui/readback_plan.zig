//! GPU Readback Planning and Format Selection for `peng-tui`
//!
//! Computes sub-rect GPU readback regions, cell-aligned crop rectangles, and
//! protocol-specific GPU offload flags (`pack_rgb24`, `png_filter`) without
//! importing `gpu` or `sdl`.

const canvas = @import("canvas.zig");
const encoder = @import("encoder.zig");
const geom = @import("geom");
const std = @import("std");
const termgfx = @import("termgfx");

const CellPixelSize = termgfx.CellPixelSize;
const CompressionMode = termgfx.CompressionMode;
const FRect = geom.FRect;
const ImageCellCrop = canvas.ImageCellCrop;
const KittyPixelOffset = encoder.KittyPixelOffset;
const PositiveDimsU32 = geom.PositiveDimsU32;
const ResolvedProtocol = termgfx.ResolvedProtocol;
const ResolvedTarget = termgfx.ResolvedTarget;

/// Pixel sub-rectangle in a rendered offscreen texture to download.
pub const ReadbackRegion = struct {
    x: u32,
    y: u32,
    w: u32,
    h: u32,
};

/// Render and placement crop geometry extracted from the active image quad.
pub const QuadBounds = struct {
    render_crop: ImageCellCrop,
    present_crop: ImageCellCrop,
    visible_rect: FRect,
};

/// Planned GPU readback region, terminal placement crop, and optional
/// sub-cell pixel offset for one offscreen frame.
pub const ReadbackPlan = struct {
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
pub fn planGpuReadback(
    bounds: QuadBounds,
    target_crop: ImageCellCrop,
    cell_px: CellPixelSize,
    protocol: ResolvedProtocol,
    pre_cropped_target: bool,
    stabilize_full_crop: bool,
    align_w4: bool,
) ReadbackPlan {
    if (pre_cropped_target) return .{ .crop = target_crop };
    const sub_opt: ?ImageCellCrop.ReadbackSubRect = if (stabilize_full_crop)
        ImageCellCrop.cellAlignedSubRect(
            bounds.render_crop,
            target_crop,
            cell_px,
        )
    else switch (protocol) {
        .kitty, .iterm2 => ImageCellCrop.visiblePixelSubRect(
            bounds.render_crop,
            bounds.visible_rect,
            cell_px,
        ) orelse ImageCellCrop.cellAlignedSubRect(
            bounds.render_crop,
            bounds.present_crop,
            cell_px,
        ),
        .sixel, .halfblocks => if (bounds.render_crop.eql(
            bounds.present_crop,
        ))
            null
        else
            ImageCellCrop.cellAlignedSubRect(
                bounds.render_crop,
                bounds.present_crop,
                cell_px,
            ),
    };
    const raw_sub = sub_opt orelse return .{ .crop = bounds.render_crop };
    const sub = if (align_w4)
        raw_sub.alignWidthDown4(bounds.render_crop, cell_px)
    else
        raw_sub;
    const is_full_tex = sub.x == 0 and sub.y == 0 and
        sub.dims.w == bounds.render_crop.px.w and
        sub.dims.h == bounds.render_crop.px.h;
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

/// Rounds `w` down to the nearest multiple of 4 when `w >= 4`.
pub fn alignWidthDown4U32(w: u32) u32 {
    return if (w >= 4) w & ~@as(u32, 3) else w;
}

/// Returns `true` when the target can use the GPU RGB24 pack compute pass for
/// an axis-aligned frame of `dims`.
pub fn wantsGpuRgb24Pack(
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

/// Returns `true` when the target benefits from GPU Paeth PNG scanline
/// pre-filtering before CPU zlib compression.
pub fn wantsGpuPngFilter(
    target: ResolvedTarget,
    compress: CompressionMode,
) bool {
    const compressed = compress.isCompressed(target.is_remote);
    return switch (target.protocol) {
        .kitty => |kitty_cfg| switch (termgfx.resolveKittyTransfer(
            kitty_cfg,
            target.is_remote,
            compress,
        )) {
            .direct => true,
            .auto => target.is_remote,
            .direct_rgba, .shm, .temp_file => false,
        },
        .iterm2 => !compressed,
        .sixel, .halfblocks => false,
    };
}

test "alignWidthDown4U32 trims widths >= 4" {
    try std.testing.expectEqual(@as(u32, 0), alignWidthDown4U32(0));
    try std.testing.expectEqual(@as(u32, 3), alignWidthDown4U32(3));
    try std.testing.expectEqual(@as(u32, 4), alignWidthDown4U32(4));
    try std.testing.expectEqual(@as(u32, 4), alignWidthDown4U32(7));
    try std.testing.expectEqual(@as(u32, 100), alignWidthDown4U32(103));
}

test "wantsGpuRgb24Pack and wantsGpuPngFilter select expected paths" {
    const dims: PositiveDimsU32 = .{ .w = 320, .h = 200 };
    const local_kitty_auto: ResolvedTarget = .{
        .protocol = .{ .kitty = .{ .transfer = .auto } },
        .is_remote = false,
    };
    const remote_kitty_auto: ResolvedTarget = .{
        .protocol = .{ .kitty = .{ .transfer = .auto } },
        .is_remote = true,
    };
    const local_kitty_shm: ResolvedTarget = .{
        .protocol = .{ .kitty = .{ .transfer = .shm } },
        .is_remote = false,
    };
    const local_iterm: ResolvedTarget = .{
        .protocol = .iterm2,
        .is_remote = false,
    };
    const remote_iterm: ResolvedTarget = .{
        .protocol = .iterm2,
        .is_remote = true,
    };
    const local_sixel: ResolvedTarget = .{
        .protocol = .sixel,
        .is_remote = false,
    };

    try std.testing.expect(
        wantsGpuRgb24Pack(local_kitty_auto, .auto, false, true, dims),
    );
    try std.testing.expect(
        !wantsGpuRgb24Pack(local_kitty_auto, .auto, false, false, dims),
    );
    try std.testing.expect(
        !wantsGpuRgb24Pack(remote_kitty_auto, .auto, false, true, dims),
    );
    try std.testing.expect(
        wantsGpuRgb24Pack(local_kitty_shm, .auto, true, true, dims),
    );
    try std.testing.expect(
        !wantsGpuRgb24Pack(local_kitty_shm, .auto, false, true, dims),
    );
    try std.testing.expect(
        !wantsGpuRgb24Pack(local_sixel, .auto, true, true, dims),
    );

    try std.testing.expect(wantsGpuPngFilter(remote_kitty_auto, .auto));
    try std.testing.expect(!wantsGpuPngFilter(local_kitty_auto, .auto));
    try std.testing.expect(wantsGpuPngFilter(local_iterm, .never));
    try std.testing.expect(!wantsGpuPngFilter(remote_iterm, .auto));
    try std.testing.expect(!wantsGpuPngFilter(local_sixel, .auto));
}

test "planGpuReadback handles pre-cropped, full sixel, and aligned subrect" {
    const cell_px: CellPixelSize = .{ .w = 10, .h = 20 };
    const full_crop: ImageCellCrop = .{
        .col_off = 0,
        .row_off = 0,
        .cols = 10,
        .rows = 5,
        .px = .{ .w = 100, .h = 100 },
    };
    const pre = planGpuReadback(
        .{
            .render_crop = full_crop,
            .present_crop = full_crop,
            .visible_rect = .{ .x = 0, .y = 0, .w = 100, .h = 100 },
        },
        full_crop,
        cell_px,
        .{ .kitty = .{} },
        true,
        false,
        false,
    );
    try std.testing.expect(pre.region == null);
    try std.testing.expect(pre.crop.eql(full_crop));

    const sixel = planGpuReadback(
        .{
            .render_crop = full_crop,
            .present_crop = full_crop,
            .visible_rect = .{ .x = 0, .y = 0, .w = 100, .h = 100 },
        },
        full_crop,
        cell_px,
        .sixel,
        false,
        false,
        false,
    );
    try std.testing.expect(sixel.region == null);

    const kitty_sub = planGpuReadback(
        .{
            .render_crop = full_crop,
            .present_crop = full_crop,
            .visible_rect = .{ .x = 20, .y = 10, .w = 53, .h = 60 },
        },
        full_crop,
        cell_px,
        .{ .kitty = .{} },
        false,
        false,
        true,
    );
    try std.testing.expect(kitty_sub.region != null);
    try std.testing.expectEqual(@as(u32, 0), kitty_sub.region.?.w % 4);
}
