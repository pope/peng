//! UI & Rendering Subsystem Module
//!
//! Provides native immediate-mode UI layout, geometry transformation passes,
//! text measurement, overlay panels, and 2-pass UI render pipelines.

const hash = @import("hash.zig");
const widgets = @import("widgets.zig");

/// Image adjustment and EXIF metadata editing panels.
pub const edit_panel = @import("edit_panel.zig");

/// UI layout generation and viewport hierarchy declaration.
pub const layout = @import("layout.zig");

/// Command palette modal and quick-action menu rendering.
pub const palette = @import("palette.zig");

/// Immediate-mode UI draw commands to GPU vertex batch translator.
pub const renderer = @import("renderer.zig");

/// Image metadata, histogram, and statistics display overlay.
pub const stats = @import("stats.zig");

/// Text truncation, sizing, and font measure helpers.
pub const text_utils = @import("text_utils.zig");

/// Color palette, styling constants, and theme definitions.
pub const theme = @import("theme.zig");

/// UI view model state and layout data structures.
pub const view_model = @import("view_model.zig");

/// Active image dissolve crossfade state.
pub const ActiveImageDissolve = view_model.ActiveImageDissolve;

/// Mutually exclusive active canvas image transition state.
pub const CanvasTransition = view_model.CanvasTransition;

/// Primary UI view model containing active layout state and flags.
pub const UiViewModel = view_model.UiViewModel;

test {
    _ = edit_panel;
    _ = hash;
    _ = layout;
    _ = palette;
    _ = renderer;
    _ = stats;
    _ = text_utils;
    _ = theme;
    _ = view_model;
    _ = widgets;
}
