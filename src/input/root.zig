//! Input Polling Module
//! Isolates SDL3 event pump polling, scancode sampling, and wait strategies.

pub const polling = @import("polling.zig");
const std = @import("std");

pub const EventWaitStrategy = polling.EventWaitStrategy;
pub const FrameInputState = polling.FrameInputState;
pub const mapKeyFromSdl = polling.mapKeyFromSdl;
pub const mapModFromSdl = polling.mapModFromSdl;
pub const pollFrameInput = polling.pollFrameInput;
pub const processSdlEvent = polling.processSdlEvent;
pub const selectEventWaitStrategy = polling.selectEventWaitStrategy;

test {
    _ = polling;
}

test "processSdlEvent updates FrameInputState" {
    const allocator = std.testing.allocator;
    var input_state: FrameInputState = .{
        .frame_allocator = allocator,
        .keys_pressed = .empty,
        .mouse_inside = false,
    };
    defer input_state.keys_pressed.deinit(allocator);

    try processSdlEvent(.mouse_enter, &input_state);
    try std.testing.expect(input_state.mouse_inside);

    try processSdlEvent(.window_close_requested, &input_state);
    try std.testing.expectEqual(.window_close, input_state.quit_request);

    // Terminate supersedes window_close and cannot be downgraded by a
    // subsequent window_close
    try processSdlEvent(.quit, &input_state);
    try std.testing.expectEqual(.terminate, input_state.quit_request);

    try processSdlEvent(.window_close_requested, &input_state);
    try std.testing.expectEqual(.terminate, input_state.quit_request);
}
