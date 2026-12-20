const geom = @import("geom");
const gpu_pkg = @import("gpu");
const intents = @import("intents");
const palette_pkg = @import("palette");
const state = @import("state");
const triage = @import("triage");
const vfs = @import("vfs");

const AnimationChannel = state.AnimationChannel;
const Classification = triage.Classification;
const DecodeTelemetry = state.DecodeTelemetry;
const EditParam = intents.EditParam;
const IngestTelemetry = state.IngestTelemetry;
const PhysicalDims = geom.PhysicalDims;
const MediaEntry = vfs.MediaEntry;
const MediaItemSlice = state.MediaItemSlice;
const OverlayState = state.OverlayState;
const PaletteState = palette_pkg.PaletteState;
const SlideshowMode = state.SlideshowMode;
const SnackbarDisplay = state.SnackbarDisplay;
const TextureRef = gpu_pkg.TextureRef;
const ThumbnailInfo = state.ThumbnailInfo;
const UiRenderMetricsSnapshot = state.UiRenderMetricsSnapshot;
const UvRect = geom.UvRect;
const ViewerStats = state.ViewerStats;
const ViewMode = triage.ViewMode;
const ViewportParams = state.ViewportParams;
const VisibleState = state.VisibleState;

/// Read-only GPU thumbnail snapshot projected for UI rendering.
pub const UiThumbnailSnapshot = struct {
    texture: TextureRef,
    uv: UvRect,
    info: ThumbnailInfo,
};

/// Mutually exclusive display and telemetry view of an image's primary asset.
pub const UiAssetView = union(enum) {
    none: struct {
        start_time_ms: ?u64 = null,
    },
    cpu: struct {
        w: f32,
        h: f32,
        mime_type: []const u8,
        size_bytes: u64,
        decode: DecodeTelemetry,
    },
    gpu: struct {
        texture: TextureRef,
        w: f32,
        h: f32,
        mime_type: []const u8,
        size_bytes: u64,
        decode: DecodeTelemetry,
        ingest: IngestTelemetry,
    },
    failed,
};

/// Pure read-only image snapshot projected from cache residency before Phase 3.
/// Carries no owning CPU surfaces or slot internals.
pub const UiImageSnapshot = struct {
    auth_dims: PhysicalDims = .{ .w = 0.0, .h = 0.0 },
    is_thumb_only_loading: bool = false,
    is_raw: bool = false,
    sensor_dims: ?PhysicalDims = null,
    full_dims: ?PhysicalDims = null,
    asset: UiAssetView = .{ .none = .{} },
    thumbnail: ?UiThumbnailSnapshot = null,
    thumbnail_info: ?ThumbnailInfo = null,

    /// Returns `true` when the primary asset has a resident GPU texture.
    pub inline fn hasGpuTexture(self: UiImageSnapshot) bool {
        return switch (self.asset) {
            .gpu => true,
            .none, .cpu, .failed => false,
        };
    }
};

/// Active dissolve payload for image transitions between frames.
pub const ActiveImageDissolve = struct {
    prev_entry: UiImageSnapshot,
    prev_rotation: f32,
    prev_zoom: f32 = 1.0,
    prev_pan_x: f32 = 0.0,
    prev_pan_y: f32 = 0.0,
};

/// Mutually exclusive active canvas image transition state.
pub const CanvasTransition = union(enum) {
    none,
    thumb_crossfade,
    image_dissolve: ActiveImageDissolve,
};

/// Complete read-only UI frame snapshot separating the application update
/// phase from the render phase.
pub const UiViewModel = struct {
    is_fullscreen: bool,
    items: MediaItemSlice = .empty,
    current_entry: ?UiImageSnapshot = null,
    view_mode: ViewMode = .default,
    visible_state: VisibleState = .empty_directory,
    is_loading_files: bool,
    slideshow: SlideshowMode = .inactive,
    manga_mode: bool = false,
    overlays: OverlayState,
    active_slider: ?EditParam = null,
    window_title: []const u8 = "Peng Image Viewer",
    viewport: ViewportParams,
    palette: *const PaletteState,
    snackbar: SnackbarDisplay = .none,
    anim_values: [state.animation_state.CHANNEL_COUNT]f32 = @splat(0.0),
    transition: CanvasTransition = .none,
    current_time_ms: u64 = 0,
    stats: ViewerStats = .{},
    render_metrics: UiRenderMetricsSnapshot = .{},

    /// Returns the animated scalar value for the specified channel.
    pub inline fn anim(self: UiViewModel, channel: AnimationChannel) f32 {
        return self.anim_values[@backingInt(channel)];
    }

    /// Returns the total number of media entries in the active playlist.
    pub inline fn totalImages(self: UiViewModel) usize {
        return self.items.len;
    }

    /// Returns the raw playlist index of the selected image, if any.
    pub inline fn currentIndex(self: UiViewModel) ?usize {
        return switch (self.visible_state) {
            .selected => |s| s.raw_index,
            .empty_directory, .filtered_empty => null,
        };
    }

    /// Returns the media entry of the currently selected image, if any.
    pub inline fn currentMediaEntry(self: UiViewModel) ?MediaEntry {
        const idx = self.currentIndex() orelse return null;
        return self.getMediaEntry(idx);
    }

    /// Returns the triage classification of the currently selected image.
    pub inline fn currentClassification(self: UiViewModel) Classification {
        return switch (self.visible_state) {
            .selected => |s| s.classification,
            .empty_directory, .filtered_empty => .unflagged,
        };
    }

    /// Safely retrieves the media entry at `idx` if within bounds.
    pub inline fn getMediaEntry(self: UiViewModel, idx: usize) ?MediaEntry {
        if (idx < self.items.len) {
            return self.items.items(.entry)[idx];
        }
        return null;
    }

    /// Safely retrieves the classification at `idx`, defaulting to `.unflagged`
    /// if out of bounds.
    pub inline fn getClassification(
        self: UiViewModel,
        idx: usize,
    ) Classification {
        if (idx < self.items.len) {
            return self.items.items(.classification)[idx];
        }
        return .unflagged;
    }
};
