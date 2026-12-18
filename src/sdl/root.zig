//! SDL3 Low-Level Platform Abstraction Module
//!
//! Idiomatic Zig wrappers around SDL3 C APIs for window management,
//! GPU command buffers, event polling, surfaces, and fonts.

const builtin = @import("builtin");
pub const events = @import("events.zig");
pub const font = @import("font.zig");
pub const gpu = @import("gpu.zig");
pub const keys = @import("keys.zig");
pub const surface = @import("surface.zig");
const wayland_shm = @import("wayland_shm.zig");
pub const window = @import("window.zig");

pub const Cursor = window.Cursor;
pub const disableScreenSaver = window.disableScreenSaver;
pub const enableScreenSaver = window.enableScreenSaver;
pub const Event = events.Event;
pub const event_type = events.event_type;
pub const Font = font.Font;
pub const getError = events.getError;
pub const getPrimaryDisplayContentScale = window.getPrimaryDisplayContentScale;
pub const hint = events.hint;
pub const init = events.init;
pub const init_flags = events.init_flags;
pub const initTtf = font.initTtf;
pub const mouse = events.mouse;
pub const PixelFormat = surface.PixelFormat;
pub const quit = events.quit;
pub const quitTtf = font.quitTtf;
pub const SoftwarePresenter = window.SoftwarePresenter;
pub const Surface = surface.Surface;
pub const SystemCursor = window.SystemCursor;
pub const wasInit = events.wasInit;
pub const Window = window.Window;
pub const window_flags = window.window_flags;

const has_glibc_malloc_trim = builtin.link_libc and
    builtin.os.tag == .linux and
    builtin.abi.isGnu();

extern "c" fn malloc_trim(pad: usize) c_int;

/// Returns unused freed pages from C `malloc` arenas (including worker thread
/// arenas created by `SDL_image` / `SDL_Surface` decodes) to the OS kernel.
pub fn reclaimProcessHeap() void {
    if (comptime has_glibc_malloc_trim) {
        _ = malloc_trim(0);
    }
}

test {
    _ = events;
    _ = font;
    _ = gpu;
    _ = keys;
    _ = surface;
    _ = wayland_shm;
    _ = window;
}
