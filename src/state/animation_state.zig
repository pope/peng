const easing = @import("easing.zig");
const std = @import("std");

const EasingType = easing.EasingType;

/// Bounded set of distinct animation channels in the application.
pub const AnimationChannel = enum(u8) {
    palette_reveal = 0,
    thumb_crossfade = 1,
    title_overlay = 2,
    snackbar = 3,
    image_crossfade = 4,
    edit_panel = 5,
};

pub const CHANNEL_COUNT: usize =
    @typeInfo(AnimationChannel).@"enum".field_names.len;

/// Standard animation duration constants.
pub const duration_thumb_crossfade_ms: f32 = 120.0;
pub const duration_image_dissolve_ms: f32 = 200.0;
pub const min_slideshow_dissolve_interval_s: f32 = 0.5;

/// Critically-damped spring angular frequencies (`omega`, rad/s) for spatial
/// UI chrome channels. Higher values settle faster with zero overshoot.
pub const spring_omega_palette: f32 = 28.0;
pub const spring_omega_edit_panel: f32 = 24.0;
pub const spring_omega_title_overlay: f32 = 26.0;
pub const spring_omega_snackbar: f32 = 26.0;

const spring_settle_pos_eps: f32 = 0.002;
const spring_settle_vel_eps: f32 = 0.01;

fn defaultChannelValue(channel: AnimationChannel) f32 {
    return switch (channel) {
        .thumb_crossfade, .image_crossfade => 1.0,
        .palette_reveal, .title_overlay, .snackbar, .edit_panel => 0.0,
    };
}

/// Data-Oriented animation manager using flat static Structure-of-Arrays (SoA)
/// layout. Zero heap allocations, cache-friendly contiguous parallel arrays.
pub const AnimationState = struct {
    comptime {
        std.debug.assert(CHANNEL_COUNT <= 32);
    }

    values: [CHANNEL_COUNT]f32 = initValues(),
    start_vals: [CHANNEL_COUNT]f32 = initValues(),
    target_vals: [CHANNEL_COUNT]f32 = initValues(),
    elapsed_ms: [CHANNEL_COUNT]f32 = @splat(0.0),
    durations_ms: [CHANNEL_COUNT]f32 = @splat(0.0),
    easings: [CHANNEL_COUNT]EasingType = @splat(.linear),
    velocities: [CHANNEL_COUNT]f32 = @splat(0.0),
    spring_omegas: [CHANNEL_COUNT]f32 = @splat(0.0),
    active_mask: u32 = 0,
    spring_mask: u32 = 0,

    fn initValues() [CHANNEL_COUNT]f32 {
        var vals: [CHANNEL_COUNT]f32 = @splat(0.0);
        inline for (std.meta.tags(AnimationChannel)) |ch| {
            vals[@backingInt(ch)] = defaultChannelValue(ch);
        }
        return vals;
    }

    /// Instant zero-branch check for AppState.isBusy() to determine if the
    /// event loop should tick.
    pub inline fn hasActiveAnimations(self: *const AnimationState) bool {
        return self.active_mask != 0;
    }

    /// Direct O(1) indexed lookup of the current animated value for `channel`.
    pub inline fn get(
        self: *const AnimationState,
        channel: AnimationChannel,
    ) f32 {
        return self.values[@backingInt(channel)];
    }

    /// Returns true if the specified channel is currently animating.
    pub inline fn isActive(
        self: *const AnimationState,
        channel: AnimationChannel,
    ) bool {
        const bit = @as(u32, 1) << @intCast(@backingInt(channel));
        return (self.active_mask & bit) != 0;
    }

    /// Starts an animation on `channel`, smoothly continuing from its current
    /// value.
    pub fn start(
        self: *AnimationState,
        channel: AnimationChannel,
        target: f32,
        duration_ms: f32,
        easing_type: EasingType,
    ) void {
        const idx = @backingInt(channel);
        const current_val = self.values[idx];
        if (duration_ms <= 0.0 or current_val == target) {
            self.setImmediate(channel, target);
            return;
        }

        self.start_vals[idx] = current_val;
        self.target_vals[idx] = target;
        self.elapsed_ms[idx] = 0.0;
        self.durations_ms[idx] = duration_ms;
        self.easings[idx] = easing_type;
        self.velocities[idx] = 0.0;
        const bit = @as(u32, 1) << @intCast(idx);
        self.spring_mask &= ~bit;
        self.active_mask |= bit;
    }

    /// Starts or retargets a critically-damped spring on `channel` toward
    /// `target` with angular frequency `omega` (rad/s), preserving current
    /// velocity across mid-flight interruptions.
    pub fn startSpring(
        self: *AnimationState,
        channel: AnimationChannel,
        target: f32,
        omega: f32,
    ) void {
        const idx = @backingInt(channel);
        const current_val = self.values[idx];
        const vel = self.velocities[idx];
        if (omega <= 0.0 or
            (@abs(current_val - target) < spring_settle_pos_eps and
                @abs(vel) < spring_settle_vel_eps))
        {
            self.setImmediate(channel, target);
            return;
        }

        self.start_vals[idx] = current_val;
        self.target_vals[idx] = target;
        self.spring_omegas[idx] = omega;
        const bit = @as(u32, 1) << @intCast(idx);
        self.spring_mask |= bit;
        self.active_mask |= bit;
    }

    /// Starts an animation on `channel` with an explicit starting baseline,
    /// overriding previous value.
    pub fn startFrom(
        self: *AnimationState,
        channel: AnimationChannel,
        from_val: f32,
        target: f32,
        duration_ms: f32,
        easing_type: EasingType,
    ) void {
        const idx = @backingInt(channel);
        if (duration_ms <= 0.0 or from_val == target) {
            self.setImmediate(channel, target);
            return;
        }

        self.values[idx] = from_val;
        self.start_vals[idx] = from_val;
        self.target_vals[idx] = target;
        self.elapsed_ms[idx] = 0.0;
        self.durations_ms[idx] = duration_ms;
        self.easings[idx] = easing_type;
        self.velocities[idx] = 0.0;
        const bit = @as(u32, 1) << @intCast(idx);
        self.spring_mask &= ~bit;
        self.active_mask |= bit;
    }

    /// Sets the value directly without animating, deactivating the channel.
    pub fn setImmediate(self: *AnimationState, channel: AnimationChannel, val: f32) void {
        const idx = @backingInt(channel);
        self.values[idx] = val;
        self.start_vals[idx] = val;
        self.target_vals[idx] = val;
        self.velocities[idx] = 0.0;
        const bit = @as(u32, 1) << @intCast(idx);
        self.spring_mask &= ~bit;
        self.active_mask &= ~bit;
    }

    /// Immediately snaps `channel` to its target value and marks it inactive.
    pub fn settle(self: *AnimationState, channel: AnimationChannel) void {
        const idx = @backingInt(channel);
        self.values[idx] = self.target_vals[idx];
        self.velocities[idx] = 0.0;
        const bit = @as(u32, 1) << @intCast(idx);
        self.spring_mask &= ~bit;
        self.active_mask &= ~bit;
    }

    /// Immediately snaps all active channels to their target values and marks all inactive.
    pub fn settleAll(self: *AnimationState) void {
        if (self.active_mask == 0) return;
        var mask = self.active_mask;
        while (mask != 0) {
            const idx = @ctz(mask);
            self.values[idx] = self.target_vals[idx];
            self.velocities[idx] = 0.0;
            mask &= mask - 1;
        }
        self.active_mask = 0;
        self.spring_mask = 0;
    }

    /// Ticks all active animation channels forward by `delta_ms`.
    pub fn tick(self: *AnimationState, delta_ms: f32) void {
        if (self.active_mask == 0) return;

        const safe_delta = @max(delta_ms, 0.0);
        const dt_s = safe_delta * 0.001;
        var mask = self.active_mask;
        while (mask != 0) {
            const idx = @ctz(mask);
            const bit = @as(u32, 1) << @intCast(idx);
            mask &= ~bit;

            if ((self.spring_mask & bit) != 0) {
                const omega = self.spring_omegas[idx];
                const target = self.target_vals[idx];
                const x0 = self.values[idx] - target;
                const v0 = self.velocities[idx];
                const decay = @exp(-omega * dt_s);
                const c2 = v0 + omega * x0;
                const x_next = (x0 + c2 * dt_s) * decay;
                const v_next = (c2 - omega * (x0 + c2 * dt_s)) * decay;

                if (@abs(x_next) < spring_settle_pos_eps and
                    @abs(v_next) < spring_settle_vel_eps)
                {
                    self.values[idx] = target;
                    self.velocities[idx] = 0.0;
                    self.active_mask &= ~bit;
                    self.spring_mask &= ~bit;
                } else {
                    self.values[idx] = target + x_next;
                    self.velocities[idx] = v_next;
                }
            } else {
                self.elapsed_ms[idx] += safe_delta;
                const dur = self.durations_ms[idx];
                if (self.elapsed_ms[idx] >= dur) {
                    self.values[idx] = self.target_vals[idx];
                    self.active_mask &= ~bit;
                } else {
                    const t = self.elapsed_ms[idx] / dur;
                    const factor = self.easings[idx].eval(t);
                    const delta = self.target_vals[idx] - self.start_vals[idx];
                    self.values[idx] = self.start_vals[idx] + delta * factor;
                }
            }
        }
    }
};

test "AnimationState lifecycle and static SoA layout" {
    var anim: AnimationState = .{};

    try std.testing.expectEqual(@as(usize, CHANNEL_COUNT), anim.values.len);
    try std.testing.expect(!anim.hasActiveAnimations());
    try std.testing.expectEqual(@as(f32, 0.0), anim.get(.palette_reveal));

    // Start palette reveal animation: 0.0 -> 1.0 over 100ms
    anim.start(.palette_reveal, 1.0, 100.0, .linear);
    try std.testing.expect(anim.hasActiveAnimations());
    try std.testing.expect(anim.isActive(.palette_reveal));

    // Tick 50ms (halfway)
    anim.tick(50.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), anim.get(.palette_reveal), 0.001);
    try std.testing.expect(anim.hasActiveAnimations());

    // Tick remaining 50ms (complete)
    anim.tick(50.0);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), anim.get(.palette_reveal), 0.001);
    try std.testing.expect(!anim.hasActiveAnimations());
    try std.testing.expect(!anim.isActive(.palette_reveal));
}

test "AnimationState smooth interruption" {
    var anim: AnimationState = .{};

    // Start 0.0 -> 1.0 over 100ms
    anim.start(.palette_reveal, 1.0, 100.0, .linear);
    anim.tick(40.0);
    const mid_val = anim.get(.palette_reveal);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), mid_val, 0.001);

    // Reverse mid-flight towards 0.0 over 100ms
    anim.start(.palette_reveal, 0.0, 100.0, .linear);
    const reveal_idx = @backingInt(AnimationChannel.palette_reveal);
    try std.testing.expectApproxEqAbs(
        @as(f32, 0.4),
        anim.start_vals[reveal_idx],
        0.001,
    );

    // Advance 50ms: halfway from 0.4 down to 0.0 is 0.2
    anim.tick(50.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), anim.get(.palette_reveal), 0.001);
}

test "AnimationState settleAll" {
    var anim: AnimationState = .{};

    anim.start(.palette_reveal, 1.0, 500.0, .ease_out_cubic);
    anim.start(.thumb_crossfade, 0.8, 300.0, .linear);
    try std.testing.expect(anim.hasActiveAnimations());

    anim.settleAll();
    try std.testing.expect(!anim.hasActiveAnimations());
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), anim.get(.palette_reveal), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), anim.get(.thumb_crossfade), 0.001);
}

test "AnimationState startFrom explicit baseline" {
    var anim: AnimationState = .{};

    // Set initial value to 0.7
    anim.setImmediate(.palette_reveal, 0.7);
    try std.testing.expectEqual(@as(f32, 0.7), anim.get(.palette_reveal));
    try std.testing.expect(!anim.isActive(.palette_reveal));

    // startFrom should explicitly reset to 0.0 and animate to 1.0
    anim.startFrom(.palette_reveal, 0.0, 1.0, 100.0, .linear);
    try std.testing.expect(anim.isActive(.palette_reveal));
    try std.testing.expectEqual(@as(f32, 0.0), anim.get(.palette_reveal));

    // Tick 50ms (halfway)
    anim.tick(50.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), anim.get(.palette_reveal), 0.001);

    // Tick remaining 50ms (settles)
    anim.tick(50.0);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), anim.get(.palette_reveal), 0.001);
    try std.testing.expect(!anim.isActive(.palette_reveal));
}

test "AnimationState zero duration snapping and target equal" {
    var anim: AnimationState = .{};

    // Duration <= 0.0 snaps immediately without activating channel
    anim.start(.palette_reveal, 0.9, 0.0, .linear);
    try std.testing.expect(!anim.hasActiveAnimations());
    try std.testing.expectEqual(@as(f32, 0.9), anim.get(.palette_reveal));

    // Start with current == target also snaps without activating channel
    anim.start(.palette_reveal, 0.9, 100.0, .linear);
    try std.testing.expect(!anim.hasActiveAnimations());
    try std.testing.expectEqual(@as(f32, 0.9), anim.get(.palette_reveal));

    // startFrom with from == target snaps without activating
    anim.startFrom(.palette_reveal, 0.4, 0.4, 100.0, .linear);
    try std.testing.expect(!anim.hasActiveAnimations());
    try std.testing.expectEqual(@as(f32, 0.4), anim.get(.palette_reveal));
}

test "AnimationState settle single channel while other remains active" {
    var anim: AnimationState = .{};

    anim.start(.palette_reveal, 1.0, 200.0, .linear);
    anim.start(.thumb_crossfade, 0.5, 200.0, .linear);
    try std.testing.expect(anim.isActive(.palette_reveal));
    try std.testing.expect(anim.isActive(.thumb_crossfade));

    // Settle only palette_reveal
    anim.settle(.palette_reveal);
    try std.testing.expect(!anim.isActive(.palette_reveal));
    try std.testing.expect(anim.isActive(.thumb_crossfade));
    try std.testing.expect(anim.hasActiveAnimations());
    try std.testing.expectEqual(@as(f32, 1.0), anim.get(.palette_reveal));

    // Advance thumb_crossfade
    anim.tick(100.0);
    // 1.0 -> 0.5 halfway is 0.75
    try std.testing.expectApproxEqAbs(
        @as(f32, 0.75),
        anim.get(.thumb_crossfade),
        0.001,
    );
    try std.testing.expect(anim.isActive(.thumb_crossfade));

    anim.tick(100.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), anim.get(.thumb_crossfade), 0.001);
    try std.testing.expect(!anim.hasActiveAnimations());
}

test "AnimationState title_overlay channel transitions" {
    var anim: AnimationState = .{};

    // Initial default value is 0.0 (hidden)
    try std.testing.expectEqual(@as(f32, 0.0), anim.get(.title_overlay));
    try std.testing.expect(!anim.isActive(.title_overlay));

    const open_ms: f32 = 140.0;
    const close_ms: f32 = 200.0;

    // Open transition (0.0 -> 1.0)
    anim.start(.title_overlay, 1.0, open_ms, .ease_out_quad);
    try std.testing.expect(anim.isActive(.title_overlay));
    try std.testing.expect(anim.hasActiveAnimations());

    // Advance 50%
    anim.tick(open_ms / 2.0);
    try std.testing.expect(anim.get(.title_overlay) > 0.4);
    try std.testing.expect(anim.get(.title_overlay) < 1.0);

    // Settle open
    anim.tick(open_ms / 2.0);
    try std.testing.expectApproxEqAbs(
        @as(f32, 1.0),
        anim.get(.title_overlay),
        0.001,
    );
    try std.testing.expect(!anim.isActive(.title_overlay));

    // Close transition (1.0 -> 0.0)
    anim.start(.title_overlay, 0.0, close_ms, .ease_out_quad);
    anim.tick(close_ms);
    try std.testing.expectApproxEqAbs(
        @as(f32, 0.0),
        anim.get(.title_overlay),
        0.001,
    );
    try std.testing.expect(!anim.hasActiveAnimations());
}

test "AnimationState image_crossfade channel transitions" {
    var anim: AnimationState = .{};

    // Initial default value is 1.0 (settled / visible)
    try std.testing.expectEqual(@as(f32, 1.0), anim.get(.image_crossfade));
    try std.testing.expect(!anim.isActive(.image_crossfade));

    // Start transition from 0.0 to 1.0 over duration_image_dissolve_ms with .ease_in_out_cubic
    anim.startFrom(.image_crossfade, 0.0, 1.0, duration_image_dissolve_ms, .ease_in_out_cubic);
    try std.testing.expect(anim.isActive(.image_crossfade));
    try std.testing.expect(anim.hasActiveAnimations());
    try std.testing.expectEqual(@as(f32, 0.0), anim.get(.image_crossfade));

    // Advance 50%: with ease_in_out_cubic, 50% time evaluates to exactly 0.5
    anim.tick(duration_image_dissolve_ms / 2.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), anim.get(.image_crossfade), 0.001);
    try std.testing.expect(anim.isActive(.image_crossfade));

    // Advance remaining 50%: settles at 1.0
    anim.tick(duration_image_dissolve_ms / 2.0);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), anim.get(.image_crossfade), 0.001);
    try std.testing.expect(!anim.isActive(.image_crossfade));
    try std.testing.expect(!anim.hasActiveAnimations());
}

test "AnimationState critically-damped spring preserves velocity and settles" {
    var anim: AnimationState = .{};
    anim.startSpring(.edit_panel, 1.0, spring_omega_edit_panel);
    try std.testing.expect(anim.isActive(.edit_panel));

    // Step forward 50ms: moves toward 1.0 with positive velocity, no overshoot
    anim.tick(50.0);
    const mid = anim.get(.edit_panel);
    const idx = @backingInt(AnimationChannel.edit_panel);
    const vel_before = anim.velocities[idx];
    try std.testing.expect(mid > 0.2 and mid < 1.0);
    try std.testing.expect(vel_before > 0.0);

    // Mid-flight reversal preserves velocity instead of snapping to zero
    anim.startSpring(.edit_panel, 0.0, spring_omega_edit_panel);
    try std.testing.expectEqual(vel_before, anim.velocities[idx]);

    // Ticking forward smoothly decelerates, reverses, and settles cleanly at 0
    for (0..30) |_| {
        anim.tick(16.0);
    }
    try std.testing.expectApproxEqAbs(
        @as(f32, 0.0),
        anim.get(.edit_panel),
        0.001,
    );
    try std.testing.expect(!anim.isActive(.edit_panel));
    try std.testing.expectEqual(@as(f32, 0.0), anim.velocities[idx]);
}
