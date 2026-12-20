//! Windowing, Display State, Cursor, and OS Event Lifecycle Adapter
//!
//! Layer 2 adapter fencing `sdl.Window`, `sdl.Cursor`, screensaver inhibition,
//! text input toggling, and wake/terminate event signals behind a single
//! module so `app` and `peng-tui` need zero direct `sdl` imports.

const sdl = @import("sdl");

pub const display = @import("display.zig");

/// OS window display state (`visible` vs `hidden`).
pub const DisplayState = display.DisplayState;

/// Underlying display backend (`headless` vs `windowed`).
pub const DisplayBackend = display.DisplayBackend;

/// Active window handle paired with cached title, flags, and cursor state.
pub const ActiveWindow = display.ActiveWindow;

/// OS cursor handle lifecycle state.
pub const CursorState = display.CursorState;

/// Enables OS text input events when a visible window is active.
pub const startTextInput = display.startTextInput;

/// Disables OS text input events when a visible window is active.
pub const stopTextInput = display.stopTextInput;

/// Logical cursor shapes supported by `ActiveWindow.syncCursor`.
pub const CursorKind = enum {
    default,
    pointer,
};

/// Opaque window handle wrapping `sdl.Window`.
pub const Window = struct {
    raw: sdl.Window,

    /// Wraps an `sdl.Window` handle for Layer 2 callers.
    pub inline fn fromSdl(win: sdl.Window) Window {
        return .{ .raw = win };
    }

    /// Unwraps the underlying `sdl.Window` handle for Layer 2 callers.
    pub inline fn toSdl(self: Window) sdl.Window {
        return self.raw;
    }

    /// Destroys the underlying OS window.
    pub inline fn destroy(self: Window) void {
        self.raw.destroy();
    }

    /// Logical or physical 2D window dimensions.
    pub const Size = struct { w: i32, h: i32 };

    /// Returns the window's logical size in points/screen coordinates.
    pub inline fn getSize(self: Window) Size {
        const sz = self.raw.getSize();
        return .{ .w = sz.w, .h = sz.h };
    }

    /// Returns the window's physical drawable size in pixels.
    pub inline fn getSizeInPixels(self: Window) Size {
        const sz = self.raw.getSizeInPixels();
        return .{ .w = sz.w, .h = sz.h };
    }

    /// Returns the window's content display scale factor.
    pub inline fn getDisplayScale(self: Window) f32 {
        return self.raw.getDisplayScale();
    }

    /// Returns the window's surface pixel format identifier.
    pub inline fn getPixelFormat(self: Window) u32 {
        return self.raw.getPixelFormat();
    }

    /// Shows the window on screen.
    pub inline fn show(self: Window) bool {
        return self.raw.show();
    }

    /// Hides the window from screen.
    pub inline fn hide(self: Window) bool {
        return self.raw.hide();
    }

    /// Restores a minimized or maximized window.
    pub inline fn restore(self: Window) bool {
        return self.raw.restore();
    }

    /// Raises the window above other windows and requests input focus.
    pub inline fn raise(self: Window) bool {
        return self.raw.raise();
    }

    /// Toggles fullscreen mode on the window.
    pub inline fn setFullscreen(self: Window, fullscreen: bool) !void {
        return self.raw.setFullscreen(fullscreen);
    }

    /// Toggles window border decorations (`true` shows borders).
    pub inline fn setBordered(self: Window, bordered: bool) bool {
        return self.raw.setBordered(bordered);
    }

    /// Updates the OS window title.
    pub inline fn setTitle(self: Window, title: [:0]const u8) void {
        self.raw.setTitle(title);
    }

    /// Enables OS text input events for this window.
    pub inline fn startTextInput(self: Window) bool {
        return self.raw.startTextInput();
    }

    /// Disables OS text input events for this window.
    pub inline fn stopTextInput(self: Window) bool {
        return self.raw.stopTextInput();
    }
};

/// Re-enables the OS screensaver / idle power manager.
pub fn enableScreenSaver() bool {
    return sdl.enableScreenSaver();
}

/// Pushes a wake event onto the SDL event queue so blocked main loops resume.
pub fn pushWakeEvent() void {
    _ = sdl.events.pushUserEvent();
}

/// Returns `true` if a process termination signal (SIGINT/SIGTERM) was caught.
pub fn consumeTerminateSignal() bool {
    return sdl.events.consumeTerminateSignal();
}

test {
    _ = display;
}
