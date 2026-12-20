//! Engine Core Module
//!
//! Houses shared preview and thumbnail encoding helpers (`preview`,
//! `thumbcache`) used by worker threads and standalone CLI utilities.
//!
//! INVARIANT: Code in `src/core/` MUST NOT depend on `src/app/` or `src/ui/`
//! (zero imports of `AppState`, systems, workers, or app actions).

pub const preview = @import("preview.zig");
pub const thumbcache = @import("thumbcache.zig");

test {
    _ = preview;
    _ = thumbcache;
}
