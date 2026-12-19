const interaction_pkg = @import("interaction.zig");
const palette_pkg = @import("palette");
const snackbar = @import("snackbar.zig");
const std = @import("std");
const types = @import("types.zig");

const InteractionState = interaction_pkg.InteractionState;
const OverlayState = types.OverlayState;
const PaletteState = palette_pkg.PaletteState;

/// Pure UI state container managing command palettes, overlays, snackbar,
/// and layout interaction tracking (zero I/O or socket handles).
pub const UiState = struct {
    palette: PaletteState,
    overlays: OverlayState = .{},
    snackbar: snackbar.SnackbarState = .{},
    interaction: InteractionState = .{},

    /// Initializes UI state and allocates command palette storage.
    pub fn init(allocator: std.mem.Allocator) !UiState {
        return .{
            .palette = try PaletteState.init(allocator),
        };
    }

    /// Releases palette allocations.
    pub fn deinit(self: *UiState, allocator: std.mem.Allocator) void {
        self.palette.deinit(allocator);
        self.* = undefined;
    }
};
