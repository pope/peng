const geom = @import("geom");
const gpu_pkg = @import("gpu");
const std = @import("std");

const FontMeasurer = gpu_pkg.text_cache.FontMeasurer;
const LogicalDims = geom.LogicalDims;

/// Font measurement context passed to UI layout and truncation helpers.
pub const MeasureTextUserData = struct {
    measurer: FontMeasurer = .empty,
};

/// Measures text pixel width and height for layout element sizing.
pub fn measureText(
    text: []const u8,
    font_id: u16,
    font_size: u16,
    data: *const MeasureTextUserData,
) LogicalDims {
    const clean_text = if (std.mem.findScalar(u8, text, 0)) |idx|
        text[0..idx]
    else
        text;
    if (clean_text.len == 0) return .{ .w = 0, .h = 0 };

    const target_size = @as(f32, @floatFromInt(font_size));
    const dims = data.measurer.measure(
        font_id,
        target_size,
        clean_text,
    );
    return .{ .w = dims.w, .h = dims.h };
}

/// Result of middle-truncating a filename, containing the display string and
/// index boundaries for fuzzy match remapping.
pub const TruncatedFilename = struct {
    display: []const u8,
    head_len: usize,
    tail_start_idx: usize,
};

/// Truncates a filename in the middle with an ellipsis ("...") so that
/// rendered text does not exceed `max_w` pixels.
pub fn truncateFilenameMiddle(
    allocator: std.mem.Allocator,
    text: []const u8,
    max_w: f32,
    font_size: u16,
    data: *const MeasureTextUserData,
) TruncatedFilename {
    if (!data.measurer.hasPrimaryFont()) return .{
        .display = text,
        .head_len = text.len,
        .tail_start_idx = text.len,
    };
    const target_size = @as(f32, @floatFromInt(font_size));

    const size = data.measurer.measure(0, target_size, text);
    if (size.w <= max_w) {
        return .{
            .display = text,
            .head_len = text.len,
            .tail_start_idx = text.len,
        };
    }

    const dots_size = data.measurer.measure(0, target_size, "...");
    const available_w = max_w - dots_size.w;
    if (available_w <= 0) return .{
        .display = "...",
        .head_len = 0,
        .tail_start_idx = text.len,
    };

    const half_w = available_w / 2.0;

    var head_len: usize = 0;
    var head_w: f32 = 0.0;
    if (data.measurer.measurePrefix(0, target_size, text, half_w)) |m| {
        head_len = m.len;
        head_w = m.w;
        while (head_len > 0 and head_len < text.len and
            (text[head_len] & 0xC0) == 0x80)
        {
            head_len -= 1;
        }
    }

    const tail_available_w = available_w - head_w;

    const tail_len: usize = if (data.measurer.measureSuffix(
        0,
        target_size,
        text[head_len..],
        tail_available_w,
    )) |m| m.len else 0;

    const tail_start_idx = text.len - tail_len;

    const display = allocator.print(
        "{s}...{s}",
        .{ text[0..head_len], text[tail_start_idx..] },
    ) catch return .{
        .display = text,
        .head_len = text.len,
        .tail_start_idx = text.len,
    };

    return .{
        .display = display,
        .head_len = head_len,
        .tail_start_idx = tail_start_idx,
    };
}

/// Truncates a filename in the middle with an ellipsis ("...") returning only
/// the display string.
pub fn truncateFilename(
    allocator: std.mem.Allocator,
    text: []const u8,
    max_w: f32,
    font_size: u16,
    data: *const MeasureTextUserData,
) []const u8 {
    return truncateFilenameMiddle(
        allocator,
        text,
        max_w,
        font_size,
        data,
    ).display;
}

/// Truncates a directory path from the left with leading "..." so that
/// rendered text fits within `max_w` pixels.
pub fn truncateDirectory(
    allocator: std.mem.Allocator,
    text: []const u8,
    max_w: f32,
    font_size: u16,
    data: *const MeasureTextUserData,
) []const u8 {
    const initial_dim = measureText(text, 0, font_size, data);
    if (initial_dim.w <= max_w) {
        return text;
    }

    const dots_w = measureText("...", 0, font_size, data).w;
    const available_w = max_w - dots_w;
    if (available_w <= 0) return "...";

    const target_size = @as(f32, @floatFromInt(font_size));
    const best_len: usize = if (data.measurer.measureSuffix(
        0,
        target_size,
        text,
        available_w,
    )) |m| m.len else 0;

    return allocator.print(
        "...{s}",
        .{text[text.len - best_len ..]},
    ) catch text;
}

/// Formats a byte size as a fractional megabyte string (e.g. "1.5 MB").
pub fn formatSize(allocator: std.mem.Allocator, bytes: u64) ![]const u8 {
    const kb = @as(f64, @floatFromInt(bytes)) / 1024.0;
    const mb = kb / 1024.0;
    return allocator.print("{d:.1} MB", .{mb});
}

test "formatSize" {
    const str = try formatSize(std.testing.allocator, 1048576);
    defer std.testing.allocator.free(str);
    try std.testing.expectEqualStrings("1.0 MB", str);
}

test "truncateFilename fallback without fonts" {
    const data: MeasureTextUserData = .{};
    const res = truncateFilename(
        std.testing.allocator,
        "very_long_filename.png",
        100.0,
        16,
        &data,
    );
    try std.testing.expectEqualStrings("very_long_filename.png", res);
}

test "truncateDirectory fallback without fonts" {
    const data: MeasureTextUserData = .{};
    const res = truncateDirectory(
        std.testing.allocator,
        "/long/path/to/folder",
        100.0,
        13,
        &data,
    );
    try std.testing.expectEqualStrings("/long/path/to/folder", res);
}
