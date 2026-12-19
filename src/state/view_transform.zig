const geom = @import("geom");
const intents = @import("intents");
const std = @import("std");
const viewport = @import("viewport.zig");

const DpiScale = geom.DpiScale;
const LogicalDims = geom.LogicalDims;
const PhysicalDims = geom.PhysicalDims;
const UvRect = geom.UvRect;
const ZoomDirection = viewport.ZoomDirection;
const ZoomFactor = viewport.ZoomFactor;
const ZoomPreset = intents.ZoomPreset;

/// Returns `true` if the normalized rotation angle is approximately 90 or
/// 270 degrees (swapping width and height).
pub fn isAngle90or270(angle: f32) bool {
    const norm = @mod(@mod(angle, 360.0) + 360.0, 360.0);
    return std.math.approxEqAbs(f32, norm, 90.0, 0.1) or
        std.math.approxEqAbs(f32, norm, 270.0, 0.1);
}

/// Computed visual dimensions of an image, its destination layout bounds,
/// and its base scale factor.
pub const ViewDims = struct {
    draw_dims: PhysicalDims = .{},
    base_scale: f32,
};

/// Calculates rotated image dimensions, fitted screen rectangle bounds,
/// and base scale according to `ZoomPreset`.
pub fn computeViewDims(
    raw_dims: PhysicalDims,
    rotation_angle: f32,
    view_dims: PhysicalDims,
    scale_mode: ZoomPreset,
) ViewDims {
    if (raw_dims.w <= 0.0 or raw_dims.h <= 0.0 or
        view_dims.w <= 0.0 or view_dims.h <= 0.0)
    {
        return .{
            .draw_dims = .{},
            .base_scale = 1.0,
        };
    }

    const is_90_or_270 = isAngle90or270(rotation_angle);
    const img_w = if (is_90_or_270) raw_dims.h else raw_dims.w;
    const img_h = if (is_90_or_270) raw_dims.w else raw_dims.h;

    const r_img = img_w / img_h;
    const r_view = view_dims.w / view_dims.h;

    var draw_w: f32 = img_w;
    var draw_h: f32 = img_h;

    switch (scale_mode) {
        .none => {
            draw_w = img_w;
            draw_h = img_h;
        },
        .shrink => {
            if (img_w <= view_dims.w and img_h <= view_dims.h) {
                draw_w = img_w;
                draw_h = img_h;
            } else {
                if (r_img > r_view) {
                    draw_w = view_dims.w;
                    draw_h = view_dims.w / r_img;
                } else {
                    draw_h = view_dims.h;
                    draw_w = view_dims.h * r_img;
                }
            }
        },
        .full => {
            if (r_img > r_view) {
                draw_w = view_dims.w;
                draw_h = view_dims.w / r_img;
            } else {
                draw_h = view_dims.h;
                draw_w = view_dims.h * r_img;
            }
        },
        .crop => {
            if (r_img > r_view) {
                draw_h = view_dims.h;
                draw_w = view_dims.h * r_img;
            } else {
                draw_w = view_dims.w;
                draw_h = view_dims.w / r_img;
            }
        },
        .fit_width => {
            draw_w = view_dims.w;
            draw_h = view_dims.w / r_img;
        },
        .fit_height => {
            draw_h = view_dims.h;
            draw_w = view_dims.h * r_img;
        },
    }

    return .{
        .draw_dims = .{ .w = draw_w, .h = draw_h },
        .base_scale = draw_w / img_w,
    };
}

/// Evaluates `computeViewDims` in physical framebuffer space (`viewport`
/// converted via `scale`) and converts the resulting draw bounds back into
/// logical UI points (`LogicalDims`) for UI layout.
pub fn computeLogicalDrawDims(
    src_phys: PhysicalDims,
    viewport_logical: LogicalDims,
    scale: DpiScale,
    rotation_angle: f32,
    scale_mode: ZoomPreset,
) LogicalDims {
    if (src_phys.w <= 0.0 or src_phys.h <= 0.0 or
        viewport_logical.w <= 0.0 or viewport_logical.h <= 0.0)
    {
        return .{ .w = 0.0, .h = 0.0 };
    }
    const phys_view = viewport_logical.toPhysical(scale);
    const dims = computeViewDims(
        src_phys,
        rotation_angle,
        .{ .w = @max(phys_view.w, 1.0), .h = @max(phys_view.h, 1.0) },
        scale_mode,
    );
    return dims.draw_dims.toLogical(scale);
}

/// Computes fitted layout dimensions in logical UI points (`LogicalDims`) for
/// an image with authoritative dimensions `src_phys`, promoting `.shrink` to
/// `.full` when `thumb_only_loading` is `true`.
pub fn computeDrawDims(
    src_phys: PhysicalDims,
    thumb_only_loading: bool,
    viewport_logical: LogicalDims,
    scale: DpiScale,
    rotation_angle: f32,
    fit_mode: ZoomPreset,
) LogicalDims {
    const effective_fit_mode: ZoomPreset =
        if (fit_mode == .shrink and thumb_only_loading) .full else fit_mode;
    return computeLogicalDrawDims(
        src_phys,
        viewport_logical,
        scale,
        rotation_angle,
        effective_fit_mode,
    );
}

/// Computes the universal pixel zoom factor Z for a target preset.
pub fn computePresetZoom(
    raw_dims: PhysicalDims,
    rotation_angle: f32,
    view_dims: PhysicalDims,
    preset: ZoomPreset,
) f32 {
    if (raw_dims.w <= 0.0 or raw_dims.h <= 0.0 or
        view_dims.w <= 0.0 or view_dims.h <= 0.0)
    {
        return 1.0;
    }
    const is_90_or_270 = isAngle90or270(rotation_angle);
    const img_w = if (is_90_or_270) raw_dims.h else raw_dims.w;
    const img_h = if (is_90_or_270) raw_dims.w else raw_dims.h;

    return switch (preset) {
        .none => 1.0,
        .shrink => if (img_w <= view_dims.w and img_h <= view_dims.h)
            1.0
        else
            @min(view_dims.w / img_w, view_dims.h / img_h),
        .full => @min(view_dims.w / img_w, view_dims.h / img_h),
        .crop => @max(view_dims.w / img_w, view_dims.h / img_h),
        .fit_width => view_dims.w / img_w,
        .fit_height => view_dims.h / img_h,
    };
}

/// Restricts zoom factor within safe universal bounds [ZoomFactor.min,
/// ZoomFactor.max] to avoid excessive under- or over-magnification.
pub fn clampZoomFactor(factor: f32) ZoomFactor {
    return ZoomFactor.init(factor);
}

/// Computes the next predefined zoom level in `direction` from `current_zoom`
/// across the sorted, deduplicated levels `[fit, fill, 1.0, 2.0, 4.0]`. Beyond
/// the extremes, `.in` doubles and `.out` halves symmetrically, clamped to
/// `[ZoomFactor.min, ZoomFactor.max]`.
pub fn computeZoomStepTarget(
    current_zoom: f32,
    raw_dims: PhysicalDims,
    rotation_angle: f32,
    view_dims: PhysicalDims,
    direction: ZoomDirection,
) ZoomFactor {
    const rel_eps: f32 = 0.01;
    const fit_scale = computePresetZoom(
        raw_dims,
        rotation_angle,
        view_dims,
        .full,
    );
    const fill_scale = computePresetZoom(
        raw_dims,
        rotation_angle,
        view_dims,
        .crop,
    );

    var raw = [5]f32{
        fit_scale,
        fill_scale,
        1.0,
        2.0,
        4.0,
    };
    for (1..raw.len) |i| {
        const key = raw[i];
        var j = i;
        while (j > 0 and raw[j - 1] > key) {
            raw[j] = raw[j - 1];
            j -= 1;
        }
        raw[j] = key;
    }

    var levels: [5]f32 = undefined;
    var len: usize = 0;
    for (raw) |lvl| {
        if (!std.math.isFinite(lvl) or lvl <= 0.0) continue;
        if (len == 0 or lvl > levels[len - 1] * (1.0 + rel_eps)) {
            levels[len] = lvl;
            len += 1;
        }
    }

    const cur = clampZoomFactor(current_zoom).get();
    const target: f32 = switch (direction) {
        .in => blk: {
            if (len > 0 and cur * 2.0 < levels[0] * (1.0 - rel_eps)) {
                break :blk cur * 2.0;
            }
            const thresh = cur * (1.0 + rel_eps);
            for (levels[0..len]) |lvl| {
                if (lvl > thresh) break :blk lvl;
            }
            break :blk cur * 2.0;
        },
        .out => blk: {
            if (len > 0 and cur * 0.5 > levels[len - 1] * (1.0 + rel_eps)) {
                break :blk cur * 0.5;
            }
            const thresh = cur * (1.0 - rel_eps);
            var idx = len;
            while (idx > 0) {
                idx -= 1;
                if (levels[idx] < thresh) break :blk levels[idx];
            }
            break :blk cur * 0.5;
        },
    };
    return clampZoomFactor(target);
}

/// Mutually exclusive thumbnail letterbox or pillarbox padding result.
/// Mathematically guarantees:
/// 1. Letterbox and pillarbox padding are mutually exclusive.
/// 2. Active image axes are centered symmetrically (e.g. v_max == 1.0 - v_min).
/// 3. Unpadded axis stays normalized to full span [0.0, 1.0].
pub const ThumbnailPadding = union(enum) {
    none,
    letterbox: struct {
        v_min: f32,
        v_max: f32,
        pad_px: f32,
    },
    pillarbox: struct {
        u_min: f32,
        u_max: f32,
        pad_px: f32,
    },

    /// Converts thumbnail padding boundaries into a normalized UvRect for GPU rendering.
    pub fn toUvRect(self: ThumbnailPadding) UvRect {
        return switch (self) {
            .none => .{},
            .letterbox => |lb| .{
                .u_min = 0.0,
                .v_min = lb.v_min,
                .u_max = 1.0,
                .v_max = lb.v_max,
            },
            .pillarbox => |pb| .{
                .u_min = pb.u_min,
                .v_min = 0.0,
                .u_max = pb.u_max,
                .v_max = 1.0,
            },
        };
    }
};

/// Computes normalized thumbnail padding to remove letterbox/pillarbox margins
/// in embedded camera thumbnails.
pub fn computeThumbnailPadding(
    full_dims: PhysicalDims,
    thumb_dims: PhysicalDims,
    dct_snapped: bool,
) ThumbnailPadding {
    if (!std.math.isFinite(full_dims.w) or
        !std.math.isFinite(full_dims.h) or
        !std.math.isFinite(thumb_dims.w) or
        !std.math.isFinite(thumb_dims.h) or
        full_dims.w <= 0.0 or full_dims.h <= 0.0 or
        thumb_dims.w <= 0.0 or thumb_dims.h <= 0.0)
    {
        return .none;
    }

    const ar_full = full_dims.w / full_dims.h;
    const ar_thumb = thumb_dims.w / thumb_dims.h;

    if (std.math.approxEqAbs(f32, ar_full, ar_thumb, 0.01)) {
        return .none;
    }

    if (ar_full > ar_thumb) {
        // Full image is wider than thumbnail container -> Letterboxing
        const raw_pad_px = (thumb_dims.h - (thumb_dims.w / ar_full)) / 2.0;
        const pad_px = if (dct_snapped) blk: {
            // Camera hardware RAW preview JPEG encoders align active image
            // and padding to 8-pixel DCT block boundaries.
            const nearest_block_px = @round(raw_pad_px / 8.0) * 8.0;
            const can_snap = nearest_block_px > 0.0 and
                nearest_block_px * 2.0 < thumb_dims.h and
                @abs(raw_pad_px - nearest_block_px) <= 2.0;
            break :blk if (can_snap) nearest_block_px else raw_pad_px;
        } else raw_pad_px;

        const v_pad = pad_px / thumb_dims.h;
        const v_min = std.math.clamp(v_pad, 0.0, 0.49);
        return .{
            .letterbox = .{
                .v_min = v_min,
                .v_max = 1.0 - v_min,
                .pad_px = pad_px,
            },
        };
    } else {
        // Full image is taller than thumbnail container -> Pillarboxing
        const raw_pad_px = (thumb_dims.w - (thumb_dims.h * ar_full)) / 2.0;
        const pad_px = if (dct_snapped) blk: {
            const nearest_block_px = @round(raw_pad_px / 8.0) * 8.0;
            const can_snap = nearest_block_px > 0.0 and
                nearest_block_px * 2.0 < thumb_dims.w and
                @abs(raw_pad_px - nearest_block_px) <= 2.0;
            break :blk if (can_snap) nearest_block_px else raw_pad_px;
        } else raw_pad_px;

        const u_pad = pad_px / thumb_dims.w;
        const u_min = std.math.clamp(u_pad, 0.0, 0.49);
        return .{
            .pillarbox = .{
                .u_min = u_min,
                .u_max = 1.0 - u_min,
                .pad_px = pad_px,
            },
        };
    }
}

/// Computes normalized UV crop boundaries to remove letterbox/pillarbox padding
/// in embedded thumbnails.
/// When `dct_snapped` is true, letterbox/pillarbox margins are aligned to
/// 8-pixel DCT block boundaries as encoded by camera hardware preview
/// generators (e.g. Fujifilm RAF, Ricoh GR IIIx JPEG).
/// When `dct_snapped` is false (e.g. Sony ARW, standard Fujifilm JPEG), exact
/// theoretical aspect-ratio padding is preserved to prevent over-cropping real
/// image pixels and vertical stretch distortion.
pub fn computeThumbnailUvCrop(
    full_dims: PhysicalDims,
    thumb_dims: PhysicalDims,
    dct_snapped: bool,
) UvRect {
    return computeThumbnailPadding(
        full_dims,
        thumb_dims,
        dct_snapped,
    ).toUvRect();
}

test "computeThumbnailUvCrop letterboxing (3:2 in 4:3 thumb snaps to 8px DCT block)" {
    // 8192x5461 (3:2 = 1.50) in 160x120 (4:3 = 1.333)
    // Theoretical padding is 6.67px; camera hardware preview encoder aligns
    // to 8px DCT block boundary.
    const crop = computeThumbnailUvCrop(
        .{ .w = 8192.0, .h = 5461.0 },
        .{ .w = 160.0, .h = 120.0 },
        true,
    );
    try std.testing.expectEqual(@as(f32, 0.0), crop.u_min);
    try std.testing.expectEqual(@as(f32, 1.0), crop.u_max);
    try std.testing.expectApproxEqAbs(@as(f32, 8.0 / 120.0), crop.v_min, 0.001);
    try std.testing.expectApproxEqAbs(
        @as(f32, 1.0 - (8.0 / 120.0)),
        crop.v_max,
        0.001,
    );
}

test "computeThumbnailUvCrop letterboxing (3:2 in 4:3 thumb when dct_snapped is false)" {
    // 7728x5152 (3:2 = 1.50) in 160x120 (4:3 = 1.333)
    // In-camera JPEGs or non-snapped RAW previews downscale directly to exact
    // aspect ratio with 6.67px padding.
    const crop = computeThumbnailUvCrop(
        .{ .w = 7728.0, .h = 5152.0 },
        .{ .w = 160.0, .h = 120.0 },
        false,
    );
    try std.testing.expectEqual(@as(f32, 0.0), crop.u_min);
    try std.testing.expectEqual(@as(f32, 1.0), crop.u_max);
    try std.testing.expectApproxEqAbs(
        @as(f32, 6.66667 / 120.0),
        crop.v_min,
        0.001,
    );
    try std.testing.expectApproxEqAbs(
        @as(f32, 1.0 - (6.66667 / 120.0)),
        crop.v_max,
        0.001,
    );
}

test "computeThumbnailUvCrop letterboxing (16:9 in 4:3 thumb snaps to 16px DCT block)" {
    // 3840x2160 (16:9 = 1.7778) in 160x120 (4:3 = 1.333)
    // Theoretical padding is 15.0px; snaps to nearest 16px DCT block boundary
    // (88px active image).
    const crop = computeThumbnailUvCrop(
        .{ .w = 3840.0, .h = 2160.0 },
        .{ .w = 160.0, .h = 120.0 },
        true,
    );
    try std.testing.expectEqual(@as(f32, 0.0), crop.u_min);
    try std.testing.expectEqual(@as(f32, 1.0), crop.u_max);
    try std.testing.expectApproxEqAbs(
        @as(f32, 16.0 / 120.0),
        crop.v_min,
        0.001,
    );
    try std.testing.expectApproxEqAbs(
        @as(f32, 1.0 - (16.0 / 120.0)),
        crop.v_max,
        0.001,
    );
}

test "computeThumbnailUvCrop pillarboxing (3:4 portrait in 4:3 thumb)" {
    // 3000x4000 (3:4 = 0.75) in 160x120 (4:3 = 1.333)
    const crop = computeThumbnailUvCrop(
        .{ .w = 3000.0, .h = 4000.0 },
        .{ .w = 160.0, .h = 120.0 },
        false,
    );
    try std.testing.expectEqual(@as(f32, 0.0), crop.v_min);
    try std.testing.expectEqual(@as(f32, 1.0), crop.v_max);
    try std.testing.expectApproxEqAbs(@as(f32, 0.21875), crop.u_min, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.78125), crop.u_max, 0.001);
}

test "computeViewDims fit_width, fit_height, and crop" {
    // 800x1600 portrait image (1:2 aspect ratio) in 1000x800 viewport
    const fw = computeViewDims(
        .{ .w = 800.0, .h = 1600.0 },
        0.0,
        .{ .w = 1000.0, .h = 800.0 },
        .fit_width,
    );
    try std.testing.expectEqual(@as(f32, 1000.0), fw.draw_dims.w);
    try std.testing.expectEqual(@as(f32, 2000.0), fw.draw_dims.h);

    const fh = computeViewDims(
        .{ .w = 800.0, .h = 1600.0 },
        0.0,
        .{ .w = 1000.0, .h = 800.0 },
        .fit_height,
    );
    try std.testing.expectEqual(@as(f32, 400.0), fh.draw_dims.w);
    try std.testing.expectEqual(@as(f32, 800.0), fh.draw_dims.h);

    // Portrait image (r_img = 0.5 <= r_view = 1.25) in .crop mode fills width
    // (draw_w = 1000) and preserves 1:2 aspect ratio (draw_h = 2000).
    const crop_portrait = computeViewDims(
        .{ .w = 800.0, .h = 1600.0 },
        0.0,
        .{ .w = 1000.0, .h = 800.0 },
        .crop,
    );
    try std.testing.expectEqual(
        @as(f32, 1000.0),
        crop_portrait.draw_dims.w,
    );
    try std.testing.expectEqual(
        @as(f32, 2000.0),
        crop_portrait.draw_dims.h,
    );
    try std.testing.expectEqual(@as(f32, 1.25), crop_portrait.base_scale);

    // Landscape image (1600x800, r_img = 2.0 > r_view = 1.25) in .crop mode
    // fills height (draw_h = 800) and preserves 2:1 aspect (draw_w = 1600).
    const crop_landscape = computeViewDims(
        .{ .w = 1600.0, .h = 800.0 },
        0.0,
        .{ .w = 1000.0, .h = 800.0 },
        .crop,
    );
    try std.testing.expectEqual(
        @as(f32, 1600.0),
        crop_landscape.draw_dims.w,
    );
    try std.testing.expectEqual(
        @as(f32, 800.0),
        crop_landscape.draw_dims.h,
    );
    try std.testing.expectEqual(@as(f32, 1.0), crop_landscape.base_scale);
}

test "computeThumbnailUvCrop matching aspect ratios" {
    const crop = computeThumbnailUvCrop(
        .{ .w = 1600.0, .h = 1200.0 },
        .{ .w = 160.0, .h = 120.0 },
        false,
    );
    try std.testing.expectEqual(@as(f32, 0.0), crop.u_min);
    try std.testing.expectEqual(@as(f32, 0.0), crop.v_min);
    try std.testing.expectEqual(@as(f32, 1.0), crop.u_max);
    try std.testing.expectEqual(@as(f32, 1.0), crop.v_max);
}

test "computeThumbnailPadding tagged union variants" {
    // Letterbox test
    const lb_pad = computeThumbnailPadding(
        .{ .w = 8192.0, .h = 5461.0 },
        .{ .w = 160.0, .h = 120.0 },
        true,
    );
    switch (lb_pad) {
        .letterbox => |lb| {
            try std.testing.expectEqual(@as(f32, 8.0), lb.pad_px);
            try std.testing.expectApproxEqAbs(
                @as(f32, 8.0 / 120.0),
                lb.v_min,
                0.001,
            );
            try std.testing.expectApproxEqAbs(
                @as(f32, 1.0 - (8.0 / 120.0)),
                lb.v_max,
                0.001,
            );
        },
        else => unreachable,
    }

    // Pillarbox test
    const pb_pad = computeThumbnailPadding(
        .{ .w = 3000.0, .h = 4000.0 },
        .{ .w = 160.0, .h = 120.0 },
        false,
    );
    switch (pb_pad) {
        .pillarbox => |pb| {
            try std.testing.expectApproxEqAbs(@as(f32, 35.0), pb.pad_px, 0.01);
            try std.testing.expectApproxEqAbs(
                @as(f32, 0.21875),
                pb.u_min,
                0.001,
            );
            try std.testing.expectApproxEqAbs(
                @as(f32, 0.78125),
                pb.u_max,
                0.001,
            );
        },
        else => unreachable,
    }

    // None test
    const none_pad = computeThumbnailPadding(
        .{ .w = 1600.0, .h = 1200.0 },
        .{ .w = 160.0, .h = 120.0 },
        false,
    );
    try std.testing.expectEqual(ThumbnailPadding.none, none_pad);
}

test "computePresetZoom calculations" {
    // 1024x682 image in 1024x768 viewport
    const z_fit = computePresetZoom(
        .{ .w = 1024.0, .h = 682.0 },
        0.0,
        .{ .w = 1024.0, .h = 768.0 },
        .full,
    );
    try std.testing.expectEqual(@as(f32, 1.0), z_fit);

    const z_crop = computePresetZoom(
        .{ .w = 1024.0, .h = 682.0 },
        0.0,
        .{ .w = 1024.0, .h = 768.0 },
        .crop,
    );
    try std.testing.expectApproxEqAbs(@as(f32, 768.0 / 682.0), z_crop, 0.0001);

    const z_none = computePresetZoom(
        .{ .w = 1024.0, .h = 682.0 },
        0.0,
        .{ .w = 1024.0, .h = 768.0 },
        .none,
    );
    try std.testing.expectEqual(@as(f32, 1.0), z_none);

    // Rotated 90 degrees (becomes 682x1024)
    const z_fit_rot = computePresetZoom(
        .{ .w = 1024.0, .h = 682.0 },
        90.0,
        .{ .w = 1024.0, .h = 768.0 },
        .full,
    );
    try std.testing.expectApproxEqAbs(
        @as(f32, 768.0 / 1024.0),
        z_fit_rot,
        0.0001,
    );

    const z_crop_rot = computePresetZoom(
        .{ .w = 1024.0, .h = 682.0 },
        90.0,
        .{ .w = 1024.0, .h = 768.0 },
        .crop,
    );
    try std.testing.expectApproxEqAbs(
        @as(f32, 1024.0 / 682.0),
        z_crop_rot,
        0.0001,
    );
}

test "clampZoomFactor bounds" {
    try std.testing.expectEqual(@as(f32, 100.0), clampZoomFactor(150.0).get());
    try std.testing.expectEqual(@as(f32, 0.001), clampZoomFactor(0.0001).get());
    try std.testing.expectEqual(@as(f32, 1.5), clampZoomFactor(1.5).get());
}

test "computeZoomStepTarget steps predefined levels and doubles/halves" {
    // 2000x1000 image in 1000x1000 viewport -> fit = 0.5, fill = 1.0.
    // Deduplicated levels: [0.5, 1.0, 2.0, 4.0].
    const img: PhysicalDims = .{ .w = 2000.0, .h = 1000.0 };
    const view: PhysicalDims = .{ .w = 1000.0, .h = 1000.0 };

    const s1 = computeZoomStepTarget(0.5, img, 0.0, view, .in).get();
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), s1, 0.001);
    const s2 = computeZoomStepTarget(s1, img, 0.0, view, .in).get();
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), s2, 0.001);
    const s3 = computeZoomStepTarget(s2, img, 0.0, view, .in).get();
    try std.testing.expectApproxEqAbs(@as(f32, 4.0), s3, 0.001);
    const s4 = computeZoomStepTarget(s3, img, 0.0, view, .in).get();
    try std.testing.expectApproxEqAbs(@as(f32, 8.0), s4, 0.001);
    const s5 = computeZoomStepTarget(s4, img, 0.0, view, .in).get();
    try std.testing.expectApproxEqAbs(@as(f32, 16.0), s5, 0.001);

    // Stepping back out reverses symmetrically: 16 -> 8 -> 4 -> 2 -> 1 -> 0.5
    // -> 0.25 -> 0.125, and stepping back in from 0.125 returns 0.25 -> 0.5.
    const d0 = computeZoomStepTarget(s5, img, 0.0, view, .out).get();
    try std.testing.expectApproxEqAbs(@as(f32, 8.0), d0, 0.001);
    const d1 = computeZoomStepTarget(d0, img, 0.0, view, .out).get();
    try std.testing.expectApproxEqAbs(@as(f32, 4.0), d1, 0.001);
    const d2 = computeZoomStepTarget(d1, img, 0.0, view, .out).get();
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), d2, 0.001);
    const d3 = computeZoomStepTarget(d2, img, 0.0, view, .out).get();
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), d3, 0.001);
    const d4 = computeZoomStepTarget(d3, img, 0.0, view, .out).get();
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), d4, 0.001);
    const d5 = computeZoomStepTarget(d4, img, 0.0, view, .out).get();
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), d5, 0.001);
    const d6 = computeZoomStepTarget(d5, img, 0.0, view, .out).get();
    try std.testing.expectApproxEqAbs(@as(f32, 0.125), d6, 0.001);

    const up1 = computeZoomStepTarget(d6, img, 0.0, view, .in).get();
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), up1, 0.001);
    const up2 = computeZoomStepTarget(up1, img, 0.0, view, .in).get();
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), up2, 0.001);

    // Relative epsilon preserves small-scale levels (fit=0.005, fill=0.0125).
    const huge: PhysicalDims = .{ .w = 200000.0, .h = 80000.0 };
    const small_in = computeZoomStepTarget(0.005, huge, 0.0, view, .in).get();
    try std.testing.expectApproxEqAbs(@as(f32, 0.0125), small_in, 0.0001);

    // 90-degree rotation swaps dimensions (1000x2000 in 1000x500 -> fit=0.25,
    // fill=1.0).
    const rot_view: PhysicalDims = .{ .w = 1000.0, .h = 500.0 };
    const rot_in = computeZoomStepTarget(0.25, img, 90.0, rot_view, .in).get();
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), rot_in, 0.001);
}

test "computeDrawDims - DPI scale and thumbnail-only shrink override" {
    const view_dims: LogicalDims = .{ .w = 1000.0, .h = 800.0 };
    const retina_scale = DpiScale.init(2.0, 2.0);
    const full_src: PhysicalDims = .{ .w = 1200.0, .h = 900.0 };

    const shrink_dims = computeDrawDims(
        full_src,
        false,
        view_dims,
        retina_scale,
        0.0,
        .shrink,
    );
    try std.testing.expectApproxEqAbs(@as(f32, 600.0), shrink_dims.w, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 450.0), shrink_dims.h, 0.001);

    const none_dims = computeDrawDims(
        full_src,
        false,
        view_dims,
        retina_scale,
        0.0,
        .none,
    );
    try std.testing.expectApproxEqAbs(@as(f32, 600.0), none_dims.w, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 450.0), none_dims.h, 0.001);

    const full_dims = computeDrawDims(
        full_src,
        false,
        view_dims,
        retina_scale,
        0.0,
        .full,
    );
    try std.testing.expectApproxEqAbs(@as(f32, 1000.0), full_dims.w, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 750.0), full_dims.h, 0.001);

    // Loading entry with only a low-res thumbnail promotes `.shrink` -> `.full`
    const promoted = computeDrawDims(
        .{ .w = 160.0, .h = 120.0 },
        true,
        view_dims,
        .{},
        0.0,
        .shrink,
    );
    try std.testing.expectApproxEqAbs(@as(f32, 1000.0), promoted.w, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 750.0), promoted.h, 0.001);
}

fn verifyViewTransformInvariants(
    raw: PhysicalDims,
    view: PhysicalDims,
    rot_step: u2,
    preset: ZoomPreset,
    dct_snapped: bool,
) !void {
    const angle: f32 = @as(f32, @floatFromInt(rot_step)) * 90.0;
    const swapped = (rot_step & 1) == 1;
    const rot_w = if (swapped) raw.h else raw.w;
    const rot_h = if (swapped) raw.w else raw.h;

    const vd = computeViewDims(raw, angle, view, preset);
    try std.testing.expect(std.math.isFinite(vd.base_scale));
    try std.testing.expect(vd.base_scale > 0.0);
    try std.testing.expect(vd.draw_dims.asPositive() != null);

    // Aspect ratio and base_scale consistency.
    try std.testing.expectApproxEqRel(
        rot_w / rot_h,
        vd.draw_dims.w / vd.draw_dims.h,
        1e-4,
    );
    try std.testing.expectApproxEqRel(
        rot_w * vd.base_scale,
        vd.draw_dims.w,
        1e-4,
    );
    try std.testing.expectApproxEqRel(
        rot_h * vd.base_scale,
        vd.draw_dims.h,
        1e-4,
    );

    const eps: f32 = 1e-2;
    switch (preset) {
        .none => {
            try std.testing.expectApproxEqAbs(rot_w, vd.draw_dims.w, eps);
            try std.testing.expectApproxEqAbs(rot_h, vd.draw_dims.h, eps);
            try std.testing.expectApproxEqRel(
                @as(f32, 1.0),
                vd.base_scale,
                1e-5,
            );
        },
        .shrink => {
            try std.testing.expect(vd.draw_dims.w <= view.w + eps);
            try std.testing.expect(vd.draw_dims.h <= view.h + eps);
            try std.testing.expect(vd.base_scale <= 1.0 + 1e-5);
        },
        .full => {
            try std.testing.expect(vd.draw_dims.w <= view.w + eps);
            try std.testing.expect(vd.draw_dims.h <= view.h + eps);
            const hits_w = @abs(vd.draw_dims.w - view.w) <= eps;
            const hits_h = @abs(vd.draw_dims.h - view.h) <= eps;
            try std.testing.expect(hits_w or hits_h);
        },
        .crop => {
            try std.testing.expect(vd.draw_dims.w >= view.w - eps);
            try std.testing.expect(vd.draw_dims.h >= view.h - eps);
            const hits_w = @abs(vd.draw_dims.w - view.w) <= eps;
            const hits_h = @abs(vd.draw_dims.h - view.h) <= eps;
            try std.testing.expect(hits_w or hits_h);
        },
        .fit_width => {
            try std.testing.expectApproxEqAbs(view.w, vd.draw_dims.w, eps);
        },
        .fit_height => {
            try std.testing.expectApproxEqAbs(view.h, vd.draw_dims.h, eps);
        },
    }

    // Thumbnail UV crop symmetry, bounds, and single-axis invariance.
    const uv = computeThumbnailUvCrop(raw, view, dct_snapped);
    try std.testing.expect(uv.u_min >= 0.0 and uv.u_min < uv.u_max);
    try std.testing.expect(uv.u_max <= 1.0);
    try std.testing.expect(uv.v_min >= 0.0 and uv.v_min < uv.v_max);
    try std.testing.expect(uv.v_max <= 1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), uv.u_min + uv.u_max, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), uv.v_min + uv.v_max, 1e-5);
    const full_u = uv.u_min == 0.0 and uv.u_max == 1.0;
    const full_v = uv.v_min == 0.0 and uv.v_max == 1.0;
    try std.testing.expect(full_u or full_v);
}

fn fuzzViewTransform(_: void, smith: *std.testing.Smith) !void {
    const raw: PhysicalDims = .{
        .w = @floatFromInt(smith.valueRangeAtMost(u16, 16, 8192)),
        .h = @floatFromInt(smith.valueRangeAtMost(u16, 16, 8192)),
    };
    const view: PhysicalDims = .{
        .w = @floatFromInt(smith.valueRangeAtMost(u16, 16, 4096)),
        .h = @floatFromInt(smith.valueRangeAtMost(u16, 16, 4096)),
    };
    const rot_step = smith.value(u2);
    const preset = smith.value(ZoomPreset);
    const dct_snapped = smith.value(bool);
    try verifyViewTransformInvariants(raw, view, rot_step, preset, dct_snapped);
}

test "fuzz state view_transform invariants" {
    try std.testing.fuzz({}, fuzzViewTransform, .{});
}

test "property state view_transform across presets, rotations, and UV crops" {
    var prng = std.Random.DefaultPrng.init(0x50454e47_76747261);
    const rng = prng.random();
    const presets = [_]ZoomPreset{
        .none,
        .shrink,
        .full,
        .crop,
        .fit_width,
        .fit_height,
    };

    for (0..128) |_| {
        const raw: PhysicalDims = .{
            .w = @floatFromInt(rng.intRangeAtMost(u16, 16, 8192)),
            .h = @floatFromInt(rng.intRangeAtMost(u16, 16, 8192)),
        };
        const view: PhysicalDims = .{
            .w = @floatFromInt(rng.intRangeAtMost(u16, 16, 4096)),
            .h = @floatFromInt(rng.intRangeAtMost(u16, 16, 4096)),
        };
        const rot_step = rng.int(u2);
        const dct_snapped = rng.boolean();
        for (presets) |preset| {
            try verifyViewTransformInvariants(
                raw,
                view,
                rot_step,
                preset,
                dct_snapped,
            );
        }
    }
}
