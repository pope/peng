//! Preview Subcommand Argument Parsing and Canonical Rewriting
//!
//! Pure, zero-`termgfx` parser for `peng-msg preview ...` CLI flags,
//! composite first-argument shell splitting, positional `W H` size shorthand,
//! and canonical IPC command formatting.

const flagparse = @import("flagparse");
const geom = @import("geom");
const std = @import("std");

const FlagToken = flagparse.FlagToken;
const PositiveDimsU32 = geom.PositiveDimsU32;

/// Parsed preview subcommand arguments before terminal protocol resolution.
pub const ParsedPreviewArgs = struct {
    clear_first: bool = false,
    pixels: ?PositiveDimsU32 = null,
    cells: ?PositiveDimsU32 = null,
    protocol_raw: ?[]const u8 = null,
    output_path: ?[]const u8 = null,
    src_path: []u8,

    /// Releases the owned `src_path` buffer allocated by `parsePreviewArgs`.
    pub fn deinit(self: *ParsedPreviewArgs, gpa: std.mem.Allocator) void {
        gpa.free(self.src_path);
        self.* = undefined;
    }
};

/// Parses a `<W>x<H>` (or `<W>X<H>`) dimension pair into `PositiveDimsU32`.
pub fn parseSizePair(raw: []const u8) ?PositiveDimsU32 {
    const sep = std.mem.findAny(u8, raw, "xX") orelse return null;
    if (sep == 0 or sep + 1 >= raw.len) return null;
    const w = std.fmt.parseInt(i64, raw[0..sep], 10) catch return null;
    const h = std.fmt.parseInt(i64, raw[sep + 1 ..], 10) catch return null;
    return PositiveDimsU32.initClamped(w, h, 4096);
}

/// Splits a composite first argument (such as `"preview --size=160x120 a.jpg"`)
/// into tokens appended to `out`, preserving trailing arguments after `--`.
pub fn splitCompositeArgs(
    gpa: std.mem.Allocator,
    single_rest: []const u8,
    trailing: []const []const u8,
    nextTokenFn: *const fn (*[]const u8) ?[]const u8,
    out: *std.ArrayList([]const u8),
) !void {
    var expect_value = false;
    var cursor = std.mem.trim(u8, single_rest, " \t");
    while (cursor.len > 0) {
        var probe = cursor;
        const tok = nextTokenFn(&probe) orelse break;
        try out.append(gpa, tok);
        cursor = std.mem.trim(u8, probe, " \t");
        if (expect_value) {
            expect_value = false;
            continue;
        }
        if (std.mem.eql(u8, tok, "--")) {
            if (cursor.len > 0) {
                try out.append(gpa, cursor);
            }
            break;
        }
        const flag = FlagToken.split(tok);
        if (flag.inline_value == null and
            (flag.is("--size") or
                flag.is("--cells") or
                flag.is("--protocol") or
                flag.is("--output") or
                flag.is("-o")))
        {
            expect_value = true;
        }
    }
    try out.appendSlice(gpa, trailing);
}

/// Parses `peng-msg preview` flags and positional image path arguments.
/// Returns `ParsedPreviewArgs` owning `src_path`; caller must call `deinit`.
pub fn parsePreviewArgs(
    gpa: std.mem.Allocator,
    clear_initial: bool,
    args: []const []const u8,
) !ParsedPreviewArgs {
    var clear_first = clear_initial;
    var pixels: ?PositiveDimsU32 = null;
    var cells: ?PositiveDimsU32 = null;
    var protocol_raw: ?[]const u8 = null;
    var output_path: ?[]const u8 = null;
    var saw_end_of_options = false;

    var positional: std.ArrayList([]const u8) = .empty;
    defer positional.deinit(gpa);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const tok = args[i];
        if (saw_end_of_options) {
            try positional.append(gpa, tok);
            continue;
        }
        if (std.mem.eql(u8, tok, "--")) {
            saw_end_of_options = true;
            continue;
        }
        const flag = FlagToken.split(tok);
        if (flag.is("--clear") or flag.is("-c")) {
            flag.expectNoValue() catch return error.UnexpectedFlagValue;
            clear_first = true;
            continue;
        }
        if (positional.items.len == 0 and
            std.mem.eql(u8, tok, "clear") and
            i + 1 < args.len)
        {
            clear_first = true;
            continue;
        }
        if (flag.is("--size")) {
            const val = flag.nextSliceValue(args, &i) orelse
                return error.MissingSizeValue;
            pixels = parseSizePair(val) orelse return error.InvalidSizeValue;
            continue;
        }
        if (flag.is("--cells")) {
            const val = flag.nextSliceValue(args, &i) orelse
                return error.MissingCellsValue;
            cells = parseSizePair(val) orelse return error.InvalidCellsValue;
            continue;
        }
        if (flag.is("--protocol")) {
            const val = flag.nextSliceValue(args, &i) orelse
                return error.MissingProtocolValue;
            protocol_raw = val;
            continue;
        }
        if (flag.is("--output") or flag.is("-o")) {
            const val = flag.nextSliceValue(args, &i) orelse
                return error.MissingOutputValue;
            if (val.len == 0 or
                std.mem.findAny(u8, val, "\r\n\"") != null)
            {
                return error.InvalidOutputValue;
            }
            output_path = val;
            continue;
        }
        if (FlagToken.isFlag(tok)) {
            return error.UnknownPreviewFlag;
        }
        try positional.append(gpa, tok);
    }

    if (positional.items.len == 0) return error.MissingPreviewPath;

    var path_start: usize = 0;
    if (pixels == null and !saw_end_of_options and positional.items.len >= 3) {
        if (std.fmt.parseInt(i64, positional.items[0], 10)) |w_i| {
            if (std.fmt.parseInt(i64, positional.items[1], 10)) |h_i| {
                pixels = PositiveDimsU32.initClamped(w_i, h_i, 4096) orelse
                    return error.InvalidSizeValue;
                path_start = 2;
            } else |_| {}
        } else |_| {}
    }

    const joined_src = try std.mem.join(
        gpa,
        " ",
        positional.items[path_start..],
    );
    errdefer gpa.free(joined_src);
    if (joined_src.len == 0) return error.MissingPreviewPath;
    if (std.mem.findAny(u8, joined_src, "\r\n") != null) {
        return error.InvalidPreviewPath;
    }

    return .{
        .clear_first = clear_first,
        .pixels = pixels,
        .cells = cells,
        .protocol_raw = protocol_raw,
        .output_path = output_path,
        .src_path = joined_src,
    };
}

/// Formats a canonical IPC `preview --output` command line (newline-ended).
pub fn formatOutputCommandAlloc(
    gpa: std.mem.Allocator,
    abs_out: []const u8,
    max_dims: PositiveDimsU32,
    abs_src: []const u8,
) ![]u8 {
    return gpa.print(
        "preview --output \"{s}\" --size {d}x{d} -- {s}\n",
        .{ abs_out, max_dims.w, max_dims.h, abs_src },
    );
}

/// Formats a canonical IPC `preview --format` command line (newline-ended).
pub fn formatTerminalCommandAlloc(
    gpa: std.mem.Allocator,
    fmt_str: []const u8,
    max_dims: PositiveDimsU32,
    abs_src: []const u8,
) ![]u8 {
    return gpa.print(
        "preview --format {s} --size {d}x{d} -- {s}\n",
        .{ fmt_str, max_dims.w, max_dims.h, abs_src },
    );
}

test "parsePreviewArgs parses flags, positional W H, and -- separator" {
    const gpa = std.testing.allocator;

    var p1 = try parsePreviewArgs(gpa, false, &.{
        "--clear",
        "--size=320x240",
        "--protocol",
        "sixel",
        "my",
        "photo.jpg",
    });
    defer p1.deinit(gpa);
    try std.testing.expect(p1.clear_first);
    try std.testing.expectEqual(
        @as(?PositiveDimsU32, .{ .w = 320, .h = 240 }),
        p1.pixels,
    );
    try std.testing.expectEqualStrings("sixel", p1.protocol_raw.?);
    try std.testing.expectEqualStrings("my photo.jpg", p1.src_path);

    var p2 = try parsePreviewArgs(gpa, false, &.{ "640", "480", "a.png" });
    defer p2.deinit(gpa);
    try std.testing.expectEqual(
        @as(?PositiveDimsU32, .{ .w = 640, .h = 480 }),
        p2.pixels,
    );
    try std.testing.expectEqualStrings("a.png", p2.src_path);

    var p3 = try parsePreviewArgs(gpa, false, &.{ "--", "--weird.png" });
    defer p3.deinit(gpa);
    try std.testing.expectEqualStrings("--weird.png", p3.src_path);

    try std.testing.expectError(
        error.UnexpectedFlagValue,
        parsePreviewArgs(gpa, false, &.{ "--clear=1", "a.png" }),
    );
    try std.testing.expectError(
        error.InvalidOutputValue,
        parsePreviewArgs(gpa, false, &.{ "-o", "bad\"name.png", "a.png" }),
    );
}

test "formatOutputCommandAlloc and formatTerminalCommandAlloc" {
    const gpa = std.testing.allocator;
    const dims: PositiveDimsU32 = .{ .w = 800, .h = 600 };

    const out_cmd = try formatOutputCommandAlloc(
        gpa,
        "/tmp/out.png",
        dims,
        "/tmp/in.jpg",
    );
    defer gpa.free(out_cmd);
    try std.testing.expectEqualStrings(
        "preview --output \"/tmp/out.png\" --size 800x600 -- /tmp/in.jpg\n",
        out_cmd,
    );

    const term_cmd = try formatTerminalCommandAlloc(
        gpa,
        "rgba",
        dims,
        "/tmp/in.jpg",
    );
    defer gpa.free(term_cmd);
    try std.testing.expectEqualStrings(
        "preview --format rgba --size 800x600 -- /tmp/in.jpg\n",
        term_cmd,
    );
}
