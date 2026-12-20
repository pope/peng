//! UI Frame Render Key Hashing for `peng-tui`
//!
//! Computes a deterministic digest over the infobar model, active overlay,
//! viewport dimensions, and image state so unchanged terminal UI frames skip
//! re-rendering.

const canvas = @import("canvas.zig");
const geom = @import("geom");
const infobar = @import("infobar.zig");
const intents = @import("intents");
const overlays = @import("overlays.zig");
const palette = @import("palette");
const present = @import("present.zig");
const std = @import("std");

const InfobarModel = infobar.InfobarModel;
const InfobarPosition = intents.InfobarPosition;
const PaletteState = palette.PaletteState;
const UiImageState = present.UiImageState;
const ViewportLayout = canvas.ViewportLayout;

/// Active overlay tag and view model for the terminal UI.
pub const ActiveOverlayTag = enum {
    none,
    palette,
    stats,
    details,
};

/// Active overlay payload hashed into `UiRenderKey`.
pub const OverlayKeyInput = union(ActiveOverlayTag) {
    none,
    palette: struct {
        state: *const PaletteState,
        playlist_len: usize,
    },
    stats: overlays.StatsModel,
    details: overlays.DetailsModel,
};

/// Digest identifying the complete visible state of the terminal UI layer.
pub const UiRenderKey = struct {
    cols: u16,
    rows: u16,
    infobar_pos: InfobarPosition,
    image: UiImageState,
    overlay: ActiveOverlayTag,
    content_hash: u64,

    fn hashBool(hasher: *std.hash.Wyhash, val: bool) void {
        hasher.update(&.{@intFromBool(val)});
    }

    fn hashEnum(hasher: *std.hash.Wyhash, val: anytype) void {
        const b: u8 = @intCast(@backingInt(val));
        hasher.update(&.{b});
    }

    fn hashOptInt(
        hasher: *std.hash.Wyhash,
        comptime T: type,
        val: ?T,
    ) void {
        if (val) |v| {
            hasher.update(&.{1});
            hasher.update(std.mem.asBytes(&v));
        } else {
            hasher.update(&.{0});
        }
    }

    fn hashInfobar(
        hasher: *std.hash.Wyhash,
        m: InfobarModel,
    ) void {
        hashOptInt(hasher, usize, m.visible_pos);
        hasher.update(std.mem.asBytes(&m.visible_count));
        hashBool(hasher, m.is_loading);
        hasher.update(m.filename);
        hasher.update(&.{0});
        hashBool(hasher, m.is_raw_jpeg_pair);
        hashEnum(hasher, m.classification);
        hashEnum(hasher, m.view_mode);
        hasher.update(std.mem.asBytes(&m.image_w));
        hasher.update(std.mem.asBytes(&m.image_h));
        geom.hashF32(hasher, m.zoom_factor);
        hashEnum(hasher, m.fit_mode);
        hashBool(hasher, m.is_manual_zoom);
        hashEnum(hasher, m.scale_filter);
        geom.hashF32(hasher, m.rotation_deg);
        hashBool(hasher, m.has_edits);
        hashBool(hasher, m.compare_original);
        hashBool(hasher, m.slideshow_active);
        hashBool(hasher, m.slideshow_paused);
        hasher.update(m.notification);
        hasher.update(&.{0});
    }

    /// Computes a `UiRenderKey` for the current frame layout, infobar model,
    /// image presentation state, and active overlay.
    pub fn init(
        layout: ViewportLayout,
        infobar_pos: InfobarPosition,
        image: UiImageState,
        infobar_model: InfobarModel,
        overlay_input: OverlayKeyInput,
    ) UiRenderKey {
        var hasher = std.hash.Wyhash.init(0);
        hashInfobar(&hasher, infobar_model);

        switch (overlay_input) {
            .none => {},
            .palette => |p| {
                const pal = p.state;
                if (pal.visibleMode()) |mode| {
                    hashEnum(&hasher, std.meta.activeTag(mode));
                    switch (mode) {
                        .prompt => |kind| {
                            hashEnum(&hasher, std.meta.activeTag(kind));
                            switch (kind) {
                                .edit_param => |param| hashEnum(&hasher, param),
                                .go_to_image, .slideshow_interval => {},
                            }
                        },
                        .files, .actions, .directory_navigator => {},
                    }
                }
                hasher.update(std.mem.asBytes(&pal.selected_idx));
                hasher.update(pal.query.items);
                hasher.update(&.{0});
                hasher.update(pal.current_nav_dir.items);
                hasher.update(&.{0});
                hasher.update(std.mem.asBytes(&pal.matches.items.len));
                if (pal.matches.items.len <= 32) {
                    hasher.update(std.mem.sliceAsBytes(pal.matches.items));
                } else {
                    const sel = @min(
                        pal.selected_idx,
                        pal.matches.items.len - 1,
                    );
                    const start = sel -| 16;
                    const end = @min(start + 32, pal.matches.items.len);
                    hasher.update(std.mem.sliceAsBytes(
                        pal.matches.items[start..end],
                    ));
                }
                hasher.update(std.mem.asBytes(&pal.dir_items.items.len));
                hasher.update(std.mem.asBytes(&pal.current_dir_image_count));
                const dir_gen = pal.dir_scan_generation.load(.monotonic);
                const dir_scans = pal.active_dir_scans.load(.monotonic);
                hasher.update(std.mem.asBytes(&dir_gen));
                hasher.update(std.mem.asBytes(&dir_scans));
                hasher.update(std.mem.asBytes(&p.playlist_len));
            },
            .stats => |s| {
                hasher.update(s.protocol_label);
                hasher.update(&.{0});
                hashEnum(&hasher, std.meta.activeTag(s.quality_stats));
                switch (s.quality_stats) {
                    .unsupported, .calibrating => {},
                    .full_only, .armed_on_motion, .interactive_active => |ms| {
                        hasher.update(std.mem.asBytes(&@as(
                            u64,
                            @bitCast(ms),
                        )));
                    },
                }
                hasher.update(std.mem.asBytes(&s.viewport_cols));
                hasher.update(std.mem.asBytes(&s.viewport_rows));
                hasher.update(std.mem.asBytes(&s.viewport_px_w));
                hasher.update(std.mem.asBytes(&s.viewport_px_h));
                hasher.update(std.mem.asBytes(&s.cell_px_w));
                hasher.update(std.mem.asBytes(&s.cell_px_h));
                hasher.update(std.mem.asBytes(&@as(
                    u64,
                    @bitCast(s.gpu_pass_ms),
                )));
                hasher.update(std.mem.asBytes(&@as(
                    u64,
                    @bitCast(s.term_encode_ms),
                )));
                hasher.update(std.mem.asBytes(&@as(u64, @bitCast(s.read_ms))));
                hasher.update(std.mem.asBytes(&@as(
                    u64,
                    @bitCast(s.decode_ms),
                )));
                hasher.update(std.mem.asBytes(&@as(
                    u64,
                    @bitCast(s.upload_ms),
                )));
                hasher.update(std.mem.asBytes(&s.vram_bytes));
                hasher.update(std.mem.asBytes(&s.cached_entries));
                hasher.update(std.mem.asBytes(&s.total_images));
                hashBool(&hasher, s.debug_show_thumb);
            },
            .details => |d| {
                hasher.update(d.filename);
                hasher.update(&.{0});
                hasher.update(d.source_path);
                hasher.update(&.{0});
                hasher.update(std.mem.asBytes(&d.width));
                hasher.update(std.mem.asBytes(&d.height));
                hashOptInt(&hasher, u64, d.file_size_bytes);
                hashEnum(&hasher, d.classification);
                hasher.update(std.mem.asBytes(&d.zoom_pct));
                hasher.update(std.mem.asBytes(&d.rotation_deg));
                hasher.update(d.filter_name);
            },
        }

        return .{
            .cols = layout.cols,
            .rows = layout.rows,
            .infobar_pos = infobar_pos,
            .image = image,
            .overlay = std.meta.activeTag(overlay_input),
            .content_hash = hasher.final(),
        };
    }

    /// Returns `true` when two keys represent the same rendered UI frame.
    pub fn eql(a: UiRenderKey, b: UiRenderKey) bool {
        return std.meta.eql(a, b);
    }
};

test "UiRenderKey detects changes across infobar, details, stats, and palette" {
    const layout: ViewportLayout = .{
        .cols = 80,
        .rows = 24,
        .image_row = 1,
        .image_cols = 80,
        .image_rows = 22,
        .infobar_row = 23,
        .cell_px = .{ .w = 10, .h = 20 },
        .image_px = .{ .w = 800, .h = 440 },
    };
    const base_bar: InfobarModel = .{
        .visible_pos = 1,
        .visible_count = 3,
        .is_loading = false,
        .filename = "a.jpg",
        .is_raw_jpeg_pair = false,
        .classification = .unflagged,
        .view_mode = .default,
        .image_w = 100,
        .image_h = 200,
        .zoom_factor = 1.0,
        .fit_mode = .full,
        .is_manual_zoom = false,
        .scale_filter = .linear,
        .rotation_deg = 0.0,
        .has_edits = false,
        .compare_original = false,
        .slideshow_active = false,
        .slideshow_paused = false,
        .notification = "",
    };
    const k0 = UiRenderKey.init(layout, .bottom, .none, base_bar, .none);
    var changed_bar = base_bar;
    changed_bar.filename = "b.jpg";
    const k_bar = UiRenderKey.init(layout, .bottom, .none, changed_bar, .none);
    try std.testing.expect(!UiRenderKey.eql(k0, k_bar));

    const k_det1 = UiRenderKey.init(layout, .bottom, .none, base_bar, .{
        .details = .{
            .filename = "a.jpg",
            .source_path = "/tmp/a.jpg",
            .width = 100,
            .height = 200,
            .file_size_bytes = 42,
            .classification = .unflagged,
            .zoom_pct = 100,
            .rotation_deg = 0,
            .filter_name = "linear",
        },
    });
    const k_det2 = UiRenderKey.init(layout, .bottom, .none, base_bar, .{
        .details = .{
            .filename = "a.jpg",
            .source_path = "/tmp/a.jpg",
            .width = 100,
            .height = 200,
            .file_size_bytes = 99,
            .classification = .unflagged,
            .zoom_pct = 100,
            .rotation_deg = 0,
            .filter_name = "linear",
        },
    });
    try std.testing.expect(!UiRenderKey.eql(k_det1, k_det2));

    const k_stats1 = UiRenderKey.init(layout, .bottom, .none, base_bar, .{
        .stats = .{
            .protocol_label = "kitty",
            .quality_stats = .{ .full_only = 10.0 },
            .viewport_cols = 80,
            .viewport_rows = 22,
            .viewport_px_w = 800,
            .viewport_px_h = 440,
            .cell_px_w = 10,
            .cell_px_h = 20,
            .gpu_pass_ms = 1.0,
            .term_encode_ms = 2.0,
            .read_ms = 0.5,
            .decode_ms = 3.0,
            .upload_ms = 0.5,
            .vram_bytes = 1024,
            .cached_entries = 1,
            .total_images = 3,
            .debug_show_thumb = false,
        },
    });
    const k_stats2 = UiRenderKey.init(layout, .bottom, .none, base_bar, .{
        .stats = .{
            .protocol_label = "kitty",
            .quality_stats = .{ .full_only = 10.0 },
            .viewport_cols = 80,
            .viewport_rows = 22,
            .viewport_px_w = 800,
            .viewport_px_h = 440,
            .cell_px_w = 10,
            .cell_px_h = 20,
            .gpu_pass_ms = 1.0,
            .term_encode_ms = 2.0,
            .read_ms = 0.5,
            .decode_ms = 3.0,
            .upload_ms = 0.5,
            .vram_bytes = 2048,
            .cached_entries = 1,
            .total_images = 3,
            .debug_show_thumb = false,
        },
    });
    try std.testing.expect(!UiRenderKey.eql(k_stats1, k_stats2));

    var pal = try PaletteState.init(std.testing.allocator);
    defer pal.deinit(std.testing.allocator);
    const k_pal1 = UiRenderKey.init(layout, .bottom, .none, base_bar, .{
        .palette = .{ .state = &pal, .playlist_len = 3 },
    });
    pal.selected_idx = 2;
    const k_pal2 = UiRenderKey.init(layout, .bottom, .none, base_bar, .{
        .palette = .{ .state = &pal, .playlist_len = 3 },
    });
    try std.testing.expect(!UiRenderKey.eql(k_pal1, k_pal2));
}
