//! Pure-Zig Terminal UI Subsystem (`peng-tui`)
//!
//! Provides `libvaxis`-backed input translation, infobar/overlay layout, and
//! terminal presentation helpers without depending on SDL or `app`.

pub const canvas = @import("canvas.zig");
pub const cli = @import("cli.zig");
pub const encoder = @import("encoder.zig");
pub const fence = @import("fence.zig");
pub const infobar = @import("infobar.zig");
pub const input = @import("input.zig");
pub const overlays = @import("overlays.zig");
pub const present = @import("present.zig");
pub const quality = @import("quality.zig");
pub const readback_plan = @import("readback_plan.zig");
pub const render_key = @import("render_key.zig");

test {
    _ = canvas;
    _ = cli;
    _ = encoder;
    _ = fence;
    _ = infobar;
    _ = input;
    _ = overlays;
    _ = present;
    _ = quality;
    _ = readback_plan;
    _ = render_key;
}
