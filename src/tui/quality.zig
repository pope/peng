//! Adaptive Interactive Quality Controller (`peng-tui`)
//!
//! Tracks end-to-end `.full` frame turnaround time against a 60 FPS target
//! (`~16.7 ms`) with hysteresis. Fast machines/windows stay at `.full` quality
//! even while panning or zooming; slower terminals, 4K frames, Sixel, or SSH
//! links drop to `.interactive` during continuous viewport motion and snap back
//! to `.full` once motion settles.

const std = @import("std");

/// Rendering quality tier for a terminal graphics frame.
pub const Quality = enum {
    /// Native viewport resolution and full encoder quality.
    full,
    /// Reduced-cost interactive tier used during active pan/zoom/edit motion
    /// when full-quality throughput falls below the 60 FPS target.
    interactive,
};

/// Pure telemetry snapshot of `AdaptiveQuality` formatted by the UI layer.
pub const QualityStats = union(enum) {
    /// Active protocol does not use adaptive half-resolution scaling.
    unsupported,
    /// Awaiting the first `.full` frame turnaround measurement.
    calibrating,
    /// Full-resolution throughput meets the 60 FPS target (payload: EMA ms).
    full_only: f64,
    /// Settled at 1x, armed to drop to 0.5x on motion (payload: EMA ms).
    armed_on_motion: f64,
    /// Currently rendering at 0.5x interactive resolution (payload: EMA ms).
    interactive_active: f64,
};

/// Pure state machine deciding between `.full` and `.interactive` quality
/// based on measured `.full` frame turnaround time and viewport motion.
pub const AdaptiveQuality = struct {
    /// Enter `.interactive` during motion once `.full` EMA exceeds ~18 ms
    /// (just above a 16.7 ms / 60 FPS frame budget).
    const enter_interactive_ms: f64 = 18.0;
    /// Return to `.full` during motion once `.full` EMA drops to <= 14 ms
    /// (hysteresis band to prevent chatter around 60 FPS).
    const exit_interactive_ms: f64 = 14.0;
    /// Delay after the last viewport change before snapping back to `.full`.
    const settle_delay_ms: u64 = 140;
    /// Exponential moving average smoothing factor for `.full` frame times.
    const ema_alpha: f64 = 0.35;

    const BudgetState = union(enum) {
        uncalibrated,
        calibrated: struct {
            ema_ms: f64,
            prefer_interactive: bool,
        },
    };

    const MotionState = union(enum) {
        settled,
        moving: struct {
            last_change_ms: u64,
            rendered_interactive: bool = false,
        },
    };

    budget: BudgetState = .uncalibrated,
    motion: MotionState = .settled,

    /// Records a completed `.full` frame's end-to-end turnaround time in
    /// milliseconds (host render/encode/write + terminal ack RTT). Only `.full`
    /// frames should be recorded so fast `.interactive` frames never oscillate
    /// the budget decision.
    pub fn recordFullFrameMs(self: *AdaptiveQuality, total_ms: f64) void {
        if (!std.math.isFinite(total_ms) or total_ms < 0.0) return;
        switch (self.budget) {
            .uncalibrated => {
                self.budget = .{
                    .calibrated = .{
                        .ema_ms = total_ms,
                        .prefer_interactive = total_ms > enter_interactive_ms,
                    },
                };
            },
            .calibrated => |*cal| {
                cal.ema_ms = ema_alpha * total_ms +
                    (1.0 - ema_alpha) * cal.ema_ms;
                if (cal.prefer_interactive) {
                    if (cal.ema_ms <= exit_interactive_ms) {
                        cal.prefer_interactive = false;
                    }
                } else if (cal.ema_ms > enter_interactive_ms) {
                    cal.prefer_interactive = true;
                }
            },
        }
    }

    /// Marks continuous viewport motion (pan, zoom, rotation, or edit change)
    /// on the current image at monotonic timestamp `now_ms`.
    pub fn onViewportChanged(self: *AdaptiveQuality, now_ms: u64) void {
        switch (self.motion) {
            .settled => {
                self.motion = .{ .moving = .{ .last_change_ms = now_ms } };
            },
            .moving => |*m| m.last_change_ms = now_ms,
        }
    }

    /// Resets motion to `.settled` when switching to a different image so
    /// newly navigated photos always render immediately at `.full` quality.
    pub fn onImageChanged(self: *AdaptiveQuality) void {
        self.motion = .settled;
    }

    /// Returns the quality tier to use at `now_ms`, automatically settling
    /// once `settle_delay_ms` has elapsed since the last viewport change.
    pub fn currentQuality(self: *AdaptiveQuality, now_ms: u64) Quality {
        switch (self.motion) {
            .settled => return .full,
            .moving => |m| {
                if (now_ms -| m.last_change_ms >= settle_delay_ms) {
                    self.motion = .settled;
                    return .full;
                }
                return switch (self.budget) {
                    .uncalibrated => .full,
                    .calibrated => |cal| if (cal.prefer_interactive)
                        .interactive
                    else
                        .full,
                };
            },
        }
    }

    /// Records the quality tier that was actually rendered so the event loop
    /// knows whether a settle timer is needed to snap back to `.full`.
    pub fn markRendered(self: *AdaptiveQuality, quality: Quality) void {
        switch (self.motion) {
            .settled => {},
            .moving => |*m| {
                m.rendered_interactive = switch (quality) {
                    .interactive => true,
                    .full => false,
                };
            },
        }
    }

    /// Returns `true` while continuous viewport motion is active (prior to
    /// `settle_delay_ms` elapsing), regardless of whether quality dropped to
    /// `.interactive` or stayed at `.full`.
    pub fn isMoving(self: *const AdaptiveQuality) bool {
        return switch (self.motion) {
            .settled => false,
            .moving => true,
        };
    }

    /// Returns milliseconds remaining until an `.interactive` frame should
    /// settle back to `.full`, `0` if already due, or `null` when idle or
    /// already at `.full` quality.
    pub fn settleTimeoutMs(self: *const AdaptiveQuality, now_ms: u64) ?i32 {
        return switch (self.motion) {
            .settled => null,
            .moving => |m| {
                if (!m.rendered_interactive) return null;
                const elapsed = now_ms -| m.last_change_ms;
                if (elapsed >= settle_delay_ms) return 0;
                const rem = settle_delay_ms - elapsed;
                return std.math.cast(i32, rem) orelse std.math.maxInt(i32);
            },
        };
    }

    /// Returns a pure telemetry snapshot describing whether half-res
    /// interactive scaling is active, armed for motion, or inactive.
    pub fn statsSnapshot(
        self: *const AdaptiveQuality,
        active_quality: Quality,
        supported: bool,
    ) QualityStats {
        if (!supported) return .unsupported;
        return switch (self.budget) {
            .uncalibrated => .calibrating,
            .calibrated => |cal| switch (active_quality) {
                .interactive => .{ .interactive_active = cal.ema_ms },
                .full => if (cal.prefer_interactive)
                    .{ .armed_on_motion = cal.ema_ms }
                else
                    .{ .full_only = cal.ema_ms },
            },
        };
    }
};

test "AdaptiveQuality stays full on fast 60 FPS machines during motion" {
    var aq: AdaptiveQuality = .{};
    // Uncalibrated starts full.
    aq.onViewportChanged(100);
    try std.testing.expectEqual(Quality.full, aq.currentQuality(110));

    // Fast 10 ms full frames keep motion at .full.
    aq.recordFullFrameMs(10.0);
    aq.onViewportChanged(200);
    try std.testing.expectEqual(Quality.full, aq.currentQuality(210));
    aq.markRendered(.full);
    try std.testing.expectEqual(@as(?i32, null), aq.settleTimeoutMs(210));
}

test "AdaptiveQuality drops to interactive when slow and snaps on settle" {
    var aq: AdaptiveQuality = .{};
    aq.recordFullFrameMs(40.0);

    aq.onViewportChanged(1000);
    try std.testing.expectEqual(Quality.interactive, aq.currentQuality(1020));
    aq.markRendered(.interactive);
    try std.testing.expectEqual(@as(?i32, 120), aq.settleTimeoutMs(1020));

    // Once settle_delay_ms passes, timeout hits 0 and quality snaps to .full.
    const settled_t = 1000 + AdaptiveQuality.settle_delay_ms;
    try std.testing.expectEqual(@as(?i32, 0), aq.settleTimeoutMs(settled_t));
    try std.testing.expectEqual(Quality.full, aq.currentQuality(settled_t));
    try std.testing.expectEqual(@as(?i32, null), aq.settleTimeoutMs(settled_t));
}

test "AdaptiveQuality uses hysteresis and resets to full on image change" {
    var aq: AdaptiveQuality = .{};
    aq.recordFullFrameMs(25.0);
    aq.onViewportChanged(500);
    try std.testing.expectEqual(Quality.interactive, aq.currentQuality(510));

    // Switching images immediately resets to .full.
    aq.onImageChanged();
    try std.testing.expectEqual(Quality.full, aq.currentQuality(520));

    // Drive EMA strictly inside the (14, 18] hysteresis band: 3 x 15 ms from
    // 25 ms yields EMA = 17.74625 ms, preserving prefer_interactive.
    for (0..3) |_| aq.recordFullFrameMs(15.0);
    const ema_mid = switch (aq.budget) {
        .calibrated => |c| c.ema_ms,
        .uncalibrated => return error.TestExpectedCalibrated,
    };
    try std.testing.expect(ema_mid > 14.0 and ema_mid <= 18.0);
    aq.onViewportChanged(600);
    try std.testing.expectEqual(Quality.interactive, aq.currentQuality(610));

    // Non-finite / negative samples are ignored while interactive (EMA intact).
    aq.recordFullFrameMs(std.math.nan(f64));
    aq.recordFullFrameMs(std.math.inf(f64));
    aq.recordFullFrameMs(-5.0);
    const ema_after_bad = switch (aq.budget) {
        .calibrated => |c| c.ema_ms,
        .uncalibrated => return error.TestExpectedCalibrated,
    };
    try std.testing.expectEqual(ema_mid, ema_after_bad);
    try std.testing.expectEqual(Quality.interactive, aq.currentQuality(615));

    // Sustained fast frames drop EMA below exit_interactive_ms (14 ms).
    for (0..8) |_| aq.recordFullFrameMs(8.0);
    const ema_fast = switch (aq.budget) {
        .calibrated => |c| c.ema_ms,
        .uncalibrated => return error.TestExpectedCalibrated,
    };
    try std.testing.expect(ema_fast <= 14.0);
    try std.testing.expectEqual(Quality.full, aq.currentQuality(620));
}

test "AdaptiveQuality.statsSnapshot reports all telemetry states" {
    var aq: AdaptiveQuality = .{};

    try std.testing.expectEqual(
        QualityStats.unsupported,
        aq.statsSnapshot(.full, false),
    );
    try std.testing.expectEqual(
        QualityStats.calibrating,
        aq.statsSnapshot(.full, true),
    );

    aq.recordFullFrameMs(42.0);
    try std.testing.expectEqual(
        QualityStats{ .armed_on_motion = 42.0 },
        aq.statsSnapshot(.full, true),
    );
    try std.testing.expectEqual(
        QualityStats{ .interactive_active = 42.0 },
        aq.statsSnapshot(.interactive, true),
    );

    var fast: AdaptiveQuality = .{};
    fast.recordFullFrameMs(10.0);
    try std.testing.expectEqual(
        QualityStats{ .full_only = 10.0 },
        fast.statsSnapshot(.full, true),
    );
}
