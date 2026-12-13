//! UI Interaction & Pure-Zig Layout Encapsulation Subsystem
//!
//! Provides the boundary for UI interaction state, layout hit-testing, and
//! scroll synchronization across viewer overlays.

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
