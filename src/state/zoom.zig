//! Zoom Factor and Direction Primitives
//!
//! Leaf value types shared by `viewport.zig` and `view_transform.zig` to keep
//! internal imports acyclic.

const std = @import("std");

/// Type-safe zoom factor wrapper protecting against zero-initialization,
/// division-by-zero, and NaN.
pub const ZoomFactor = struct {
    value: f32 = 1.0,

    pub const min: f32 = 0.001;
    pub const max: f32 = 100.0;

    /// Initializes a sanitized zoom factor clamped to [min, max], defaulting to
    /// 1.0 on invalid or non-positive input.
    pub fn init(raw: f32) ZoomFactor {
        if (std.math.isNan(raw) or raw <= 0.0) {
            return .{ .value = 1.0 };
        }
        return .{ .value = std.math.clamp(raw, min, max) };
    }

    /// Returns the active zoom scalar, guaranteed to be positive and non-NaN.
    pub fn get(self: ZoomFactor) f32 {
        if (self.value <= 0.0 or std.math.isNan(self.value)) {
            return 1.0;
        }
        return self.value;
    }

    /// Computes the ratio of `new_zoom` relative to `self`.
    pub fn ratioTo(self: ZoomFactor, new_zoom: ZoomFactor) f32 {
        return new_zoom.get() / self.get();
    }
};

/// Cardinal zoom direction for keyboard zooming.
pub const ZoomDirection = enum(u1) {
    in = 0,
    out = 1,
};
