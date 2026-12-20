const geom = @import("geom");
const state = @import("state");
const std = @import("std");
const text_utils = @import("text_utils.zig");
const theme = @import("theme.zig");

const Color = theme.Color;
const ElementTag = state.draw_list.ElementTag;
const FRect = geom.FRect;
const measureText = text_utils.measureText;
const MeasureTextUserData = text_utils.MeasureTextUserData;
const UiDrawList = state.draw_list.UiDrawList;

/// Visual style parameters for a single-line pill badge emitted by
/// `renderPillBadge` or `renderPillBadgeRight`.
pub const PillBadgeStyle = struct {
    bg_color: Color,
    border_color: Color,
    text_color: Color,
    pad_x: f32 = 6.0,
    pad_y: f32 = 2.0,
    min_h: f32 = 17.0,
    corner_radius: f32 = 4.0,
    font_size: u16 = 11,
    optical_center: bool = true,
};

fn emitPillBadge(
    list: *UiDrawList,
    x: f32,
    center_y: f32,
    text: []const u8,
    dims: geom.LogicalDims,
    style: PillBadgeStyle,
) !f32 {
    const bw = dims.w + style.pad_x * 2.0;
    const bh = if (dims.h > 0.0) dims.h + style.pad_y * 2.0 else style.min_h;
    const y = center_y - bh * 0.5;
    const rect: FRect = .{ .x = x, .y = y, .w = bw, .h = bh };

    try list.addRect(rect, .{
        .background_color = style.bg_color,
        .corner_radius = .all(style.corner_radius),
    });
    try list.addBorder(rect, .{
        .color = style.border_color,
        .width = .all(1),
        .corner_radius = .all(style.corner_radius),
    });
    try list.addText(.{
        .x = x + style.pad_x,
        .y = if (style.optical_center) y else y + style.pad_y,
        .w = dims.w,
        .h = if (style.optical_center) bh else dims.h,
    }, .{
        .text = text,
        .color = style.text_color,
        .font_size = style.font_size,
        .font_id = 0,
        .optical_center = style.optical_center,
    });
    return bw;
}

/// Measures `text` once and emits a left-aligned pill badge centered vertically
/// around `center_y`, returning its rendered logical width.
pub fn renderPillBadge(
    list: *UiDrawList,
    x: f32,
    center_y: f32,
    text: []const u8,
    style: PillBadgeStyle,
    measure_data: *const MeasureTextUserData,
) !f32 {
    const dims = measureText(text, 0, style.font_size, measure_data);
    return emitPillBadge(list, x, center_y, text, dims, style);
}

/// Measures `text` once and emits a right-aligned pill badge whose right edge
/// sits at `right_x` (centered vertically around `center_y`), returning its
/// rendered logical width.
pub fn renderPillBadgeRight(
    list: *UiDrawList,
    right_x: f32,
    center_y: f32,
    text: []const u8,
    style: PillBadgeStyle,
    measure_data: *const MeasureTextUserData,
) !f32 {
    const dims = measureText(text, 0, style.font_size, measure_data);
    const bw = dims.w + style.pad_x * 2.0;
    return emitPillBadge(list, right_x - bw, center_y, text, dims, style);
}

/// Emits a rounded frosted-glass surface with an optional drop shadow,
/// blur-tagged fill, and 1px border.
pub fn renderFrostedSurface(
    list: *UiDrawList,
    rect: FRect,
    corner_radius: f32,
    bg_color: Color,
    border_color: Color,
    enable_blur: bool,
    shadow_alpha: ?f32,
) !void {
    if (shadow_alpha) |alpha| {
        try list.addDropShadow(rect, .all(corner_radius), 12.0, 4.0, alpha);
    }
    try list.addRect(rect, .{
        .background_color = bg_color,
        .corner_radius = .all(corner_radius),
        .tag = if (enable_blur) .blurred_surface else .none,
    });
    try list.addBorder(rect, .{
        .width = .all(1),
        .color = border_color,
        .corner_radius = .all(corner_radius),
    });
}

test "renderPillBadge and renderPillBadgeRight align bounds and centering" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var list: UiDrawList = .{ .allocator = arena.allocator() };
    const measure_data: MeasureTextUserData = .{};
    const style: PillBadgeStyle = .{
        .bg_color = theme.surface0,
        .border_color = theme.surface1,
        .text_color = theme.text,
        .pad_x = 8.0,
        .pad_y = 3.0,
        .min_h = 20.0,
        .optical_center = true,
    };

    const bw_left = try renderPillBadge(
        &list,
        40.0,
        100.0,
        "PICK",
        style,
        &measure_data,
    );
    try std.testing.expectApproxEqAbs(@as(f32, 16.0), bw_left, 0.001);
    try std.testing.expectEqual(@as(usize, 3), list.commands.items.len);

    // Without fonts dims = {0, 0}, so height falls back to style.min_h (20).
    const rect_cmd = list.commands.items[0];
    try std.testing.expectApproxEqAbs(@as(f32, 40.0), rect_cmd.rect.x, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 90.0), rect_cmd.rect.y, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 16.0), rect_cmd.rect.w, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 20.0), rect_cmd.rect.h, 0.001);

    const text_cmd = list.commands.items[2];
    try std.testing.expectApproxEqAbs(@as(f32, 48.0), text_cmd.rect.x, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 90.0), text_cmd.rect.y, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 20.0), text_cmd.rect.h, 0.001);
    switch (text_cmd.payload) {
        .text => |t| {
            try std.testing.expectEqualStrings("PICK", t.text);
            try std.testing.expect(t.optical_center);
        },
        .rectangle,
        .border,
        .text_runs,
        .image,
        .atlas_preview,
        .close_icon,
        .scissor_start,
        .scissor_end,
        => return error.TestUnexpectedResult,
    }

    // Right-aligned badge with optical_center = false anchors right edge.
    var style_right = style;
    style_right.optical_center = false;
    const bw_right = try renderPillBadgeRight(
        &list,
        300.0,
        50.0,
        "RAW",
        style_right,
        &measure_data,
    );
    try std.testing.expectApproxEqAbs(@as(f32, 16.0), bw_right, 0.001);
    const right_bg = list.commands.items[3];
    try std.testing.expectApproxEqAbs(
        @as(f32, 300.0),
        right_bg.rect.x + right_bg.rect.w,
        0.001,
    );
    const right_txt = list.commands.items[5];
    try std.testing.expectApproxEqAbs(
        right_bg.rect.y + style_right.pad_y,
        right_txt.rect.y,
        0.001,
    );
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), right_txt.rect.h, 0.001);
}

test "renderFrostedSurface emits optional drop shadow and blur tag" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const bounds: FRect = .{ .x = 10.0, .y = 20.0, .w = 200.0, .h = 100.0 };

    // 1. Blur enabled + drop shadow alpha -> shadow, blurred_surface, border.
    var list_blur: UiDrawList = .{ .allocator = arena.allocator() };
    try renderFrostedSurface(
        &list_blur,
        bounds,
        8.0,
        theme.base_translucent,
        theme.surface0,
        true,
        0.35,
    );
    try std.testing.expectEqual(@as(usize, 3), list_blur.commands.items.len);
    switch (list_blur.commands.items[0].payload) {
        .rectangle => |r| try std.testing.expectEqual(
            ElementTag.overlay_shadow,
            r.tag,
        ),
        .border,
        .text,
        .text_runs,
        .image,
        .atlas_preview,
        .close_icon,
        .scissor_start,
        .scissor_end,
        => return error.TestUnexpectedResult,
    }
    switch (list_blur.commands.items[1].payload) {
        .rectangle => |r| try std.testing.expectEqual(
            ElementTag.blurred_surface,
            r.tag,
        ),
        .border,
        .text,
        .text_runs,
        .image,
        .atlas_preview,
        .close_icon,
        .scissor_start,
        .scissor_end,
        => return error.TestUnexpectedResult,
    }

    // 2. Blur disabled + no shadow -> fill (.none) + border only.
    var list_plain: UiDrawList = .{ .allocator = arena.allocator() };
    try renderFrostedSurface(
        &list_plain,
        bounds,
        8.0,
        theme.base_translucent,
        theme.surface0,
        false,
        null,
    );
    try std.testing.expectEqual(@as(usize, 2), list_plain.commands.items.len);
    switch (list_plain.commands.items[0].payload) {
        .rectangle => |r| try std.testing.expectEqual(
            ElementTag.none,
            r.tag,
        ),
        .border,
        .text,
        .text_runs,
        .image,
        .atlas_preview,
        .close_icon,
        .scissor_start,
        .scissor_end,
        => return error.TestUnexpectedResult,
    }
}
