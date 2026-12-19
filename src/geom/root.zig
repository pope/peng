//! 2D Geometry & Coordinate Space Primitives Module
//!
//! Provides zero-dependency 2D coordinate, dimension, DPI scaling, and
//! rectangle primitives shared across image header probing, viewport math,
//! GPU rasterization, and UI layout.
//!
//! INVARIANT: `src/geom/` is a pure `std` leaf module with zero internal or C
//! module dependencies.

const std = @import("std");

/// Strictly positive (`>= 1`) integer 2D pixel dimensions (`w x h`).
pub const PositiveDimsU32 = struct {
    w: u32 = 800,
    h: u32 = 600,

    /// Constructs `PositiveDimsU32` when both `w_i` and `h_i` are strictly
    /// positive (`> 0`), clamping each axis to `max_dim`, or returns `null`.
    pub inline fn initClamped(
        w_i: i64,
        h_i: i64,
        max_dim: u32,
    ) ?PositiveDimsU32 {
        if (w_i <= 0 or h_i <= 0 or max_dim == 0) return null;
        const max_i64: i64 = @intCast(max_dim);
        return .{
            .w = @intCast(@min(w_i, max_i64)),
            .h = @intCast(@min(h_i, max_i64)),
        };
    }

    /// Parses a `<W>x<H>` or `<W>X<H>` positive integer dimension string.
    /// When `max_dim` is non-null, positive axes are clamped to `max_dim`.
    /// Returns `null` on invalid syntax, non-positive axes, or overflow.
    pub fn parseWxH(val: []const u8, max_dim: ?u32) ?PositiveDimsU32 {
        const sep = std.mem.findScalar(u8, val, 'x') orelse
            std.mem.findScalar(u8, val, 'X') orelse
            return null;
        if (max_dim) |cap| {
            const w = std.fmt.parseInt(i64, val[0..sep], 10) catch
                return null;
            const h = std.fmt.parseInt(i64, val[sep + 1 ..], 10) catch
                return null;
            return initClamped(w, h, cap);
        }
        const w = std.fmt.parseInt(u32, val[0..sep], 10) catch return null;
        const h = std.fmt.parseInt(u32, val[sep + 1 ..], 10) catch
            return null;
        if (w == 0 or h == 0) return null;
        return .{ .w = w, .h = h };
    }
};

/// Display DPI scale factor mapping between logical UI points and physical
/// framebuffer pixels (`physical = logical * scale`).
pub const DpiScale = struct {
    x: f32 = 1.0,
    y: f32 = 1.0,

    /// Returns a sanitized `DpiScale` where non-positive or non-finite scale
    /// axes fall back to `1.0`.
    pub inline fn init(scale_x: f32, scale_y: f32) DpiScale {
        return .{
            .x = if (scale_x > 0.0 and std.math.isFinite(scale_x))
                scale_x
            else
                1.0,
            .y = if (scale_y > 0.0 and std.math.isFinite(scale_y))
                scale_y
            else
                1.0,
        };
    }
};

/// 2D width and height expressed in logical UI points (window layout space).
pub const LogicalDims = struct {
    w: f32 = 0.0,
    h: f32 = 0.0,

    /// Converts logical dimensions into physical framebuffer pixel dimensions
    /// using the display `DpiScale`.
    pub inline fn toPhysical(self: LogicalDims, scale: DpiScale) PhysicalDims {
        const s = DpiScale.init(scale.x, scale.y);
        return .{
            .w = self.w * s.x,
            .h = self.h * s.y,
        };
    }
};

/// 2D width and height expressed in physical framebuffer or image texel pixels.
pub const PhysicalDims = struct {
    w: f32 = 0.0,
    h: f32 = 0.0,

    /// Returns a `PhysicalDims` only when both `w` and `h` are strictly
    /// positive and finite, or `null` otherwise.
    pub inline fn initPositive(w: f32, h: f32) ?PhysicalDims {
        if (w > 0.0 and h > 0.0 and
            std.math.isFinite(w) and std.math.isFinite(h))
        {
            return .{ .w = w, .h = h };
        }
        return null;
    }

    /// Returns this instance if both dimensions are strictly positive and
    /// finite, or `null` otherwise.
    pub inline fn asPositive(self: PhysicalDims) ?PhysicalDims {
        return initPositive(self.w, self.h);
    }

    /// Converts strictly positive finite physical dimensions to integer pixel
    /// dimensions, or returns `null` if either axis is non-positive or
    /// non-finite.
    pub inline fn toPositiveU32(self: PhysicalDims) ?PositiveDimsU32 {
        const valid = self.asPositive() orelse return null;
        const max_dim: f32 = @floatFromInt(std.math.maxInt(u24));
        const w_u32: u32 = @intFromFloat(@min(valid.w, max_dim));
        const h_u32: u32 = @intFromFloat(@min(valid.h, max_dim));
        if (w_u32 == 0 or h_u32 == 0) return null;
        return .{ .w = w_u32, .h = h_u32 };
    }

    /// Converts physical pixel dimensions into logical UI point dimensions
    /// using the display `DpiScale`.
    pub inline fn toLogical(self: PhysicalDims, scale: DpiScale) LogicalDims {
        const s = DpiScale.init(scale.x, scale.y);
        return .{
            .w = self.w / s.x,
            .h = self.h / s.y,
        };
    }
};

/// 2D coordinates or offset expressed in logical UI points (window layout
/// space).
pub const LogicalPoint = struct {
    x: f32 = 0.0,
    y: f32 = 0.0,

    /// Converts a logical UI point into physical framebuffer pixel coordinates
    /// using the display `DpiScale`.
    pub inline fn toPhysical(
        self: LogicalPoint,
        scale: DpiScale,
    ) PhysicalPoint {
        const s = DpiScale.init(scale.x, scale.y);
        return .{
            .x = self.x * s.x,
            .y = self.y * s.y,
        };
    }
};

/// 2D coordinates or offset expressed in physical framebuffer pixels.
pub const PhysicalPoint = struct {
    x: f32 = 0.0,
    y: f32 = 0.0,

    /// Converts physical framebuffer pixel coordinates into a logical UI point
    /// using the display `DpiScale`.
    pub inline fn toLogical(self: PhysicalPoint, scale: DpiScale) LogicalPoint {
        const s = DpiScale.init(scale.x, scale.y);
        return .{
            .x = self.x / s.x,
            .y = self.y / s.y,
        };
    }
};

/// Integer pixel rectangle for scissor clipping and bounds.
pub const Rect = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,
};

/// Floating-point pixel rectangle for UI and viewport quad emission.
pub const FRect = struct {
    x: f32 = 0.0,
    y: f32 = 0.0,
    w: f32 = 0.0,
    h: f32 = 0.0,

    /// Slices `amount` (clamped to `[0.0, self.w]`) off the left edge of this
    /// rectangle, advancing `self.x` and shrinking `self.w`, and returns the
    /// sliced-off left sub-rectangle.
    pub inline fn cutLeft(self: *FRect, amount: f32) FRect {
        const slice_w = std.math.clamp(amount, 0.0, self.w);
        const result: FRect = .{
            .x = self.x,
            .y = self.y,
            .w = slice_w,
            .h = self.h,
        };
        self.x += slice_w;
        self.w -= slice_w;
        return result;
    }

    /// Slices `amount` (clamped to `[0.0, self.w]`) off the right edge of this
    /// rectangle, shrinking `self.w`, and returns the sliced-off right
    /// sub-rectangle.
    pub inline fn cutRight(self: *FRect, amount: f32) FRect {
        const slice_w = std.math.clamp(amount, 0.0, self.w);
        self.w -= slice_w;
        return .{
            .x = self.x + self.w,
            .y = self.y,
            .w = slice_w,
            .h = self.h,
        };
    }

    /// Slices `amount` (clamped to `[0.0, self.h]`) off the top edge of this
    /// rectangle, advancing `self.y` and shrinking `self.h`, and returns the
    /// sliced-off top sub-rectangle.
    pub inline fn cutTop(self: *FRect, amount: f32) FRect {
        const slice_h = std.math.clamp(amount, 0.0, self.h);
        const result: FRect = .{
            .x = self.x,
            .y = self.y,
            .w = self.w,
            .h = slice_h,
        };
        self.y += slice_h;
        self.h -= slice_h;
        return result;
    }

    /// Slices `amount` (clamped to `[0.0, self.h]`) off the bottom edge of
    /// this rectangle, shrinking `self.h`, and returns the sliced-off bottom
    /// sub-rectangle.
    pub inline fn cutBottom(self: *FRect, amount: f32) FRect {
        const slice_h = std.math.clamp(amount, 0.0, self.h);
        self.h -= slice_h;
        return .{
            .x = self.x,
            .y = self.y + self.h,
            .w = self.w,
            .h = slice_h,
        };
    }

    /// Returns a new rectangle inset uniformly on all four edges by `pad`.
    pub inline fn inset(self: FRect, pad: f32) FRect {
        return self.insetXY(pad, pad);
    }

    /// Returns a new rectangle inset horizontally by `pad_x` and vertically
    /// by `pad_y`.
    pub inline fn insetXY(self: FRect, pad_x: f32, pad_y: f32) FRect {
        return self.insetEdges(pad_x, pad_x, pad_y, pad_y);
    }

    /// Returns a new rectangle inset by individual edge amounts, clamping
    /// resulting width and height to zero.
    pub inline fn insetEdges(
        self: FRect,
        left: f32,
        right: f32,
        top: f32,
        bottom: f32,
    ) FRect {
        return .{
            .x = self.x + left,
            .y = self.y + top,
            .w = @max(0.0, self.w - left - right),
            .h = @max(0.0, self.h - top - bottom),
        };
    }

    /// Returns the center point of this rectangle in logical coordinates.
    pub inline fn center(self: FRect) LogicalPoint {
        return .{
            .x = self.x + self.w * 0.5,
            .y = self.y + self.h * 0.5,
        };
    }

    /// Returns a new rectangle of dimensions `(target_w, target_h)` centered
    /// inside this rectangle.
    pub inline fn centered(self: FRect, target_w: f32, target_h: f32) FRect {
        return .{
            .x = self.x + (self.w - target_w) * 0.5,
            .y = self.y + (self.h - target_h) * 0.5,
            .w = target_w,
            .h = target_h,
        };
    }

    /// Returns `true` if `pt` falls within this rectangle's half-open bounds
    /// `[x, x + w)` and `[y, y + h)`.
    pub inline fn contains(self: FRect, pt: LogicalPoint) bool {
        return self.w > 0.0 and self.h > 0.0 and
            pt.x >= self.x and pt.x < self.x + self.w and
            pt.y >= self.y and pt.y < self.y + self.h;
    }

    /// Feeds this rectangle's coordinates canonically into `hasher`.
    pub fn hash(self: FRect, hasher: *std.hash.Wyhash) void {
        hashF32(hasher, self.x);
        hashF32(hasher, self.y);
        hashF32(hasher, self.w);
        hashF32(hasher, self.h);
    }
};

/// Returns canonical IEEE-754 bits for `val`, normalizing `-0.0` to `+0.0`
/// and any NaN payload/sign to a single quiet NaN (`0x7fc0_0000`).
pub inline fn canonicalF32Bits(val: f32) u32 {
    if (std.math.isNan(val)) return 0x7fc0_0000;
    const canon: f32 = if (val == 0.0) 0.0 else val;
    return @bitCast(canon);
}

/// Feeds a canonicalized `f32` into `hasher`.
pub inline fn hashF32(hasher: *std.hash.Wyhash, val: f32) void {
    const bits = canonicalF32Bits(val);
    hasher.update(std.mem.asBytes(&bits));
}

inline fn hashOptF32(hasher: *std.hash.Wyhash, val: ?f32) void {
    if (val) |v| {
        hasher.update(&.{1});
        hashF32(hasher, v);
    } else {
        hasher.update(&.{0});
    }
}

/// 2D floating-point coordinate in screen pixels.
pub const FPoint = struct {
    x: f32,
    y: f32,
};

/// Complete per-quad render descriptor specifying UV sub-rectangles, alpha,
/// rotation, and dynamic geometry overrides for rendering and transitions.
pub const UvRect = struct {
    u_min: f32 = 0.0,
    v_min: f32 = 0.0,
    u_max: f32 = 1.0,
    v_max: f32 = 1.0,
    alpha: f32 = 1.0,
    rotation_angle: ?f32 = null,
    override_zoom: ?f32 = null,
    override_pan: ?PhysicalPoint = null,
    source_dims: ?PhysicalDims = null,

    /// Feeds every field of this `UvRect` canonically into `hasher` without
    /// reading optional alignment padding or undefined `null` payloads.
    pub fn hash(self: UvRect, hasher: *std.hash.Wyhash) void {
        hashF32(hasher, self.u_min);
        hashF32(hasher, self.v_min);
        hashF32(hasher, self.u_max);
        hashF32(hasher, self.v_max);
        hashF32(hasher, self.alpha);
        hashOptF32(hasher, self.rotation_angle);
        hashOptF32(hasher, self.override_zoom);
        if (self.override_pan) |p| {
            hasher.update(&.{1});
            hashF32(hasher, p.x);
            hashF32(hasher, p.y);
        } else {
            hasher.update(&.{0});
        }
        if (self.source_dims) |d| {
            hasher.update(&.{1});
            hashF32(hasher, d.w);
            hashF32(hasher, d.h);
        } else {
            hasher.update(&.{0});
        }
    }
};

test "PositiveDimsU32.initClamped" {
    const valid = PositiveDimsU32.initClamped(800, 600, 4096);
    try std.testing.expect(valid != null);
    try std.testing.expectEqual(@as(u32, 800), valid.?.w);
    try std.testing.expectEqual(@as(u32, 600), valid.?.h);

    const clamped = PositiveDimsU32.initClamped(5000, 3000, 4096);
    try std.testing.expect(clamped != null);
    try std.testing.expectEqual(@as(u32, 4096), clamped.?.w);
    try std.testing.expectEqual(@as(u32, 3000), clamped.?.h);

    try std.testing.expect(PositiveDimsU32.initClamped(0, 600, 4096) == null);
    try std.testing.expect(PositiveDimsU32.initClamped(800, 0, 4096) == null);
    try std.testing.expect(PositiveDimsU32.initClamped(-10, 600, 4096) == null);
    try std.testing.expect(PositiveDimsU32.initClamped(800, -5, 4096) == null);
    try std.testing.expect(PositiveDimsU32.initClamped(-1, -1, 4096) == null);
    try std.testing.expect(PositiveDimsU32.initClamped(800, 600, 0) == null);
}

test "LogicalDims, PhysicalDims, LogicalPoint, and PhysicalPoint conversions" {
    const scale = DpiScale.init(2.0, 2.0);
    const log_dims: LogicalDims = .{ .w = 1000.0, .h = 800.0 };
    const phys_dims = log_dims.toPhysical(scale);
    try std.testing.expectApproxEqAbs(@as(f32, 2000.0), phys_dims.w, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1600.0), phys_dims.h, 0.001);

    const roundtrip_dims = phys_dims.toLogical(scale);
    try std.testing.expectApproxEqAbs(
        @as(f32, 1000.0),
        roundtrip_dims.w,
        0.001,
    );
    try std.testing.expectApproxEqAbs(@as(f32, 800.0), roundtrip_dims.h, 0.001);

    const log_pt: LogicalPoint = .{ .x = 250.0, .y = 150.0 };
    const phys_pt = log_pt.toPhysical(scale);
    try std.testing.expectApproxEqAbs(@as(f32, 500.0), phys_pt.x, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 300.0), phys_pt.y, 0.001);

    const roundtrip_pt = phys_pt.toLogical(scale);
    try std.testing.expectApproxEqAbs(@as(f32, 250.0), roundtrip_pt.x, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 150.0), roundtrip_pt.y, 0.001);

    // Invalid / non-positive scale sanitizes to 1.0
    const bad_scale = DpiScale.init(0.0, std.math.nan(f32));
    try std.testing.expectEqual(@as(f32, 1.0), bad_scale.x);
    try std.testing.expectEqual(@as(f32, 1.0), bad_scale.y);
}

test "PhysicalDims.initPositive and asPositive validation" {
    // Valid strictly positive dimensions
    const valid = PhysicalDims.initPositive(100.0, 50.0);
    try std.testing.expect(valid != null);
    try std.testing.expectEqual(
        PhysicalDims{ .w = 100.0, .h = 50.0 },
        valid.?,
    );
    try std.testing.expectEqual(
        PhysicalDims{ .w = 100.0, .h = 50.0 },
        valid.?.asPositive().?,
    );

    // Zero dimensions
    try std.testing.expect(PhysicalDims.initPositive(0.0, 50.0) == null);
    try std.testing.expect(PhysicalDims.initPositive(100.0, 0.0) == null);
    try std.testing.expect(
        (PhysicalDims{ .w = 0.0, .h = 50.0 }).asPositive() == null,
    );
    try std.testing.expect(
        (PhysicalDims{ .w = 100.0, .h = 0.0 }).asPositive() == null,
    );

    // Negative dimensions
    try std.testing.expect(PhysicalDims.initPositive(-10.0, 50.0) == null);
    try std.testing.expect(PhysicalDims.initPositive(100.0, -10.0) == null);
    try std.testing.expect(
        (PhysicalDims{ .w = -10.0, .h = 50.0 }).asPositive() == null,
    );

    // NaN and Inf
    try std.testing.expect(
        PhysicalDims.initPositive(std.math.nan(f32), 50.0) == null,
    );
    try std.testing.expect(
        PhysicalDims.initPositive(100.0, std.math.nan(f32)) == null,
    );
    try std.testing.expect(
        PhysicalDims.initPositive(std.math.inf(f32), 50.0) == null,
    );
    try std.testing.expect(
        PhysicalDims.initPositive(100.0, std.math.inf(f32)) == null,
    );
}

test "FRect.cutLeft, cutRight, cutTop, cutBottom" {
    var rect: FRect = .{ .x = 10.0, .y = 20.0, .w = 100.0, .h = 50.0 };

    // Cut 20 off left
    const left = rect.cutLeft(20.0);
    try std.testing.expectEqual(
        FRect{ .x = 10.0, .y = 20.0, .w = 20.0, .h = 50.0 },
        left,
    );
    try std.testing.expectEqual(
        FRect{ .x = 30.0, .y = 20.0, .w = 80.0, .h = 50.0 },
        rect,
    );

    // Cut 15 off right
    const right = rect.cutRight(15.0);
    try std.testing.expectEqual(
        FRect{ .x = 95.0, .y = 20.0, .w = 15.0, .h = 50.0 },
        right,
    );
    try std.testing.expectEqual(
        FRect{ .x = 30.0, .y = 20.0, .w = 65.0, .h = 50.0 },
        rect,
    );

    // Cut 10 off top
    const top = rect.cutTop(10.0);
    try std.testing.expectEqual(
        FRect{ .x = 30.0, .y = 20.0, .w = 65.0, .h = 10.0 },
        top,
    );
    try std.testing.expectEqual(
        FRect{ .x = 30.0, .y = 30.0, .w = 65.0, .h = 40.0 },
        rect,
    );

    // Cut 10 off bottom
    const bottom = rect.cutBottom(10.0);
    try std.testing.expectEqual(
        FRect{ .x = 30.0, .y = 60.0, .w = 65.0, .h = 10.0 },
        bottom,
    );
    try std.testing.expectEqual(
        FRect{ .x = 30.0, .y = 30.0, .w = 65.0, .h = 30.0 },
        rect,
    );

    // Clamping: cutting more than available width
    const over_cut = rect.cutLeft(200.0);
    try std.testing.expectEqual(
        FRect{ .x = 30.0, .y = 30.0, .w = 65.0, .h = 30.0 },
        over_cut,
    );
    try std.testing.expectEqual(@as(f32, 0.0), rect.w);

    // Clamping: negative cut amounts are clamped to 0
    var zero_cut_rect: FRect = .{ .x = 5.0, .y = 5.0, .w = 50.0, .h = 50.0 };
    const neg_cut = zero_cut_rect.cutTop(-10.0);
    try std.testing.expectEqual(
        FRect{ .x = 5.0, .y = 5.0, .w = 50.0, .h = 0.0 },
        neg_cut,
    );
    try std.testing.expectEqual(
        FRect{ .x = 5.0, .y = 5.0, .w = 50.0, .h = 50.0 },
        zero_cut_rect,
    );
}

test "FRect.inset, insetXY, insetEdges, center, centered, contains" {
    const r: FRect = .{ .x = 10.0, .y = 20.0, .w = 100.0, .h = 60.0 };

    // Inset
    const in1 = r.inset(5.0);
    try std.testing.expectEqual(
        FRect{ .x = 15.0, .y = 25.0, .w = 90.0, .h = 50.0 },
        in1,
    );

    // InsetXY
    const in_xy = r.insetXY(10.0, 5.0);
    try std.testing.expectEqual(
        FRect{ .x = 20.0, .y = 25.0, .w = 80.0, .h = 50.0 },
        in_xy,
    );

    // InsetEdges with clamping
    const in_edges = r.insetEdges(5.0, 10.0, 15.0, 20.0);
    try std.testing.expectEqual(
        FRect{ .x = 15.0, .y = 35.0, .w = 85.0, .h = 25.0 },
        in_edges,
    );
    const in_over = r.inset(100.0);
    try std.testing.expectEqual(@as(f32, 0.0), in_over.w);
    try std.testing.expectEqual(@as(f32, 0.0), in_over.h);

    // Center and centered
    const c = r.center();
    try std.testing.expectEqual(LogicalPoint{ .x = 60.0, .y = 50.0 }, c);

    const ctr = r.centered(40.0, 20.0);
    try std.testing.expectEqual(
        FRect{ .x = 40.0, .y = 40.0, .w = 40.0, .h = 20.0 },
        ctr,
    );

    // Contains
    try std.testing.expect(r.contains(.{ .x = 10.0, .y = 20.0 }));
    try std.testing.expect(r.contains(.{ .x = 60.0, .y = 50.0 }));
    try std.testing.expect(!r.contains(.{ .x = 9.9, .y = 20.0 }));
    try std.testing.expect(!r.contains(.{ .x = 110.0, .y = 50.0 }));
    try std.testing.expect(!r.contains(.{ .x = 50.0, .y = 80.0 }));
    try std.testing.expect(!r.contains(.{ .x = 50.0, .y = 19.9 }));

    // Empty rect contains nothing
    const empty_rect: FRect = .{ .x = 0.0, .y = 0.0, .w = 0.0, .h = 10.0 };
    try std.testing.expect(!empty_rect.contains(.{ .x = 0.0, .y = 5.0 }));
}

test "canonicalF32Bits and UvRect.hash ignore -0.0 and null payload residue" {
    try std.testing.expectEqual(
        canonicalF32Bits(0.0),
        canonicalF32Bits(-0.0),
    );

    const uv_clean: UvRect = .{};
    var uv_reused: UvRect = .{
        .u_min = -0.0,
        .v_min = -0.0,
        .override_pan = .{ .x = 123.5, .y = -456.25 },
        .source_dims = .{ .w = 4000.0, .h = 3000.0 },
    };
    uv_reused.override_pan = null;
    uv_reused.source_dims = null;

    var h1 = std.hash.Wyhash.init(0);
    uv_clean.hash(&h1);
    var h2 = std.hash.Wyhash.init(0);
    uv_reused.hash(&h2);
    try std.testing.expectEqual(h1.final(), h2.final());

    var uv_with_dims = uv_clean;
    uv_with_dims.source_dims = .{ .w = 1920.0, .h = 1080.0 };
    var h3 = std.hash.Wyhash.init(0);
    uv_with_dims.hash(&h3);
    try std.testing.expect(h1.final() != h3.final());
}

test "PositiveDimsU32.parseWxH validates and optionally clamps" {
    try std.testing.expectEqual(
        PositiveDimsU32{ .w = 800, .h = 600 },
        PositiveDimsU32.parseWxH("800x600", null).?,
    );
    try std.testing.expectEqual(
        PositiveDimsU32{ .w = 1920, .h = 1080 },
        PositiveDimsU32.parseWxH("1920X1080", null).?,
    );
    try std.testing.expectEqual(
        PositiveDimsU32{ .w = 4096, .h = 2048 },
        PositiveDimsU32.parseWxH("9999x2048", 4096).?,
    );
    try std.testing.expect(PositiveDimsU32.parseWxH("0x600", null) == null);
    try std.testing.expect(PositiveDimsU32.parseWxH("800x0", 4096) == null);
    try std.testing.expect(PositiveDimsU32.parseWxH("-10x600", 4096) == null);
    try std.testing.expect(PositiveDimsU32.parseWxH("800", null) == null);
    try std.testing.expect(PositiveDimsU32.parseWxH("800xabc", null) == null);
    try std.testing.expect(
        PositiveDimsU32.parseWxH("5000000000x10", null) == null,
    );
}

const CutEdge = enum { left, right, top, bottom };

fn applyCheckedCut(
    bounds: FRect,
    rem: *FRect,
    edge: CutEdge,
    raw_amt: f32,
) !f64 {
    const piece = switch (edge) {
        .left => rem.cutLeft(raw_amt),
        .right => rem.cutRight(raw_amt),
        .top => rem.cutTop(raw_amt),
        .bottom => rem.cutBottom(raw_amt),
    };

    try std.testing.expect(piece.w >= 0.0 and piece.h >= 0.0);
    try std.testing.expect(rem.w >= 0.0 and rem.h >= 0.0);
    try std.testing.expect(piece.x >= bounds.x);
    try std.testing.expect(piece.y >= bounds.y);
    try std.testing.expect(piece.x + piece.w <= bounds.x + bounds.w);
    try std.testing.expect(piece.y + piece.h <= bounds.y + bounds.h);

    return @as(f64, piece.w) * @as(f64, piece.h);
}

fn fuzzParseWxH(_: void, smith: *std.testing.Smith) !void {
    var buf: [64]u8 = undefined;
    const len = smith.slice(&buf);
    const input = buf[0..len];

    if (PositiveDimsU32.parseWxH(input, null)) |dims| {
        try std.testing.expect(dims.w >= 1 and dims.h >= 1);

        var rt_buf: [32]u8 = undefined;
        const formatted = try std.mem.print(
            &rt_buf,
            "{d}x{d}",
            .{ dims.w, dims.h },
        );
        try std.testing.expectEqual(
            dims,
            PositiveDimsU32.parseWxH(formatted, null).?,
        );
    }

    const cap = smith.value(u32);
    if (PositiveDimsU32.parseWxH(input, cap)) |clamped| {
        try std.testing.expect(cap > 0);
        try std.testing.expect(clamped.w >= 1 and clamped.w <= cap);
        try std.testing.expect(clamped.h >= 1 and clamped.h <= cap);
    }
}

fn fuzzRectCutSequence(_: void, smith: *std.testing.Smith) !void {
    const init_x: f32 = @floatFromInt(smith.valueRangeAtMost(i16, -1000, 1000));
    const init_y: f32 = @floatFromInt(smith.valueRangeAtMost(i16, -1000, 1000));
    const init_w: f32 = @floatFromInt(smith.valueRangeAtMost(u16, 0, 4096));
    const init_h: f32 = @floatFromInt(smith.valueRangeAtMost(u16, 0, 4096));

    const bounds: FRect = .{ .x = init_x, .y = init_y, .w = init_w, .h = init_h };
    var rem = bounds;
    var cut_area: f64 = 0.0;

    while (!smith.eos()) {
        const edge = smith.value(CutEdge);
        const raw_amt: f32 = @floatFromInt(
            smith.valueRangeAtMost(i16, -64, 5000),
        );
        cut_area += try applyCheckedCut(bounds, &rem, edge, raw_amt);
    }

    const initial_area = @as(f64, bounds.w) * @as(f64, bounds.h);
    const rem_area = @as(f64, rem.w) * @as(f64, rem.h);
    try std.testing.expectApproxEqAbs(initial_area, cut_area + rem_area, 1e-3);
}

test "fuzz PositiveDimsU32.parseWxH" {
    try std.testing.fuzz({}, fuzzParseWxH, .{});
}

test "fuzz FRect cut sequence invariants" {
    try std.testing.fuzz({}, fuzzRectCutSequence, .{});
}

test "property parseWxH, DpiScale round-trip, and FRect cuts" {
    var prng = std.Random.DefaultPrng.init(0x50454e47_67656f6d);
    const rng = prng.random();
    const edges = [_]CutEdge{ .left, .right, .top, .bottom };

    for (0..256) |_| {
        const w = rng.intRangeAtMost(u32, 1, 65536);
        const h = rng.intRangeAtMost(u32, 1, 65536);
        const cap = rng.intRangeAtMost(u32, 1, 8192);
        const sep: u8 = if (rng.boolean()) 'x' else 'X';
        var dim_buf: [32]u8 = undefined;
        const dim_str = try std.mem.print(
            &dim_buf,
            "{d}{c}{d}",
            .{ w, sep, h },
        );
        try std.testing.expectEqual(
            PositiveDimsU32{ .w = w, .h = h },
            PositiveDimsU32.parseWxH(dim_str, null).?,
        );
        try std.testing.expectEqual(
            PositiveDimsU32{ .w = @min(w, cap), .h = @min(h, cap) },
            PositiveDimsU32.parseWxH(dim_str, cap).?,
        );
        try std.testing.expect(PositiveDimsU32.parseWxH(dim_str, 0) == null);

        const sx = 0.25 + rng.float(f32) * 7.75;
        const sy = 0.25 + rng.float(f32) * 7.75;
        const scale = DpiScale.init(sx, sy);
        const logical: LogicalDims = .{
            .w = 1.0 + rng.float(f32) * 8191.0,
            .h = 1.0 + rng.float(f32) * 8191.0,
        };
        const back = logical.toPhysical(scale).toLogical(scale);
        try std.testing.expectApproxEqRel(logical.w, back.w, 1e-5);
        try std.testing.expectApproxEqRel(logical.h, back.h, 1e-5);

        const bounds: FRect = .{
            .x = @floatFromInt(rng.intRangeAtMost(i16, -1000, 1000)),
            .y = @floatFromInt(rng.intRangeAtMost(i16, -1000, 1000)),
            .w = @floatFromInt(rng.intRangeAtMost(u16, 0, 4096)),
            .h = @floatFromInt(rng.intRangeAtMost(u16, 0, 4096)),
        };
        var rem = bounds;
        var cut_area: f64 = 0.0;
        const n_cuts = rng.intRangeAtMost(usize, 1, 16);
        for (0..n_cuts) |_| {
            const edge = edges[rng.uintLessThan(usize, edges.len)];
            const amt: f32 = @floatFromInt(rng.intRangeAtMost(i16, -64, 5000));
            cut_area += try applyCheckedCut(bounds, &rem, edge, amt);
        }
        const initial_area = @as(f64, bounds.w) * @as(f64, bounds.h);
        const rem_area = @as(f64, rem.w) * @as(f64, rem.h);
        try std.testing.expectApproxEqAbs(
            initial_area,
            cut_area + rem_area,
            1e-3,
        );
    }
}

test "PhysicalDims.toPositiveU32, FRect.hash, NaN canonicalization, UvRect" {
    // PhysicalDims.toPositiveU32 rejects non-positive, sub-pixel, non-finite.
    try std.testing.expect(
        (PhysicalDims{ .w = 0, .h = 100 }).toPositiveU32() == null,
    );
    try std.testing.expect(
        (PhysicalDims{ .w = -5, .h = 100 }).toPositiveU32() == null,
    );
    try std.testing.expect(
        (PhysicalDims{ .w = std.math.nan(f32), .h = 100 }).toPositiveU32() ==
            null,
    );
    try std.testing.expect(
        (PhysicalDims{ .w = std.math.inf(f32), .h = 100 }).toPositiveU32() ==
            null,
    );
    try std.testing.expect(
        (PhysicalDims{ .w = 0.5, .h = 100.0 }).toPositiveU32() == null,
    );

    try std.testing.expectEqual(
        @as(?PositiveDimsU32, .{ .w = 1920, .h = 1080 }),
        (PhysicalDims{ .w = 1920.9, .h = 1080.2 }).toPositiveU32(),
    );
    const clamped = (PhysicalDims{ .w = 1e20, .h = 500.0 }).toPositiveU32().?;
    try std.testing.expectEqual(@as(u32, std.math.maxInt(u24)), clamped.w);
    try std.testing.expectEqual(@as(u32, 500), clamped.h);

    // canonicalF32Bits collapses distinct quiet NaN payloads and -0.0
    const nan_a: f32 = @bitCast(@as(u32, 0x7fc0_0001));
    const nan_b: f32 = @bitCast(@as(u32, 0x7fc0_abcd));
    try std.testing.expectEqual(
        canonicalF32Bits(nan_a),
        canonicalF32Bits(nan_b),
    );
    try std.testing.expectEqual(
        @as(u32, 0x7fc0_0000),
        canonicalF32Bits(nan_a),
    );
    try std.testing.expectEqual(
        canonicalF32Bits(0.0),
        canonicalF32Bits(-0.0),
    );

    // FRect.hash canonicalizes -0.0 and distinguishes different rects
    var h1 = std.hash.Wyhash.init(0);
    (FRect{ .x = -0.0, .y = 0.0, .w = 10.0, .h = 20.0 }).hash(&h1);
    var h2 = std.hash.Wyhash.init(0);
    (FRect{ .x = 0.0, .y = -0.0, .w = 10.0, .h = 20.0 }).hash(&h2);
    var h3 = std.hash.Wyhash.init(0);
    (FRect{ .x = 1.0, .y = 0.0, .w = 10.0, .h = 20.0 }).hash(&h3);
    try std.testing.expectEqual(h1.final(), h2.final());
    try std.testing.expect(h1.final() != h3.final());

    // UvRect.hash exercises non-null rotation, override_zoom, override_pan,
    // and source_dims, canonicalizing -0.0 on optionals.
    const uv_a: UvRect = .{
        .rotation_angle = -0.0,
        .override_zoom = 2.0,
        .override_pan = .{ .x = -0.0, .y = 5.0 },
        .source_dims = .{ .w = 800.0, .h = 600.0 },
    };
    const uv_b: UvRect = .{
        .rotation_angle = 0.0,
        .override_zoom = 2.0,
        .override_pan = .{ .x = 0.0, .y = 5.0 },
        .source_dims = .{ .w = 800.0, .h = 600.0 },
    };
    const uv_c: UvRect = .{
        .rotation_angle = 90.0,
        .override_zoom = 2.0,
        .override_pan = .{ .x = 0.0, .y = 5.0 },
        .source_dims = .{ .w = 800.0, .h = 600.0 },
    };
    var uh1 = std.hash.Wyhash.init(0);
    uv_a.hash(&uh1);
    var uh2 = std.hash.Wyhash.init(0);
    uv_b.hash(&uh2);
    var uh3 = std.hash.Wyhash.init(0);
    uv_c.hash(&uh3);
    try std.testing.expectEqual(uh1.final(), uh2.final());
    try std.testing.expect(uh1.final() != uh3.final());
}
