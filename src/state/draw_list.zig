//! Pure Immediate-Mode UI Draw List
//!
//! Defines backend-agnostic draw command structs, `UiDrawList`, and
//! `hasBlurredSurface` shared between `ui` (producer) and `gpu` (consumer).
//! Has zero dependencies on `sdl`, `gpu`, or `ui`.

const geom = @import("geom");
const std = @import("std");
const types = @import("types.zig");

const FRect = geom.FRect;
const TextureHandle = types.TextureHandle;
const UvRect = geom.UvRect;

/// Semantic rendering tag for UI draw commands (blur split, shadow pass,
/// dashed drop-zone border).
pub const ElementTag = enum {
    none,
    drop_zone_box,
    blurred_surface,
    overlay_shadow,
};

/// Corner radii in logical UI points.
pub const CornerRadius = struct {
    top_left: f32 = 0.0,
    top_right: f32 = 0.0,
    bottom_left: f32 = 0.0,
    bottom_right: f32 = 0.0,

    /// Returns uniform corner radii across all four corners.
    pub inline fn all(radius: f32) CornerRadius {
        return .{
            .top_left = radius,
            .top_right = radius,
            .bottom_left = radius,
            .bottom_right = radius,
        };
    }
};

/// Border stroke widths per edge in logical UI points.
pub const BorderWidth = struct {
    left: u16 = 0,
    right: u16 = 0,
    top: u16 = 0,
    bottom: u16 = 0,

    /// Returns uniform stroke widths across all four edges.
    pub inline fn all(width: u16) BorderWidth {
        return .{
            .left = width,
            .right = width,
            .top = width,
            .bottom = width,
        };
    }
};

/// Configuration for filled rectangle UI render commands.
pub const RectConfig = struct {
    background_color: [4]f32,
    corner_radius: CornerRadius = .{},
    /// Edge softness / drop-shadow blur radius in logical UI points.
    softness: f32 = 0.0,
    tag: ElementTag = .none,
};

/// Configuration for outlined border UI render commands.
pub const BorderConfig = struct {
    color: [4]f32,
    width: BorderWidth = .{},
    corner_radius: CornerRadius = .{},
    tag: ElementTag = .none,
};

/// Configuration for single-string text UI render commands.
pub const TextConfig = struct {
    text: []const u8,
    color: [4]f32,
    font_size: u16 = 13,
    font_id: u16 = 0,
    /// When true, centers the string vertically inside `rect` using its actual
    /// glyph ink bounds rather than the font's full line-box height (ideal for
    /// pill badges, key caps, and buttons).
    optical_center: bool = false,
};

/// Styled sub-slice span for multi-color text runs.
pub const TextSpan = struct {
    text: []const u8,
    color: [4]f32,
};

/// Configuration for contiguous multi-span styled text runs.
pub const TextRunsConfig = struct {
    spans: []const TextSpan,
    font_size: u16 = 13,
    font_id: u16 = 0,
};

/// Configuration for textured image quad render commands.
pub const ImageConfig = struct {
    texture: TextureHandle,
    uv: UvRect = .{},
};

/// Configuration for analytic SDF close (`×`) icon render commands.
pub const CloseIconConfig = struct {
    color: [4]f32,
    stroke_width: f32 = 1.5,
};

/// Variant payload for pure-Zig immediate-mode UI draw commands.
pub const CommandPayload = union(enum) {
    scissor_start,
    scissor_end,
    rectangle: RectConfig,
    border: BorderConfig,
    close_icon: CloseIconConfig,
    text: TextConfig,
    text_runs: TextRunsConfig,
    image: ImageConfig,
    atlas_preview: [4]f32,
};

/// Immediate-mode UI draw command with bounding rectangle and payload.
pub const UiCommand = struct {
    rect: FRect = .{},
    payload: CommandPayload,
};

/// Flat command list buffer accumulating immediate-mode UI draw commands.
pub const UiDrawList = struct {
    allocator: std.mem.Allocator,
    commands: std.ArrayList(UiCommand) = .empty,
    /// Number of open `pushScissor` scopes whose matching `popScissor` slots
    /// are already reserved in `commands.capacity`.
    reserved_pops: usize = 0,

    /// Appends a command to the draw list while keeping enough spare capacity
    /// for all open `pushScissor` calls to pop infallibly.
    pub fn append(self: *UiDrawList, cmd: UiCommand) !void {
        try self.commands.ensureUnusedCapacity(
            self.allocator,
            self.reserved_pops + 1,
        );
        self.commands.appendAssumeCapacity(cmd);
    }

    /// Reserves an empty command slot and returns its index.
    pub fn reserve(self: *UiDrawList) !usize {
        const idx = self.commands.items.len;
        try self.append(.{
            .rect = .{},
            .payload = .scissor_end,
        });
        return idx;
    }

    /// Overwrites a previously reserved command slot at `index`.
    pub fn set(self: *UiDrawList, index: usize, cmd: UiCommand) void {
        self.commands.items[index] = cmd;
    }

    /// Appends a filled rectangle command.
    pub fn addRect(
        self: *UiDrawList,
        rect: FRect,
        config: RectConfig,
    ) !void {
        try self.append(.{
            .rect = rect,
            .payload = .{ .rectangle = config },
        });
    }

    /// Appends a soft analytic SDF drop shadow behind `rect`.
    /// `rect`, `corner_radius`, `blur_radius`, and `y_offset` are in logical
    /// UI points; `alpha` is normalized (`0.0..1.0`).
    pub fn addDropShadow(
        self: *UiDrawList,
        rect: FRect,
        corner_radius: CornerRadius,
        blur_radius: f32,
        y_offset: f32,
        alpha: f32,
    ) !void {
        if (alpha <= 0.001) return;
        try self.addRect(.{
            .x = rect.x,
            .y = rect.y + y_offset,
            .w = rect.w,
            .h = rect.h,
        }, .{
            .background_color = .{ 0, 0, 0, alpha * 255.0 },
            .corner_radius = corner_radius,
            .softness = blur_radius,
            .tag = .overlay_shadow,
        });
    }

    /// Appends an outlined border command.
    pub fn addBorder(
        self: *UiDrawList,
        rect: FRect,
        config: BorderConfig,
    ) !void {
        try self.append(.{
            .rect = rect,
            .payload = .{ .border = config },
        });
    }

    /// Appends an analytic SDF close (`×`) icon command centered inside `rect`.
    pub fn addCloseIcon(
        self: *UiDrawList,
        rect: FRect,
        config: CloseIconConfig,
    ) !void {
        try self.append(.{
            .rect = rect,
            .payload = .{ .close_icon = config },
        });
    }

    /// Appends a single-color text command.
    pub fn addText(
        self: *UiDrawList,
        rect: FRect,
        config: TextConfig,
    ) !void {
        try self.append(.{
            .rect = rect,
            .payload = .{ .text = config },
        });
    }

    /// Appends a multi-span styled text runs command.
    pub fn addTextRuns(
        self: *UiDrawList,
        rect: FRect,
        config: TextRunsConfig,
    ) !void {
        try self.append(.{
            .rect = rect,
            .payload = .{ .text_runs = config },
        });
    }

    /// Appends a textured image quad command.
    pub fn addImage(
        self: *UiDrawList,
        rect: FRect,
        config: ImageConfig,
    ) !void {
        try self.append(.{
            .rect = rect,
            .payload = .{ .image = config },
        });
    }

    /// Appends a quad sampling the full `(0.0, 0.0)..(1.0, 1.0)` UV range of
    /// the unified UI + font glyph atlas texture tinted by `tint`.
    pub fn addAtlasPreview(
        self: *UiDrawList,
        rect: FRect,
        tint: [4]f32,
    ) !void {
        try self.append(.{
            .rect = rect,
            .payload = .{ .atlas_preview = tint },
        });
    }

    /// Pushes a scissor clipping rectangle command and pre-reserves capacity
    /// for its matching `popScissor` so popping is infallible.
    pub fn pushScissor(self: *UiDrawList, rect: FRect) !void {
        try self.commands.ensureUnusedCapacity(
            self.allocator,
            self.reserved_pops + 2,
        );
        self.commands.appendAssumeCapacity(.{
            .rect = rect,
            .payload = .scissor_start,
        });
        self.reserved_pops += 1;
    }

    /// Pops the most recent scissor clipping rectangle command infallibly.
    pub fn popScissor(self: *UiDrawList) void {
        std.debug.assert(self.reserved_pops > 0);
        self.reserved_pops -= 1;
        self.commands.appendAssumeCapacity(.{
            .rect = .{},
            .payload = .scissor_end,
        });
    }
};

/// Returns true if any render command in the slice renders a blurred surface.
pub fn hasBlurredSurface(r_commands: []const UiCommand) bool {
    for (r_commands) |rcmd| {
        if (rcmd.payload == .rectangle and
            rcmd.payload.rectangle.tag == .blurred_surface)
        {
            return true;
        }
    }
    return false;
}

test "hasBlurredSurface detects blurred_surface tag" {
    var list: UiDrawList = .{ .allocator = std.testing.allocator };
    defer list.commands.deinit(std.testing.allocator);

    try list.pushScissor(.{ .x = 0, .y = 0, .w = 100, .h = 100 });
    defer list.popScissor();
    try list.addRect(.{ .x = 0, .y = 0, .w = 50, .h = 50 }, .{
        .background_color = .{ 10, 20, 30, 255 },
    });
    try list.addBorder(.{ .x = 0, .y = 0, .w = 50, .h = 50 }, .{
        .color = .{ 255, 255, 255, 255 },
        .width = BorderWidth.all(1),
    });
    try std.testing.expect(!hasBlurredSurface(list.commands.items));

    try list.addRect(.{ .x = 0, .y = 0, .w = 50, .h = 50 }, .{
        .background_color = .{ 10, 20, 30, 200 },
        .tag = .blurred_surface,
    });
    try std.testing.expect(hasBlurredSurface(list.commands.items));
}
