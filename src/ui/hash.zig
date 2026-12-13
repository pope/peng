//! Deterministic whole-frame draw-list hashing for immediate-mode UI caching.

const geom = @import("geom");
const gpu_pkg = @import("gpu");
const renderer = @import("renderer.zig");
const state = @import("state");
const std = @import("std");
const theme = @import("theme.zig");

const Color = theme.Color;
const CornerRadius = renderer.CornerRadius;
const DpiScale = geom.DpiScale;
const FrameHash = gpu_pkg.graphics.FrameHash;
const FRect = geom.FRect;
const LogicalDims = geom.LogicalDims;
const UiCommand = renderer.UiCommand;
const UiDrawList = renderer.UiDrawList;
const ViewportParams = state.ViewportParams;

fn hashF32(hasher: *std.hash.Wyhash, val: f32) void {
    const canon: f32 = if (val == 0.0) 0.0 else val;
    const bits: u32 = @bitCast(canon);
    hasher.update(std.mem.asBytes(&bits));
}

fn hashOptF32(hasher: *std.hash.Wyhash, val: ?f32) void {
    if (val) |v| {
        hasher.update(&.{1});
        hashF32(hasher, v);
    } else {
        hasher.update(&.{0});
    }
}

fn hashColor(hasher: *std.hash.Wyhash, c: Color) void {
    for (c) |ch| hashF32(hasher, ch);
}

fn hashRect(hasher: *std.hash.Wyhash, r: FRect) void {
    hashF32(hasher, r.x);
    hashF32(hasher, r.y);
    hashF32(hasher, r.w);
    hashF32(hasher, r.h);
}

fn hashCornerRadius(hasher: *std.hash.Wyhash, r: CornerRadius) void {
    hashF32(hasher, r.top_left);
    hashF32(hasher, r.top_right);
    hashF32(hasher, r.bottom_left);
    hashF32(hasher, r.bottom_right);
}

/// Computes a deterministic 64-bit Wyhash over all visual inputs of a UI
/// frame: logical dimensions, DPI scale, viewport shader parameters, every
/// `UiCommand` (including texture handles, upload IDs, and text bytes), and
/// `atlas_revision` when `.atlas_preview` is rendered.
pub fn computeDrawListHash(
    commands: []const UiCommand,
    view_params: ViewportParams,
    logical_dims: LogicalDims,
    scale: DpiScale,
    atlas_revision: u64,
) FrameHash {
    var hasher = std.hash.Wyhash.init(0);
    hashF32(&hasher, logical_dims.w);
    hashF32(&hasher, logical_dims.h);
    hashF32(&hasher, scale.x);
    hashF32(&hasher, scale.y);

    hashF32(&hasher, view_params.pan_x);
    hashF32(&hasher, view_params.pan_y);
    hashF32(&hasher, view_params.zoom_factor.get());
    hashF32(&hasher, view_params.rotation_angle);
    hasher.update(&.{
        @intCast(@backingInt(view_params.mode)),
        @intCast(@backingInt(view_params.fit_mode)),
        @intFromBool(view_params.compare_original),
    });
    const scale_mode = view_params.getShaderScaleModeInt();
    hasher.update(std.mem.asBytes(&scale_mode));
    for (view_params.edits.values) |v| hashF32(&hasher, v);

    const cmd_count: u64 = commands.len;
    hasher.update(std.mem.asBytes(&cmd_count));

    for (commands) |cmd| {
        hashRect(&hasher, cmd.rect);
        const tag_byte: u8 = @intCast(@backingInt(std.meta.activeTag(
            cmd.payload,
        )));
        hasher.update(&.{tag_byte});
        switch (cmd.payload) {
            .scissor_start, .scissor_end => {},
            .rectangle => |cfg| {
                hashColor(&hasher, cfg.background_color);
                hashCornerRadius(&hasher, cfg.corner_radius);
                hashF32(&hasher, cfg.softness);
                hasher.update(&.{@intCast(@backingInt(cfg.tag))});
            },
            .border => |cfg| {
                hashColor(&hasher, cfg.color);
                hasher.update(std.mem.asBytes(&cfg.width.left));
                hasher.update(std.mem.asBytes(&cfg.width.right));
                hasher.update(std.mem.asBytes(&cfg.width.top));
                hasher.update(std.mem.asBytes(&cfg.width.bottom));
                hashCornerRadius(&hasher, cfg.corner_radius);
                hasher.update(&.{@intCast(@backingInt(cfg.tag))});
            },
            .close_icon => |cfg| {
                hashColor(&hasher, cfg.color);
                hashF32(&hasher, cfg.stroke_width);
            },
            .text => |cfg| {
                const len: u64 = cfg.text.len;
                hasher.update(std.mem.asBytes(&len));
                hasher.update(cfg.text);
                hashColor(&hasher, cfg.color);
                hasher.update(std.mem.asBytes(&cfg.font_size));
                hasher.update(std.mem.asBytes(&cfg.font_id));
                hasher.update(&.{@intFromBool(cfg.optical_center)});
            },
            .text_runs => |cfg| {
                const span_count: u64 = cfg.spans.len;
                hasher.update(std.mem.asBytes(&span_count));
                for (cfg.spans) |span| {
                    const slen: u64 = span.text.len;
                    hasher.update(std.mem.asBytes(&slen));
                    hasher.update(span.text);
                    hashColor(&hasher, span.color);
                }
                hasher.update(std.mem.asBytes(&cfg.font_size));
                hasher.update(std.mem.asBytes(&cfg.font_id));
            },
            .image => |cfg| {
                const handle = cfg.texture.rawHandle();
                hasher.update(std.mem.asBytes(&handle));
                const upload_id_raw: u64 = @backingInt(cfg.texture.upload_id);
                hasher.update(std.mem.asBytes(&upload_id_raw));
                hashF32(&hasher, cfg.uv.u_min);
                hashF32(&hasher, cfg.uv.v_min);
                hashF32(&hasher, cfg.uv.u_max);
                hashF32(&hasher, cfg.uv.v_max);
                hashF32(&hasher, cfg.uv.alpha);
                hashOptF32(&hasher, cfg.uv.rotation_angle);
                hashOptF32(&hasher, cfg.uv.override_zoom);
                hashOptF32(&hasher, cfg.uv.override_pan_x);
                hashOptF32(&hasher, cfg.uv.override_pan_y);
                hashOptF32(&hasher, cfg.uv.source_w);
                hashOptF32(&hasher, cfg.uv.source_h);
            },
            .atlas_preview => |tint| {
                hashColor(&hasher, tint);
                hasher.update(std.mem.asBytes(&atlas_revision));
            },
        }
    }
    return @fromBackingInt(hasher.final());
}

test "computeDrawListHash detects visual, edit, and atlas changes" {
    const allocator = std.testing.allocator;
    var list_a = UiDrawList{ .allocator = allocator };
    defer list_a.commands.deinit(allocator);
    try list_a.addRect(.{ .x = 0.0, .y = 0.0, .w = 100.0, .h = 50.0 }, .{
        .background_color = .{ 10, 20, 30, 255 },
    });
    try list_a.addText(.{ .x = 4.0, .y = 4.0, .w = 80.0, .h = 20.0 }, .{
        .text = "hello",
        .color = .{ 255, 255, 255, 255 },
    });

    // -0.0 and +0.0 canonicalize to the same hash.
    var list_neg_zero = UiDrawList{ .allocator = allocator };
    defer list_neg_zero.commands.deinit(allocator);
    try list_neg_zero.addRect(.{
        .x = -0.0,
        .y = -0.0,
        .w = 100.0,
        .h = 50.0,
    }, .{
        .background_color = .{ 10, 20, 30, 255 },
    });
    try list_neg_zero.addText(.{ .x = 4.0, .y = 4.0, .w = 80.0, .h = 20.0 }, .{
        .text = "hello",
        .color = .{ 255, 255, 255, 255 },
    });

    const dims = LogicalDims{ .w = 1280.0, .h = 720.0 };
    const scale = DpiScale.init(1.0, 1.0);
    const vp = ViewportParams{};

    const h_base = computeDrawListHash(
        list_a.commands.items,
        vp,
        dims,
        scale,
        1,
    );
    const h_neg_zero = computeDrawListHash(
        list_neg_zero.commands.items,
        vp,
        dims,
        scale,
        1,
    );
    try std.testing.expectEqual(h_base, h_neg_zero);

    // Changing hover fill color changes hash.
    list_neg_zero.commands.items[0].payload.rectangle.background_color[0] = 11;
    const h_color = computeDrawListHash(
        list_neg_zero.commands.items,
        vp,
        dims,
        scale,
        1,
    );
    try std.testing.expect(h_base != h_color);

    // Changing ViewportParams edits changes hash.
    var vp_edited = vp;
    vp_edited.edits.set(.brightness, 0.25);
    const h_edit = computeDrawListHash(
        list_a.commands.items,
        vp_edited,
        dims,
        scale,
        1,
    );
    try std.testing.expect(h_base != h_edit);

    // Atlas revision changes hash when .atlas_preview is present.
    try list_a.addAtlasPreview(.{ .x = 0, .y = 0, .w = 64, .h = 64 }, .{
        255,
        255,
        255,
        255,
    });
    const h_atlas_1 = computeDrawListHash(
        list_a.commands.items,
        vp,
        dims,
        scale,
        1,
    );
    const h_atlas_2 = computeDrawListHash(
        list_a.commands.items,
        vp,
        dims,
        scale,
        2,
    );
    try std.testing.expect(h_atlas_1 != h_atlas_2);
}
