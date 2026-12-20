//! UI Interaction & Pure-Zig Layout Encapsulation Subsystem
//!
//! Provides the boundary for UI interaction state, layout hit-testing, and
//! scroll synchronization across viewer overlays.

const builtin = @import("builtin");
const geom = @import("geom");
const intents = @import("intents");
const palette_pkg = @import("palette");
const std = @import("std");
const types = @import("types.zig");

const EditParam = intents.EditParam;
const FRect = geom.FRect;
const FrameInput = types.FrameInput;
const getPaletteConfig = palette_pkg.getPaletteConfig;
const LogicalDims = geom.LogicalDims;
const LogicalPoint = geom.LogicalPoint;
const PaletteState = palette_pkg.PaletteState;

/// Visible item hit-test record for the command palette overlay.
pub const PaletteItemHit = struct {
    rect: FRect,
    real_idx: usize,
};

/// Hit-test target union for interactive controls on the image edit panel.
pub const EditPanelHit = union(enum) {
    close,
    reset_all,
    toggle_compare,
    reset_param: EditParam,
    slider: struct {
        param: EditParam,
        track_x: f32,
        track_w: f32,
    },
};

/// Click hit-test outcome for the command palette overlay.
pub const PaletteClickHit = union(enum) {
    outside,
    inside_unmatched,
    item: usize,
};

/// Identifies a floating overlay card with a close button.
pub const FloatingPanelKind = enum(u2) {
    info = 0,
    stats = 1,
    atlas = 2,

    /// Number of floating overlay panel kinds.
    pub const count: usize = 3;
};

/// Co-present hit-test rectangles for a floating overlay card and its close
/// button.
pub const FloatingPanelRects = struct {
    card: FRect,
    close_btn: FRect,
};

/// Co-present hit-test rectangles for the docked edit side panel.
pub const EditPanelRects = struct {
    panel: FRect,
    close_btn: FRect,
    reset_btn: FRect,
    compare_btn: FRect,
    scroll_list: FRect,
};

/// Co-present hit-test rectangles for an individual edit parameter slider.
pub const SliderRects = struct {
    track: FRect,
    knob: FRect,
    reset_btn: FRect,
};

/// Command palette modal bounds paired with pointer-capture gating.
pub const PaletteModalRect = struct {
    rect: FRect,
    captures_pointer: bool,
};

/// Internal interaction state tracking pointer location and layout bounds.
pub const InteractionState = struct {
    has_layout: bool = false,
    pointer: ?LogicalPoint = null,
    palette_scroll_y: f32 = 0.0,
    edit_scroll_y: f32 = 0.0,
    edit_content_h: f32 = 0.0,

    viewport: ?FRect = null,
    floating_panels: [FloatingPanelKind.count]?FloatingPanelRects =
        @splat(null),
    edit_panel: ?EditPanelRects = null,
    sliders: [EditParam.count]?SliderRects = @splat(null),
    palette_modal: ?PaletteModalRect = null,
    palette_items: [32]PaletteItemHit = undefined,
    palette_item_count: usize = 0,

    /// Resets all interaction state back to uninitialized default values.
    pub fn reset(self: *InteractionState) void {
        self.* = .{};
    }

    /// Resets all recorded hit-test geometries before the frame layout pass.
    pub fn beginFrameLayout(self: *InteractionState) void {
        self.has_layout = true;
        self.viewport = null;
        self.floating_panels = @splat(null);
        self.edit_panel = null;
        self.sliders = @splat(null);
        self.palette_modal = null;
        self.palette_item_count = 0;
    }

    /// Returns true if the pointer is currently inside `rect`.
    pub fn isHovered(self: *const InteractionState, rect: FRect) bool {
        const pt = self.pointer orelse return false;
        return rect.contains(pt);
    }

    /// Injects test pointer position for unit testing.
    pub fn setPointerStateForTest(
        self: *InteractionState,
        pt: LogicalPoint,
    ) void {
        if (!builtin.is_test) {
            @compileError("setPointerStateForTest is only for unit tests");
        }
        self.pointer = pt;
    }

    /// Records the bounding rectangles for the specified floating overlay
    /// panel and its close button.
    pub fn setFloatingPanelRects(
        self: *InteractionState,
        kind: FloatingPanelKind,
        rects: FloatingPanelRects,
    ) void {
        self.floating_panels[@backingInt(kind)] = rects;
    }

    /// Returns the recorded hit-test rectangles for `kind`, if laid out.
    pub fn getFloatingPanelRects(
        self: *const InteractionState,
        kind: FloatingPanelKind,
    ) ?FloatingPanelRects {
        return self.floating_panels[@backingInt(kind)];
    }

    /// Records the bounding rectangles for the edit side panel and its
    /// controls.
    pub fn setEditPanelRects(
        self: *InteractionState,
        panel: FRect,
        close_btn: FRect,
        reset_btn: FRect,
        compare_btn: FRect,
        scroll_list: FRect,
    ) void {
        self.edit_panel = .{
            .panel = panel,
            .close_btn = close_btn,
            .reset_btn = reset_btn,
            .compare_btn = compare_btn,
            .scroll_list = scroll_list,
        };
    }

    /// Records the bounding rectangles for an individual slider.
    pub fn setSliderRects(
        self: *InteractionState,
        param: EditParam,
        track: FRect,
        knob: FRect,
        reset_btn: FRect,
    ) void {
        const idx = @backingInt(param);
        if (idx < EditParam.count) {
            self.sliders[idx] = .{
                .track = track,
                .knob = knob,
                .reset_btn = reset_btn,
            };
        }
    }

    /// Records the bounding rectangle for the command palette modal dialog.
    pub fn setPaletteModalRect(
        self: *InteractionState,
        rect: FRect,
        captures_pointer: bool,
    ) void {
        self.palette_modal = .{
            .rect = rect,
            .captures_pointer = captures_pointer,
        };
    }

    /// Records a visible palette item hit target.
    pub fn recordPaletteItem(
        self: *InteractionState,
        rect: FRect,
        real_idx: usize,
    ) void {
        if (self.palette_item_count < self.palette_items.len) {
            self.palette_items[self.palette_item_count] = .{
                .rect = rect,
                .real_idx = real_idx,
            };
            self.palette_item_count += 1;
        }
    }

    /// Synchronizes window dimensions, mouse pointer state, and scroll
    /// containers.
    pub fn syncFrameInput(
        self: *InteractionState,
        input: FrameInput,
        is_slider_active: bool,
    ) void {
        self.pointer = if (input.mouse_inside)
            input.logicalMousePos()
        else
            null;

        const pt = self.pointer orelse return;
        if (!is_slider_active and input.scroll_delta_y != 0.0) {
            if (self.edit_panel) |edit| {
                if (edit.scroll_list.contains(pt)) {
                    const max_scroll =
                        @max(0.0, self.edit_content_h - edit.scroll_list.h);
                    const next_scroll = self.edit_scroll_y +
                        (input.scroll_delta_y * 24.0);
                    self.edit_scroll_y =
                        std.math.clamp(next_scroll, -max_scroll, 0.0);
                }
            }
        }
    }

    /// Returns true if the pointer is currently hovering over an interactive
    /// UI control (close buttons, edit panel controls, or palette items).
    pub fn isPointerOverInteractive(self: *const InteractionState) bool {
        if (!self.has_layout) return false;
        const pt = self.pointer orelse return false;
        if (self.palette_modal) |modal| {
            if (modal.captures_pointer) {
                for (self.palette_items[0..self.palette_item_count]) |item| {
                    if (item.rect.contains(pt)) return true;
                }
                return false;
            }
        }
        for (self.floating_panels) |panel_opt| {
            if (panel_opt) |panel| {
                if (panel.close_btn.contains(pt)) return true;
            }
        }
        return self.hitTestEditPanel() != null;
    }

    /// Returns true if pointer is hovering over `kind`'s close button.
    pub fn isPointerOverFloatingCloseBtn(
        self: *const InteractionState,
        kind: FloatingPanelKind,
    ) bool {
        if (!self.has_layout) return false;
        const pt = self.pointer orelse return false;
        const panel = self.floating_panels[@backingInt(kind)] orelse
            return false;
        return panel.close_btn.contains(pt);
    }

    /// Returns true if pointer is hovering over `kind`'s overlay panel card.
    pub fn isPointerOverFloatingPanel(
        self: *const InteractionState,
        kind: FloatingPanelKind,
    ) bool {
        if (!self.has_layout) return false;
        const pt = self.pointer orelse return false;
        const panel = self.floating_panels[@backingInt(kind)] orelse
            return false;
        return panel.card.contains(pt);
    }

    /// Returns true if pointer is hovering over the edit side panel.
    pub fn isPointerOverEditPanel(self: *const InteractionState) bool {
        if (!self.has_layout) return false;
        const pt = self.pointer orelse return false;
        const edit = self.edit_panel orelse return false;
        return edit.panel.contains(pt);
    }

    /// Returns true if pointer is hovering over the main viewport.
    pub fn isPointerOverViewport(self: *const InteractionState) bool {
        if (!self.has_layout) return false;
        const pt = self.pointer orelse return false;
        const vp = self.viewport orelse return false;
        if (!vp.contains(pt)) return false;
        if (self.palette_modal) |modal| {
            if (modal.captures_pointer and modal.rect.contains(pt)) {
                return false;
            }
        }
        for (self.floating_panels) |panel_opt| {
            if (panel_opt) |panel| {
                if (panel.card.contains(pt)) return false;
            }
        }
        return true;
    }

    /// Resolves the center coordinates of the main viewport element in logical
    /// UI coordinates, falling back to layout math when element is not found.
    pub fn resolveViewportCenter(
        self: *const InteractionState,
        win_dims: LogicalDims,
        edit_docked_w: f32,
    ) LogicalPoint {
        if (self.viewport) |vp| {
            return vp.center();
        }
        const available_width =
            @max(win_dims.w - edit_docked_w, 1.0);
        return .{
            .x = available_width * 0.5,
            .y = win_dims.h * 0.5,
        };
    }

    /// Hit-tests pointer clicks against edit panel controls (buttons and
    /// sliders).
    pub fn hitTestEditPanel(self: *const InteractionState) ?EditPanelHit {
        if (!self.has_layout) return null;
        const pt = self.pointer orelse return null;
        const edit = self.edit_panel orelse return null;

        if (edit.close_btn.contains(pt)) return .close;
        if (edit.reset_btn.contains(pt)) return .reset_all;
        if (edit.compare_btn.contains(pt)) return .toggle_compare;

        inline for (std.enums.values(EditParam)) |param| {
            const idx = @backingInt(param);
            if (self.sliders[idx]) |slider| {
                if (slider.reset_btn.contains(pt)) {
                    return .{ .reset_param = param };
                }
                if (slider.track.contains(pt) or slider.knob.contains(pt)) {
                    return .{
                        .slider = .{
                            .param = param,
                            .track_x = slider.track.x,
                            .track_w = slider.track.w,
                        },
                    };
                }
            }
        }

        return null;
    }

    /// Hit-tests a mouse pointer click against the command palette modal and
    /// items.
    pub fn hitTestPaletteClick(
        self: *const InteractionState,
    ) PaletteClickHit {
        if (!self.has_layout) return .inside_unmatched;
        const pt = self.pointer orelse return .inside_unmatched;

        if (self.palette_modal) |modal| {
            if (!modal.rect.contains(pt)) {
                return .outside;
            }
        }

        for (self.palette_items[0..self.palette_item_count]) |item| {
            if (item.rect.contains(pt)) {
                return .{ .item = item.real_idx };
            }
        }
        return .inside_unmatched;
    }

    /// Synchronizes palette scroll container offset with the active selection
    /// index.
    pub fn syncPaletteScroll(
        self: *InteractionState,
        palette: *PaletteState,
    ) void {
        const mode = palette.visibleMode() orelse return;
        const cfg = getPaletteConfig(mode);
        self.palette_scroll_y = cfg.resolveScrollOffsetY(
            self.palette_scroll_y,
            palette.matches.items.len,
            palette.selected_idx,
            palette.selection_dirty,
        );
        palette.selection_dirty = false;
    }
};

test "resolveViewportCenter fallback arithmetic" {
    var state_inst: InteractionState = .{};

    const center = state_inst.resolveViewportCenter(
        .{ .w = 1000.0, .h = 800.0 },
        200.0,
    );
    // available_width = 1000 - 200 = 800 -> center x = 400, center y = 400
    try std.testing.expectEqual(@as(f32, 400.0), center.x);
    try std.testing.expectEqual(@as(f32, 400.0), center.y);
}

test "interaction state hit-testing, viewport isolation, and null pointer" {
    var state_inst: InteractionState = .{};

    state_inst.beginFrameLayout();
    state_inst.viewport = .{ .x = -50, .y = -50, .w = 850, .h = 650 };
    state_inst.setFloatingPanelRects(.info, .{
        .card = .{ .x = -20, .y = -20, .w = 320, .h = 220 },
        .close_btn = .{ .x = -10, .y = -10, .w = 20, .h = 20 },
    });

    // Null pointer (mouse outside window) must never falsely match panels
    // dragged over negative coordinates like (-1, -1).
    try std.testing.expect(!state_inst.isPointerOverFloatingCloseBtn(.info));
    try std.testing.expect(!state_inst.isPointerOverFloatingPanel(.info));
    try std.testing.expect(!state_inst.isPointerOverViewport());
    try std.testing.expect(!state_inst.isPointerOverInteractive());
    try std.testing.expectEqual(
        PaletteClickHit.inside_unmatched,
        state_inst.hitTestPaletteClick(),
    );

    state_inst.setPointerStateForTest(.{ .x = 0, .y = 0 });
    try std.testing.expect(state_inst.isPointerOverFloatingCloseBtn(.info));
    try std.testing.expect(state_inst.isPointerOverFloatingPanel(.info));
    try std.testing.expect(!state_inst.isPointerOverViewport());

    state_inst.setPointerStateForTest(.{ .x = 500, .y = 300 });
    try std.testing.expect(!state_inst.isPointerOverFloatingCloseBtn(.info));
    try std.testing.expect(!state_inst.isPointerOverFloatingPanel(.info));
    try std.testing.expect(state_inst.isPointerOverViewport());
}

test "InteractionState edit panel hitTestEditPanel and slider hit order" {
    var s: InteractionState = .{};

    // Unlaid-out state must return null / false everywhere.
    s.setPointerStateForTest(.{ .x = 750.0, .y = 30.0 });
    try std.testing.expectEqual(@as(?EditPanelHit, null), s.hitTestEditPanel());
    try std.testing.expect(!s.isPointerOverEditPanel());

    s.beginFrameLayout();
    s.setEditPanelRects(
        .{ .x = 720.0, .y = 0.0, .w = 280.0, .h = 600.0 },
        .{ .x = 960.0, .y = 20.0, .w = 24.0, .h = 24.0 },
        .{ .x = 890.0, .y = 20.0, .w = 60.0, .h = 24.0 },
        .{ .x = 810.0, .y = 20.0, .w = 70.0, .h = 24.0 },
        .{ .x = 736.0, .y = 81.0, .w = 248.0, .h = 499.0 },
    );
    s.setSliderRects(
        .brightness,
        .{ .x = 736.0, .y = 140.0, .w = 248.0, .h = 20.0 },
        .{ .x = 853.0, .y = 136.0, .w = 14.0, .h = 28.0 },
        .{ .x = 930.0, .y = 114.0, .w = 54.0, .h = 18.0 },
    );

    try std.testing.expect(s.isPointerOverEditPanel());
    try std.testing.expectEqual(@as(?EditPanelHit, null), s.hitTestEditPanel());

    s.setPointerStateForTest(.{ .x = 970.0, .y = 30.0 });
    try std.testing.expectEqual(
        @as(?EditPanelHit, .close),
        s.hitTestEditPanel(),
    );
    try std.testing.expect(s.isPointerOverInteractive());

    s.setPointerStateForTest(.{ .x = 910.0, .y = 30.0 });
    try std.testing.expectEqual(
        @as(?EditPanelHit, .reset_all),
        s.hitTestEditPanel(),
    );

    s.setPointerStateForTest(.{ .x = 840.0, .y = 30.0 });
    try std.testing.expectEqual(
        @as(?EditPanelHit, .toggle_compare),
        s.hitTestEditPanel(),
    );

    s.setPointerStateForTest(.{ .x = 950.0, .y = 120.0 });
    try std.testing.expectEqual(
        @as(?EditPanelHit, .{ .reset_param = .brightness }),
        s.hitTestEditPanel(),
    );

    // Hit on slider track away from knob
    s.setPointerStateForTest(.{ .x = 760.0, .y = 150.0 });
    try std.testing.expectEqual(
        @as(?EditPanelHit, .{
            .slider = .{
                .param = .brightness,
                .track_x = 736.0,
                .track_w = 248.0,
            },
        }),
        s.hitTestEditPanel(),
    );

    // Hit on protruding knob top above track rect
    s.setPointerStateForTest(.{ .x = 860.0, .y = 137.0 });
    try std.testing.expectEqual(
        @as(?EditPanelHit, .{
            .slider = .{
                .param = .brightness,
                .track_x = 736.0,
                .track_w = 248.0,
            },
        }),
        s.hitTestEditPanel(),
    );

    // Outside panel
    s.setPointerStateForTest(.{ .x = 100.0, .y = 100.0 });
    try std.testing.expect(!s.isPointerOverEditPanel());
    try std.testing.expectEqual(@as(?EditPanelHit, null), s.hitTestEditPanel());
}

test "InteractionState palette modal capture precedence and click hits" {
    var s: InteractionState = .{};
    s.beginFrameLayout();
    s.viewport = .{ .x = 0.0, .y = 0.0, .w = 1000.0, .h = 800.0 };
    s.setFloatingPanelRects(.info, .{
        .card = .{ .x = 20.0, .y = 20.0, .w = 200.0, .h = 120.0 },
        .close_btn = .{ .x = 190.0, .y = 30.0, .w = 20.0, .h = 20.0 },
    });
    s.setPaletteModalRect(
        .{ .x = 250.0, .y = 150.0, .w = 500.0, .h = 400.0 },
        true,
    );

    // Fill past 32-item capacity to verify saturation guard without OOB.
    s.recordPaletteItem(.{ .x = 260.0, .y = 240.0, .w = 480.0, .h = 30.0 }, 10);
    s.recordPaletteItem(.{ .x = 260.0, .y = 274.0, .w = 480.0, .h = 30.0 }, 20);
    for (0..40) |i| {
        s.recordPaletteItem(
            .{ .x = 260.0, .y = 320.0, .w = 10.0, .h = 10.0 },
            100 + i,
        );
    }
    try std.testing.expectEqual(@as(usize, 32), s.palette_item_count);

    // While modal captures pointer, floating close button underneath is masked.
    s.setPointerStateForTest(.{ .x = 200.0, .y = 40.0 });
    try std.testing.expect(!s.isPointerOverInteractive());
    try std.testing.expectEqual(
        PaletteClickHit.outside,
        s.hitTestPaletteClick(),
    );

    // Inside modal on second item
    s.setPointerStateForTest(.{ .x = 300.0, .y = 285.0 });
    try std.testing.expect(s.isPointerOverInteractive());
    try std.testing.expect(!s.isPointerOverViewport());
    try std.testing.expectEqual(
        PaletteClickHit{ .item = 20 },
        s.hitTestPaletteClick(),
    );

    // Inside modal header/gap between items
    s.setPointerStateForTest(.{ .x = 300.0, .y = 180.0 });
    try std.testing.expect(!s.isPointerOverInteractive());
    try std.testing.expect(!s.isPointerOverViewport());
    try std.testing.expectEqual(
        PaletteClickHit.inside_unmatched,
        s.hitTestPaletteClick(),
    );

    // Closing modal releases pointer capture -> viewport & floating panels hit.
    s.setPaletteModalRect(
        .{ .x = 250.0, .y = 150.0, .w = 500.0, .h = 400.0 },
        false,
    );
    s.setPointerStateForTest(.{ .x = 300.0, .y = 180.0 });
    try std.testing.expect(s.isPointerOverViewport());
    s.setPointerStateForTest(.{ .x = 200.0, .y = 40.0 });
    try std.testing.expect(s.isPointerOverInteractive());
}

test "InteractionState syncFrameInput scroll clamp, palette scroll, and reset" {
    const allocator = std.testing.allocator;
    var s: InteractionState = .{};
    s.beginFrameLayout();
    s.viewport = .{ .x = 100.0, .y = 50.0, .w = 600.0, .h = 500.0 };
    s.edit_content_h = 500.0;
    s.setEditPanelRects(
        .{ .x = 720.0, .y = 0.0, .w = 280.0, .h = 300.0 },
        .{ .x = 960.0, .y = 20.0, .w = 24.0, .h = 24.0 },
        .{ .x = 890.0, .y = 20.0, .w = 60.0, .h = 24.0 },
        .{ .x = 810.0, .y = 20.0, .w = 70.0, .h = 24.0 },
        .{ .x = 736.0, .y = 80.0, .w = 248.0, .h = 200.0 },
    );

    // Recorded viewport overrides fallback center math.
    const vp_center = s.resolveViewportCenter(
        .{ .w = 1000.0, .h = 800.0 },
        280.0,
    );
    try std.testing.expectEqual(@as(f32, 400.0), vp_center.x);
    try std.testing.expectEqual(@as(f32, 300.0), vp_center.y);

    var base_input: FrameInput = .{
        .win_w = 1000.0,
        .win_h = 800.0,
        .scale_x = 1.0,
        .scale_y = 1.0,
        .mouse_x = 800.0,
        .mouse_y = 150.0,
        .mouse_left_down = false,
        .mouse_left_clicked = false,
        .mouse_inside = true,
        .scroll_delta_x = 0.0,
        .scroll_delta_y = -5.0,
        .keys_pressed = .empty,
        .key_modifiers = .{},
        .text_input = null,
        .dropped_path = null,
        .delta_time_ms = 16.0,
    };

    // Scroll down inside scroll_list: -5 * 24 = -120 (max_scroll = 300).
    s.syncFrameInput(base_input, false);
    try std.testing.expectApproxEqAbs(@as(f32, -120.0), s.edit_scroll_y, 0.001);

    // Active slider drag suppresses wheel scroll.
    s.syncFrameInput(base_input, true);
    try std.testing.expectApproxEqAbs(@as(f32, -120.0), s.edit_scroll_y, 0.001);

    // Clamp at bottom (-max_scroll = -300) and top (0).
    base_input.scroll_delta_y = -20.0;
    s.syncFrameInput(base_input, false);
    try std.testing.expectApproxEqAbs(@as(f32, -300.0), s.edit_scroll_y, 0.001);

    base_input.scroll_delta_y = 50.0;
    s.syncFrameInput(base_input, false);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), s.edit_scroll_y, 0.001);

    // Mouse outside clears pointer and ignores scroll.
    base_input.mouse_inside = false;
    base_input.scroll_delta_y = -5.0;
    s.syncFrameInput(base_input, false);
    try std.testing.expectEqual(@as(?LogicalPoint, null), s.pointer);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), s.edit_scroll_y, 0.001);

    // syncPaletteScroll scrolls to keep selected item in view and clears dirty.
    var pal = try PaletteState.init(allocator);
    defer pal.deinit(allocator);
    pal.lifecycle = .{ .open = .actions };
    for (0..20) |i| {
        try pal.matches.append(allocator, i);
    }
    pal.selected_idx = 18;
    pal.selection_dirty = true;
    s.syncPaletteScroll(&pal);
    try std.testing.expect(s.palette_scroll_y < 0.0);
    try std.testing.expect(!pal.selection_dirty);

    // reset() clears layout, pointer, and scroll offsets.
    s.reset();
    try std.testing.expect(!s.has_layout);
    try std.testing.expectEqual(@as(?FRect, null), s.viewport);
    try std.testing.expectEqual(@as(f32, 0.0), s.palette_scroll_y);
    try std.testing.expectEqual(@as(f32, 0.0), s.edit_scroll_y);
}
