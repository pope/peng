//! Image Adjustment Side Panel Layout & Sliders
//!
//! Provides the layout and slider widgets for tone, color, and presence
//! photographic adjustments in the docked edit side panel.

const geom = @import("geom");
const intents = @import("intents");
const palette = @import("palette");
const renderer = @import("renderer.zig");
const state = @import("state");
const std = @import("std");
const text_utils = @import("text_utils.zig");
const theme = @import("theme.zig");
const view_model = @import("view_model.zig");

const EditParam = intents.EditParam;
const FRect = geom.FRect;
const measureText = text_utils.measureText;
const MeasureTextUserData = text_utils.MeasureTextUserData;
const UiDrawList = renderer.UiDrawList;
const UiViewModel = view_model.UiViewModel;
const withAlpha = theme.withAlpha;

/// Default docked width of the edit panel in logical UI points.
pub const panel_width: f32 = state.edit_panel_width;
/// Inset padding inside the edit panel in logical UI points.
pub const panel_padding: f32 = state.edit_panel_padding;
/// Usable content width for adjustment sliders and controls.
pub const content_width: f32 = panel_width - (panel_padding * 2.0);

fn clipRect(r: FRect, sc: FRect) FRect {
    const rx = @max(r.x, sc.x);
    const ry = @max(r.y, sc.y);
    const r_right = @min(r.x + r.w, sc.x + sc.w);
    const r_bot = @min(r.y + r.h, sc.y + sc.h);
    return .{
        .x = rx,
        .y = ry,
        .w = @max(0.0, r_right - rx),
        .h = @max(0.0, r_bot - ry),
    };
}

/// Renders an interactive slider row with parameter title, value readout,
/// background groove, relative fill bar, landmark notch, and thumb knob.
pub fn renderSlider(
    interaction: *state.InteractionState,
    list: *UiDrawList,
    param: EditParam,
    current_val: f32,
    formatted_value: []const u8,
    progress: f32,
    is_active: bool,
    cur_x: f32,
    cur_y: f32,
    scroll_rect: FRect,
    measure_data: *const MeasureTextUserData,
) !void {
    const spec = intents.getSpec(param);
    const track_w = content_width;
    const track_rect: FRect = .{
        .x = cur_x,
        .y = cur_y + 26.0,
        .w = track_w,
        .h = 20.0,
    };
    const is_hovered = interaction.isHovered(track_rect);
    const is_modified = @abs(current_val - spec.default) > 1e-4;

    const span = spec.max - spec.min;
    const is_non_finite =
        std.math.isNan(current_val) or std.math.isInf(current_val);
    const safe_val = if (is_non_finite) spec.default else current_val;
    const t = if (span > 0.0)
        std.math.clamp((safe_val - spec.min) / span, 0.0, 1.0)
    else
        0.0;
    const t_neutral = if (span > 0.0)
        std.math.clamp((spec.default - spec.min) / span, 0.0, 1.0)
    else
        0.0;

    const knob_d: f32 = if (is_active or is_hovered)
        state.slider_knob_active_diameter
    else
        14.0;
    const usable_w = @max(track_w - knob_d, 1.0);
    const knob_x = t * usable_w;

    const knob_center_x = (knob_d * 0.5) + (t * usable_w);
    const neutral_center_x = (knob_d * 0.5) + (t_neutral * usable_w);

    const fill_left = @min(knob_center_x, neutral_center_x);
    const fill_w = @abs(knob_center_x - neutral_center_x);

    // Top row: Label and Value / Reset button
    const reset_dims = measureText(formatted_value, 0, 12, measure_data);
    const reset_w = reset_dims.w + 12.0;
    const reset_h = reset_dims.h + 4.0;
    const reset_rect: FRect = .{
        .x = cur_x + track_w - reset_w,
        .y = cur_y + @round((20.0 - reset_h) * 0.5),
        .w = reset_w,
        .h = reset_h,
    };

    const lbl_color = if (is_modified) theme.text else theme.subtext0;
    const lbl_dims = measureText(spec.label, 0, 13, measure_data);
    const lbl_rect: FRect = .{
        .x = cur_x,
        .y = cur_y + @round((20.0 - lbl_dims.h) * 0.5),
        .w = @max(0.0, track_w - reset_w),
        .h = lbl_dims.h,
    };
    try list.addText(lbl_rect, .{
        .text = spec.label,
        .color = withAlpha(lbl_color, progress),
        .font_size = 13,
        .font_id = 0,
    });

    const reset_hovered = interaction.isHovered(reset_rect);
    const reset_bg = if (is_modified and reset_hovered)
        withAlpha(theme.surface1, progress)
    else if (is_modified)
        withAlpha(theme.surface0, progress)
    else
        theme.transparent;
    try list.addRect(reset_rect, .{
        .background_color = reset_bg,
        .corner_radius = .all(4),
    });

    const reset_col = if (is_modified)
        withAlpha(theme.mauve, progress)
    else
        withAlpha(theme.subtext1, progress);
    const reset_txt_rect = reset_rect.centered(reset_dims.w, reset_dims.h);
    try list.addText(reset_txt_rect, .{
        .text = formatted_value,
        .color = reset_col,
        .font_size = 12,
        .font_id = 0,
    });

    // Bottom row: Interactive Slider Track
    // 1. Background Track Groove
    const groove_rect: FRect = .{
        .x = cur_x,
        .y = track_rect.y + 8.0,
        .w = track_w,
        .h = 4.0,
    };
    try list.addRect(groove_rect, .{
        .background_color = withAlpha(theme.surface0, progress),
        .corner_radius = .all(2),
    });

    // 2. Center/Neutral Landmark Notch
    const notch_w: f32 = 2.0;
    const notch_h: f32 = 8.0;
    const notch_x = cur_x + neutral_center_x - (notch_w * 0.5);
    const notch_y = track_rect.y + 6.0;
    try list.addRect(.{
        .x = notch_x,
        .y = notch_y,
        .w = notch_w,
        .h = notch_h,
    }, .{
        .background_color = withAlpha(theme.surface1, progress),
        .corner_radius = .all(1),
    });

    // 3. Relative Fill Bar
    if (fill_w > 0.5) {
        try list.addRect(.{
            .x = cur_x + fill_left,
            .y = track_rect.y + 8.0,
            .w = fill_w,
            .h = 4.0,
        }, .{
            .background_color = withAlpha(theme.mauve, progress * 0.7),
            .corner_radius = .all(2),
        });
    }

    // 4. Thumb Knob Handle
    const knob_rect: FRect = .{
        .x = cur_x + knob_x,
        .y = track_rect.y + @round((20.0 - knob_d) * 0.5),
        .w = knob_d,
        .h = knob_d,
    };
    try list.addRect(knob_rect, .{
        .background_color = withAlpha(theme.text, progress),
        .corner_radius = .all(knob_d * 0.5),
    });
    try list.addBorder(knob_rect, .{
        .color = withAlpha(theme.crust, progress),
        .width = .all(1),
        .corner_radius = .all(knob_d * 0.5),
    });

    interaction.setSliderRects(
        param,
        clipRect(track_rect, scroll_rect),
        clipRect(knob_rect, scroll_rect),
        clipRect(reset_rect, scroll_rect),
    );
}

/// Renders the complete Edit Side Panel layout tree including header,
/// quick action buttons, and adjustment sliders.
pub fn renderEditPanel(
    interaction: *state.InteractionState,
    list: *UiDrawList,
    ui_model: UiViewModel,
    panel_rect: FRect,
    progress: f32,
    frame_allocator: std.mem.Allocator,
    measure_data: *const MeasureTextUserData,
) !void {
    const vp = ui_model.viewport;
    const has_adjustments = vp.hasAdjustments();
    const is_comparing = vp.compare_original;

    try list.pushScissor(panel_rect);
    defer list.popScissor() catch {};

    try list.addRect(panel_rect, .{
        .background_color = withAlpha(theme.mantle, progress),
    });
    try list.addBorder(panel_rect, .{
        .color = withAlpha(theme.surface0, progress),
        .width = .{ .left = 1 },
    });

    const content_x = panel_rect.x + panel_padding;

    // Header Row: Title & Action Buttons
    var header_rect: FRect = .{
        .x = content_x,
        .y = panel_rect.y + 20.0,
        .w = content_width,
        .h = 28.0,
    };

    // Close Side Panel Button ('x')
    const close_slot = header_rect.cutRight(24.0);
    const close_btn_rect = close_slot.centered(24.0, 24.0);
    const close_hovered = interaction.isHovered(close_btn_rect);
    try list.addRect(close_btn_rect, .{
        .background_color = if (close_hovered)
            withAlpha(theme.surface1, progress)
        else
            withAlpha(theme.surface0, progress),
        .corner_radius = .all(12),
    });
    try list.addCloseIcon(close_btn_rect.centered(7.0, 7.0), .{
        .color = withAlpha(theme.text, progress),
        .stroke_width = 1.25,
    });

    _ = header_rect.cutRight(8.0);

    // Reset All Adjustments Button
    const reset_w = measureText("Reset", 0, 11, measure_data).w + 16.0;
    const reset_slot = header_rect.cutRight(reset_w);
    const reset_btn_rect = reset_slot.centered(reset_w, 24.0);
    const reset_hovered = interaction.isHovered(reset_btn_rect);
    try list.addRect(reset_btn_rect, .{
        .background_color = if (has_adjustments and reset_hovered)
            withAlpha(theme.surface1, progress)
        else
            withAlpha(theme.surface0, progress),
        .corner_radius = .all(6),
    });
    const reset_col = if (has_adjustments)
        withAlpha(theme.text, progress)
    else
        withAlpha(theme.subtext1, progress);
    const reset_txt_dims = measureText("Reset", 0, 11, measure_data);
    try list.addText(.{
        .x = reset_btn_rect.x + (reset_btn_rect.w - reset_txt_dims.w) * 0.5,
        .y = reset_btn_rect.y,
        .w = reset_txt_dims.w,
        .h = reset_btn_rect.h,
    }, .{
        .text = "Reset",
        .color = reset_col,
        .font_size = 11,
        .font_id = 0,
        .optical_center = true,
    });

    _ = header_rect.cutRight(8.0);

    // Before / After Comparison Toggle Button
    const cmp_label = if (is_comparing) "Original" else "Compare";
    const cmp_w = measureText(cmp_label, 0, 11, measure_data).w + 16.0;
    const cmp_slot = header_rect.cutRight(cmp_w);
    const cmp_btn_rect = cmp_slot.centered(cmp_w, 24.0);
    const cmp_hovered = interaction.isHovered(cmp_btn_rect);
    const cmp_bg = if (is_comparing)
        withAlpha(theme.mauve, progress * 0.3)
    else if (has_adjustments and cmp_hovered)
        withAlpha(theme.surface1, progress)
    else
        withAlpha(theme.surface0, progress);
    try list.addRect(cmp_btn_rect, .{
        .background_color = cmp_bg,
        .corner_radius = .all(6),
    });
    if (is_comparing) {
        try list.addBorder(cmp_btn_rect, .{
            .color = withAlpha(theme.mauve, progress),
            .width = .all(1),
            .corner_radius = .all(6),
        });
    }
    const cmp_col = if (is_comparing)
        withAlpha(theme.mauve, progress)
    else if (has_adjustments)
        withAlpha(theme.text, progress)
    else
        withAlpha(theme.subtext1, progress);
    const cmp_txt_dims = measureText(cmp_label, 0, 11, measure_data);
    try list.addText(.{
        .x = cmp_btn_rect.x + (cmp_btn_rect.w - cmp_txt_dims.w) * 0.5,
        .y = cmp_btn_rect.y,
        .w = cmp_txt_dims.w,
        .h = cmp_btn_rect.h,
    }, .{
        .text = cmp_label,
        .color = cmp_col,
        .font_size = 11,
        .font_id = 0,
        .optical_center = true,
    });

    // Panel Title
    const title_dims = measureText("Adjustments", 0, 16, measure_data);
    const title_rect: FRect = .{
        .x = header_rect.x,
        .y = header_rect.y + @round((28.0 - title_dims.h) * 0.5),
        .w = header_rect.w,
        .h = title_dims.h,
    };
    try list.addText(title_rect, .{
        .text = "Adjustments",
        .color = withAlpha(theme.mauve, progress),
        .font_size = 16,
        .font_id = 0,
    });

    // Divider
    try list.addRect(.{
        .x = content_x,
        .y = panel_rect.y + 64.0,
        .w = content_width,
        .h = 1.0,
    }, .{
        .background_color = withAlpha(theme.surface0, progress),
    });

    // Scrollable Adjustments List
    const scroll_rect: FRect = .{
        .x = content_x,
        .y = panel_rect.y + 81.0,
        .w = content_width,
        .h = @max(0.0, panel_rect.h - 81.0 - 20.0),
    };

    interaction.setEditPanelRects(
        panel_rect,
        close_btn_rect,
        reset_btn_rect,
        cmp_btn_rect,
        scroll_rect,
    );

    try list.pushScissor(scroll_rect);
    defer list.popScissor() catch {};

    var cur_y = scroll_rect.y + interaction.edit_scroll_y;
    const active_sl = ui_model.active_slider;

    inline for (
        std.enums.values(intents.EditDomain),
        0..,
    ) |domain, domain_idx| {
        // Section Category Label
        cur_y += 10.0;
        const dom_dims = measureText(domain.label(), 0, 11, measure_data);
        try list.addText(.{
            .x = content_x,
            .y = cur_y,
            .w = content_width,
            .h = dom_dims.h,
        }, .{
            .text = domain.label(),
            .color = withAlpha(theme.subtext0, progress),
            .font_size = 11,
            .font_id = 0,
        });
        cur_y += dom_dims.h + 26.0;

        var is_first_slider = true;
        inline for (intents.specs) |spec| {
            if (spec.domain == domain) {
                if (!is_first_slider) {
                    cur_y += 12.0;
                }
                is_first_slider = false;
                const val = vp.edits.get(spec.param);
                const str = try intents.formatEditParamValueAlloc(
                    frame_allocator,
                    spec,
                    val,
                );
                const is_active = !is_comparing and active_sl == spec.param;
                try renderSlider(
                    interaction,
                    list,
                    spec.param,
                    val,
                    str,
                    progress,
                    is_active,
                    content_x,
                    cur_y,
                    scroll_rect,
                    measure_data,
                );
                cur_y += 46.0;
            }
        }

        // Divider between sections
        if (domain_idx + 1 < std.enums.values(intents.EditDomain).len) {
            cur_y += 16.0;
            try list.addRect(.{
                .x = content_x,
                .y = cur_y,
                .w = content_width,
                .h = 1.0,
            }, .{
                .background_color = withAlpha(theme.surface0, progress),
            });
            cur_y += 1.0 + 16.0;
        }
    }

    cur_y += 16.0 + 16.0;
    const total_content_h = cur_y -
        (scroll_rect.y + interaction.edit_scroll_y);
    interaction.edit_content_h = total_content_h;
}

test "renderEditPanel emits balanced panel and scroll scissors" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const frame_alloc = arena.allocator();

    var pal_state = try palette.PaletteState.init(allocator);
    defer pal_state.deinit(allocator);

    var interaction_inst: state.InteractionState = .{};
    interaction_inst.beginFrameLayout();

    var vp: state.ViewportParams = .{};
    vp.edits.set(.brightness, 0.5);
    const model: UiViewModel = .{
        .is_fullscreen = false,
        .is_loading_files = false,
        .overlays = .{},
        .viewport = vp,
        .palette = &pal_state,
    };

    var list: UiDrawList = .{ .allocator = frame_alloc };
    const panel_rect: FRect = .{ .x = 720, .y = 0, .w = panel_width, .h = 360 };
    const data: MeasureTextUserData = .{};
    try renderEditPanel(
        &interaction_inst,
        &list,
        model,
        panel_rect,
        1.0,
        frame_alloc,
        &data,
    );

    var depth: i32 = 0;
    var max_depth: i32 = 0;
    var scissor_starts: u32 = 0;
    var scroll_scissor_rect: ?FRect = null;
    var cmds_in_scroll: u32 = 0;
    for (list.commands.items) |cmd| {
        switch (cmd.payload) {
            .scissor_start => {
                depth += 1;
                scissor_starts += 1;
                max_depth = @max(max_depth, depth);
                if (depth == 2) scroll_scissor_rect = cmd.rect;
            },
            .scissor_end => depth -= 1,
            .rectangle,
            .border,
            .text,
            .text_runs,
            .image,
            .atlas_preview,
            .close_icon,
            => {
                if (depth == 2) cmds_in_scroll += 1;
            },
        }
    }

    try std.testing.expectEqual(@as(i32, 0), depth);
    try std.testing.expectEqual(@as(i32, 2), max_depth);
    try std.testing.expectEqual(@as(u32, 2), scissor_starts);
    try std.testing.expect(cmds_in_scroll > 0);
    try std.testing.expect(interaction_inst.edit_content_h > panel_rect.h);
    try std.testing.expectEqual(
        panel_rect,
        interaction_inst.edit_panel.?.panel,
    );

    // Scroll scissor stays strictly inside panel_rect, and recorded slider
    // hit rects remain clipped within the scroll scissor vertically.
    const sc = scroll_scissor_rect.?;
    try std.testing.expect(sc.y > panel_rect.y);
    try std.testing.expect(sc.y + sc.h <= panel_rect.y + panel_rect.h + 0.01);
    const br_track =
        interaction_inst.sliders[@backingInt(EditParam.brightness)].?.track;
    try std.testing.expect(br_track.w > 0.0 and br_track.h > 0.0);
    try std.testing.expect(br_track.y >= sc.y - 0.01);
    try std.testing.expect(br_track.y + br_track.h <= sc.y + sc.h + 0.01);
}

test "renderEditPanel records all slider and header hit rects and NaN safety" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const frame_alloc = arena.allocator();

    var pal_state = try palette.PaletteState.init(allocator);
    defer pal_state.deinit(allocator);

    var interaction_inst: state.InteractionState = .{};
    interaction_inst.beginFrameLayout();

    var vp: state.ViewportParams = .{};
    vp.edits.set(.highlights, 0.45);
    vp.compare_original = true;
    const model: UiViewModel = .{
        .is_fullscreen = false,
        .is_loading_files = false,
        .overlays = .{},
        .viewport = vp,
        .palette = &pal_state,
        .active_slider = .highlights,
    };

    var list: UiDrawList = .{ .allocator = frame_alloc };
    // Tall panel keeps all 13 sliders visible inside scroll_rect.
    const panel_rect: FRect = .{ .x = 720, .y = 0, .w = panel_width, .h = 1500 };
    const data: MeasureTextUserData = .{};
    try renderEditPanel(
        &interaction_inst,
        &list,
        model,
        panel_rect,
        1.0,
        frame_alloc,
        &data,
    );

    const edit_rects = interaction_inst.edit_panel orelse
        return error.TestUnexpectedResult;
    try std.testing.expect(interaction_inst.edit_content_h > 400.0);

    // Every EditParam slider must have non-empty track, knob, and reset rects.
    for (std.enums.values(EditParam)) |param| {
        const sl = interaction_inst.sliders[@backingInt(param)] orelse
            return error.TestUnexpectedResult;
        try std.testing.expect(sl.track.w > 0.0 and sl.track.h > 0.0);
        try std.testing.expect(sl.knob.w > 0.0 and sl.knob.h > 0.0);
        try std.testing.expect(sl.reset_btn.w > 0.0 and sl.reset_btn.h > 0.0);
    }

    // Header buttons hit-test accurately via recorded centers.
    interaction_inst.setPointerStateForTest(edit_rects.close_btn.center());
    try std.testing.expectEqual(
        @as(?state.EditPanelHit, .close),
        interaction_inst.hitTestEditPanel(),
    );
    interaction_inst.setPointerStateForTest(edit_rects.reset_btn.center());
    try std.testing.expectEqual(
        @as(?state.EditPanelHit, .reset_all),
        interaction_inst.hitTestEditPanel(),
    );
    interaction_inst.setPointerStateForTest(edit_rects.compare_btn.center());
    try std.testing.expectEqual(
        @as(?state.EditPanelHit, .toggle_compare),
        interaction_inst.hitTestEditPanel(),
    );

    // Highlights slider track, knob, and value-reset hit-test accurately.
    const hi_sl = interaction_inst.sliders[@backingInt(EditParam.highlights)].?;
    interaction_inst.setPointerStateForTest(hi_sl.reset_btn.center());
    try std.testing.expectEqual(
        @as(?state.EditPanelHit, .{ .reset_param = .highlights }),
        interaction_inst.hitTestEditPanel(),
    );
    interaction_inst.setPointerStateForTest(hi_sl.track.center());
    switch (interaction_inst.hitTestEditPanel() orelse
        return error.TestUnexpectedResult) {
        .slider => |sl_hit| try std.testing.expectEqual(
            EditParam.highlights,
            sl_hit.param,
        ),
        .close, .reset_all, .toggle_compare, .reset_param => {
            return error.TestUnexpectedResult;
        },
    }

    // NaN slider value falls back cleanly to default with finite geometry.
    var nan_list: UiDrawList = .{ .allocator = frame_alloc };
    var nan_inter: state.InteractionState = .{};
    nan_inter.beginFrameLayout();
    const scroll_r: FRect = .{ .x = 0.0, .y = 0.0, .w = 300.0, .h = 200.0 };
    try renderSlider(
        &nan_inter,
        &nan_list,
        .saturation,
        std.math.nan(f32),
        "0%",
        1.0,
        false,
        16.0,
        10.0,
        scroll_r,
        &data,
    );
    const nan_sl = nan_inter.sliders[@backingInt(EditParam.saturation)].?;
    try std.testing.expect(std.math.isFinite(nan_sl.knob.x));
    try std.testing.expect(std.math.isFinite(nan_sl.knob.y));
}
