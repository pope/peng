//! Command-Line Argument Parser for `peng-tui`
//!
//! Pure, zero-SDL CLI parser supporting terminal graphics protocol selection,
//! infobar placement, scaling/filter presets, slideshow interval, RAW+JPEG
//! stacking toggle, and optional debug log file redirection.

const builtin = @import("builtin");
const canvas = @import("canvas.zig");
const flagparse = @import("flagparse");
const intents = @import("intents");
const state = @import("state");
const std = @import("std");
const termgfx = @import("termgfx");
const thumbcache = @import("thumbcache");

const CompressionMode = termgfx.CompressionMode;
const FlagToken = flagparse.FlagToken;
const InfobarPosition = canvas.InfobarPosition;
const ProtocolMode = termgfx.ProtocolMode;
const SlideshowMode = state.SlideshowMode;
const TextureScaleMode = intents.TextureScaleMode;
const ThumbCacheMode = thumbcache.ThumbCacheMode;
const ZoomPreset = intents.ZoomPreset;
const filter_modes_string = intents.filter_modes_string;
const protocol_modes_string = termgfx.protocol_modes_string;
const scale_modes_string = intents.scale_modes_string;
const thumb_cache_modes_string = thumbcache.thumb_cache_modes_string;

/// Parsed command-line options for `peng-tui`.
pub const TuiCliArgs = union(enum) {
    help,
    run: Run,

    /// Validated execution options for a `peng-tui` session.
    pub const Run = struct {
        path: ?[]const u8 = null,
        protocol: ProtocolMode = .auto,
        compress: CompressionMode = .auto,
        infobar: InfobarPosition = .bottom,
        default_scale: ZoomPreset = .full,
        scale_filter: TextureScaleMode = .linear,
        slideshow_interval_s: ?f32 = null,
        stack_raw_jpeg: bool = true,
        thumb_cache: ThumbCacheMode = .all,
        log_file: ?[]const u8 = null,

        /// Releases owned `path` and `log_file` strings allocated by
        /// `parseArgs`.
        pub fn deinit(self: *Run, allocator: std.mem.Allocator) void {
            if (self.path) |p| allocator.free(p);
            if (self.log_file) |lf| allocator.free(lf);
            self.* = undefined;
        }
    };

    /// Releases owned `path` and `log_file` strings allocated by `parseArgs`.
    pub fn deinit(self: *TuiCliArgs, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .help => {},
            .run => |*r| r.deinit(allocator),
        }
        self.* = undefined;
    }
};

/// Parses an infobar placement string (`bottom`, `top`, `none`).
pub fn parseInfobarPosition(str: []const u8) ?InfobarPosition {
    if (std.ascii.eqlIgnoreCase(str, "bottom")) return .bottom;
    if (std.ascii.eqlIgnoreCase(str, "top")) return .top;
    if (std.ascii.eqlIgnoreCase(str, "none")) return .none;
    return null;
}

fn rejectInlineValue(tok: FlagToken) !void {
    if (tok.inline_value != null) {
        if (!builtin.is_test) {
            std.log.err("Flag {s} does not take a value.", .{tok.name});
        }
        return error.UnexpectedFlagValue;
    }
}

fn nextSliceValue(
    tok: FlagToken,
    args: []const []const u8,
    i: *usize,
) ![]const u8 {
    return tok.nextSliceValue(args, i) orelse {
        if (!builtin.is_test) {
            std.log.err("Missing value for {s} flag.", .{tok.name});
        }
        return error.MissingArgument;
    };
}

/// Parses a slice of CLI arguments (excluding `argv[0]`) into `TuiCliArgs`.
/// Owned strings (`path`, `log_file`) are duplicated with `allocator`.
pub fn parseArgs(
    allocator: std.mem.Allocator,
    args: []const []const u8,
) !TuiCliArgs {
    var result: TuiCliArgs.Run = .{};
    errdefer result.deinit(allocator);

    var positional_only = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (positional_only) {
            if (result.path == null) {
                result.path = try allocator.dupe(u8, arg);
            }
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            positional_only = true;
            continue;
        }
        const tok = FlagToken.split(arg);
        if (tok.is("-h") or tok.is("--help")) {
            try rejectInlineValue(tok);
            result.deinit(allocator);
            return .help;
        } else if (tok.is("--protocol")) {
            const val = try nextSliceValue(tok, args, &i);
            result.protocol = ProtocolMode.parse(val) orelse {
                if (!builtin.is_test) {
                    std.log.err(
                        "Unknown protocol: {s}. Valid: {s}.",
                        .{ val, protocol_modes_string },
                    );
                }
                return error.InvalidProtocol;
            };
        } else if (tok.is("--compress")) {
            const val = try nextSliceValue(tok, args, &i);
            result.compress = CompressionMode.parse(val) orelse {
                if (!builtin.is_test) {
                    std.log.err(
                        "Unknown compress mode: {s}. " ++
                            "Valid: auto, always, never.",
                        .{val},
                    );
                }
                return error.InvalidCompressMode;
            };
        } else if (tok.is("--infobar")) {
            const val = try nextSliceValue(tok, args, &i);
            result.infobar = parseInfobarPosition(val) orelse {
                if (!builtin.is_test) {
                    std.log.err(
                        "Unknown infobar position: {s}. " ++
                            "Valid: bottom, top, none.",
                        .{val},
                    );
                }
                return error.InvalidInfobar;
            };
        } else if (tok.is("-s") or tok.is("--scale")) {
            const val = try nextSliceValue(tok, args, &i);
            result.default_scale = ZoomPreset.parse(val) orelse {
                if (!builtin.is_test) {
                    std.log.err(
                        "Unknown scale mode: {s}. Valid: {s}.",
                        .{ val, scale_modes_string },
                    );
                }
                return error.InvalidScale;
            };
        } else if (tok.is("--filter")) {
            const val = try nextSliceValue(tok, args, &i);
            result.scale_filter = std.meta.stringToEnum(
                TextureScaleMode,
                val,
            ) orelse {
                if (!builtin.is_test) {
                    std.log.err(
                        "Unknown filter mode: {s}. Valid: {s}.",
                        .{ val, filter_modes_string },
                    );
                }
                return error.InvalidFilter;
            };
        } else if (tok.is("--slideshow")) {
            const val = try nextSliceValue(tok, args, &i);
            const secs = std.fmt.parseFloat(f32, val) catch {
                if (!builtin.is_test) {
                    std.log.err(
                        "Invalid --slideshow interval: {s}. " ++
                            "Expected {d:.1}-{d:.0} seconds.",
                        .{
                            val,
                            SlideshowMode.min_interval_s,
                            SlideshowMode.max_interval_s,
                        },
                    );
                }
                return error.InvalidSlideshowInterval;
            };
            if (!std.math.isFinite(secs) or
                secs < SlideshowMode.min_interval_s or
                secs > SlideshowMode.max_interval_s)
            {
                if (!builtin.is_test) {
                    std.log.err(
                        "Invalid --slideshow interval: {s}. " ++
                            "Expected {d:.1}-{d:.0} seconds.",
                        .{
                            val,
                            SlideshowMode.min_interval_s,
                            SlideshowMode.max_interval_s,
                        },
                    );
                }
                return error.InvalidSlideshowInterval;
            }
            result.slideshow_interval_s = secs;
        } else if (tok.is("--stack-raw-jpeg")) {
            try rejectInlineValue(tok);
            result.stack_raw_jpeg = true;
        } else if (tok.is("--no-stack-raw-jpeg")) {
            try rejectInlineValue(tok);
            result.stack_raw_jpeg = false;
        } else if (tok.is("--thumb-cache")) {
            const val = try nextSliceValue(tok, args, &i);
            result.thumb_cache = ThumbCacheMode.parse(val) orelse {
                if (!builtin.is_test) {
                    std.log.err(
                        "Unknown thumb-cache mode: {s}. Valid: {s}.",
                        .{ val, thumb_cache_modes_string },
                    );
                }
                return error.InvalidThumbCacheMode;
            };
        } else if (tok.is("--no-thumb-cache")) {
            try rejectInlineValue(tok);
            result.thumb_cache = .off;
        } else if (tok.is("--log-file")) {
            const val = try nextSliceValue(tok, args, &i);
            if (val.len == 0) {
                if (!builtin.is_test) {
                    std.log.err("Empty value for --log-file flag.", .{});
                }
                return error.InvalidLogFile;
            }
            const next = try allocator.dupe(u8, val);
            if (result.log_file) |old| allocator.free(old);
            result.log_file = next;
        } else if (FlagToken.isFlag(arg)) {
            if (!builtin.is_test) {
                std.log.err(
                    "Unknown flag: {s}. Use --help for usage.",
                    .{arg},
                );
            }
            return error.UnknownFlag;
        } else if (result.path == null) {
            result.path = try allocator.dupe(u8, arg);
        }
    }
    return .{ .run = result };
}

/// Prints `peng-tui` CLI usage documentation to standard output.
pub fn printHelp(
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
) void {
    var buf: [2048]u8 = undefined;
    var w = std.Io.File.stdout().writerStreaming(io, &buf);
    w.interface.print(
        \\Usage: peng-tui [OPTIONS] [PATH]
        \\
        \\GPU-accelerated terminal image viewer and photo triage tool.
        \\On exit, any Pick/Reject classifications are printed as TSV to stdout.
        \\
        \\Options:
        \\  --protocol <MODE>      Terminal graphics protocol (default: auto):
        \\                         {s}
        \\  --compress <auto|always|never>
        \\                         Payload compression override (default: auto)
        \\  --infobar <bottom|top|none>
        \\                         Infobar placement (default: bottom)
        \\  -s, --scale <fit|fill|shrink|1:1|width|height>
        \\                         Default image scale mode (default: fit)
        \\  --filter <nearest|linear|pixel_art|mitchell|lanczos3|fsr|tiny_cnn>
        \\                         GPU resampling filter (default: linear)
        \\  --slideshow <SECONDS>  Start slideshow with interval in seconds
        \\  --stack-raw-jpeg       Group RAW and companion JPEG files (default)
        \\  --no-stack-raw-jpeg    Display RAW and companion JPEG separately
        \\  --thumb-cache <MODE>   Thumb cache (all, missing, read_only, off)
        \\  --no-thumb-cache       Disable XDG shared thumbnail cache
        \\  --log-file <PATH>      Write debug logs to a file instead of muting
        \\  -h, --help             Show this help message
        \\
    , .{termgfx.protocolModesString(environ_map)}) catch |err| {
        std.log.warn("Failed to write peng-tui usage: {}", .{err});
    };
    w.interface.flush() catch |err| {
        std.log.warn("Failed to flush peng-tui usage: {}", .{err});
    };
}

test "parseArgs parses all flags and positional path" {
    const allocator = std.testing.allocator;
    const raw = [_][]const u8{
        "--protocol",
        "halfblocks",
        "--compress",
        "always",
        "--infobar",
        "top",
        "-s",
        "fill",
        "--filter",
        "lanczos3",
        "--slideshow",
        "2.5",
        "--no-stack-raw-jpeg",
        "--thumb-cache",
        "read_only",
        "--log-file",
        "/tmp/peng-tui.log",
        "testfiles/images/",
    };
    var parsed = try parseArgs(allocator, &raw);
    defer parsed.deinit(allocator);
    const run = parsed.run;

    try std.testing.expectEqual(ProtocolMode.halfblocks, run.protocol);
    try std.testing.expectEqual(CompressionMode.always, run.compress);
    try std.testing.expectEqual(InfobarPosition.top, run.infobar);
    try std.testing.expectEqual(ZoomPreset.crop, run.default_scale);
    try std.testing.expectEqual(
        TextureScaleMode.lanczos3,
        run.scale_filter,
    );
    try std.testing.expectEqual(@as(?f32, 2.5), run.slideshow_interval_s);
    try std.testing.expect(!run.stack_raw_jpeg);
    try std.testing.expectEqual(ThumbCacheMode.read_only, run.thumb_cache);
    try std.testing.expectEqualStrings("/tmp/peng-tui.log", run.log_file.?);
    try std.testing.expectEqualStrings("testfiles/images/", run.path.?);
}

test "parseArgs rejects invalid flag values without leaking" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(
        error.InvalidProtocol,
        parseArgs(allocator, &.{ "--protocol", "bogus" }),
    );
    try std.testing.expectError(
        error.InvalidCompressMode,
        parseArgs(allocator, &.{ "--compress", "bogus" }),
    );
    try std.testing.expectError(
        error.MissingArgument,
        parseArgs(allocator, &.{"--compress"}),
    );
    try std.testing.expectError(
        error.InvalidScale,
        parseArgs(allocator, &.{ "--scale", "bogus" }),
    );
    try std.testing.expectError(
        error.InvalidFilter,
        parseArgs(allocator, &.{ "--filter", "bogus" }),
    );
    try std.testing.expectError(
        error.InvalidSlideshowInterval,
        parseArgs(allocator, &.{ "--slideshow", "0" }),
    );
    try std.testing.expectError(
        error.MissingArgument,
        parseArgs(allocator, &.{"--log-file"}),
    );
    try std.testing.expectError(
        error.UnknownFlag,
        parseArgs(allocator, &.{ "testfiles/images/", "--nope" }),
    );
    try std.testing.expectError(
        error.InvalidInfobar,
        parseArgs(allocator, &.{ "--infobar", "left" }),
    );
    try std.testing.expectError(
        error.InvalidSlideshowInterval,
        parseArgs(allocator, &.{ "--slideshow", "nan" }),
    );
    try std.testing.expectError(
        error.InvalidSlideshowInterval,
        parseArgs(allocator, &.{ "--slideshow", "inf" }),
    );
    try std.testing.expectError(
        error.InvalidSlideshowInterval,
        parseArgs(allocator, &.{ "--slideshow", "9999" }),
    );
    try std.testing.expectError(
        error.InvalidThumbCacheMode,
        parseArgs(allocator, &.{ "--thumb-cache", "bogus" }),
    );
}

test "parseArgs defaults, help, case-insensitive infobar, and OOM safety" {
    const allocator = std.testing.allocator;

    var defaults = try parseArgs(allocator, &.{});
    defer defaults.deinit(allocator);
    const def_run = defaults.run;
    try std.testing.expectEqual(ProtocolMode.auto, def_run.protocol);
    try std.testing.expectEqual(InfobarPosition.bottom, def_run.infobar);
    try std.testing.expectEqual(ZoomPreset.full, def_run.default_scale);
    try std.testing.expectEqual(
        TextureScaleMode.linear,
        def_run.scale_filter,
    );
    try std.testing.expect(def_run.stack_raw_jpeg);
    try std.testing.expectEqual(ThumbCacheMode.all, def_run.thumb_cache);
    try std.testing.expect(def_run.path == null);
    try std.testing.expect(def_run.log_file == null);

    try std.testing.expectEqual(
        @as(?InfobarPosition, .top),
        parseInfobarPosition("TOP"),
    );

    var help_parsed = try parseArgs(
        allocator,
        &.{ "--log-file", "/tmp/a.log", "-h" },
    );
    defer help_parsed.deinit(allocator);
    try std.testing.expectEqual(TuiCliArgs.help, help_parsed);

    const dup_args = [_][]const u8{
        "--log-file",
        "/tmp/first.log",
        "--log-file",
        "/tmp/second.log",
        "testfiles/images/",
    };
    const Runner = struct {
        fn run(a: std.mem.Allocator) !void {
            var p = try parseArgs(a, &dup_args);
            defer p.deinit(a);
            try std.testing.expectEqualStrings(
                "/tmp/second.log",
                p.run.log_file.?,
            );
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Runner.run, .{});
}

test "parseArgs supports -- end-of-options separator" {
    const allocator = std.testing.allocator;

    var dash_file = try parseArgs(
        allocator,
        &.{ "--protocol", "sixel", "--", "-weird-name.jpg" },
    );
    defer dash_file.deinit(allocator);
    try std.testing.expectEqual(ProtocolMode.sixel, dash_file.run.protocol);
    try std.testing.expectEqualStrings("-weird-name.jpg", dash_file.run.path.?);

    var dash_help = try parseArgs(allocator, &.{ "--", "--help" });
    defer dash_help.deinit(allocator);
    try std.testing.expectEqualStrings("--help", dash_help.run.path.?);

    var trailing = try parseArgs(allocator, &.{ "--infobar", "none", "--" });
    defer trailing.deinit(allocator);
    try std.testing.expectEqual(InfobarPosition.none, trailing.run.infobar);
    try std.testing.expect(trailing.run.path == null);
}

test "parseArgs supports --flag=value, bare -, and rejects bad inline values" {
    const allocator = std.testing.allocator;
    const raw = [_][]const u8{
        "--protocol=kitty",
        "--compress=never",
        "--infobar=top",
        "--scale=fill",
        "--filter=mitchell",
        "--slideshow=3.5",
        "--thumb-cache=missing",
        "--log-file=/tmp/tui=debug.log",
        "-",
    };
    var parsed = try parseArgs(allocator, &raw);
    defer parsed.deinit(allocator);
    const run = parsed.run;

    try std.testing.expectEqual(ProtocolMode.kitty, run.protocol);
    try std.testing.expectEqual(CompressionMode.never, run.compress);
    try std.testing.expectEqual(InfobarPosition.top, run.infobar);
    try std.testing.expectEqual(ZoomPreset.crop, run.default_scale);
    try std.testing.expectEqual(
        TextureScaleMode.mitchell,
        run.scale_filter,
    );
    try std.testing.expectEqual(@as(?f32, 3.5), run.slideshow_interval_s);
    try std.testing.expectEqual(ThumbCacheMode.missing, run.thumb_cache);
    try std.testing.expectEqualStrings(
        "/tmp/tui=debug.log",
        run.log_file.?,
    );
    try std.testing.expectEqualStrings("-", run.path.?);

    try std.testing.expectError(
        error.UnexpectedFlagValue,
        parseArgs(allocator, &.{"--no-thumb-cache=1"}),
    );
    try std.testing.expectError(
        error.UnexpectedFlagValue,
        parseArgs(allocator, &.{"--help=1"}),
    );
    try std.testing.expectError(
        error.InvalidProtocol,
        parseArgs(allocator, &.{ "--protocol=", "kitty" }),
    );
    try std.testing.expectError(
        error.InvalidLogFile,
        parseArgs(allocator, &.{"--log-file="}),
    );
    try std.testing.expectError(
        error.UnknownFlag,
        parseArgs(allocator, &.{"-s=fit"}),
    );
}
