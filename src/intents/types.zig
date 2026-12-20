//! Pure Intent Data Types & Enums
//!
//! Defines intent data structures, scaling modes, palette modes,
//! and command payloads without depending on UI, hardware, or state structs.

const geom = @import("geom");
const std = @import("std");
const triage = @import("triage");

const PhysicalPoint = geom.PhysicalPoint;
const ViewMode = triage.ViewMode;

/// Target zoom presets for instant snapping and responsive tracking.
pub const ZoomPreset = enum {
    none,
    shrink,
    full,
    crop,
    fit_width,
    fit_height,

    pub inline fn isFill(self: ZoomPreset) bool {
        return self == .crop;
    }

    /// Returns the canonical human-readable display label for HUDs and
    /// snackbars.
    pub fn label(self: ZoomPreset) []const u8 {
        return switch (self) {
            .none => "Original (1:1)",
            .shrink => "Fit if Larger",
            .full => "Fit Window",
            .crop => "Fill Window (Crop)",
            .fit_width => "Fit Width",
            .fit_height => "Fit Height",
        };
    }

    /// Returns a compact label suitable for terminal infobars.
    pub fn shortLabel(self: ZoomPreset) []const u8 {
        return switch (self) {
            .none => "1:1",
            .shrink => "shrink",
            .full => "fit",
            .crop => "fill",
            .fit_width => "fit-w",
            .fit_height => "fit-h",
        };
    }

    /// Parses a scale mode name or alias (`fit`, `fill`, `1:1`, `actual`,
    /// `width`, `height`) into a `ZoomPreset`.
    pub fn parse(val: []const u8) ?ZoomPreset {
        if (std.mem.eql(u8, val, "fit")) return .full;
        if (std.mem.eql(u8, val, "fill")) return .crop;
        if (std.mem.eql(u8, val, "1:1") or
            std.mem.eql(u8, val, "actual")) return .none;
        if (std.mem.eql(u8, val, "width")) return .fit_width;
        if (std.mem.eql(u8, val, "height")) return .fit_height;
        return std.meta.stringToEnum(ZoomPreset, val);
    }
};

/// High-quality GPU texture resampling and reconstruction filter algorithms.
pub const TextureScaleMode = enum(i32) {
    nearest = 0,
    linear = 1,
    pixel_art = 2,
    mitchell = 3,
    lanczos3 = 4,
    fsr = 5,
    tiny_cnn = 6,

    /// Returns the canonical human-readable display label for HUDs and
    /// snackbars.
    pub fn label(self: TextureScaleMode) []const u8 {
        return switch (self) {
            .nearest => "Nearest Neighbor",
            .linear => "Bilinear",
            .pixel_art => "Pixel Art",
            .mitchell => "Mitchell-Netravali",
            .lanczos3 => "Lanczos3",
            .fsr => "AMD FSR 1.0 (EASU + RCAS)",
            .tiny_cnn => "Tiny CNN (Neural SR)",
        };
    }

    /// Returns a concise display label suitable for compact UI bars and
    /// details panels.
    pub fn shortLabel(self: TextureScaleMode) []const u8 {
        return switch (self) {
            .nearest => "Nearest",
            .linear => "Linear",
            .pixel_art => "PixelAA",
            .mitchell => "Mitchell",
            .lanczos3 => "Lanczos3",
            .fsr => "FSR",
            .tiny_cnn => "TinyCNN",
        };
    }
};

/// Comptime-generated comma-separated list of all valid ZoomPreset names
/// via reflection.
pub const scale_modes_string: []const u8 = blk: {
    var str: []const u8 = "";
    const field_names = @typeInfo(ZoomPreset).@"enum".field_names;
    for (field_names, 0..) |name, i| {
        str = if (i > 0) str ++ ", " ++ name else name;
    }
    break :blk str;
};

/// Comptime-generated comma-separated list of all valid TextureScaleMode names
/// via reflection.
pub const filter_modes_string: []const u8 = blk: {
    var str: []const u8 = "";
    const field_names = @typeInfo(TextureScaleMode).@"enum".field_names;
    for (field_names, 0..) |name, i| {
        str = if (i > 0) str ++ ", " ++ name else name;
    }
    break :blk str;
};

/// Target parameter identifier for image editing controls and sliders.
pub const EditParam = enum(u8) {
    brightness = 0,
    contrast = 1,
    contrast_blend = 2,
    highlights = 3,
    shadows = 4,
    whites = 5,
    blacks = 6,
    temperature = 7,
    tint = 8,
    vibrance = 9,
    saturation = 10,
    texture = 11,
    clarity = 12,

    /// Total number of photographic grading adjustment parameters.
    pub const count = std.enums.values(EditParam).len;
};

/// Domain category for grouping photographic adjustments.
pub const EditDomain = enum(u2) {
    tone = 0,
    color = 1,
    presence = 2,

    /// Returns human-readable section title for UI headings.
    pub fn label(self: EditDomain) []const u8 {
        return switch (self) {
            .tone => "LIGHT & TONE",
            .color => "COLOR & BALANCE",
            .presence => "PRESENCE & DETAIL",
        };
    }
};

/// Formatting mode for value readouts across UI, snackbar, and stats.
pub const DisplayKind = enum(u3) {
    percent,
    multiplier,
    temperature,
    tint,
    ratio_percent,
};

/// Canonical compile-time specification for a photographic grading parameter.
pub const ParamSpec = struct {
    param: EditParam,
    domain: EditDomain,
    slug: []const u8,
    label: []const u8,
    min: f32,
    max: f32,
    default: f32,
    step: f32,
    snap_radius: f32,
    display_kind: DisplayKind,
    prompt_label: []const u8,
    prompt_placeholder: []const u8,

    /// Clamps value to parameter bounds, defaulting on NaN/Inf.
    pub fn clamp(self: ParamSpec, val: f32) f32 {
        if (std.math.isNan(val) or std.math.isInf(val)) return self.default;
        return std.math.clamp(val, self.min, self.max);
    }

    /// Snaps value to default within snap_radius, then clamps.
    pub fn snap(self: ParamSpec, val: f32) f32 {
        if (@abs(val - self.default) < self.snap_radius) {
            return self.default;
        }
        return self.clamp(val);
    }
};

/// Compile-time table of specifications for all 13 photographic adjustments.
pub const specs = [EditParam.count]ParamSpec{
    .{
        .param = .brightness,
        .domain = .tone,
        .slug = "brightness",
        .label = "Exposure",
        .min = -1.0,
        .max = 1.0,
        .default = 0.0,
        .step = 0.05,
        .snap_radius = 0.025,
        .display_kind = .percent,
        .prompt_label = "Set Brightness",
        .prompt_placeholder = "Enter brightness (-1.0 to 1.0, e.g. 0.2)...",
    },
    .{
        .param = .contrast,
        .domain = .tone,
        .slug = "contrast",
        .label = "Contrast",
        .min = 0.0,
        .max = 3.0,
        .default = 1.0,
        .step = 0.05,
        .snap_radius = 0.035,
        .display_kind = .multiplier,
        .prompt_label = "Set Contrast",
        .prompt_placeholder = "Enter contrast (0.0 to 3.0, e.g. 1.5)...",
    },
    .{
        .param = .contrast_blend,
        .domain = .tone,
        .slug = "contrast_blend",
        .label = "Contrast Blend",
        .min = 0.0,
        .max = 1.0,
        .default = 1.0,
        .step = 0.05,
        .snap_radius = 0.025,
        .display_kind = .ratio_percent,
        .prompt_label = "Set Contrast Blend",
        .prompt_placeholder = "Enter contrast blend " ++
            "(0.0 Luma to 1.0 RGB, e.g. 0.5)...",
    },
    .{
        .param = .highlights,
        .domain = .tone,
        .slug = "highlights",
        .label = "Highlights",
        .min = -1.0,
        .max = 1.0,
        .default = 0.0,
        .step = 0.05,
        .snap_radius = 0.025,
        .display_kind = .percent,
        .prompt_label = "Set Highlights",
        .prompt_placeholder = "Enter highlights (-1.0 to 1.0, e.g. -0.3)...",
    },
    .{
        .param = .shadows,
        .domain = .tone,
        .slug = "shadows",
        .label = "Shadows",
        .min = -1.0,
        .max = 1.0,
        .default = 0.0,
        .step = 0.05,
        .snap_radius = 0.025,
        .display_kind = .percent,
        .prompt_label = "Set Shadows",
        .prompt_placeholder = "Enter shadows (-1.0 to 1.0, e.g. 0.2)...",
    },
    .{
        .param = .whites,
        .domain = .tone,
        .slug = "whites",
        .label = "Whites",
        .min = -1.0,
        .max = 1.0,
        .default = 0.0,
        .step = 0.05,
        .snap_radius = 0.025,
        .display_kind = .percent,
        .prompt_label = "Set Whites",
        .prompt_placeholder = "Enter whites (-1.0 to 1.0, e.g. 0.1)...",
    },
    .{
        .param = .blacks,
        .domain = .tone,
        .slug = "blacks",
        .label = "Blacks",
        .min = -1.0,
        .max = 1.0,
        .default = 0.0,
        .step = 0.05,
        .snap_radius = 0.025,
        .display_kind = .percent,
        .prompt_label = "Set Blacks",
        .prompt_placeholder = "Enter blacks (-1.0 to 1.0, e.g. -0.1)...",
    },
    .{
        .param = .temperature,
        .domain = .color,
        .slug = "temperature",
        .label = "Temperature",
        .min = -1.0,
        .max = 1.0,
        .default = 0.0,
        .step = 0.05,
        .snap_radius = 0.025,
        .display_kind = .temperature,
        .prompt_label = "Set Temperature",
        .prompt_placeholder = "Enter temperature (-1.0 to 1.0, e.g. 0.2)...",
    },
    .{
        .param = .tint,
        .domain = .color,
        .slug = "tint",
        .label = "Tint",
        .min = -1.0,
        .max = 1.0,
        .default = 0.0,
        .step = 0.05,
        .snap_radius = 0.025,
        .display_kind = .tint,
        .prompt_label = "Set Tint",
        .prompt_placeholder = "Enter tint (-1.0 to 1.0, e.g. 0.05)...",
    },
    .{
        .param = .vibrance,
        .domain = .color,
        .slug = "vibrance",
        .label = "Vibrance",
        .min = -1.0,
        .max = 1.0,
        .default = 0.0,
        .step = 0.05,
        .snap_radius = 0.025,
        .display_kind = .percent,
        .prompt_label = "Set Vibrance",
        .prompt_placeholder = "Enter vibrance (-1.0 to 1.0, e.g. 0.25)...",
    },
    .{
        .param = .saturation,
        .domain = .color,
        .slug = "saturation",
        .label = "Saturation",
        .min = -1.0,
        .max = 1.0,
        .default = 0.0,
        .step = 0.05,
        .snap_radius = 0.025,
        .display_kind = .percent,
        .prompt_label = "Set Saturation",
        .prompt_placeholder = "Enter saturation (-1.0 to 1.0, e.g. 0.1)...",
    },
    .{
        .param = .texture,
        .domain = .presence,
        .slug = "texture",
        .label = "Texture",
        .min = -1.0,
        .max = 1.0,
        .default = 0.0,
        .step = 0.05,
        .snap_radius = 0.025,
        .display_kind = .percent,
        .prompt_label = "Set Texture",
        .prompt_placeholder = "Enter texture (-1.0 to 1.0, e.g. 0.25)...",
    },
    .{
        .param = .clarity,
        .domain = .presence,
        .slug = "clarity",
        .label = "Clarity",
        .min = -1.0,
        .max = 1.0,
        .default = 0.0,
        .step = 0.05,
        .snap_radius = 0.025,
        .display_kind = .percent,
        .prompt_label = "Set Clarity",
        .prompt_placeholder = "Enter clarity (-1.0 to 1.0, e.g. 0.3)...",
    },
};

comptime {
    std.debug.assert(specs.len == EditParam.count);
    for (0..specs.len) |i| {
        const p: EditParam = @fromBackingInt(@intCast(i));
        std.debug.assert(specs[i].param == p);
        std.debug.assert(specs[i].min < specs[i].max);
        std.debug.assert(specs[i].default >= specs[i].min);
        std.debug.assert(specs[i].default <= specs[i].max);
        std.debug.assert(specs[i].step > 0.0);
    }
}

/// Returns the specification for the given EditParam.
pub inline fn getSpec(param: EditParam) ParamSpec {
    return specs[@backingInt(param)];
}

/// Looks up an EditParam by its IPC/configuration slug.
pub fn fromSlug(slug: []const u8) ?EditParam {
    inline for (specs) |spec| {
        if (std.mem.eql(u8, spec.slug, slug)) return spec.param;
    }
    return null;
}

/// Maximum formatted byte length returned by `formatEditParamValue` (covers
/// `"-100000 (Magenta)"` and `"-1000.00x"` with headroom).
pub const max_edit_value_len: usize = 32;

/// Formats an edit parameter value into `buf` without heap allocation.
/// Neutral defaults, non-finite inputs, and undersized-buffer fallbacks return
/// static string literals that do not reference `buf`; active values are
/// formatted into `buf`.
pub fn formatEditParamValue(
    buf: []u8,
    spec: ParamSpec,
    val: f32,
) []const u8 {
    const neutral: []const u8 = switch (spec.display_kind) {
        .percent => "0%",
        .multiplier => "1.00x",
        .temperature, .tint => "0",
        .ratio_percent => "100%",
    };
    if (!std.math.isFinite(val)) return neutral;

    return switch (spec.display_kind) {
        .percent => blk: {
            const clamped = std.math.clamp(val, -1000.0, 1000.0);
            const pct: i32 = @intFromFloat(@round(clamped * 100.0));
            if (pct == 0) break :blk "0%";
            if (pct > 0) {
                break :blk std.mem.print(buf, "+{d}%", .{pct}) catch neutral;
            }
            break :blk std.mem.print(buf, "{d}%", .{pct}) catch neutral;
        },
        .multiplier => blk: {
            const clamped = std.math.clamp(val, -1000.0, 1000.0);
            if (@abs(clamped - 1.0) < 1e-4) break :blk "1.00x";
            const norm: f32 = if (@abs(clamped) < 0.005) 0.0 else clamped;
            break :blk std.mem.print(buf, "{d:.2}x", .{norm}) catch neutral;
        },
        .ratio_percent => blk: {
            const clamped = std.math.clamp(val, -1000.0, 1000.0);
            const pct: i32 = @intFromFloat(@round(clamped * 100.0));
            if (pct == 100) break :blk "100%";
            if (pct == 50) break :blk "50%";
            if (pct == 0) break :blk "0%";
            break :blk std.mem.print(buf, "{d}%", .{pct}) catch neutral;
        },
        .temperature => blk: {
            const clamped = std.math.clamp(val, -1000.0, 1000.0);
            const val_int: i32 = @intFromFloat(@round(clamped * 100.0));
            if (val_int == 0) break :blk "0";
            if (val_int > 0) {
                break :blk std.mem.print(
                    buf,
                    "+{d} (Warm)",
                    .{val_int},
                ) catch neutral;
            }
            break :blk std.mem.print(
                buf,
                "{d} (Cool)",
                .{val_int},
            ) catch neutral;
        },
        .tint => blk: {
            const clamped = std.math.clamp(val, -1000.0, 1000.0);
            const val_int: i32 = @intFromFloat(@round(clamped * 100.0));
            if (val_int == 0) break :blk "0";
            if (val_int > 0) {
                break :blk std.mem.print(
                    buf,
                    "+{d} (Magenta)",
                    .{val_int},
                ) catch neutral;
            }
            break :blk std.mem.print(
                buf,
                "{d} (Green)",
                .{val_int},
            ) catch neutral;
        },
    };
}

/// Result of `formatEditParamValueAlloc`, distinguishing static neutral
/// literals from heap-allocated active value strings.
pub const FormattedEditValue = union(enum) {
    static: []const u8,
    owned: []u8,

    /// Borrows the formatted text slice regardless of backing storage.
    pub inline fn slice(self: FormattedEditValue) []const u8 {
        return switch (self) {
            .static => |s| s,
            .owned => |o| o,
        };
    }

    /// Releases the underlying heap buffer if this value is `.owned`.
    pub fn deinit(self: FormattedEditValue, allocator: std.mem.Allocator) void {
        switch (self) {
            .static => {},
            .owned => |o| allocator.free(o),
        }
    }
};

/// Formats an edit parameter value with explicit ownership: returns `.static`
/// literals zero-alloc for neutral defaults and non-finite inputs, and `.owned`
/// heap slices allocated via `allocator` for active values.
pub fn formatEditParamValueAlloc(
    allocator: std.mem.Allocator,
    spec: ParamSpec,
    val: f32,
) !FormattedEditValue {
    var stack_buf: [max_edit_value_len]u8 = undefined;
    const formatted = formatEditParamValue(&stack_buf, spec, val);
    if (formatted.ptr != &stack_buf) return .{ .static = formatted };
    return .{ .owned = try allocator.dupe(u8, formatted) };
}

/// Direction increment for stepped parameter adjustments.
pub const StepDirection = enum(i8) {
    up = 1,
    down = -1,
};

/// Tagged union representing all photographic adjustment commands.
pub const AdjustIntent = union(enum) {
    /// Set a parameter to an absolute value (clamped to parameter descriptor
    /// bounds).
    set: struct {
        param: EditParam,
        value: f32,
    },
    /// Step a parameter by a relative increment (+step or -step)
    step: struct {
        param: EditParam,
        direction: StepDirection,
    },
    /// Batch update for tone quad (atomic IPC / preset application)
    batch_tone: struct {
        highlights: f32,
        shadows: f32,
        whites: f32,
        blacks: f32,
    },
    /// Batch update for color & white balance
    batch_color: struct {
        temperature: f32,
        tint: f32,
        vibrance: f32,
        saturation: f32,
    },
    /// Batch update for clarity & texture (presence & detail)
    batch_presence: struct {
        clarity: f32,
        texture: f32,
    },
    /// Reset a single parameter to its neutral default
    reset_param: EditParam,
    /// Reset all photographic adjustments
    reset_all,
    /// Toggle Before/After comparison
    toggle_compare,
    /// Explicitly set comparison mode
    set_compare: bool,
};

/// Sub-mode for single-line text or numeric input prompt dialogs.
pub const PromptKind = union(enum) {
    go_to_image,
    slideshow_interval,
    edit_param: EditParam,
};

/// Active modal command palette or interactive numeric dialog mode.
pub const ActivePaletteMode = union(enum) {
    files,
    actions,
    directory_navigator,
    prompt: PromptKind,

    /// Returns true if this palette mode requires single-line text/numeric
    /// input validation.
    pub fn isTextInputDialog(self: ActivePaletteMode) bool {
        return switch (self) {
            .prompt => true,
            .files, .actions, .directory_navigator => false,
        };
    }
};

/// Requested modal command palette target (including `.inactive` to dismiss).
pub const PaletteMode = union(enum) {
    inactive,
    files,
    actions,
    directory_navigator,
    prompt: PromptKind,

    /// Converts a requested `PaletteMode` into an `ActivePaletteMode`, or
    /// `null` when `.inactive`.
    pub fn toActive(self: PaletteMode) ?ActivePaletteMode {
        return switch (self) {
            .inactive => null,
            .files => .files,
            .actions => .actions,
            .directory_navigator => .directory_navigator,
            .prompt => |kind| .{ .prompt = kind },
        };
    }
};

/// Target path payload for `.open_path`, optionally carrying a file kind
/// already verified during same-frame IPC validation to avoid a duplicate
/// `statx` syscall on the render thread.
pub const OpenPathTarget = struct {
    path: []const u8,
    known_kind: ?std.Io.File.Kind = null,
};

/// Serialized intent union representing discrete user commands dispatched
/// by keybindings, mouse clicks, command palettes, or remote IPC sockets.
pub const AppIntent = union(enum) {
    // Viewport spatial transforms & adjustments
    set_zoom: f32,
    zoom_by: f32,
    zoom_in,
    zoom_out,
    zoom_step_in,
    zoom_step_out,
    set_pan: PhysicalPoint,
    pan_by: struct { dx: f32, dy: f32 },
    reset_zoom,

    // Image scaling modes & GPU filters
    set_scale: ZoomPreset,
    cycle_scale_mode,
    set_filter: TextureScaleMode,
    cycle_filter,
    cycle_filter_prev,

    // Photographic color & tonal adjustments (unified tagged union)
    adjust: AdjustIntent,

    // Image orientation
    rotate_cw,
    rotate_ccw,
    reset_rotation,

    // Image navigation
    open_path: OpenPathTarget,
    open_window,
    next_image,
    prev_image,
    first_image,
    last_image,
    go_to_image: usize,
    refresh_directory,

    // Image triage & classification
    mark_pick,
    mark_reject,
    unflag,
    clear_classifications,
    cycle_view_mode,
    set_view_mode: ViewMode,

    // Palettes & Overlays
    set_palette: struct {
        mode: PaletteMode,
        query: ?[]const u8 = null,
    },
    toggle_info,
    set_info: bool,
    toggle_stats,
    set_stats: bool,
    toggle_atlas,
    set_atlas: bool,
    toggle_edit_panel,
    set_edit_panel: bool,
    dismiss_overlays,
    toggle_title,
    set_title: bool,
    toggle_snackbar,
    set_snackbar: bool,
    toggle_blur,
    set_blur: bool,
    toggle_fullscreen,
    set_fullscreen: bool,
    toggle_windowless,
    set_windowless: bool,

    toggle_debug_thumb,
    set_debug_thumb: bool,

    // Slideshow controls
    start_slideshow,
    start_slideshow_interval: f32,
    stop_slideshow,

    // Manga mode controls
    toggle_manga_mode,
    set_manga_mode: bool,

    // Image transition controls
    toggle_crossfade,
    set_crossfade: bool,

    // RAW + JPEG stacking controls
    toggle_raw_jpeg_stacking,
    set_raw_jpeg_stacking: bool,
    toggle_pair_stream,

    // Thumbnail cache maintenance
    precache_directory,

    // Application lifecycle
    quit,
    quit_server,
};

test "ParamSpec - Compile-time assertions verify all 13 parameters" {
    try std.testing.expectEqual(EditParam.count, specs.len);
    inline for (specs, 0..) |spec, i| {
        const expected_param: EditParam = @fromBackingInt(@intCast(i));
        try std.testing.expectEqual(expected_param, spec.param);
        try std.testing.expect(spec.min < spec.max);
        try std.testing.expect(spec.default >= spec.min);
        try std.testing.expect(spec.default <= spec.max);
        try std.testing.expect(spec.step > 0.0);
        try std.testing.expect(spec.snap_radius > 0.0);
        try std.testing.expect(spec.slug.len > 0);
        try std.testing.expect(spec.label.len > 0);
    }
}

test "ParamSpec - clamp and snap behavior around defaults" {
    for (specs) |spec| {
        // Clamp out-of-bounds
        try std.testing.expectEqual(spec.min, spec.clamp(spec.min - 10.0));
        try std.testing.expectEqual(spec.max, spec.clamp(spec.max + 10.0));
        try std.testing.expectEqual(spec.default, spec.clamp(spec.default));

        // Snap near default on whichever side stays in bounds (important for
        // contrast_blend where default == max == 1.0).
        const dir: f32 = if (spec.default + spec.snap_radius * 1.5 <= spec.max)
            1.0
        else
            -1.0;
        const near_def = spec.default + dir * spec.snap_radius * 0.5;
        try std.testing.expectEqual(spec.default, spec.snap(near_def));

        // Beyond snap radius, returns the exact unsnapped value.
        const far_def = spec.default + dir * spec.snap_radius * 1.5;
        try std.testing.expectEqual(far_def, spec.snap(far_def));

        // NaN and Inf clamp to default
        try std.testing.expectEqual(
            spec.default,
            spec.clamp(std.math.nan(f32)),
        );
        try std.testing.expectEqual(
            spec.default,
            spec.clamp(std.math.inf(f32)),
        );
    }
}

test "ParamSpec - fromSlug lookup returns exact EditParam for all 13 slugs" {
    for (specs) |spec| {
        const found = fromSlug(spec.slug);
        try std.testing.expect(found != null);
        try std.testing.expectEqual(spec.param, found.?);
    }
    try std.testing.expect(fromSlug("nonexistent") == null);
    try std.testing.expect(fromSlug("") == null);
}

test "PaletteMode.toActive and ActivePaletteMode.isTextInputDialog" {
    const bright: PaletteMode = .{ .prompt = .{ .edit_param = .brightness } };
    const goto: PaletteMode = .{ .prompt = .go_to_image };
    const slide: PaletteMode = .{ .prompt = .slideshow_interval };
    const inactive: PaletteMode = .inactive;
    const files: PaletteMode = .files;
    const actions: PaletteMode = .actions;
    const dir_nav: PaletteMode = .directory_navigator;

    try std.testing.expectEqual(
        @as(?ActivePaletteMode, null),
        inactive.toActive(),
    );
    try std.testing.expectEqual(
        @as(?ActivePaletteMode, .files),
        files.toActive(),
    );
    try std.testing.expectEqual(
        @as(?ActivePaletteMode, .actions),
        actions.toActive(),
    );
    try std.testing.expectEqual(
        @as(?ActivePaletteMode, .directory_navigator),
        dir_nav.toActive(),
    );
    try std.testing.expectEqual(
        @as(?ActivePaletteMode, .{ .prompt = .{ .edit_param = .brightness } }),
        bright.toActive(),
    );
    try std.testing.expectEqual(
        @as(?ActivePaletteMode, .{ .prompt = .go_to_image }),
        goto.toActive(),
    );
    try std.testing.expectEqual(
        @as(?ActivePaletteMode, .{ .prompt = .slideshow_interval }),
        slide.toActive(),
    );

    try std.testing.expect(bright.toActive().?.isTextInputDialog());
    try std.testing.expect(goto.toActive().?.isTextInputDialog());
    try std.testing.expect(slide.toActive().?.isTextInputDialog());
    try std.testing.expect(!files.toActive().?.isTextInputDialog());
    try std.testing.expect(!actions.toActive().?.isTextInputDialog());
    try std.testing.expect(!dir_nav.toActive().?.isTextInputDialog());
}

test "formatEditParamValue guards non-finite, huge values, and tiny buffers" {
    var buf: [32]u8 = undefined;
    const temp = getSpec(.temperature);
    const bright = getSpec(.brightness);
    const contrast = getSpec(.contrast);

    // Neutral defaults return static literals outside `buf`.
    const t0 = formatEditParamValue(&buf, temp, 0.0);
    try std.testing.expectEqualStrings("0", t0);
    try std.testing.expect(t0.ptr != &buf);

    // Non-finite inputs return neutral static literals.
    try std.testing.expectEqualStrings(
        "0",
        formatEditParamValue(&buf, temp, std.math.nan(f32)),
    );
    try std.testing.expectEqualStrings(
        "1.00x",
        formatEditParamValue(&buf, contrast, std.math.inf(f32)),
    );

    // Huge finite values clamp safely without @intFromFloat trap or overflow.
    try std.testing.expectEqualStrings(
        "+100000%",
        formatEditParamValue(&buf, bright, 1e20),
    );
    try std.testing.expectEqualStrings(
        "-100000 (Cool)",
        formatEditParamValue(&buf, temp, -1e20),
    );
    try std.testing.expectEqualStrings(
        "1000.00x",
        formatEditParamValue(&buf, contrast, 1e30),
    );
    try std.testing.expectEqualStrings(
        "0.00x",
        formatEditParamValue(&buf, contrast, -0.0),
    );

    // Undersized buffer falls back to neutral literal cleanly.
    var tiny: [2]u8 = undefined;
    try std.testing.expectEqualStrings(
        "0",
        formatEditParamValue(&tiny, temp, 0.35),
    );
}

test "formatEditParamValueAlloc zero-alloc defaults and active allocations" {
    const alloc = std.testing.allocator;

    const b0 = try formatEditParamValueAlloc(alloc, getSpec(.brightness), 0.0);
    defer b0.deinit(alloc);
    try std.testing.expectEqualStrings("0%", b0.slice());
    try std.testing.expect(b0 == .static);
    const bp = try formatEditParamValueAlloc(alloc, getSpec(.brightness), 0.25);
    defer bp.deinit(alloc);
    try std.testing.expectEqualStrings("+25%", bp.slice());
    try std.testing.expect(bp == .owned);
    const bn = try formatEditParamValueAlloc(
        alloc,
        getSpec(.brightness),
        -0.40,
    );
    defer bn.deinit(alloc);
    try std.testing.expectEqualStrings("-40%", bn.slice());
    const b_nan = try formatEditParamValueAlloc(
        alloc,
        getSpec(.brightness),
        std.math.nan(f32),
    );
    defer b_nan.deinit(alloc);
    try std.testing.expectEqualStrings("0%", b_nan.slice());

    const c1 = try formatEditParamValueAlloc(alloc, getSpec(.contrast), 1.0);
    defer c1.deinit(alloc);
    try std.testing.expectEqualStrings("1.00x", c1.slice());
    const c2 = try formatEditParamValueAlloc(alloc, getSpec(.contrast), 1.5);
    defer c2.deinit(alloc);
    try std.testing.expectEqualStrings("1.50x", c2.slice());
    const c_inf = try formatEditParamValueAlloc(
        alloc,
        getSpec(.contrast),
        std.math.inf(f32),
    );
    defer c_inf.deinit(alloc);
    try std.testing.expectEqualStrings("1.00x", c_inf.slice());

    const t0 = try formatEditParamValueAlloc(
        alloc,
        getSpec(.temperature),
        0.0,
    );
    defer t0.deinit(alloc);
    try std.testing.expectEqualStrings("0", t0.slice());
    const tw = try formatEditParamValueAlloc(
        alloc,
        getSpec(.temperature),
        0.35,
    );
    defer tw.deinit(alloc);
    try std.testing.expectEqualStrings("+35 (Warm)", tw.slice());

    const m0 = try formatEditParamValueAlloc(alloc, getSpec(.tint), 0.0);
    defer m0.deinit(alloc);
    try std.testing.expectEqualStrings("0", m0.slice());
    const mg = try formatEditParamValueAlloc(alloc, getSpec(.tint), -0.20);
    defer mg.deinit(alloc);
    try std.testing.expectEqualStrings("-20 (Green)", mg.slice());
    const mm = try formatEditParamValueAlloc(alloc, getSpec(.tint), 0.25);
    defer mm.deinit(alloc);
    try std.testing.expectEqualStrings("+25 (Magenta)", mm.slice());

    const cb = getSpec(.contrast_blend);
    const cb100 = try formatEditParamValueAlloc(alloc, cb, 1.0);
    defer cb100.deinit(alloc);
    try std.testing.expectEqualStrings("100%", cb100.slice());
    const cb50 = try formatEditParamValueAlloc(alloc, cb, 0.5);
    defer cb50.deinit(alloc);
    try std.testing.expectEqualStrings("50%", cb50.slice());
    const cb0 = try formatEditParamValueAlloc(alloc, cb, 0.0);
    defer cb0.deinit(alloc);
    try std.testing.expectEqualStrings("0%", cb0.slice());
    const cb75 = try formatEditParamValueAlloc(alloc, cb, 0.75);
    defer cb75.deinit(alloc);
    try std.testing.expectEqualStrings("75%", cb75.slice());
}

test "ZoomPreset.parse covers canonical names, aliases, labels, and invalid" {
    try std.testing.expectEqual(
        @as(?ZoomPreset, .none),
        ZoomPreset.parse("none"),
    );
    try std.testing.expectEqual(
        @as(?ZoomPreset, .none),
        ZoomPreset.parse("1:1"),
    );
    try std.testing.expectEqual(
        @as(?ZoomPreset, .none),
        ZoomPreset.parse("actual"),
    );
    try std.testing.expectEqual(
        @as(?ZoomPreset, .shrink),
        ZoomPreset.parse("shrink"),
    );
    try std.testing.expectEqual(
        @as(?ZoomPreset, .full),
        ZoomPreset.parse("full"),
    );
    try std.testing.expectEqual(
        @as(?ZoomPreset, .full),
        ZoomPreset.parse("fit"),
    );
    try std.testing.expectEqual(
        @as(?ZoomPreset, .crop),
        ZoomPreset.parse("crop"),
    );
    try std.testing.expectEqual(
        @as(?ZoomPreset, .crop),
        ZoomPreset.parse("fill"),
    );
    try std.testing.expectEqual(
        @as(?ZoomPreset, .fit_width),
        ZoomPreset.parse("fit_width"),
    );
    try std.testing.expectEqual(
        @as(?ZoomPreset, .fit_width),
        ZoomPreset.parse("width"),
    );
    try std.testing.expectEqual(
        @as(?ZoomPreset, .fit_height),
        ZoomPreset.parse("fit_height"),
    );
    try std.testing.expectEqual(
        @as(?ZoomPreset, .fit_height),
        ZoomPreset.parse("height"),
    );
    try std.testing.expect(ZoomPreset.parse("") == null);
    try std.testing.expect(ZoomPreset.parse("bogus") == null);

    for (std.meta.tags(ZoomPreset)) |preset| {
        try std.testing.expect(preset.label().len > 0);
        try std.testing.expect(preset.shortLabel().len > 0);
        try std.testing.expectEqual(preset == .crop, preset.isFill());
    }
}

/// Placement of the 1-row status bar inside the terminal viewport.
pub const InfobarPosition = enum {
    bottom,
    top,
    none,

    /// Cycles infobar placement (`bottom` -> `top` -> `none` -> `bottom`).
    pub fn next(self: InfobarPosition) InfobarPosition {
        return switch (self) {
            .bottom => .top,
            .top => .none,
            .none => .bottom,
        };
    }

    /// Parses a case-insensitive infobar placement string
    /// (`bottom`, `top`, `none`).
    pub fn parse(raw: []const u8) ?InfobarPosition {
        if (std.ascii.eqlIgnoreCase(raw, "bottom")) return .bottom;
        if (std.ascii.eqlIgnoreCase(raw, "top")) return .top;
        if (std.ascii.eqlIgnoreCase(raw, "none")) return .none;
        return null;
    }
};

test "InfobarPosition.next cycles bottom -> top -> none -> bottom" {
    try std.testing.expectEqual(
        InfobarPosition.top,
        InfobarPosition.bottom.next(),
    );
    try std.testing.expectEqual(
        InfobarPosition.none,
        InfobarPosition.top.next(),
    );
    try std.testing.expectEqual(
        InfobarPosition.bottom,
        InfobarPosition.none.next(),
    );
    try std.testing.expectEqual(
        @as(?InfobarPosition, .top),
        InfobarPosition.parse("TOP"),
    );
    try std.testing.expect(InfobarPosition.parse("invalid") == null);
}
