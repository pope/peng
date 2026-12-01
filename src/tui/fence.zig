//! Terminal Present Fence (`CSI 6 n` / Cursor Position Report backpressure)
//!
//! Tracks at most one in-flight terminal graphics frame so `peng-tui` can
//! continue draining and coalescing zoom/pan/navigation inputs while the
//! terminal finishes reading temp files or decoding Sixel/iTerm2/Kitty frames.

const std = @import("std");
const termgfx = @import("termgfx");

const ResolvedTarget = termgfx.ResolvedTarget;

/// Pure state machine gating terminal image presentation on an in-flight
/// `CSI 6 n` (DSR Cursor Position Report) round-trip fence with a safety
/// timeout and automatic disable if the terminal never replies.
pub const PresentFence = struct {
    /// Maximum wait for a local terminal CPR reply before releasing the fence.
    const local_timeout_ms: u64 = 250;
    /// Maximum wait for a remote (SSH) terminal CPR reply before releasing.
    /// Kept below `libvaxis`'s 1000 ms lazy cursor-request expiry.
    const remote_timeout_ms: u64 = 900;
    /// Consecutive unanswered fences (with zero prior acks) before disabling.
    const max_initial_timeouts: u8 = 3;

    const InFlight = struct {
        sent_at_ms: u64,
        deferred: bool = false,
    };

    const State = union(enum) {
        idle,
        in_flight: InFlight,
        disabled,
    };

    const AckSupport = union(enum) {
        unverified: u8,
        verified,
    };

    /// Event-loop wait directive computed from the current fence state.
    pub const WaitAction = union(enum) {
        /// Proceed with the engine's normal wait strategy.
        normal,
        /// A deferred render or retransmit is ready now; do not block.
        retry_now,
        /// A deferred render or retransmit is waiting on the in-flight fence;
        /// cap any blocking wait to this many positive milliseconds.
        cap_timeout_ms: i32,
    };

    timeout_ms: u64,
    state: State = .idle,
    ack_support: AckSupport = .{ .unverified = 0 },

    fn init(is_remote: bool) PresentFence {
        return .{
            .timeout_ms = if (is_remote)
                remote_timeout_ms
            else
                local_timeout_ms,
        };
    }

    /// Initializes a `PresentFence` for `target`. Local Sixel starts
    /// `.disabled` because the PTY buffer already blocks `writev` for most of
    /// each frame and skipping the fence preserves tail-parse / next-encode
    /// pipelining.
    pub fn initForTarget(target: ResolvedTarget) PresentFence {
        const enabled = switch (target.protocol) {
            .sixel => target.is_remote,
            .kitty, .iterm2, .halfblocks => true,
        };
        var fence = init(target.is_remote);
        if (!enabled) fence.state = .disabled;
        return fence;
    }

    /// Returns `true` when the fence is idle and should emit a `CSI 6 n`
    /// query after flushing a presented image frame.
    pub fn shouldSend(self: *const PresentFence) bool {
        return switch (self.state) {
            .idle => true,
            .in_flight, .disabled => false,
        };
    }

    /// Records that a frame and its trailing `CSI 6 n` fence were flushed at
    /// monotonic timestamp `now_ms`. No-op unless currently `.idle`.
    pub fn markSent(self: *PresentFence, now_ms: u64) void {
        switch (self.state) {
            .idle => self.state = .{ .in_flight = .{ .sent_at_ms = now_ms } },
            .in_flight, .disabled => {},
        }
    }

    /// Records that an image render was skipped because a previous frame is
    /// still in flight, so the event loop should wake when the fence clears.
    pub fn markDeferred(self: *PresentFence) void {
        switch (self.state) {
            .in_flight => |*f| f.deferred = true,
            .idle, .disabled => {},
        }
    }

    /// Handles a `cursor_position` reply from the terminal at `now_ms`,
    /// releasing any in-flight fence, confirming `CSI 6 n` support, and
    /// returning the measured round-trip latency in milliseconds when a fence
    /// was in flight.
    ///
    /// TODO: `CSI 6 n` replies carry no frame ID, so a late reply from a
    /// timed-out frame can release the next `.in_flight` frame early (depth 2
    /// until inputs pause). Revisit with stale-ack tracking if slow frames
    /// cause noticeable depth-2 lag.
    pub fn onAck(self: *PresentFence, now_ms: u64) ?u64 {
        switch (self.state) {
            .in_flight => |f| {
                const rtt = now_ms -| f.sent_at_ms;
                self.state = .idle;
                self.ack_support = .verified;
                return rtt;
            },
            .idle => {
                self.ack_support = .verified;
                return null;
            },
            .disabled => return null,
        }
    }

    /// Result of checking whether an in-flight fence is still blocking new
    /// frames.
    pub const BusyStatus = union(enum) {
        /// No fence is currently blocking presentation.
        ready,
        /// A fence is still in flight and has not reached `timeout_ms`.
        busy,
        /// The in-flight fence just expired at `timeout_ms`. Payload holds
        /// `timeout_ms` when the terminal has previously acknowledged
        /// `CSI 6 n`, or `null` while unverified.
        timed_out: ?u64,
    };

    /// Checks whether an in-flight frame is still blocking presentation at
    /// `now_ms`. Automatically transitions to `.idle` (or `.disabled` if the
    /// terminal has never replied) on timeout.
    pub fn checkBusy(self: *PresentFence, now_ms: u64) BusyStatus {
        switch (self.state) {
            .idle, .disabled => return .ready,
            .in_flight => |f| {
                if (now_ms -| f.sent_at_ms < self.timeout_ms) return .busy;
                switch (self.ack_support) {
                    .unverified => |*timeouts| {
                        timeouts.* +|= 1;
                        self.state = if (timeouts.* >= max_initial_timeouts)
                            .disabled
                        else
                            .idle;
                        return .{ .timed_out = null };
                    },
                    .verified => {
                        self.state = .idle;
                        return .{ .timed_out = self.timeout_ms };
                    },
                }
            },
        }
    }

    /// Computes how the event loop should wait given `now_ms` and whether an
    /// external retransmit (`force_retry`) is pending.
    pub fn waitAction(
        self: *const PresentFence,
        now_ms: u64,
        force_retry: bool,
    ) WaitAction {
        return switch (self.state) {
            .idle, .disabled => if (force_retry) .retry_now else .normal,
            .in_flight => |f| {
                if (!f.deferred and !force_retry) return .normal;
                const elapsed = now_ms -| f.sent_at_ms;
                if (elapsed >= self.timeout_ms) return .retry_now;
                const rem = self.timeout_ms - elapsed;
                return .{
                    .cap_timeout_ms = std.math.cast(i32, rem) orelse
                        std.math.maxInt(i32),
                };
            },
        };
    }
};

test "PresentFence blocks while in-flight and releases on ack" {
    var fence = PresentFence.init(false);
    try std.testing.expect(fence.shouldSend());
    try std.testing.expectEqual(
        PresentFence.BusyStatus.ready,
        fence.checkBusy(100),
    );
    try std.testing.expectEqual(
        PresentFence.WaitAction.normal,
        fence.waitAction(100, false),
    );
    try std.testing.expectEqual(
        PresentFence.WaitAction.retry_now,
        fence.waitAction(100, true),
    );

    fence.markSent(100);
    try std.testing.expect(!fence.shouldSend());
    try std.testing.expectEqual(
        PresentFence.BusyStatus.busy,
        fence.checkBusy(150),
    );
    try std.testing.expectEqual(
        PresentFence.WaitAction.normal,
        fence.waitAction(150, false),
    );

    fence.markDeferred();
    try std.testing.expectEqual(
        PresentFence.WaitAction{ .cap_timeout_ms = 200 },
        fence.waitAction(150, false),
    );

    try std.testing.expectEqual(@as(?u64, 60), fence.onAck(160));
    try std.testing.expectEqual(PresentFence.State.idle, fence.state);
    try std.testing.expectEqual(
        PresentFence.AckSupport.verified,
        fence.ack_support,
    );
    try std.testing.expectEqual(
        PresentFence.BusyStatus.ready,
        fence.checkBusy(160),
    );
    try std.testing.expect(fence.shouldSend());
    try std.testing.expectEqual(
        PresentFence.WaitAction.normal,
        fence.waitAction(160, false),
    );
}

test "PresentFence releases on timeout and disables if terminal never acks" {
    var fence = PresentFence.init(false);
    const step = PresentFence.local_timeout_ms;

    for (0..PresentFence.max_initial_timeouts) |i| {
        const start: u64 = @intCast(i * 1000);
        try std.testing.expect(fence.shouldSend());
        fence.markSent(start);
        fence.markDeferred();
        try std.testing.expectEqual(
            PresentFence.WaitAction.retry_now,
            fence.waitAction(start + step, false),
        );
        try std.testing.expectEqual(
            PresentFence.BusyStatus{ .timed_out = null },
            fence.checkBusy(start + step),
        );
    }

    try std.testing.expectEqual(PresentFence.State.disabled, fence.state);
    try std.testing.expect(!fence.shouldSend());

    // Once disabled, markSent/markDeferred/onAck never re-enter in_flight.
    fence.markSent(9000);
    fence.markDeferred();
    try std.testing.expectEqual(@as(?u64, null), fence.onAck(9001));
    try std.testing.expectEqual(PresentFence.State.disabled, fence.state);
    try std.testing.expectEqual(
        PresentFence.BusyStatus.ready,
        fence.checkBusy(9001),
    );
    try std.testing.expectEqual(
        PresentFence.WaitAction.retry_now,
        fence.waitAction(9001, true),
    );
}

test "PresentFence stays enabled after transient timeout once acked" {
    var fence = PresentFence.init(true);
    try std.testing.expectEqual(
        PresentFence.remote_timeout_ms,
        fence.timeout_ms,
    );

    fence.markSent(0);
    try std.testing.expectEqual(@as(?u64, 15), fence.onAck(15));
    try std.testing.expectEqual(
        PresentFence.AckSupport.verified,
        fence.ack_support,
    );

    for (0..PresentFence.max_initial_timeouts + 2) |i| {
        const start: u64 = @intCast((i + 1) * 2000);
        fence.markSent(start);
        const expected: PresentFence.BusyStatus = .{
            .timed_out = PresentFence.remote_timeout_ms,
        };
        try std.testing.expectEqual(
            expected,
            fence.checkBusy(start + PresentFence.remote_timeout_ms),
        );
    }

    try std.testing.expectEqual(PresentFence.State.idle, fence.state);
    try std.testing.expect(fence.shouldSend());
}

test "PresentFence waitAction honors force_retry while in-flight" {
    var fence = PresentFence.init(false);
    fence.markSent(1000);
    try std.testing.expectEqual(
        PresentFence.WaitAction.normal,
        fence.waitAction(1050, false),
    );
    try std.testing.expectEqual(
        PresentFence.WaitAction{ .cap_timeout_ms = 200 },
        fence.waitAction(1050, true),
    );
}

test "PresentFence.initForTarget disables local Sixel and enables others" {
    const local_sixel = PresentFence.initForTarget(.{
        .protocol = .sixel,
        .transport = .direct,
        .kitty_transfer = .auto,
        .is_remote = false,
    });
    try std.testing.expectEqual(PresentFence.State.disabled, local_sixel.state);
    try std.testing.expect(!local_sixel.shouldSend());

    const remote_sixel = PresentFence.initForTarget(.{
        .protocol = .sixel,
        .transport = .direct,
        .kitty_transfer = .auto,
        .is_remote = true,
    });
    try std.testing.expectEqual(PresentFence.State.idle, remote_sixel.state);
    try std.testing.expectEqual(
        PresentFence.remote_timeout_ms,
        remote_sixel.timeout_ms,
    );

    const local_kitty = PresentFence.initForTarget(.{
        .protocol = .kitty,
        .transport = .direct,
        .kitty_transfer = .auto,
        .is_remote = false,
    });
    try std.testing.expectEqual(PresentFence.State.idle, local_kitty.state);
    try std.testing.expectEqual(
        PresentFence.local_timeout_ms,
        local_kitty.timeout_ms,
    );
}
