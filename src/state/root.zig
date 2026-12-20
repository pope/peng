//! Data State Module
//!
//! Encapsulates application domain state models, view parameters,
//! type wrappers, input data structures, and view transform calculations.
//! Has zero dependencies on UI rendering or app logic.

pub const animation_state = @import("animation_state.zig");
pub const draw_list = @import("draw_list.zig");
pub const easing = @import("easing.zig");
pub const interaction = @import("interaction.zig");
pub const navigation = @import("navigation.zig");
pub const snackbar = @import("snackbar.zig");
pub const telemetry = @import("telemetry.zig");
pub const types = @import("types.zig");
pub const ui_state = @import("ui_state.zig");
pub const viewer_state = @import("viewer_state.zig");
pub const view_transform = @import("view_transform.zig");
pub const viewport = @import("viewport.zig");
const zoom = @import("zoom.zig");

pub const activeDurationMs = telemetry.activeDurationMs;
pub const ActiveImageTransition = types.ActiveImageTransition;
pub const ActiveNotification = snackbar.ActiveNotification;
pub const ActivePanTap = viewport.ActivePanTap;
pub const ActiveSnackbar = types.ActiveSnackbar;
pub const ActiveZoomTap = viewport.ActiveZoomTap;
pub const AnimationChannel = animation_state.AnimationChannel;
pub const AnimationMode = viewer_state.AnimationMode;
pub const AnimationState = animation_state.AnimationState;
pub const ArchiveTelemetry = telemetry.ArchiveTelemetry;
pub const clampZoomFactor = view_transform.clampZoomFactor;
pub const computeThumbnailUvCrop = view_transform.computeThumbnailUvCrop;
pub const DecodeTelemetry = telemetry.DecodeTelemetry;
pub const DirectionFlags = viewport.DirectionFlags;
pub const DragState = types.DragState;
pub const durationToMs = telemetry.durationToMs;
pub const duration_image_dissolve_ms =
    animation_state.duration_image_dissolve_ms;
pub const duration_thumb_crossfade_ms =
    animation_state.duration_thumb_crossfade_ms;
pub const spring_omega_edit_panel = animation_state.spring_omega_edit_panel;
pub const spring_omega_palette = animation_state.spring_omega_palette;
pub const spring_omega_snackbar = animation_state.spring_omega_snackbar;
pub const spring_omega_title_overlay =
    animation_state.spring_omega_title_overlay;
pub const EasingType = easing.EasingType;
pub const edit_panel_padding = types.edit_panel_padding;
pub const edit_panel_width = types.edit_panel_width;
pub const EditPanelHit = interaction.EditPanelHit;
pub const EditPanelState = types.EditPanelState;
pub const FloatingPanel = types.FloatingPanel;
pub const FloatingPanelKind = interaction.FloatingPanelKind;
pub const FloatingPanelRects = interaction.FloatingPanelRects;
pub const FrameHash = types.FrameHash;
pub const FrameInput = types.FrameInput;
pub const FrameMetrics = telemetry.FrameMetrics;
pub const FrameMetricsSnapshot = telemetry.FrameMetricsSnapshot;
pub const FrameSample = telemetry.FrameSample;
pub const ImageEdits = viewport.ImageEdits;
pub const ImageTransition = types.ImageTransition;
pub const IngestTelemetry = telemetry.IngestTelemetry;
pub const InteractionState = interaction.InteractionState;
pub const loading_grace_period_ms = types.loading_grace_period_ms;
pub const MediaItem = navigation.MediaItem;
pub const MediaItemSlice = navigation.MediaItemSlice;
pub const MipmapTelemetry = telemetry.MipmapTelemetry;
pub const min_slideshow_dissolve_interval_s =
    animation_state.min_slideshow_dissolve_interval_s;
pub const NavigationState = navigation.NavigationState;
pub const OverlayState = types.OverlayState;
pub const PaletteClickHit = interaction.PaletteClickHit;
pub const PaletteItemHit = interaction.PaletteItemHit;
pub const PanController = viewport.PanController;
pub const PanMetrics = viewport.PanMetrics;
pub const PanTap = viewport.PanTap;
pub const present_idle_gap_ms = telemetry.present_idle_gap_ms;
pub const PresentCadence = telemetry.PresentCadence;
pub const PresentTracker = telemetry.PresentTracker;
pub const QuitRequest = types.QuitRequest;
pub const RenderStats = telemetry.RenderStats;
pub const ScrollCadence = types.ScrollCadence;
pub const slider_knob_active_diameter = types.slider_knob_active_diameter;
pub const SlideshowClock = types.SlideshowClock;
pub const SlideshowMode = types.SlideshowMode;
pub const SnackbarDisplay = types.SnackbarDisplay;
pub const SnackbarNotification = snackbar.SnackbarNotification;
pub const SnackbarPhase = snackbar.SnackbarPhase;
pub const SnackbarRule = snackbar.SnackbarRule;
pub const SnackbarState = snackbar.SnackbarState;
pub const SnackbarTrigger = snackbar.SnackbarTrigger;
pub const StatsSummary = telemetry.StatsSummary;
pub const TextureHandle = types.TextureHandle;
pub const TextureUploadId = types.TextureUploadId;
pub const ThumbnailInfo = telemetry.ThumbnailInfo;
pub const ThumbnailSource = telemetry.ThumbnailSource;
pub const ThumbnailStats = telemetry.ThumbnailStats;
pub const timestampToMs = telemetry.timestampToMs;
pub const TitleDisplay = types.TitleDisplay;
pub const TouchFinger = types.TouchFinger;
pub const TouchTracker = types.TouchTracker;
pub const UiRenderMetrics = telemetry.UiRenderMetrics;
pub const UiRenderMetricsSnapshot = telemetry.UiRenderMetricsSnapshot;
pub const UiState = ui_state.UiState;
pub const UploadMode = telemetry.UploadMode;
pub const ViewerDefaults = viewer_state.ViewerDefaults;
pub const ViewerState = viewer_state.ViewerState;
pub const ViewerStats = telemetry.ViewerStats;
pub const ViewportParams = viewport.ViewportParams;
pub const VisibleState = types.VisibleState;
pub const ZoomController = viewport.ZoomController;
pub const ZoomDirection = zoom.ZoomDirection;
pub const ZoomFactor = zoom.ZoomFactor;
pub const ZoomFlags = viewport.ZoomFlags;
pub const ZoomMode = viewport.ZoomMode;
pub const ZoomPhase = viewport.ZoomPhase;

test {
    _ = animation_state;
    _ = draw_list;
    _ = easing;
    _ = interaction;
    _ = navigation;
    _ = snackbar;
    _ = telemetry;
    _ = types;
    _ = ui_state;
    _ = viewer_state;
    _ = view_transform;
    _ = viewport;
    _ = zoom;
}
