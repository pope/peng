const geom = @import("geom");
const gpu_pkg = @import("gpu");
const intents = @import("intents");
const palette_pkg = @import("palette");
const probe = @import("probe");
const renderer = @import("renderer.zig");
const state = @import("state");
const std = @import("std");
const text_utils = @import("text_utils.zig");
const theme = @import("theme.zig");
const view_model = @import("view_model.zig");

const atlas_size = gpu_pkg.text_cache.atlas_size;
const FloatingPanelKind = state.FloatingPanelKind;
const formatSize = text_utils.formatSize;
const FRect = geom.FRect;
const getSpec = intents.getSpec;
const LogicalDims = geom.LogicalDims;
const max_font_size_pages = gpu_pkg.text_cache.max_font_size_pages;
const measureText = text_utils.measureText;
const MeasureTextUserData = text_utils.MeasureTextUserData;
const PaletteState = palette_pkg.PaletteState;
const truncateDirectory = text_utils.truncateDirectory;
const truncateFilename = text_utils.truncateFilename;
const UiDrawList = renderer.UiDrawList;
const UiViewModel = view_model.UiViewModel;

fn renderStatRow(
    list: *UiDrawList,
    cursor_x: f32,
    cursor_y: f32,
    content_w: f32,
    label: []const u8,
    value: []const u8,
    measure_data: *const MeasureTextUserData,
) !void {
    var row_rect: FRect = .{
        .x = cursor_x,
        .y = cursor_y,
        .w = content_w,
        .h = 20.0,
    };
    var label_rect = row_rect.cutLeft(145.0);
    label_rect.h = measureText(label, 0, 13, measure_data).h;
    var value_rect = row_rect;
    value_rect.h = measureText(value, 0, 13, measure_data).h;

    try list.addText(label_rect, .{
        .text = label,
        .color = theme.subtext0,
        .font_size = 13,
        .font_id = 0,
    });
    try list.addText(value_rect, .{
        .text = value,
        .color = theme.text,
        .font_size = 13,
        .font_id = 0,
    });
}

const HudCard = struct {
    list: *UiDrawList,
    card_x: f32,
    card_y: f32,
    card_w: f32,
    content_x: f32,
    content_w: f32,
    cursor_y: f32,
    bg_idx: usize,
    close_rect: FRect,
    measure_data: *const MeasureTextUserData,
    finished: bool = false,

    fn begin(
        list: *UiDrawList,
        card_x: f32,
        card_y: f32,
        card_w: f32,
        title: []const u8,
        measure_data: *const MeasureTextUserData,
    ) !HudCard {
        const content_x = card_x + 14.0;
        const content_w = card_w - 28.0;
        const header_y = card_y + 12.0;
        const bg_idx = try list.reserve();
        const close_rect = try renderFloatingHudHeader(
            list,
            content_x,
            header_y,
            content_w,
            title,
            measure_data,
        );
        return .{
            .list = list,
            .card_x = card_x,
            .card_y = card_y,
            .card_w = card_w,
            .content_x = content_x,
            .content_w = content_w,
            .cursor_y = header_y + 24.0,
            .bg_idx = bg_idx,
            .close_rect = close_rect,
            .measure_data = measure_data,
        };
    }

    fn addRow(
        self: *HudCard,
        label: []const u8,
        value: []const u8,
    ) !void {
        std.debug.assert(!self.finished);
        self.cursor_y += 6.0;
        try renderStatRow(
            self.list,
            self.content_x,
            self.cursor_y,
            self.content_w,
            label,
            value,
            self.measure_data,
        );
        self.cursor_y += 20.0;
    }

    fn finish(
        self: *HudCard,
        interaction: *state.InteractionState,
        panel: FloatingPanelKind,
        enable_blur: bool,
    ) !void {
        std.debug.assert(!self.finished);
        self.finished = true;
        const card_rect: FRect = .{
            .x = self.card_x,
            .y = self.card_y,
            .w = self.card_w,
            .h = (self.cursor_y - self.card_y) + 12.0,
        };
        self.list.set(self.bg_idx, .{
            .rect = card_rect,
            .payload = .{
                .rectangle = .{
                    .background_color = theme.base_translucent,
                    .corner_radius = .all(10),
                    .tag = if (enable_blur) .blurred_surface else .none,
                },
            },
        });
        try self.list.addBorder(card_rect, .{
            .color = theme.surface0,
            .width = .all(1),
            .corner_radius = .all(10),
        });
        interaction.setFloatingPanelRects(panel, .{
            .card = card_rect,
            .close_btn = self.close_rect,
        });
    }
};

fn renderFloatingHudHeader(
    list: *UiDrawList,
    cursor_x: f32,
    cursor_y: f32,
    content_w: f32,
    title: []const u8,
    measure_data: *const MeasureTextUserData,
) !FRect {
    const title_w = content_w - 24.0;
    const title_h = measureText(title, 0, 16, measure_data).h;
    try list.addText(.{
        .x = cursor_x,
        .y = cursor_y,
        .w = title_w,
        .h = title_h,
    }, .{
        .text = title,
        .color = theme.mauve,
        .font_size = 16,
        .font_id = 0,
    });

    const close_rect: FRect = .{
        .x = cursor_x + content_w - 24.0,
        .y = cursor_y,
        .w = 24.0,
        .h = 24.0,
    };
    try list.addRect(close_rect, .{
        .background_color = theme.surface0,
        .corner_radius = .all(12),
    });
    try list.addCloseIcon(close_rect.centered(7.0, 7.0), .{
        .color = theme.text,
        .stroke_width = 1.25,
    });

    return close_rect;
}

fn getRawContainerName(mime_type: []const u8, filename: []const u8) []const u8 {
    if (probe.ImageFormat.fromMimeType(mime_type).rawContainerName()) |name| {
        return name;
    }
    const ext = std.Io.Dir.path.extension(filename);
    if (probe.ImageFormat.fromExtension(ext).rawContainerName()) |name| {
        return name;
    }
    return "Camera RAW";
}

fn renderInfoOverlay(
    interaction: *state.InteractionState,
    list: *UiDrawList,
    ui_model: UiViewModel,
    draw_dims: LogicalDims,
    frame_allocator: std.mem.Allocator,
    measure_data: *const MeasureTextUserData,
) !void {
    if (!ui_model.overlays.info_panel.visible) return;

    var filename: []const u8 = "None";
    var display_dir: []const u8 = "N/A";
    var raw_container_candidate: []const u8 = "";
    const current_entry = ui_model.current_entry;

    if (ui_model.currentIndex()) |idx| {
        if (ui_model.getMediaEntry(idx)) |media| {
            switch (media) {
                .archive_entry => |a| {
                    const page_base = std.Io.Dir.path.basename(a.entry_name);
                    const arch_base = std.Io.Dir.path.basename(a.archive_path);
                    raw_container_candidate = a.entry_name;
                    filename = try frame_allocator.print(
                        "{s} (Page {d}/{d})",
                        .{ page_base, idx + 1, ui_model.totalImages() },
                    );
                    display_dir = try frame_allocator.print(
                        "Archive: {s}",
                        .{arch_base},
                    );
                },
                .filesystem => |f| {
                    raw_container_candidate = f.path;
                    filename = std.Io.Dir.path.basename(f.path);
                    display_dir = std.Io.Dir.path.dirname(f.path) orelse ".";
                },
                .pair => |p| {
                    raw_container_candidate = p.raw_path;
                    const raw_base = std.Io.Dir.path.basename(p.raw_path);
                    filename = try frame_allocator.print(
                        "{s} [RAW+JPG]",
                        .{raw_base},
                    );
                    display_dir =
                        std.Io.Dir.path.dirname(p.raw_path) orelse ".";
                },
            }
        }
    }

    const max_value_w: f32 = 200.0;
    const font_size_u16: u16 = 13;
    filename = truncateFilename(
        frame_allocator,
        filename,
        max_value_w,
        font_size_u16,
        measure_data,
    );
    display_dir = truncateDirectory(
        frame_allocator,
        display_dir,
        max_value_w,
        font_size_u16,
        measure_data,
    );

    var disk_size_str: []const u8 = "N/A";
    var mime_type: []const u8 = "N/A";
    var res_str: []const u8 = "N/A";
    var raw_res_str: ?[]const u8 = null;
    var is_raw_image = false;
    const z_val = ui_model.viewport.zoom_factor.get();
    var screen_w = draw_dims.w;
    var screen_h = draw_dims.h;
    if (current_entry) |entry| {
        const auth = entry.getAuthoritativeDims();
        if (auth.w > 0.0 and auth.h > 0.0) {
            const is_swapped = state.view_transform.isAngle90or270(
                ui_model.viewport.rotation_angle,
            );
            const w = if (is_swapped) auth.h else auth.w;
            const h = if (is_swapped) auth.w else auth.h;
            screen_w = w * z_val;
            screen_h = h * z_val;
        }
    }
    const screen_str = try frame_allocator.print(
        "{d:.0}x{d:.0} px",
        .{ screen_w, screen_h },
    );

    if (current_entry) |entry| {
        is_raw_image = entry.metadata.raw_metadata.isRaw();
        if (entry.metadata.raw_metadata.getSensorDims()) |s_dims| {
            if (s_dims.w > 0 and s_dims.h > 0) {
                const raw_mp = (s_dims.w * s_dims.h) / 1_000_000.0;
                raw_res_str = try frame_allocator.print(
                    "{d:.0}x{d:.0} ({d:.2} MP)",
                    .{ s_dims.w, s_dims.h, raw_mp },
                );
            }
        }
        switch (entry.resident.asset.displayView()) {
            .cpu => |asset| {
                mime_type = asset.cpu.mime_type;
                disk_size_str = try formatSize(
                    frame_allocator,
                    asset.cpu.size_bytes,
                );
                const megapixels = (asset.cpu.w * asset.cpu.h) / 1_000_000.0;
                const is_raw = entry.metadata.raw_metadata.isRaw();
                const prev_suffix = if (is_raw) " [PREVIEW]" else "";
                res_str = try frame_allocator.print(
                    "{d:.0}x{d:.0} ({d:.2} MP){s}",
                    .{ asset.cpu.w, asset.cpu.h, megapixels, prev_suffix },
                );
            },
            .gpu => |gpu| {
                mime_type = gpu.mime_type;
                disk_size_str = try formatSize(frame_allocator, gpu.size_bytes);
                const megapixels = (gpu.w * gpu.h) / 1_000_000.0;
                const is_raw = entry.metadata.raw_metadata.isRaw();
                const prev_suffix = if (is_raw) " [PREVIEW]" else "";
                res_str = try frame_allocator.print(
                    "{d:.0}x{d:.0} ({d:.2} MP){s}",
                    .{ gpu.w, gpu.h, megapixels, prev_suffix },
                );
            },
            .none => switch (entry.inflight) {
                .idle => {},
                .queued_decode, .decoding, .uploading => {
                    disk_size_str = "Loading...";
                    mime_type = "Loading...";
                    if (entry.metadata.raw_metadata.isRaw()) {
                        res_str = "Loading preview...";
                    } else if (entry.metadata.full_dims) |fd| {
                        const megapixels = (fd.w * fd.h) / 1_000_000.0;
                        res_str = try frame_allocator.print(
                            "{d:.0}x{d:.0} ({d:.2} MP)",
                            .{ fd.w, fd.h, megapixels },
                        );
                    } else {
                        res_str = "Loading...";
                    }
                },
            },
            .failed => {
                disk_size_str = "Failed";
                mime_type = "Failed";
                res_str = "Failed";
            },
        }
    }

    const pixel_zoom_pct = z_val * 100.0;
    const zoom_str = try frame_allocator.print(
        "{d:.1}x ({d:.0}%)",
        .{ z_val, pixel_zoom_pct },
    );

    const pan_str = try frame_allocator.print(
        "{d:.0}, {d:.0} px",
        .{ ui_model.viewport.pan_x, ui_model.viewport.pan_y },
    );
    const rot_str = try frame_allocator.print(
        "{d:.0}°",
        .{ui_model.viewport.rotation_angle},
    );

    var thumb_info_str: []const u8 = "N/A";
    if (current_entry) |entry| {
        var is_jpeg = std.mem.eql(u8, mime_type, "image/jpeg");
        if (ui_model.currentMediaEntry()) |media| {
            const ext = std.Io.Dir.path.extension(media.getBasename());
            if (std.ascii.eqlIgnoreCase(ext, ".jpg") or
                std.ascii.eqlIgnoreCase(ext, ".jpeg"))
            {
                is_jpeg = true;
            }
        }
        if (entry.resident.thumbnail.getInfo()) |info| {
            thumb_info_str = try frame_allocator.print(
                "{s} ({d:.0}x{d:.0} px)",
                .{ info.source.infoLabel(), info.w, info.h },
            );
        } else if (entry.metadata.raw_metadata.isRaw()) {
            thumb_info_str = "None (Preview JPEG used)";
        } else if (is_jpeg) {
            thumb_info_str = "None (Full decode used)";
        } else {
            thumb_info_str = "None";
        }
    }

    var hud = try HudCard.begin(
        list,
        ui_model.overlays.info_panel.offset_x,
        ui_model.overlays.info_panel.offset_y,
        380.0,
        "Info Overlay",
        measure_data,
    );

    // Info details
    try hud.addRow("File Name", filename);
    try hud.addRow("Directory", display_dir);
    if (is_raw_image) {
        const container_lookup = if (raw_container_candidate.len > 0)
            raw_container_candidate
        else
            filename;
        try hud.addRow(
            "Container",
            getRawContainerName(mime_type, container_lookup),
        );
        try hud.addRow("Preview MIME", "image/jpeg");
        try hud.addRow("Resolution", res_str);
        if (raw_res_str) |raw_str| {
            try hud.addRow("RAW Sensor", raw_str);
        }
    } else {
        try hud.addRow("MIME Type", mime_type);
        try hud.addRow("Resolution", res_str);
    }
    try hud.addRow("Size on Disk", disk_size_str);
    try hud.addRow("Rendered Size", screen_str);
    try hud.addRow("Scale Mode", ui_model.viewport.fit_mode.label());
    const reading_dir_str = if (ui_model.manga_mode)
        "Right-to-Left (Manga)"
    else
        "Left-to-Right (Standard)";
    try hud.addRow("Reading Order", reading_dir_str);
    try hud.addRow("Zoom Level", zoom_str);
    try hud.addRow("Pan Offset", pan_str);
    try hud.addRow("Rotation", rot_str);
    try hud.addRow("Scaling Filter", ui_model.viewport.scale_filter.label());

    // Photographic adjustments (always show Brightness/Contrast, plus
    // any non-default adjustments)
    inline for (std.enums.values(intents.EditParam)) |p| {
        if (p == .brightness or p == .contrast or
            !ui_model.viewport.edits.isParamDefault(p))
        {
            const spec = getSpec(p);
            const val_str = try intents.formatEditParamValueAlloc(
                frame_allocator,
                spec,
                ui_model.viewport.edits.get(p),
            );
            try hud.addRow(spec.label, val_str);
        }
    }
    if (ui_model.viewport.compare_original) {
        try hud.addRow("Compare Mode", "Before (Original)");
    }
    try hud.addRow("EXIF Thumbnail", thumb_info_str);
    try hud.addRow(
        "Classification",
        ui_model.currentClassification().label(),
    );
    try hud.addRow("View Filter", ui_model.view_mode.label());

    try hud.finish(interaction, .info, ui_model.overlays.enable_blur);
}

fn renderAtlasOverlay(
    interaction: *state.InteractionState,
    list: *UiDrawList,
    ui_model: UiViewModel,
    win_dims: LogicalDims,
    frame_allocator: std.mem.Allocator,
    measure_data: *const MeasureTextUserData,
) !void {
    if (!ui_model.overlays.atlas_panel.visible) return;

    const atlas_f: f32 = @floatFromInt(atlas_size);
    const max_by_win = @min(win_dims.w, win_dims.h) * 0.75;
    const preview_size = @round(@max(128.0, @min(atlas_f, max_by_win)));
    const content_w = @max(352.0, preview_size);
    var hud = try HudCard.begin(
        list,
        ui_model.overlays.atlas_panel.offset_x,
        ui_model.overlays.atlas_panel.offset_y,
        content_w + 28.0,
        "Font Atlas Debug",
        measure_data,
    );

    const rm = ui_model.render_metrics;
    const used_h = rm.atlas_used_h;
    const used_pct = (@as(f32, @floatFromInt(used_h)) * 100.0) / atlas_f;
    const atlas_mb: f64 =
        @as(f64, @floatFromInt(atlas_size * atlas_size)) / (1024.0 * 1024.0);
    const tex_str = try frame_allocator.print(
        "{d}x{d} R8_UNORM ({d:.1} MB)",
        .{ atlas_size, atlas_size, atlas_mb },
    );
    const shelf_str = try frame_allocator.print(
        "x={d}, y={d} ({d}/{d} px, {d:.1}%)",
        .{ rm.atlas_shelf_x, rm.atlas_shelf_y, used_h, atlas_size, used_pct },
    );
    const pages_str = try frame_allocator.print(
        "{d} / {d}",
        .{ rm.atlas_page_count, max_font_size_pages },
    );
    const glyphs_str = try frame_allocator.print(
        "{d} ASCII + {d} Unicode",
        .{ rm.atlas_ascii_glyphs, rm.atlas_unicode_glyphs },
    );

    try hud.addRow("Atlas Texture", tex_str);
    try hud.addRow("Shelf Cursor", shelf_str);
    try hud.addRow("Font Size Pages", pages_str);
    try hud.addRow("Cached Glyphs", glyphs_str);

    hud.cursor_y += 6.0;
    const preview_rect: FRect = .{
        .x = hud.content_x + @round((hud.content_w - preview_size) * 0.5),
        .y = hud.cursor_y,
        .w = preview_size,
        .h = preview_size,
    };
    try list.addRect(preview_rect, .{
        .background_color = theme.crust,
        .corner_radius = .all(4),
    });
    try list.addAtlasPreview(preview_rect, theme.text);
    if (used_h > 0 and used_h <= atlas_size) {
        const wy = preview_rect.y +
            (@as(f32, @floatFromInt(used_h)) / atlas_f) * preview_rect.h;
        try list.addRect(.{
            .x = preview_rect.x,
            .y = wy,
            .w = preview_rect.w,
            .h = 1.0,
        }, .{
            .background_color = theme.withAlpha(theme.blue, 0.65),
        });
    }
    try list.addBorder(preview_rect, .{
        .color = theme.surface1,
        .width = .all(1),
        .corner_radius = .all(4),
    });
    hud.cursor_y += preview_size;

    try hud.finish(interaction, .atlas, ui_model.overlays.enable_blur);
}

/// Emits UI draw commands for the image metadata panel and performance overlay.
pub fn renderStatsOverlay(
    interaction: *state.InteractionState,
    list: *UiDrawList,
    ui_model: UiViewModel,
    win_dims: LogicalDims,
    draw_dims: LogicalDims,
    frame_allocator: std.mem.Allocator,
    measure_data: *const MeasureTextUserData,
) !void {
    try renderInfoOverlay(
        interaction,
        list,
        ui_model,
        draw_dims,
        frame_allocator,
        measure_data,
    );
    try renderAtlasOverlay(
        interaction,
        list,
        ui_model,
        win_dims,
        frame_allocator,
        measure_data,
    );
    if (!ui_model.overlays.stats_panel.visible) return;

    const current_entry = ui_model.current_entry;

    var mem_size_str: []const u8 = "N/A";
    var read_str: []const u8 = "N/A";
    var decode_str: []const u8 = "N/A";
    var convert_str: []const u8 = "N/A";
    var upload_str: []const u8 = "N/A";

    if (current_entry) |entry| {
        switch (entry.resident.asset.displayView()) {
            .cpu => |asset| {
                read_str = try frame_allocator.print(
                    "{d:.2} ms",
                    .{asset.cpu.decode.read_time_ms},
                );
                decode_str = try frame_allocator.print(
                    "{d:.2} ms",
                    .{asset.cpu.decode.decode_time_ms},
                );
                convert_str = try frame_allocator.print(
                    "{d:.2} ms",
                    .{asset.cpu.decode.conversion_time_ms},
                );
            },
            .gpu => |gpu| {
                mem_size_str = try formatSize(
                    frame_allocator,
                    gpu.ingest.memory_size_bytes,
                );
                read_str = try frame_allocator.print(
                    "{d:.2} ms",
                    .{gpu.decode.read_time_ms},
                );
                decode_str = try frame_allocator.print(
                    "{d:.2} ms",
                    .{gpu.decode.decode_time_ms},
                );
                convert_str = try frame_allocator.print(
                    "{d:.2} ms",
                    .{gpu.decode.conversion_time_ms},
                );
                upload_str = try frame_allocator.print(
                    "{d:.2} ms",
                    .{gpu.ingest.upload_time_ms},
                );
            },
            .none => switch (entry.inflight) {
                .idle => {},
                .queued_decode, .decoding, .uploading => {
                    mem_size_str = "Loading...";
                    read_str = "Loading...";
                    decode_str = "Loading...";
                    convert_str = "Loading...";
                    upload_str = "Loading...";
                },
            },
            .failed => {
                mem_size_str = "Failed";
                read_str = "Failed";
                decode_str = "Failed";
                convert_str = "Failed";
                upload_str = "Failed";
            },
        }
    }

    var hud = try HudCard.begin(
        list,
        win_dims.w - 380.0 + ui_model.overlays.stats_panel.offset_x,
        ui_model.overlays.stats_panel.offset_y,
        380.0,
        "Stats for Nerds",
        measure_data,
    );

    // Stats details
    const s = ui_model.stats;
    const img = s.active_image;

    if (current_entry) |entry| {
        if (entry.metadata.raw_metadata.isRaw()) {
            try hud.addRow("Source Mode", "RAW Embedded Preview");
            if (entry.metadata.raw_metadata.getSensorDims()) |s_dims| {
                if (s_dims.w > 0 and s_dims.h > 0) {
                    const raw_mp = (s_dims.w * s_dims.h) / 1_000_000.0;
                    const r_str = try frame_allocator.print(
                        "{d:.0}x{d:.0} ({d:.2} MP)",
                        .{ s_dims.w, s_dims.h, raw_mp },
                    );
                    try hud.addRow("RAW Sensor", r_str);
                }
            }
        }
    }

    const hit_str = if (s.current_image_cache_hit) "Yes" else "No";
    try hud.addRow("Cache Hit", hit_str);
    try hud.addRow("Memory Size", mem_size_str);

    const formatted_total_vram =
        try formatSize(frame_allocator, s.total_vram_bytes);
    const total_vram_str = try frame_allocator.print(
        "{s} / 1024 MB ({d} slots)",
        .{ formatted_total_vram, s.cached_slot_count },
    );
    try hud.addRow("Total Cache VRAM", total_vram_str);

    const workers_str = try frame_allocator.print(
        "{d} / {d}",
        .{ s.active_decode_threads, s.max_decode_threads },
    );
    try hud.addRow("Decode Workers", workers_str);

    try hud.addRow("Disk Read Time", read_str);
    if (img.decode) |dec| {
        switch (dec.archive) {
            .none => {},
            .archive => |arch| {
                const cbz_time_str = try frame_allocator.print(
                    "{d:.2} ms",
                    .{arch.decompress_time_ms},
                );
                try hud.addRow("CBZ Extract Time", cbz_time_str);
                const comp_size_str = try formatSize(
                    frame_allocator,
                    arch.compressed_size_bytes,
                );
                try hud.addRow("Compressed Size", comp_size_str);
            },
        }
    }
    try hud.addRow("Decode Time", decode_str);
    try hud.addRow("Convert Time", convert_str);
    try hud.addRow("GPU Upload", upload_str);

    if (img.ingest) |ing| {
        const upload_mode_str: []const u8 = switch (ing.mode) {
            .direct => "Direct VRAM",
            .fallback => "CPU Downscale Fallback",
        };
        try hud.addRow("GPU Upload Mode", upload_mode_str);
        switch (ing.mode) {
            .direct => {},
            .fallback => |fb| {
                const fallback_time_str = try frame_allocator.print(
                    "{d:.2} ms",
                    .{fb.fallback_time_ms},
                );
                try hud.addRow("CPU Fallback Time", fallback_time_str);
            },
        }
    } else {
        try hud.addRow("GPU Upload Mode", "N/A");
    }

    const thumb_time_str: []const u8 = if (img.has_thumb)
        try frame_allocator.print(
            "{d:.2} ms ({s})",
            .{ img.thumb_upload_time_ms, img.thumb_source.shortLabel() },
        )
    else
        "N/A";
    try hud.addRow("Thumb Load Time", thumb_time_str);

    const ts = s.thumbs;
    const thumb_hits_str = if (ts.totalLookups() > 0)
        try frame_allocator.print(
            "{d} Hdr / {d} Pos / {d} Cache / {d} Miss",
            .{
                ts.header_hits,
                ts.positional_hits,
                ts.cache_hits,
                ts.misses,
            },
        )
    else
        "0 Hdr / 0 Pos / 0 Cache / 0 Miss";
    try hud.addRow("Thumb Hit Ratio", thumb_hits_str);

    const thumb_writes_str = if (ts.cache_write_queued > 0)
        try frame_allocator.print(
            "{d} Written ({d} Queued)",
            .{ ts.cache_writes, ts.cache_write_queued },
        )
    else
        try frame_allocator.print("{d} Written", .{ts.cache_writes});
    try hud.addRow("Thumb Cache Writes", thumb_writes_str);

    if (img.ingest) |ing| {
        const mipmap_status_str: []const u8 = switch (ing.mipmaps) {
            .disabled => "Disabled (1 Level)",
            .generated => |mip| try frame_allocator.print(
                "Enabled ({d} Levels)",
                .{mip.num_levels},
            ),
        };
        try hud.addRow("Mipmap Status", mipmap_status_str);

        const mipmap_time_str: []const u8 = switch (ing.mipmaps) {
            .disabled => "0.00 ms",
            .generated => |mip| try frame_allocator.print(
                "{d:.2} ms",
                .{mip.generate_time_ms},
            ),
        };
        try hud.addRow("Mipmap Gen", mipmap_time_str);
    } else {
        try hud.addRow("Mipmap Status", "N/A");
        try hud.addRow("Mipmap Gen", "N/A");
    }

    const frame_total_str = try frame_allocator.print(
        "{d:.2} ± {d:.2} ms (max {d:.2})",
        .{ s.frame.total.mean, s.frame.total.stdev, s.frame.total.max },
    );
    const frame_ingest_str = try frame_allocator.print(
        "{d:.2} ms (max {d:.2})",
        .{ s.frame.ingest.mean, s.frame.ingest.max },
    );
    const frame_intents_str = try frame_allocator.print(
        "{d:.2} ms (max {d:.2})",
        .{ s.frame.intents.mean, s.frame.intents.max },
    );
    const frame_sync_str = try frame_allocator.print(
        "{d:.2} ms (max {d:.2})",
        .{ s.frame.sync.mean, s.frame.sync.max },
    );
    const frame_layout_str = try frame_allocator.print(
        "{d:.2} ms (max {d:.2})",
        .{ s.frame.ui_layout.mean, s.frame.ui_layout.max },
    );
    const frame_encode_str = try frame_allocator.print(
        "{d:.2} ms (max {d:.2})",
        .{ s.frame.gpu_encode.mean, s.frame.gpu_encode.max },
    );
    const frame_wait_str = try frame_allocator.print(
        "{d:.2} ms (max {d:.2})",
        .{ s.frame.swapchain_wait.mean, s.frame.swapchain_wait.max },
    );
    const fps_str: []const u8 = switch (s.frame.present) {
        .active => |fps| try frame_allocator.print("{d:.1} FPS", .{fps}),
        .idle => |idle| if (idle.last_fps) |last|
            try frame_allocator.print("Idle (last {d:.1} FPS)", .{last})
        else
            "Idle",
    };
    try hud.addRow("Frame Rate", fps_str);
    try hud.addRow("Frame CPU", frame_total_str);
    try hud.addRow("  1. Ingest", frame_ingest_str);
    try hud.addRow("  2a. Intents", frame_intents_str);
    try hud.addRow("  2b. Sync/Upload", frame_sync_str);
    try hud.addRow("  3a. UI Layout", frame_layout_str);
    try hud.addRow("  3b. GPU Encode", frame_encode_str);
    try hud.addRow("Swapchain Wait", frame_wait_str);

    const rm = ui_model.render_metrics;
    const ui_batches_str = try frame_allocator.print(
        "{d}",
        .{rm.last_ui_batch_count},
    );
    const ui_verts_str = try frame_allocator.print(
        "{d}",
        .{rm.last_ui_vertex_count},
    );
    try hud.addRow("UI Batches", ui_batches_str);
    try hud.addRow("UI Vertices", ui_verts_str);

    try hud.finish(interaction, .stats, ui_model.overlays.enable_blur);
}

test "getRawContainerName - format detection" {
    // MIME type matches
    try std.testing.expectEqualStrings(
        "RAW (Fujifilm RAF)",
        getRawContainerName("image/x-fuji-raf", "sample"),
    );
    try std.testing.expectEqualStrings(
        "RAW (Sony ARW)",
        getRawContainerName("image/x-sony-arw", "sample"),
    );
    try std.testing.expectEqualStrings(
        "RAW (Canon CR2)",
        getRawContainerName("image/x-canon-cr2", "sample"),
    );
    try std.testing.expectEqualStrings(
        "RAW (Nikon NEF)",
        getRawContainerName("image/x-nikon-nef", "sample"),
    );
    try std.testing.expectEqualStrings(
        "RAW (Adobe DNG)",
        getRawContainerName("image/x-adobe-dng", "sample"),
    );
    try std.testing.expectEqualStrings(
        "RAW (Olympus ORF)",
        getRawContainerName("image/x-olympus-orf", "sample"),
    );
    try std.testing.expectEqualStrings(
        "RAW (Panasonic RW2)",
        getRawContainerName("image/x-panasonic-rw2", "sample"),
    );
    try std.testing.expectEqualStrings(
        "RAW (Pentax PEF)",
        getRawContainerName("image/x-pentax-pef", "sample"),
    );

    // Filename extension matches (lowercase and uppercase)
    try std.testing.expectEqualStrings("RAW (Fujifilm RAF)", getRawContainerName("", "photo.raf"));
    try std.testing.expectEqualStrings("RAW (Fujifilm RAF)", getRawContainerName("", "PHOTO.RAF"));
    try std.testing.expectEqualStrings("RAW (Sony ARW)", getRawContainerName("", "photo.arw"));
    try std.testing.expectEqualStrings("RAW (Sony ARW)", getRawContainerName("", "PHOTO.ARW"));
    try std.testing.expectEqualStrings("RAW (Canon CR2)", getRawContainerName("", "photo.cr2"));
    try std.testing.expectEqualStrings("RAW (Nikon NEF)", getRawContainerName("", "photo.nef"));
    try std.testing.expectEqualStrings("RAW (Adobe DNG)", getRawContainerName("", "photo.dng"));
    try std.testing.expectEqualStrings("RAW (Olympus ORF)", getRawContainerName("", "photo.orf"));
    try std.testing.expectEqualStrings("RAW (Panasonic RW2)", getRawContainerName("", "photo.rw2"));
    try std.testing.expectEqualStrings("RAW (Pentax PEF)", getRawContainerName("", "photo.pef"));

    // Fallback
    try std.testing.expectEqualStrings("Camera RAW", getRawContainerName("", "photo.xyz"));
    try std.testing.expectEqualStrings(
        "Camera RAW",
        getRawContainerName("image/jpeg", "photo.jpg"),
    );
}

test "renderStatsOverlay emits per-phase frame timings and max spikes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const frame_alloc = arena.allocator();

    var pal_state = try PaletteState.init(std.testing.allocator);
    defer pal_state.deinit(std.testing.allocator);

    var interaction_inst: state.InteractionState = .{};
    interaction_inst.beginFrameLayout();

    var overlays: state.OverlayState = .{};
    overlays.stats_panel.visible = true;

    const model: UiViewModel = .{
        .is_fullscreen = false,
        .is_loading_files = false,
        .overlays = overlays,
        .viewport = .{},
        .palette = &pal_state,
        .stats = .{
            .frame = .{
                .ingest = .{ .mean = 0.42, .stdev = 0.05, .max = 0.89 },
                .intents = .{ .mean = 0.15, .stdev = 0.02, .max = 0.30 },
                .sync = .{ .mean = 1.25, .stdev = 0.10, .max = 2.50 },
                .ui_layout = .{ .mean = 0.88, .stdev = 0.10, .max = 1.60 },
                .gpu_encode = .{ .mean = 1.30, .stdev = 0.15, .max = 2.50 },
                .swapchain_wait = .{
                    .mean = 14.20,
                    .stdev = 0.50,
                    .max = 16.40,
                },
                .total = .{ .mean = 4.00, .stdev = 0.31, .max = 6.75 },
            },
        },
        .render_metrics = .{
            .last_ui_batch_count = 5,
            .last_ui_vertex_count = 240,
        },
    };

    var draw_list: UiDrawList = .{ .allocator = frame_alloc };
    const measure_data: MeasureTextUserData = .{};
    const dims: LogicalDims = .{ .w = 1024.0, .h = 768.0 };
    try renderStatsOverlay(
        &interaction_inst,
        &draw_list,
        model,
        dims,
        dims,
        frame_alloc,
        &measure_data,
    );

    const stats_rects = interaction_inst.getFloatingPanelRects(.stats) orelse
        return error.TestExpectedStatsCard;
    const card = stats_rects.card;
    try std.testing.expectEqual(@as(f32, 380.0), card.w);
    try std.testing.expect(card.h > 0.0);

    const expected = [_][]const u8{
        "Frame Rate",
        "Idle",
        "Frame CPU",
        "4.00 ± 0.31 ms (max 6.75)",
        "  1. Ingest",
        "0.42 ms (max 0.89)",
        "  2a. Intents",
        "0.15 ms (max 0.30)",
        "  2b. Sync/Upload",
        "1.25 ms (max 2.50)",
        "  3a. UI Layout",
        "0.88 ms (max 1.60)",
        "  3b. GPU Encode",
        "1.30 ms (max 2.50)",
        "Swapchain Wait",
        "14.20 ms (max 16.40)",
        "UI Batches",
        "5",
        "UI Vertices",
        "240",
    };

    for (expected) |needle| {
        var found = false;
        for (draw_list.commands.items) |cmd| {
            switch (cmd.payload) {
                .text => |t| {
                    if (std.mem.eql(u8, t.text, needle)) {
                        found = true;
                        break;
                    }
                },
                .scissor_start,
                .scissor_end,
                .rectangle,
                .border,
                .close_icon,
                .text_runs,
                .image,
                .atlas_preview,
                => {},
            }
        }
        try std.testing.expect(found);
    }
}

fn drawListHasText(draw_list: *const UiDrawList, needle: []const u8) bool {
    for (draw_list.commands.items) |cmd| {
        switch (cmd.payload) {
            .text => |t| {
                if (std.mem.eql(u8, t.text, needle)) return true;
            },
            .scissor_start,
            .scissor_end,
            .rectangle,
            .border,
            .close_icon,
            .text_runs,
            .image,
            .atlas_preview,
            => {},
        }
    }
    return false;
}

test "renderStatsOverlay formats active and settled PresentCadence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const frame_alloc = arena.allocator();

    var pal_state = try PaletteState.init(std.testing.allocator);
    defer pal_state.deinit(std.testing.allocator);

    var overlays: state.OverlayState = .{};
    overlays.stats_panel.visible = true;
    const dims: LogicalDims = .{ .w = 1024.0, .h = 768.0 };
    const measure_data: MeasureTextUserData = .{};

    // 1. Latched swapchain FPS -> "120.0 FPS"
    var interaction_active: state.InteractionState = .{};
    interaction_active.beginFrameLayout();
    var list_active: UiDrawList = .{ .allocator = frame_alloc };
    try renderStatsOverlay(
        &interaction_active,
        &list_active,
        .{
            .is_fullscreen = false,
            .is_loading_files = false,
            .overlays = overlays,
            .viewport = .{},
            .palette = &pal_state,
            .stats = .{
                .frame = .{
                    .present = .{ .active = 120.0 },
                },
            },
        },
        dims,
        dims,
        frame_alloc,
        &measure_data,
    );
    try std.testing.expect(drawListHasText(&list_active, "Frame Rate"));
    try std.testing.expect(drawListHasText(&list_active, "120.0 FPS"));

    // 2. Settled idle with last FPS -> "Idle (last 120.0 FPS)"
    var interaction_idle: state.InteractionState = .{};
    interaction_idle.beginFrameLayout();
    var list_idle: UiDrawList = .{ .allocator = frame_alloc };
    try renderStatsOverlay(
        &interaction_idle,
        &list_idle,
        .{
            .is_fullscreen = false,
            .is_loading_files = false,
            .overlays = overlays,
            .viewport = .{},
            .palette = &pal_state,
            .stats = .{
                .frame = .{
                    .present = .{
                        .idle = .{ .last_fps = 120.0 },
                    },
                },
            },
        },
        dims,
        dims,
        frame_alloc,
        &measure_data,
    );
    try std.testing.expect(drawListHasText(&list_idle, "Frame Rate"));
    try std.testing.expect(
        drawListHasText(&list_idle, "Idle (last 120.0 FPS)"),
    );
}

test "renderInfoOverlay formats archive, RAW+JPG pair, and failed entries" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const frame_alloc = arena.allocator();

    var pal_state = try PaletteState.init(allocator);
    defer pal_state.deinit(allocator);

    var items: std.MultiArrayList(state.MediaItem) = .empty;
    defer items.deinit(allocator);
    try items.append(allocator, .{
        .id = .fromU32(1),
        .entry = .{
            .archive_entry = .{
                .archive_path = "/books/comic.cbz",
                .entry_name = "ch01/001.png",
            },
        },
        .classification = .pick,
    });
    try items.append(allocator, .{
        .id = .fromU32(2),
        .entry = .{
            .pair = .{
                .raw_path = "/dcim/DSC001.ARW",
                .jpeg_path = "/dcim/DSC001.JPG",
            },
        },
    });
    try items.append(allocator, .{
        .id = .fromU32(3),
        .entry = .{ .filesystem = .{ .path = "/photos/broken.png" } },
    });

    var overlays: state.OverlayState = .{};
    overlays.info_panel.visible = true;
    overlays.info_panel.offset_x = 24.0;
    overlays.info_panel.offset_y = 32.0;
    const draw_dims: LogicalDims = .{ .w = 800.0, .h = 600.0 };
    const measure_data: MeasureTextUserData = .{};

    // 1. Archive entry with manga mode, compare mode, and pick classification.
    var vp1: state.ViewportParams = .{};
    vp1.compare_original = true;
    var inter1: state.InteractionState = .{};
    inter1.beginFrameLayout();
    var list1: UiDrawList = .{ .allocator = frame_alloc };
    try renderInfoOverlay(
        &inter1,
        &list1,
        .{
            .is_fullscreen = false,
            .items = items.slice(),
            .visible_state = .{
                .selected = .{
                    .raw_index = 0,
                    .visible_index = 1,
                    .visible_count = 3,
                    .total_count = 3,
                    .classification = .pick,
                },
            },
            .is_loading_files = false,
            .manga_mode = true,
            .overlays = overlays,
            .viewport = vp1,
            .palette = &pal_state,
        },
        draw_dims,
        frame_alloc,
        &measure_data,
    );
    try std.testing.expect(drawListHasText(&list1, "001.png (Page 1/3)"));
    try std.testing.expect(drawListHasText(&list1, "Archive: comic.cbz"));
    try std.testing.expect(drawListHasText(&list1, "Right-to-Left (Manga)"));
    try std.testing.expect(drawListHasText(&list1, "Compare Mode"));
    try std.testing.expect(drawListHasText(&list1, "Before (Original)"));
    try std.testing.expect(drawListHasText(&list1, "Pick"));
    const info_rects = inter1.getFloatingPanelRects(.info) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(@as(f32, 24.0), info_rects.card.x, 0.001);
    try std.testing.expect(info_rects.card.h > 100.0);

    // 2. RAW+JPG pair with Sony ARW sensor dims while decoding preview.
    var inter2: state.InteractionState = .{};
    inter2.beginFrameLayout();
    var list2: UiDrawList = .{ .allocator = frame_alloc };
    try renderInfoOverlay(
        &inter2,
        &list2,
        .{
            .is_fullscreen = false,
            .items = items.slice(),
            .current_entry = .{
                .metadata = .{
                    .raw_metadata = .init(6000.0, 4000.0),
                },
                .inflight = .{ .uploading = .{} },
            },
            .visible_state = .{
                .selected = .{
                    .raw_index = 1,
                    .visible_index = 2,
                    .visible_count = 3,
                    .total_count = 3,
                    .classification = .unflagged,
                },
            },
            .is_loading_files = false,
            .overlays = overlays,
            .viewport = .{},
            .palette = &pal_state,
        },
        draw_dims,
        frame_alloc,
        &measure_data,
    );
    try std.testing.expect(drawListHasText(&list2, "DSC001.ARW [RAW+JPG]"));
    try std.testing.expect(drawListHasText(&list2, "Container"));
    try std.testing.expect(drawListHasText(&list2, "RAW (Sony ARW)"));
    try std.testing.expect(drawListHasText(&list2, "RAW Sensor"));
    try std.testing.expect(drawListHasText(&list2, "6000x4000 (24.00 MP)"));
    try std.testing.expect(drawListHasText(&list2, "Loading preview..."));
    try std.testing.expect(drawListHasText(&list2, "None (Preview JPEG used)"));

    // 3. Failed filesystem entry displays "Failed" status rows.
    var inter3: state.InteractionState = .{};
    inter3.beginFrameLayout();
    var list3: UiDrawList = .{ .allocator = frame_alloc };
    try renderInfoOverlay(
        &inter3,
        &list3,
        .{
            .is_fullscreen = false,
            .items = items.slice(),
            .current_entry = .{
                .resident = .{ .asset = .failed },
            },
            .visible_state = .{
                .selected = .{
                    .raw_index = 2,
                    .visible_index = 3,
                    .visible_count = 3,
                    .total_count = 3,
                    .classification = .unflagged,
                },
            },
            .is_loading_files = false,
            .overlays = overlays,
            .viewport = .{},
            .palette = &pal_state,
        },
        draw_dims,
        frame_alloc,
        &measure_data,
    );
    try std.testing.expect(drawListHasText(&list3, "broken.png"));
    try std.testing.expect(drawListHasText(&list3, "Failed"));
}

test "renderAtlasOverlay emits atlas metrics, preview, and hit rects" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const frame_alloc = arena.allocator();

    var pal_state = try PaletteState.init(allocator);
    defer pal_state.deinit(allocator);

    var overlays: state.OverlayState = .{};
    overlays.atlas_panel.visible = true;
    overlays.atlas_panel.offset_x = 40.0;
    overlays.atlas_panel.offset_y = 50.0;

    var inter: state.InteractionState = .{};
    inter.beginFrameLayout();
    var list: UiDrawList = .{ .allocator = frame_alloc };
    const measure_data: MeasureTextUserData = .{};
    try renderAtlasOverlay(
        &inter,
        &list,
        .{
            .is_fullscreen = false,
            .is_loading_files = false,
            .overlays = overlays,
            .viewport = .{},
            .palette = &pal_state,
            .render_metrics = .{
                .atlas_shelf_x = 128,
                .atlas_shelf_y = 64,
                .atlas_used_h = 96,
                .atlas_page_count = 3,
                .atlas_ascii_glyphs = 95,
                .atlas_unicode_glyphs = 12,
            },
        },
        .{ .w = 1000.0, .h = 800.0 },
        frame_alloc,
        &measure_data,
    );

    try std.testing.expect(drawListHasText(&list, "Font Atlas Debug"));
    try std.testing.expect(drawListHasText(&list, "95 ASCII + 12 Unicode"));
    try std.testing.expect(drawListHasText(&list, "Atlas Texture"));

    var saw_preview = false;
    for (list.commands.items) |cmd| {
        switch (cmd.payload) {
            .atlas_preview => {
                saw_preview = true;
                try std.testing.expectApproxEqAbs(
                    cmd.rect.w,
                    cmd.rect.h,
                    0.001,
                );
                try std.testing.expect(cmd.rect.w >= 128.0);
            },
            .scissor_start,
            .scissor_end,
            .rectangle,
            .border,
            .close_icon,
            .text,
            .text_runs,
            .image,
            => {},
        }
    }
    try std.testing.expect(saw_preview);

    const atlas_rects = inter.getFloatingPanelRects(.atlas) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(
        @as(f32, 40.0),
        atlas_rects.card.x,
        0.001,
    );
    try std.testing.expect(atlas_rects.close_btn.w > 0.0);
}
