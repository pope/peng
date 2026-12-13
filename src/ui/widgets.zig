const geom = @import("geom");
const renderer = @import("renderer.zig");
const text_utils = @import("text_utils.zig");
const theme = @import("theme.zig");

const Color = theme.Color;
const FRect = geom.FRect;
const measureText = text_utils.measureText;
const MeasureTextUserData = text_utils.MeasureTextUserData;
const UiDrawList = renderer.UiDrawList;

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
    const rect = FRect{ .x = x, .y = y, .w = bw, .h = bh };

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
