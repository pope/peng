const builtin = @import("builtin");
const flagparse = @import("flagparse");
const geom = @import("geom");
const intents = @import("intents");
const std = @import("std");
const termgfx = @import("termgfx");
const thumbcache = @import("thumbcache");

const ActionOptionId = intents.ActionOptionId;
const CompressionMode = termgfx.CompressionMode;
const FlagToken = flagparse.FlagToken;
const InfobarPosition = intents.InfobarPosition;
const PositiveDimsU32 = geom.PositiveDimsU32;
const PreviewSize = termgfx.PreviewSize;
const ProtocolMode = termgfx.ProtocolMode;
const TextureScaleMode = intents.TextureScaleMode;
const ThumbCacheMode = thumbcache.ThumbCacheMode;
const ThumbTier = thumbcache.ThumbTier;
const ThumbWritePolicy = thumbcache.ThumbWritePolicy;
const ZoomPreset = intents.ZoomPreset;
const filter_modes_string = intents.filter_modes_string;
const protocol_modes_string = termgfx.protocol_modes_string;
const scale_modes_string = intents.scale_modes_string;
const thumb_cache_modes_string = thumbcache.thumb_cache_modes_string;
const thumb_tiers_string = thumbcache.thumb_tiers_string;

const tui_slideshow_min_interval_s: f32 = 0.1;
const tui_slideshow_max_interval_s: f32 = 3600.0;

/// Target application scope for a command-line option or help specification.
pub const CliTarget = enum {
    main,
    ipc,
    both,

    /// Returns true if this target applies to the given scope.
    pub fn appliesTo(self: CliTarget, scope: CliTarget) bool {
        if (self == .both or scope == .both) return true;
        return self == scope;
    }
};

/// Process lifecycle command-line option identifiers owned by `config`
/// (not projected from runtime application intents).
pub const ProcessOptionId = enum {
    help,
    ipc,
    socket,
    server,
    idle_timeout,
    spawn,
    headless,
    test_mode,
    profile_startup,
    thumb_cache,
    thumb_size,
    no_thumb_cache,
};

/// Unified command-line option identifier combining process lifecycle flags
/// with startup flags projected from the `intents` capability registry.
pub const OptionId = union(enum) {
    process: ProcessOptionId,
    action: ActionOptionId,
};

/// Declarative process-lifecycle CLI option metadata owned by `config`.
pub const ProcessCliOption = struct {
    id: ProcessOptionId,
    target: CliTarget = .both,
    short: ?[]const u8 = null,
    long: []const u8,
    aliases: []const []const u8 = &.{},
    arg_name: ?[]const u8 = null,
    description: []const u8,
    hidden: bool = false,

    fn toCliOption(comptime self: ProcessCliOption) CliOption {
        return .{
            .id = .{ .process = self.id },
            .target = self.target,
            .short = self.short,
            .long = self.long,
            .aliases = self.aliases,
            .arg_name = self.arg_name,
            .description = self.description,
            .hidden = self.hidden,
        };
    }
};

/// Declarative schema describing a command-line option, its target binary,
/// aliases, placeholder, and help description.
pub const CliOption = struct {
    id: OptionId,
    target: CliTarget = .both,
    short: ?[]const u8 = null,
    long: []const u8,
    aliases: []const []const u8 = &.{},
    arg_name: ?[]const u8 = null,
    description: []const u8,
    hidden: bool = false,

    /// Returns true if the given argument matches this option's short flag,
    /// long flag, or any alias.
    pub fn matches(self: CliOption, arg: []const u8) bool {
        if (self.short) |s| {
            if (std.mem.eql(u8, arg, s)) return true;
        }
        if (std.mem.eql(u8, arg, self.long)) return true;
        for (self.aliases) |alias| {
            if (std.mem.eql(u8, arg, alias)) return true;
        }
        return false;
    }

    /// Returns true if this option requires an argument value.
    pub fn takesValue(self: CliOption) bool {
        return self.arg_name != null;
    }
};

/// Startup process flags that configure runtime initialization (not runtime actions).
pub const process_flags = [_]ProcessCliOption{
    .{
        .id = .help,
        .target = .both,
        .short = "-h",
        .long = "--help",
        .description = "Show this help message and exit",
    },
    .{
        .id = .thumb_cache,
        .target = .main,
        .long = "--thumb-cache",
        .arg_name = "<MODE>",
        .description = "Set XDG thumbnail cache policy (" ++
            thumb_cache_modes_string ++ ")",
    },
    .{
        .id = .thumb_size,
        .target = .main,
        .long = "--thumb-size",
        .arg_name = "<TIER>",
        .description = "Override XDG thumbnail write tier (" ++
            thumb_tiers_string ++ ")",
    },
    .{
        .id = .no_thumb_cache,
        .target = .main,
        .long = "--no-thumb-cache",
        .description = "Disable Freedesktop XDG shared thumbnail cache",
    },
    .{
        .id = .ipc,
        .target = .main,
        .long = "--ipc",
        .aliases = &.{"--enable-ipc"},
        .description = "Enable UNIX Domain Socket IPC server (/tmp/peng-$PID.sock)",
    },
    .{
        .id = .socket,
        .target = .both,
        .short = "-S",
        .long = "--socket",
        .aliases = &.{"--ipc-socket"},
        .arg_name = "<PATH>",
        .description = "Use an explicit UNIX domain socket path",
    },
    .{
        .id = .server,
        .target = .main,
        .long = "--server",
        .aliases = &.{"--daemon"},
        .description = "Run as a resident background server",
    },
    .{
        .id = .idle_timeout,
        .target = .both,
        .long = "--idle-timeout",
        .arg_name = "<DUR>",
        .description = "Auto-shutdown idle --server after duration " ++
            "(e.g. 5m, 300; default: 0=off)",
    },
    .{
        .id = .spawn,
        .target = .ipc,
        .short = "-s",
        .long = "--spawn",
        .aliases = &.{"--autospawn"},
        .description = "Spawn a resident peng --server if not running",
    },
    .{
        .id = .headless,
        .target = .main,
        .long = "--headless",
        .description = "Run offscreen without creating a window (for CI/scripts)",
    },
    .{
        .id = .test_mode,
        .target = .both,
        .long = "--test-mode",
        .description = "Run in deterministic test configuration",
        .hidden = true,
    },
    .{
        .id = .profile_startup,
        .target = .main,
        .long = "--profile-startup",
        .description = "Log cold-start milestone timings in milliseconds",
    },
};

/// Centralized declarative registry of all supported command-line options.
/// Merges process lifecycle flags with capabilities declared in the unified action registry.
pub const options = blk: {
    const act_opts = intents.actions.action_cli_options;
    var list: [process_flags.len + act_opts.len]CliOption = undefined;
    list[0] = process_flags[0].toCliOption(); // -h, --help
    var idx: usize = 1;
    for (act_opts) |opt| {
        list[idx] = .{
            .id = .{ .action = opt.id },
            .target = .main,
            .short = opt.short,
            .long = opt.long,
            .aliases = opt.aliases,
            .arg_name = opt.arg_name,
            .description = opt.description,
        };
        idx += 1;
    }
    for (process_flags[1..]) |opt| {
        list[idx] = opt.toCliOption();
        idx += 1;
    }
    break :blk list;
};

/// Centralized declarative registry of common IPC control commands.
/// Projected directly from the unified action registry.
const ipc_commands = intents.actions.ipc_commands;

/// Finds a registered CliOption matching the provided argument string for a specific target scope.
pub fn findOptionFor(arg: []const u8, scope: CliTarget) ?CliOption {
    for (options) |opt| {
        if (opt.target.appliesTo(scope) and opt.matches(arg)) return opt;
    }
    return null;
}

/// Pads a compile-time string slice with spaces on the right to the specified minimum width.
pub fn padRight(comptime str: []const u8, comptime width: usize) []const u8 {
    var out: []const u8 = str;
    while (out.len < width) {
        out = out ++ " ";
    }
    return out;
}

/// Formats an option's flag presentation (short flag, long flag, aliases, and argument name).
fn formatOptionFlags(comptime opt: CliOption) []const u8 {
    var col: []const u8 = "  ";
    if (opt.short) |s| {
        col = col ++ s ++ ", " ++ opt.long;
    } else {
        col = col ++ opt.long;
    }

    for (opt.aliases) |alias| {
        col = col ++ ", " ++ alias;
    }

    if (opt.arg_name) |arg| {
        col = col ++ " " ++ arg;
    }
    return col;
}

/// Formats the options section for the specified target application.
fn formatOptionsFor(
    comptime target: CliTarget,
    comptime col_width: usize,
) []const u8 {
    var text: []const u8 = "";
    for (options) |opt| {
        if (!opt.target.appliesTo(target) or opt.hidden) continue;
        const flags_str = formatOptionFlags(opt);
        if (flags_str.len < col_width) {
            const col = padRight(flags_str, col_width);
            text = text ++ col ++ opt.description ++ "\n";
        } else {
            text = text ++ flags_str ++ "\n" ++ padRight("", col_width) ++ opt.description ++ "\n";
        }
    }
    return text;
}

/// Formats the IPC command list with aligned descriptions.
fn formatIpcCommands(comptime col_width: usize) []const u8 {
    var text: []const u8 = "";
    for (ipc_commands) |cmd| {
        var col: []const u8 = "  " ++ cmd.name;
        if (cmd.args) |arg| {
            col = col ++ " " ++ arg;
        }
        if (col.len < col_width) {
            text = text ++ padRight(col, col_width) ++ cmd.description ++ "\n";
        } else {
            text = text ++ col ++ "\n" ++ padRight("", col_width) ++ cmd.description ++ "\n";
        }
    }
    return text;
}

/// Specification for generating a standardized, formatted application help message.
pub const HelpSpec = struct {
    title: []const u8,
    usage: []const u8,
    arguments: ?[]const u8 = null,
    target: CliTarget,
    options_col_width: usize = 29,
    extra_sections: ?[]const u8 = null,
};

/// Generates standardized, formatted help text at compile-time from a HelpSpec.
pub fn generateHelp(comptime spec: HelpSpec) []const u8 {
    var text: []const u8 = spec.title ++ "\n\nUsage:\n  " ++ spec.usage ++ "\n\n";

    if (spec.arguments) |args| {
        text = text ++ "Arguments:\n" ++ args ++ "\n\n";
    }

    text = text ++ "Options:\n" ++ formatOptionsFor(spec.target, spec.options_col_width);

    if (spec.extra_sections) |extra| {
        text = text ++ "\n" ++ extra;
    }

    return text;
}

/// Formatted application help text dynamically generated for the primary
/// `peng` viewer at compile-time.
pub const main_help_text: []const u8 = generateHelp(.{
    .title = "Peng — High-Performance GPU-Accelerated Image Viewer",
    .usage = "peng [options] [path]",
    .arguments =
    \\  [path]                     Path to an image file or directory to open.
    \\                             Can also read piped image paths from standard input.
    ,
    .target = .main,
    .options_col_width = 29,
});

/// Formatted help text dynamically generated for the `peng-msg` IPC utility at compile-time.
pub const ipc_help_text: []const u8 = generateHelp(.{
    .title = "Peng IPC Message Client",
    .usage = "peng-msg [options] [socket_path] <command_words...>",
    .target = .ipc,
    .options_col_width = 30,
    .extra_sections = "Common Commands:\n" ++ formatIpcCommands(30),
});

fn printHelpString(io: std.Io, text: []const u8) void {
    var stdout_write_buf: [4 * 1024]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(
        io,
        &stdout_write_buf,
    );
    if (stdout_writer.interface.writeAll(text)) {
        stdout_writer.interface.flush() catch |err| {
            std.log.warn("Failed to flush help text to stdout: {}", .{err});
        };
    } else |_| {
        std.debug.print("{s}", .{text});
    }
}

/// Prints the primary application help text to standard output.
pub fn printHelp(io: std.Io) void {
    printHelpString(io, main_help_text);
}

/// Prints the IPC client help text to standard output.
pub fn printIpcHelp(io: std.Io) void {
    printHelpString(io, ipc_help_text);
}

/// Socket endpoint for a resident `peng --server` instance (always enabled).
pub const ServerSocket = union(enum) {
    default_socket,
    custom_socket: []const u8,

    /// Frees any owned custom socket path.
    pub fn deinit(self: *ServerSocket, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .default_socket => {},
            .custom_socket => |p| gpa.free(p),
        }
        self.* = undefined;
    }
};

/// Idle auto-shutdown policy for a resident `peng --server` instance.
pub const IdleTimeout = union(enum) {
    disabled,
    after_seconds: u64,

    /// Converts a duration in seconds (`0` = disabled) into `IdleTimeout`.
    pub fn fromSeconds(sec: u64) IdleTimeout {
        return if (sec == 0) .disabled else .{ .after_seconds = sec };
    }

    /// Returns the timeout in seconds (`0` when `.disabled`).
    pub fn toSeconds(self: IdleTimeout) u64 {
        return switch (self) {
            .disabled => 0,
            .after_seconds => |sec| sec,
        };
    }

    /// Returns the saturating timeout in milliseconds (`0` when `.disabled`).
    pub fn toMillis(self: IdleTimeout) u64 {
        return switch (self) {
            .disabled => 0,
            .after_seconds => |sec| sec *| 1000,
        };
    }
};

/// IPC and resident-server socket configuration mode for `peng`.
pub const IpcMode = union(enum) {
    disabled,
    pid_socket,
    custom_socket: []const u8,
    server: Server,

    /// Resident `--server` configuration (IPC socket is always active).
    pub const Server = struct {
        socket: ServerSocket = .default_socket,
        idle_timeout: IdleTimeout = .disabled,
    };

    /// Returns `true` when running in resident `--server` mode.
    pub fn isServer(self: IpcMode) bool {
        return switch (self) {
            .server => true,
            .disabled, .pid_socket, .custom_socket => false,
        };
    }

    /// Frees any owned custom socket path string.
    pub fn deinit(self: *IpcMode, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .disabled, .pid_socket => {},
            .custom_socket => |p| gpa.free(p),
            .server => |*srv| srv.socket.deinit(gpa),
        }
        self.* = undefined;
    }
};

/// Parsed command-line arguments for the primary `peng` binary.
pub const ParsedArgs = union(enum) {
    help,
    run: Run,

    /// Validated launch configuration options for a `peng` run.
    pub const Run = struct {
        arg_path: ?[]const u8 = null,
        default_scale: ZoomPreset = .full,
        test_mode: bool = false,
        profile_startup: bool = false,
        headless: bool = false,
        ipc_mode: IpcMode = .disabled,
        enable_blur: bool = true,
        show_title: bool = false,
        windowless: bool = false,
        stack_raw_jpeg: bool = true,
        thumb_cache: ThumbCacheMode = .all,
        thumb_size: ?ThumbTier = null,

        /// Frees allocated memory associated with parsed launch options.
        pub fn deinit(self: *Run, gpa: std.mem.Allocator) void {
            if (self.arg_path) |p| gpa.free(p);
            self.ipc_mode.deinit(gpa);
            self.* = undefined;
        }
    };

    /// Frees allocated memory associated with parsed command-line arguments.
    pub fn deinit(self: *ParsedArgs, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .help => {},
            .run => |*r| r.deinit(gpa),
        }
        self.* = undefined;
    }
};

/// Auto-spawn policy for `peng-msg` when no server is listening.
pub const SpawnMode = union(enum) {
    disabled,
    enabled: Config,

    /// Server launch overrides forwarded when `--spawn` starts `peng --server`.
    pub const Config = struct {
        idle_timeout: ?IdleTimeout = null,
        test_mode: bool = false,
    };
};

/// Parsed command-line arguments for the `peng-msg` IPC client utility.
pub const ParsedIpcArgs = union(enum) {
    help,
    send: Send,

    /// Payload for an IPC command transmission.
    pub const Send = struct {
        socket_path: ?[]u8 = null,
        command: []u8,
        command_args: []const []const u8,
        spawn: SpawnMode = .disabled,

        /// Frees allocated memory for the socket path, command string, and
        /// command argument slices.
        pub fn deinit(self: *Send, gpa: std.mem.Allocator) void {
            if (self.socket_path) |p| gpa.free(p);
            gpa.free(self.command);
            for (self.command_args) |arg| gpa.free(arg);
            gpa.free(self.command_args);
            self.* = undefined;
        }
    };

    /// Frees allocated memory for the socket path and command string.
    pub fn deinit(self: *ParsedIpcArgs, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .help => {},
            .send => |*s| s.deinit(gpa),
        }
        self.* = undefined;
    }
};

/// Iterator wrapper over a slice of argument strings, primarily used for unit testing.
pub const SliceIterator = struct {
    slice: []const []const u8,
    index: usize = 0,

    pub fn next(self: *SliceIterator) ?[]const u8 {
        if (self.index < self.slice.len) {
            const item = self.slice[self.index];
            self.index += 1;
            return item;
        }
        return null;
    }
};

const max_socket_path_len: usize = 104;

fn isValidSocketPath(val: []const u8) bool {
    return val.len > 0 and val.len < max_socket_path_len;
}

fn rejectInlineValue(tok: FlagToken) !void {
    tok.expectNoValue() catch |err| {
        if (!builtin.is_test) {
            std.log.err("Flag {s} does not take a value.", .{tok.name});
        }
        return err;
    };
}

/// Parses a `<W>x<H>` or `<W>X<H>` positive dimension string.
pub fn parsePreviewSize(val: []const u8) ?PositiveDimsU32 {
    return PositiveDimsU32.parseWxH(val, null);
}

/// Parses an idle timeout duration in seconds (`300`, `300s`, `5m`, `1h`, or
/// `0` to disable). Returns `null` on invalid syntax or overflow.
pub fn parseDurationSeconds(val: []const u8) ?u64 {
    if (val.len == 0) return null;
    const last = val[val.len - 1];
    const mult: u64 = switch (last) {
        's', 'S' => 1,
        'm', 'M' => 60,
        'h', 'H' => 3600,
        else => 0,
    };
    const num_str = if (mult > 0) val[0 .. val.len - 1] else val;
    if (num_str.len == 0) return null;
    const base = std.fmt.parseInt(u64, num_str, 10) catch return null;
    const factor: u64 = if (mult > 0) mult else 1;
    const res = @mulWithOverflow(base, factor);
    if (res[1] != 0) return null;
    return res[0];
}

/// Parses flags and arguments from any iterator providing `next() ?[]const u8`.
pub fn parseArgsIterator(args_it: anytype, gpa: std.mem.Allocator) !ParsedArgs {
    var arg_path: ?[]const u8 = null;
    errdefer if (arg_path) |p| gpa.free(p);

    var default_scale: ZoomPreset = .full;
    var test_mode = false;
    var profile_startup = false;
    var headless = false;
    var server_mode = false;
    var idle_timeout: IdleTimeout = .disabled;
    const PendingSocket = union(enum) {
        none,
        pid,
        custom: []const u8,
    };
    var pending_socket: PendingSocket = .none;
    errdefer switch (pending_socket) {
        .none, .pid => {},
        .custom => |p| gpa.free(p),
    };
    var enable_blur = true;
    var show_title = false;
    var windowless = false;
    var stack_raw_jpeg = true;
    var thumb_cache: ThumbCacheMode = .all;
    var thumb_size: ?ThumbTier = null;
    var help = false;

    var end_of_options = false;

    while (args_it.next()) |arg| {
        if (!end_of_options and std.mem.eql(u8, arg, "--")) {
            end_of_options = true;
            continue;
        }
        if (!end_of_options) {
            const tok = FlagToken.split(arg);
            if (findOptionFor(tok.name, .main)) |opt| {
                if (!opt.takesValue()) try rejectInlineValue(tok);
                switch (opt.id) {
                    .process => |pid| switch (pid) {
                        .help => help = true,
                        .test_mode => test_mode = true,
                        .headless => headless = true,
                        .profile_startup => profile_startup = true,
                        .server => server_mode = true,
                        .idle_timeout => {
                            const val = tok.nextValue(args_it) orelse {
                                if (!builtin.is_test) {
                                    std.log.err(
                                        "Missing value for --idle-timeout " ++
                                            "flag.",
                                        .{},
                                    );
                                }
                                return error.MissingFlagValue;
                            };
                            const secs = parseDurationSeconds(val) orelse {
                                if (!builtin.is_test) {
                                    std.log.err(
                                        "Invalid --idle-timeout value: " ++
                                            "{s}. Expected seconds or " ++
                                            "e.g. 5m, 30s, 0.",
                                        .{val},
                                    );
                                }
                                return error.InvalidIdleTimeout;
                            };
                            idle_timeout = IdleTimeout.fromSeconds(secs);
                        },
                        .ipc => switch (pending_socket) {
                            .none => pending_socket = .pid,
                            .pid, .custom => {},
                        },
                        .socket => {
                            const val = tok.nextValue(args_it) orelse {
                                if (!builtin.is_test) {
                                    std.log.err(
                                        "Missing value for --socket flag.",
                                        .{},
                                    );
                                }
                                return error.MissingFlagValue;
                            };
                            if (!isValidSocketPath(val)) {
                                if (!builtin.is_test) {
                                    std.log.err(
                                        "Invalid socket path length: {s}",
                                        .{val},
                                    );
                                }
                                return error.InvalidSocketPath;
                            }
                            const duped = try gpa.dupe(u8, val);
                            switch (pending_socket) {
                                .none, .pid => {},
                                .custom => |old| gpa.free(old),
                            }
                            pending_socket = .{ .custom = duped };
                        },
                        .spawn => unreachable,
                        .no_thumb_cache => thumb_cache = .off,
                        .thumb_cache => {
                            const val = tok.nextValue(args_it) orelse {
                                if (!builtin.is_test) {
                                    std.log.err(
                                        "Missing value for --thumb-cache flag.",
                                        .{},
                                    );
                                }
                                return error.MissingFlagValue;
                            };
                            if (ThumbCacheMode.parse(val)) |mode| {
                                thumb_cache = mode;
                            } else {
                                if (!builtin.is_test) {
                                    std.log.err(
                                        "Unknown thumb-cache mode: {s}. " ++
                                            "Valid: {s}.",
                                        .{ val, thumb_cache_modes_string },
                                    );
                                }
                                return error.InvalidThumbCacheMode;
                            }
                        },
                        .thumb_size => {
                            const val = tok.nextValue(args_it) orelse {
                                if (!builtin.is_test) {
                                    std.log.err(
                                        "Missing value for --thumb-size flag.",
                                        .{},
                                    );
                                }
                                return error.MissingFlagValue;
                            };
                            if (ThumbTier.parse(val)) |tier| {
                                thumb_size = tier;
                            } else {
                                if (!builtin.is_test) {
                                    std.log.err(
                                        "Unknown thumb-size tier: {s}. " ++
                                            "Valid: {s}.",
                                        .{ val, thumb_tiers_string },
                                    );
                                }
                                return error.InvalidThumbSize;
                            }
                        },
                    },
                    .action => |aid| switch (aid) {
                        .blur => enable_blur = true,
                        .no_blur => enable_blur = false,
                        .title => show_title = true,
                        .windowless => windowless = true,
                        .stack_raw_jpeg => stack_raw_jpeg = true,
                        .no_stack_raw_jpeg => stack_raw_jpeg = false,
                        .scale => {
                            const val = tok.nextValue(args_it) orelse {
                                if (!builtin.is_test) {
                                    std.log.err(
                                        "Missing value for --scale flag.",
                                        .{},
                                    );
                                }
                                return error.MissingFlagValue;
                            };
                            if (ZoomPreset.parse(val)) |mode| {
                                default_scale = mode;
                            } else {
                                if (!builtin.is_test) {
                                    std.log.err(
                                        "Unknown scale mode: {s}. Valid: {s}.",
                                        .{ val, intents.scale_modes_string },
                                    );
                                }
                                return error.InvalidScaleMode;
                            }
                        },
                    },
                }
                continue;
            } else if (FlagToken.isFlag(arg)) {
                if (!builtin.is_test) {
                    std.log.err(
                        "Unknown flag: {s}. Use --help for usage information.",
                        .{arg},
                    );
                }
                return error.UnknownFlag;
            }
        }
        // Treat non-flag arguments (or arguments after `--`) as path
        if (arg_path == null) {
            arg_path = try gpa.dupe(u8, arg);
        }
    }

    if (help) {
        if (arg_path) |p| gpa.free(p);
        switch (pending_socket) {
            .none, .pid => {},
            .custom => |p| gpa.free(p),
        }
        return .help;
    }

    const ipc_mode: IpcMode = if (server_mode)
        .{
            .server = .{
                .socket = switch (pending_socket) {
                    .custom => |p| .{ .custom_socket = p },
                    .none, .pid => .default_socket,
                },
                .idle_timeout = idle_timeout,
            },
        }
    else switch (pending_socket) {
        .none => .disabled,
        .pid => .pid_socket,
        .custom => |p| .{ .custom_socket = p },
    };

    return .{
        .run = .{
            .arg_path = arg_path,
            .default_scale = default_scale,
            .test_mode = test_mode,
            .profile_startup = profile_startup,
            .headless = headless,
            .ipc_mode = ipc_mode,
            .enable_blur = enable_blur,
            .show_title = show_title,
            .windowless = windowless,
            .stack_raw_jpeg = stack_raw_jpeg,
            .thumb_cache = thumb_cache,
            .thumb_size = thumb_size,
        },
    };
}

/// Parses command-line flags and positional target paths from the process invocation.
pub fn parseCommandLineArgs(init: std.process.Init, gpa: std.mem.Allocator) !ParsedArgs {
    var args_it = try std.process.Args.Iterator.initAllocator(init.minimal.args, gpa);
    defer args_it.deinit();

    // Skip binary name
    _ = args_it.next();

    return parseArgsIterator(&args_it, gpa);
}

/// Returns `true` if `arg` looks like a Unix socket path (contains a path
/// separator `/` or `\` or ends with `.sock`) rather than an IPC command verb.
pub fn looksLikeSocketPath(arg: []const u8) bool {
    return std.mem.findAny(u8, arg, "/\\") != null or
        std.mem.endsWith(u8, arg, ".sock");
}

/// Parses `peng-msg` CLI options, optional socket path, and IPC command words
/// from any iterator providing `next() ?[]const u8`.
pub fn parseIpcArgsIterator(
    args_it: anytype,
    gpa: std.mem.Allocator,
) !ParsedIpcArgs {
    var socket_path: ?[]u8 = null;
    errdefer if (socket_path) |p| gpa.free(p);

    var command_buf: std.ArrayList(u8) = .empty;
    defer command_buf.deinit(gpa);

    var command_args: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (command_args.items) |item| gpa.free(item);
        command_args.deinit(gpa);
    }

    var spawn = false;
    var spawn_idle_timeout: ?IdleTimeout = null;
    var spawn_test_mode = false;
    var help = false;
    var end_of_options = false;
    var in_command = false;

    while (args_it.next()) |arg| {
        if (!in_command and !end_of_options and std.mem.eql(u8, arg, "--")) {
            end_of_options = true;
            continue;
        }
        if (!in_command and !end_of_options) {
            const tok = FlagToken.split(arg);
            if (findOptionFor(tok.name, .ipc)) |opt| {
                if (!opt.takesValue()) try rejectInlineValue(tok);
                switch (opt.id) {
                    .process => |pid| switch (pid) {
                        .help => help = true,
                        .spawn => spawn = true,
                        .idle_timeout => {
                            const val = tok.nextValue(args_it) orelse {
                                if (!builtin.is_test) {
                                    std.log.err(
                                        "Missing value for --idle-timeout " ++
                                            "flag.",
                                        .{},
                                    );
                                }
                                return error.MissingFlagValue;
                            };
                            const secs = parseDurationSeconds(val) orelse {
                                if (!builtin.is_test) {
                                    std.log.err(
                                        "Invalid --idle-timeout value: " ++
                                            "{s}. Expected seconds or " ++
                                            "e.g. 5m, 30s, 0.",
                                        .{val},
                                    );
                                }
                                return error.InvalidIdleTimeout;
                            };
                            spawn_idle_timeout = IdleTimeout.fromSeconds(secs);
                        },
                        .test_mode => spawn_test_mode = true,
                        .socket => {
                            const val = tok.nextValue(args_it) orelse {
                                if (!builtin.is_test) {
                                    std.log.err(
                                        "Missing value for --socket flag.",
                                        .{},
                                    );
                                }
                                return error.MissingFlagValue;
                            };
                            if (!isValidSocketPath(val)) {
                                if (!builtin.is_test) {
                                    std.log.err(
                                        "Invalid socket path length: {s}",
                                        .{val},
                                    );
                                }
                                return error.InvalidSocketPath;
                            }
                            const duped = try gpa.dupe(u8, val);
                            if (socket_path) |old| gpa.free(old);
                            socket_path = duped;
                        },
                        .ipc,
                        .server,
                        .headless,
                        .profile_startup,
                        .thumb_cache,
                        .thumb_size,
                        .no_thumb_cache,
                        => unreachable,
                    },
                    .action => unreachable,
                }
                continue;
            } else if (FlagToken.isFlag(arg)) {
                if (!builtin.is_test) {
                    std.log.err(
                        "Unknown flag: {s}. Use --help for usage information.",
                        .{arg},
                    );
                }
                return error.UnknownFlag;
            }
        }

        if (!in_command and socket_path == null and looksLikeSocketPath(arg)) {
            if (!isValidSocketPath(arg)) {
                if (!builtin.is_test) {
                    std.log.err("Invalid socket path length: {s}", .{arg});
                }
                return error.InvalidSocketPath;
            }
            socket_path = try gpa.dupe(u8, arg);
            continue;
        }

        in_command = true;
        if (command_buf.items.len > 0) {
            try command_buf.append(gpa, ' ');
        }
        try command_buf.appendSlice(gpa, arg);

        const duped_arg = try gpa.dupe(u8, arg);
        errdefer gpa.free(duped_arg);
        try command_args.append(gpa, duped_arg);
    }

    if (help) {
        if (socket_path) |p| gpa.free(p);
        for (command_args.items) |item| gpa.free(item);
        command_args.deinit(gpa);
        return .help;
    }

    if (command_args.items.len == 0 or command_buf.items.len == 0) {
        return error.MissingCommand;
    }
    try command_buf.append(gpa, '\n');

    const owned_command = try command_buf.toOwnedSlice(gpa);
    errdefer gpa.free(owned_command);
    const owned_args = try command_args.toOwnedSlice(gpa);

    return .{
        .send = .{
            .socket_path = socket_path,
            .command = owned_command,
            .command_args = owned_args,
            .spawn = if (spawn)
                .{
                    .enabled = .{
                        .idle_timeout = spawn_idle_timeout,
                        .test_mode = spawn_test_mode,
                    },
                }
            else
                .disabled,
        },
    };
}

/// Parses `peng-msg` command-line flags, optional socket path, and IPC command
/// words.
pub fn parseIpcCommandLineArgs(
    init: std.process.Init,
    gpa: std.mem.Allocator,
) !ParsedIpcArgs {
    var args_it = try std.process.Args.Iterator.initAllocator(
        init.minimal.args,
        gpa,
    );
    defer args_it.deinit();

    // Skip binary name
    _ = args_it.next();

    return parseIpcArgsIterator(&args_it, gpa);
}

/// Destination mode for `peng-preview`: write directly to a file or render to
/// stdout using a terminal graphics protocol.
pub const PreviewDestination = union(enum) {
    output_file: []u8,
    terminal: Terminal,

    /// Terminal rendering options when writing previews to stdout.
    pub const Terminal = struct {
        protocol: ProtocolMode = .auto,
        clear_first: bool = false,
    };

    /// Releases owned output path memory when targeting `.output_file`.
    pub fn deinit(self: *PreviewDestination, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .output_file => |p| gpa.free(p),
            .terminal => {},
        }
        self.* = undefined;
    }
};

/// Parsed command-line arguments for the `peng-preview` standalone utility.
pub const PreviewArgs = union(enum) {
    help,
    run: Run,

    /// Validated execution options for a `peng-preview` invocation.
    pub const Run = struct {
        path: []u8,
        size: PreviewSize = .default,
        thumb_cache: ThumbCacheMode = .all,
        destination: PreviewDestination = .{ .terminal = .{} },

        /// Releases owned path memory.
        pub fn deinit(self: *Run, gpa: std.mem.Allocator) void {
            gpa.free(self.path);
            self.destination.deinit(gpa);
            self.* = undefined;
        }
    };

    /// Releases owned path memory.
    pub fn deinit(self: *PreviewArgs, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .help => {},
            .run => |*r| r.deinit(gpa),
        }
        self.* = undefined;
    }
};

/// Prints `peng-preview` usage information to standard output.
pub fn printPreviewHelp(
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
) void {
    var buf: [2048]u8 = undefined;
    var w = std.Io.File.stdout().writerStreaming(io, &buf);
    w.interface.print(
        "Usage: peng-preview [OPTIONS] [W H] <PATH>\n\n" ++
            "Render a terminal image preview (Kitty, Sixel, or iTerm2) " ++
            "or write a JPEG/PNG preview file with -o/--output.\n\n" ++
            "Options:\n" ++
            "  -h, --help                Show this help message and exit\n" ++
            "  -c, --clear               " ++
            "Clear prior terminal graphics first (Kitty)\n" ++
            "  -o, --output <PATH>       " ++
            "Write encoded JPEG/PNG preview to file instead of stdout\n" ++
            "      --protocol <MODE>     Terminal graphics protocol (" ++
            "{s}; default: auto)\n" ++
            "      --size <WxH>          " ++
            "Maximum pixel dimensions (default: 800x600)\n" ++
            "      --cells <COLSxROWS>   " ++
            "Target cell grid (auto-computes --size via TIOCGWINSZ)\n" ++
            "      --thumb-cache <MODE>  XDG thumbnail cache policy (" ++
            thumb_cache_modes_string ++ ")\n" ++
            "      --no-thumb-cache      Disable XDG shared thumbnail cache\n",
        .{termgfx.protocolModesString(environ_map)},
    ) catch |err| {
        std.log.warn("Failed to write preview usage: {}", .{err});
    };
    w.interface.flush() catch |err| {
        std.log.warn("Failed to flush preview usage: {}", .{err});
    };
}

fn parsePreviewArgsIterator(
    args_it: anytype,
    gpa: std.mem.Allocator,
) !PreviewArgs {
    var clear_first = false;
    var output_path: ?[]u8 = null;
    errdefer if (output_path) |p| gpa.free(p);
    var size: PreviewSize = .default;
    var protocol: ProtocolMode = .auto;
    var thumb_cache: ThumbCacheMode = .all;
    var help = false;
    var end_of_options = false;

    var positional: std.ArrayList([]const u8) = .empty;
    defer positional.deinit(gpa);

    while (args_it.next()) |arg| {
        if (!end_of_options and std.mem.eql(u8, arg, "--")) {
            end_of_options = true;
            continue;
        }
        if (!end_of_options and FlagToken.isFlag(arg)) {
            const tok = FlagToken.split(arg);
            if (tok.is("-h") or tok.is("--help")) {
                try rejectInlineValue(tok);
                help = true;
            } else if (tok.is("-c") or tok.is("--clear")) {
                try rejectInlineValue(tok);
                clear_first = true;
            } else if (tok.is("-o") or tok.is("--output")) {
                const val = tok.nextValue(args_it) orelse {
                    if (!builtin.is_test) {
                        std.log.err("Missing value for --output flag.", .{});
                    }
                    return error.MissingFlagValue;
                };
                if (val.len == 0) {
                    if (!builtin.is_test) {
                        std.log.err("Empty value for --output flag.", .{});
                    }
                    return error.InvalidOutputPath;
                }
                const duped = try gpa.dupe(u8, val);
                if (output_path) |old| gpa.free(old);
                output_path = duped;
            } else if (tok.is("--no-thumb-cache")) {
                try rejectInlineValue(tok);
                thumb_cache = .off;
            } else if (tok.is("--protocol")) {
                const val = tok.nextValue(args_it) orelse {
                    if (!builtin.is_test) {
                        std.log.err("Missing value for --protocol flag.", .{});
                    }
                    return error.MissingFlagValue;
                };
                protocol = ProtocolMode.parse(val) orelse {
                    if (!builtin.is_test) {
                        std.log.err(
                            "Unknown protocol: {s}. Valid: {s}.",
                            .{ val, protocol_modes_string },
                        );
                    }
                    return error.InvalidProtocol;
                };
            } else if (tok.is("--cells")) {
                const val = tok.nextValue(args_it) orelse {
                    if (!builtin.is_test) {
                        std.log.err("Missing value for --cells flag.", .{});
                    }
                    return error.MissingFlagValue;
                };
                const dims = parsePreviewSize(val) orelse {
                    if (!builtin.is_test) {
                        std.log.err(
                            "Invalid --cells value: {s}. Expected COLSxROWS.",
                            .{val},
                        );
                    }
                    return error.InvalidPreviewSize;
                };
                size = size.withCells(.{ .cols = dims.w, .rows = dims.h });
            } else if (tok.is("--size")) {
                const val = tok.nextValue(args_it) orelse {
                    if (!builtin.is_test) {
                        std.log.err("Missing value for --size flag.", .{});
                    }
                    return error.MissingFlagValue;
                };
                const dims = parsePreviewSize(val) orelse {
                    if (!builtin.is_test) {
                        std.log.err(
                            "Invalid --size value: {s}. Expected WxH.",
                            .{val},
                        );
                    }
                    return error.InvalidPreviewSize;
                };
                size = size.withPixels(dims);
            } else if (tok.is("--thumb-cache")) {
                const val = tok.nextValue(args_it) orelse {
                    if (!builtin.is_test) {
                        std.log.err(
                            "Missing value for --thumb-cache flag.",
                            .{},
                        );
                    }
                    return error.MissingFlagValue;
                };
                thumb_cache = ThumbCacheMode.parse(val) orelse {
                    if (!builtin.is_test) {
                        std.log.err(
                            "Unknown thumb-cache mode: {s}. Valid: {s}.",
                            .{ val, thumb_cache_modes_string },
                        );
                    }
                    return error.InvalidThumbCacheMode;
                };
            } else {
                if (!builtin.is_test) {
                    std.log.err(
                        "Unknown flag: {s}. Use --help for usage.",
                        .{arg},
                    );
                }
                return error.UnknownFlag;
            }
            continue;
        }
        try positional.append(gpa, arg);
    }

    if (help) {
        if (output_path) |p| gpa.free(p);
        return .help;
    }

    var path_slice: ?[]const u8 = null;
    if (positional.items.len == 1) {
        path_slice = positional.items[0];
    } else if (positional.items.len == 3 and !size.hasExplicitPixels()) {
        const w = std.fmt.parseInt(u32, positional.items[0], 10) catch {
            if (!builtin.is_test) {
                std.log.err("Invalid width: {s}", .{positional.items[0]});
            }
            return error.InvalidPreviewSize;
        };
        const h = std.fmt.parseInt(u32, positional.items[1], 10) catch {
            if (!builtin.is_test) {
                std.log.err("Invalid height: {s}", .{positional.items[1]});
            }
            return error.InvalidPreviewSize;
        };
        if (w == 0 or h == 0) {
            if (!builtin.is_test) {
                std.log.err("Preview dimensions must be positive.", .{});
            }
            return error.InvalidPreviewSize;
        }
        size = size.withPixels(.{ .w = w, .h = h });
        path_slice = positional.items[2];
    } else if (positional.items.len > 1) {
        if (!builtin.is_test) {
            std.log.err("Too many positional arguments. Use --help.", .{});
        }
        return error.TooManyArguments;
    }

    const raw_path = path_slice orelse {
        if (!builtin.is_test) {
            std.log.err("Missing image path. Use --help for usage.", .{});
        }
        return error.MissingImagePath;
    };
    const owned_path = try gpa.dupe(u8, raw_path);
    const destination: PreviewDestination = if (output_path) |out_p|
        .{ .output_file = out_p }
    else
        .{
            .terminal = .{
                .protocol = protocol,
                .clear_first = clear_first,
            },
        };

    return .{
        .run = .{
            .path = owned_path,
            .size = size,
            .thumb_cache = thumb_cache,
            .destination = destination,
        },
    };
}

/// Parses `peng-preview` command-line flags and target path.
pub fn parsePreviewArgs(
    init: std.process.Init,
    gpa: std.mem.Allocator,
) !PreviewArgs {
    var args_it = try std.process.Args.Iterator.initAllocator(
        init.minimal.args,
        gpa,
    );
    defer args_it.deinit();
    _ = args_it.next();
    return parsePreviewArgsIterator(&args_it, gpa);
}

/// Writable Freedesktop thumbnail policy accepted by `peng-precache`.
pub const PrecacheWritePolicy = enum {
    all_missing,
    missing_embedded_only,

    /// Converts this writable policy into the general `ThumbWritePolicy`.
    pub fn toThumbWritePolicy(self: PrecacheWritePolicy) ThumbWritePolicy {
        return switch (self) {
            .all_missing => .all_missing,
            .missing_embedded_only => .missing_embedded_only,
        };
    }
};

/// Parsed command-line arguments for the `peng-precache` standalone utility.
pub const PrecacheArgs = union(enum) {
    help,
    run: Run,

    /// Validated execution options for a `peng-precache` run.
    pub const Run = struct {
        path: ?[]u8 = null,
        recursive: bool = false,
        write_policy: PrecacheWritePolicy = .all_missing,
        thumb_size: ?ThumbTier = null,

        /// Releases owned path memory.
        pub fn deinit(self: *Run, gpa: std.mem.Allocator) void {
            if (self.path) |p| gpa.free(p);
            self.* = undefined;
        }
    };

    /// Releases owned path memory.
    pub fn deinit(self: *PrecacheArgs, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .help => {},
            .run => |*r| r.deinit(gpa),
        }
        self.* = undefined;
    }
};

/// Prints `peng-precache` usage information to standard output.
pub fn printPrecacheHelp(io: std.Io) void {
    printHelpString(
        io,
        "Usage: peng-precache [OPTIONS] [PATH]\n\n" ++
            "Pre-generate Freedesktop shared thumbnails in parallel " ++
            "(default PATH: '.').\n\n" ++
            "Options:\n" ++
            "  -h, --help                Show this help message and exit\n" ++
            "  -r, -R, --recursive       Recursively scan subdirectories\n" ++
            "      --thumb-cache <MODE>  " ++
            "XDG thumbnail write policy (all, missing)\n" ++
            "      --thumb-size <TIER>   Override XDG thumbnail write tier (" ++
            thumb_tiers_string ++ ")\n",
    );
}

fn parsePrecacheArgsIterator(
    args_it: anytype,
    gpa: std.mem.Allocator,
) !PrecacheArgs {
    var path: ?[]u8 = null;
    errdefer if (path) |p| gpa.free(p);
    var recursive = false;
    var write_policy: PrecacheWritePolicy = .all_missing;
    var thumb_size: ?ThumbTier = null;
    var help = false;
    var end_of_options = false;

    while (args_it.next()) |arg| {
        if (!end_of_options and std.mem.eql(u8, arg, "--")) {
            end_of_options = true;
            continue;
        }
        if (!end_of_options and FlagToken.isFlag(arg)) {
            const tok = FlagToken.split(arg);
            if (tok.is("-h") or tok.is("--help")) {
                try rejectInlineValue(tok);
                help = true;
            } else if (tok.is("-r") or
                tok.is("-R") or
                tok.is("--recursive"))
            {
                try rejectInlineValue(tok);
                recursive = true;
            } else if (tok.is("--thumb-cache")) {
                const val = tok.nextValue(args_it) orelse {
                    if (!builtin.is_test) {
                        std.log.err(
                            "Missing value for --thumb-cache flag.",
                            .{},
                        );
                    }
                    return error.MissingFlagValue;
                };
                const mode = ThumbCacheMode.parse(val) orelse {
                    if (!builtin.is_test) {
                        std.log.err(
                            "Unknown thumb-cache mode: {s}. " ++
                                "Valid: all, missing.",
                            .{val},
                        );
                    }
                    return error.InvalidThumbCacheMode;
                };
                switch (mode) {
                    .all => write_policy = .all_missing,
                    .missing => write_policy = .missing_embedded_only,
                    .read_only, .off => {
                        if (!builtin.is_test) {
                            std.log.err(
                                "Invalid --thumb-cache mode for " ++
                                    "peng-precache: {s}. Valid: all, missing.",
                                .{val},
                            );
                        }
                        return error.InvalidThumbCacheMode;
                    },
                }
            } else if (tok.is("--thumb-size")) {
                const val = tok.nextValue(args_it) orelse {
                    if (!builtin.is_test) {
                        std.log.err(
                            "Missing value for --thumb-size flag.",
                            .{},
                        );
                    }
                    return error.MissingFlagValue;
                };
                thumb_size = ThumbTier.parse(val) orelse {
                    if (!builtin.is_test) {
                        std.log.err(
                            "Unknown thumb-size tier: {s}. Valid: {s}.",
                            .{ val, thumb_tiers_string },
                        );
                    }
                    return error.InvalidThumbSize;
                };
            } else {
                if (!builtin.is_test) {
                    std.log.err(
                        "Unknown flag: {s}. Use --help for usage.",
                        .{arg},
                    );
                }
                return error.UnknownFlag;
            }
            continue;
        }
        if (path != null) {
            if (!builtin.is_test) {
                std.log.err("Too many positional arguments. Use --help.", .{});
            }
            return error.TooManyArguments;
        }
        path = try gpa.dupe(u8, arg);
    }

    if (help) {
        if (path) |p| gpa.free(p);
        return .help;
    }

    return .{
        .run = .{
            .path = path,
            .recursive = recursive,
            .write_policy = write_policy,
            .thumb_size = thumb_size,
        },
    };
}

/// Parses `peng-precache` command-line flags and optional target path.
pub fn parsePrecacheArgs(
    init: std.process.Init,
    gpa: std.mem.Allocator,
) !PrecacheArgs {
    var args_it = try std.process.Args.Iterator.initAllocator(
        init.minimal.args,
        gpa,
    );
    defer args_it.deinit();
    _ = args_it.next();
    return parsePrecacheArgsIterator(&args_it, gpa);
}

test "CliTarget appliesTo works correctly" {
    const testing = std.testing;
    try testing.expect(CliTarget.both.appliesTo(.main));
    try testing.expect(CliTarget.both.appliesTo(.ipc));
    try testing.expect(CliTarget.both.appliesTo(.both));

    try testing.expect(CliTarget.main.appliesTo(.main));
    try testing.expect(!CliTarget.main.appliesTo(.ipc));
    try testing.expect(CliTarget.main.appliesTo(.both));

    try testing.expect(!CliTarget.ipc.appliesTo(.main));
    try testing.expect(CliTarget.ipc.appliesTo(.ipc));
    try testing.expect(CliTarget.ipc.appliesTo(.both));
}

test "scale_modes_string and filter_modes_string contain enum variants" {
    const testing = std.testing;
    const scale_str = intents.scale_modes_string;
    const filter_str = intents.filter_modes_string;
    try testing.expect(std.mem.find(u8, scale_str, "full") != null);
    try testing.expect(std.mem.find(u8, scale_str, "fit_width") != null);
    try testing.expect(std.mem.find(u8, filter_str, "mitchell") != null);
    try testing.expect(std.mem.find(u8, filter_str, "lanczos3") != null);
    try testing.expect(std.mem.find(u8, filter_str, "fsr") != null);
    try testing.expect(std.mem.find(u8, filter_str, "tiny_cnn") != null);
}

test "help_text and ipc_help_text contain visible options only" {
    const testing = std.testing;
    for (options) |opt| {
        if (opt.target.appliesTo(.main)) {
            const has_long = std.mem.find(u8, main_help_text, opt.long) != null;
            try testing.expectEqual(!opt.hidden, has_long);
            if (opt.short) |s| {
                const has_short = std.mem.find(u8, main_help_text, s) != null;
                try testing.expectEqual(!opt.hidden, has_short);
            }
        }
        if (opt.target.appliesTo(.ipc)) {
            const has_long = std.mem.find(u8, ipc_help_text, opt.long) != null;
            try testing.expectEqual(!opt.hidden, has_long);
            if (opt.short) |s| {
                const has_short = std.mem.find(u8, ipc_help_text, s) != null;
                try testing.expectEqual(!opt.hidden, has_short);
            }
        }
    }

    for (ipc_commands) |cmd| {
        try testing.expect(std.mem.find(u8, ipc_help_text, cmd.name) != null);
    }
}

test "findOptionFor respects target filtering" {
    const testing = std.testing;

    // Every ProcessOptionId tag appears exactly once in process_flags.
    try testing.expectEqual(
        std.meta.tags(ProcessOptionId).len,
        process_flags.len,
    );
    for (process_flags, 0..) |o1, i| {
        for (process_flags[i + 1 ..]) |o2| {
            try testing.expect(o1.id != o2.id);
            try testing.expect(!std.mem.eql(u8, o1.long, o2.long));
        }
    }

    try testing.expectEqual(
        OptionId{ .process = .help },
        findOptionFor("-h", .main).?.id,
    );
    try testing.expectEqual(
        OptionId{ .process = .help },
        findOptionFor("-h", .ipc).?.id,
    );

    try testing.expectEqual(
        OptionId{ .action = .scale },
        findOptionFor("--scale", .main).?.id,
    );
    try testing.expect(findOptionFor("--scale", .ipc) == null);

    try testing.expectEqual(
        OptionId{ .process = .ipc },
        findOptionFor("--ipc", .main).?.id,
    );
    try testing.expect(findOptionFor("--ipc", .ipc) == null);

    try testing.expect(findOptionFor("--unknown", .main) == null);
    try testing.expect(findOptionFor("photo.jpg", .main) == null);
}

test "parseArgsIterator handles help flags" {
    const testing = std.testing;

    {
        var it: SliceIterator = .{ .slice = &[_][]const u8{"--help"} };
        var parsed = try parseArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqual(ParsedArgs.help, parsed);
    }

    {
        var it: SliceIterator = .{ .slice = &[_][]const u8{"-h"} };
        var parsed = try parseArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqual(ParsedArgs.help, parsed);
    }

    // Early --help frees already-parsed path and socket allocations cleanly.
    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{
                "--socket=/tmp/early.sock",
                "--scale",
                "crop",
                "some_photo.jpg",
                "-h",
            },
        };
        var parsed = try parseArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqual(ParsedArgs.help, parsed);
    }

    {
        var it: SliceIterator = .{ .slice = &[_][]const u8{"some_photo.jpg"} };
        var parsed = try parseArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqualStrings(
            "some_photo.jpg",
            parsed.run.arg_path.?,
        );
    }
}

test "parseArgsIterator handles blur and other flags" {
    const testing = std.testing;

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{
                "--no-blur",
                "--ipc",
                "--headless",
                "--test-mode",
                "--title",
            },
        };
        var parsed = try parseArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        const run = parsed.run;
        try testing.expect(!run.enable_blur);
        try testing.expectEqual(IpcMode.pid_socket, run.ipc_mode);
        try testing.expect(run.headless);
        try testing.expect(run.test_mode);
        try testing.expect(run.show_title);
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{
                "--disable-blur",
                "--enable-ipc",
                "--title-overlay",
            },
        };
        var parsed = try parseArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        const run = parsed.run;
        try testing.expect(!run.enable_blur);
        try testing.expectEqual(IpcMode.pid_socket, run.ipc_mode);
        try testing.expect(run.show_title);
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "--socket", "/tmp/peng.sock", "--ipc" },
        };
        var parsed = try parseArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        const run = parsed.run;
        try testing.expectEqualStrings(
            "/tmp/peng.sock",
            run.ipc_mode.custom_socket,
        );
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "-S", "/tmp/custom.sock" },
        };
        var parsed = try parseArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqualStrings(
            "/tmp/custom.sock",
            parsed.run.ipc_mode.custom_socket,
        );
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{"--socket"},
        };
        try testing.expectError(
            error.MissingFlagValue,
            parseArgsIterator(&it, testing.allocator),
        );
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "--socket", "" },
        };
        try testing.expectError(
            error.InvalidSocketPath,
            parseArgsIterator(&it, testing.allocator),
        );
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "--enable-blur", "--blur" },
        };
        var parsed = try parseArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expect(parsed.run.enable_blur);
        try testing.expect(!parsed.run.show_title);
    }
}

test "parseArgsIterator handles windowless flags" {
    const testing = std.testing;

    // Test -W short flag
    {
        var it: SliceIterator = .{ .slice = &[_][]const u8{"-W"} };
        var parsed = try parseArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expect(parsed.run.windowless);
    }

    // Test --windowless long flag
    {
        var it: SliceIterator = .{ .slice = &[_][]const u8{"--windowless"} };
        var parsed = try parseArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expect(parsed.run.windowless);
    }

    // Test --borderless alias
    {
        var it: SliceIterator = .{ .slice = &[_][]const u8{"--borderless"} };
        var parsed = try parseArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expect(parsed.run.windowless);
    }

    // Test --undecorated alias
    {
        var it: SliceIterator = .{ .slice = &[_][]const u8{"--undecorated"} };
        var parsed = try parseArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expect(parsed.run.windowless);
    }
}

test "parseArgsIterator rejects unknown flags and honors -- separator" {
    const testing = std.testing;

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "photo.jpg", "--unknown-flag" },
        };
        try testing.expectError(
            error.UnknownFlag,
            parseArgsIterator(&it, testing.allocator),
        );
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{"--update-baselines"},
        };
        try testing.expectError(
            error.UnknownFlag,
            parseArgsIterator(&it, testing.allocator),
        );
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{"--scale"},
        };
        try testing.expectError(
            error.MissingFlagValue,
            parseArgsIterator(&it, testing.allocator),
        );
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "--scale", "bogus" },
        };
        try testing.expectError(
            error.InvalidScaleMode,
            parseArgsIterator(&it, testing.allocator),
        );
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "--", "-dash-file.jpg" },
        };
        var parsed = try parseArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqualStrings(
            "-dash-file.jpg",
            parsed.run.arg_path.?,
        );
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "--scale", "width" },
        };
        var parsed = try parseArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqual(
            ZoomPreset.fit_width,
            parsed.run.default_scale,
        );
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "--scale", "height" },
        };
        var parsed = try parseArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqual(
            ZoomPreset.fit_height,
            parsed.run.default_scale,
        );
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "--thumb-cache", "missing" },
        };
        var parsed = try parseArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqual(ThumbCacheMode.missing, parsed.run.thumb_cache);
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "--thumb-cache", "read-only" },
        };
        var parsed = try parseArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqual(
            ThumbCacheMode.read_only,
            parsed.run.thumb_cache,
        );
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{"--no-thumb-cache"},
        };
        var parsed = try parseArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqual(ThumbCacheMode.off, parsed.run.thumb_cache);
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{"--thumb-cache"},
        };
        try testing.expectError(
            error.MissingFlagValue,
            parseArgsIterator(&it, testing.allocator),
        );
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "--thumb-cache", "invalid" },
        };
        try testing.expectError(
            error.InvalidThumbCacheMode,
            parseArgsIterator(&it, testing.allocator),
        );
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "--thumb-size", "normal" },
        };
        var parsed = try parseArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqual(ThumbTier.normal, parsed.run.thumb_size.?);
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "--thumb-size", "x-large" },
        };
        var parsed = try parseArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqual(ThumbTier.x_large, parsed.run.thumb_size.?);
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{"--thumb-size"},
        };
        try testing.expectError(
            error.MissingFlagValue,
            parseArgsIterator(&it, testing.allocator),
        );
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "--thumb-size", "invalid" },
        };
        try testing.expectError(
            error.InvalidThumbSize,
            parseArgsIterator(&it, testing.allocator),
        );
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{"--server"},
        };
        var parsed = try parseArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expect(parsed.run.ipc_mode.isServer());
        try testing.expectEqual(
            ServerSocket.default_socket,
            parsed.run.ipc_mode.server.socket,
        );
        try testing.expectEqual(
            IdleTimeout.disabled,
            parsed.run.ipc_mode.server.idle_timeout,
        );
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "--server", "-S", "/tmp/srv.sock" },
        };
        var parsed = try parseArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expect(parsed.run.ipc_mode.isServer());
        try testing.expectEqualStrings(
            "/tmp/srv.sock",
            parsed.run.ipc_mode.server.socket.custom_socket,
        );
    }
}

test "parsePreviewArgsIterator supports positional W H and --size WxH" {
    const testing = std.testing;

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "-c", "640", "480", "photo.jpg" },
        };
        var parsed = try parsePreviewArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expect(parsed.run.destination.terminal.clear_first);
        try testing.expectEqual(
            PreviewSize{ .pixels = .{ .w = 640, .h = 480 } },
            parsed.run.size,
        );
        try testing.expectEqualStrings("photo.jpg", parsed.run.path);
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{
                "--clear",
                "--size",
                "1024x768",
                "--no-thumb-cache",
                "photo.RAF",
            },
        };
        var parsed = try parsePreviewArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expect(parsed.run.destination.terminal.clear_first);
        try testing.expectEqual(
            PreviewSize{ .pixels = .{ .w = 1024, .h = 768 } },
            parsed.run.size,
        );
        try testing.expectEqual(ThumbCacheMode.off, parsed.run.thumb_cache);
        try testing.expectEqualStrings("photo.RAF", parsed.run.path);
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "--size", "0x600", "a.jpg" },
        };
        try testing.expectError(
            error.InvalidPreviewSize,
            parsePreviewArgsIterator(&it, testing.allocator),
        );
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{
                "--size",
                "800x600",
                "640",
                "480",
                "a.jpg",
            },
        };
        try testing.expectError(
            error.TooManyArguments,
            parsePreviewArgsIterator(&it, testing.allocator),
        );
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "640", "a.jpg" },
        };
        try testing.expectError(
            error.TooManyArguments,
            parsePreviewArgsIterator(&it, testing.allocator),
        );
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{"--clear"},
        };
        try testing.expectError(
            error.MissingImagePath,
            parsePreviewArgsIterator(&it, testing.allocator),
        );
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "--", "-dash.jpg" },
        };
        var parsed = try parsePreviewArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqualStrings("-dash.jpg", parsed.run.path);
    }
}

test "parsePrecacheArgsIterator parses flags and optional path" {
    const testing = std.testing;

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{
                "-r",
                "--thumb-cache",
                "missing",
                "--thumb-size",
                "x-large",
                "photos",
            },
        };
        var parsed = try parsePrecacheArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expect(parsed.run.recursive);
        try testing.expectEqual(
            PrecacheWritePolicy.missing_embedded_only,
            parsed.run.write_policy,
        );
        try testing.expectEqual(ThumbTier.x_large, parsed.run.thumb_size.?);
        try testing.expectEqualStrings("photos", parsed.run.path.?);
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{"--recursive"},
        };
        var parsed = try parsePrecacheArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expect(parsed.run.recursive);
        try testing.expect(parsed.run.path == null);
    }

    // Early --help frees already-parsed path without leaking.
    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "photos", "--help" },
        };
        var parsed = try parsePrecacheArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqual(PrecacheArgs.help, parsed);
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "--thumb-cache", "read_only" },
        };
        try testing.expectError(
            error.InvalidThumbCacheMode,
            parsePrecacheArgsIterator(&it, testing.allocator),
        );
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "--thumb-cache", "off" },
        };
        try testing.expectError(
            error.InvalidThumbCacheMode,
            parsePrecacheArgsIterator(&it, testing.allocator),
        );
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "dir1", "dir2" },
        };
        try testing.expectError(
            error.TooManyArguments,
            parsePrecacheArgsIterator(&it, testing.allocator),
        );
    }
}

test "parseIpcArgsIterator handles explicit/default socket and --spawn" {
    const testing = std.testing;

    // 1. Positional socket path + command words
    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "/tmp/peng.sock", "open", "photo.jpg" },
        };
        var parsed = try parseIpcArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqual(SpawnMode.disabled, parsed.send.spawn);
        try testing.expectEqualStrings(
            "/tmp/peng.sock",
            parsed.send.socket_path.?,
        );
        try testing.expectEqualStrings("open photo.jpg\n", parsed.send.command);
    }

    // 2. Default socket (no socket path given) + --spawn
    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "-s", "open", "/home/user/photo.jpg" },
        };
        var parsed = try parseIpcArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqual(
            SpawnMode{ .enabled = .{} },
            parsed.send.spawn,
        );
        try testing.expectEqual(@as(?[]u8, null), parsed.send.socket_path);
        try testing.expectEqualStrings(
            "open /home/user/photo.jpg\n",
            parsed.send.command,
        );
    }

    // 3. Explicit -S / --socket flag + --spawn
    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "--spawn", "-S", "custom_name", "quit" },
        };
        var parsed = try parseIpcArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqual(
            SpawnMode{ .enabled = .{} },
            parsed.send.spawn,
        );
        try testing.expectEqualStrings(
            "custom_name",
            parsed.send.socket_path.?,
        );
        try testing.expectEqualStrings("quit\n", parsed.send.command);
    }

    // 3b. Hidden --test-mode flag alongside --spawn
    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "--spawn", "--test-mode", "open" },
        };
        var parsed = try parseIpcArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqual(
            SpawnMode{ .enabled = .{ .test_mode = true } },
            parsed.send.spawn,
        );
        try testing.expectEqualStrings("open\n", parsed.send.command);
    }

    // 4. Negative numeric arguments after command verb are preserved
    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{
                "/tmp/peng.sock",
                "adjust",
                "-0.25",
                "1.2",
            },
        };
        var parsed = try parseIpcArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqualStrings(
            "adjust -0.25 1.2\n",
            parsed.send.command,
        );
    }

    // 5. Missing command returns error.MissingCommand
    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{"/tmp/peng.sock"},
        };
        try testing.expectError(
            error.MissingCommand,
            parseIpcArgsIterator(&it, testing.allocator),
        );
    }
}

test "parsePreviewArgsIterator parses --protocol flag" {
    const testing = std.testing;

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "--protocol", "sixel", "photo.jpg" },
        };
        var parsed = try parsePreviewArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqual(
            ProtocolMode.sixel,
            parsed.run.destination.terminal.protocol,
        );
        try testing.expectEqualStrings("photo.jpg", parsed.run.path);
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{
                "--protocol",
                "iterm2",
                "--cells",
                "60x30",
                "photo.jpg",
            },
        };
        var parsed = try parsePreviewArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqual(
            ProtocolMode.iterm2,
            parsed.run.destination.terminal.protocol,
        );
        try testing.expectEqual(
            PreviewSize{ .cells = .{ .cols = 60, .rows = 30 } },
            parsed.run.size,
        );
        try testing.expectEqualStrings("photo.jpg", parsed.run.path);
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{
                "--size",
                "400x300",
                "--cells",
                "60x30",
                "photo.jpg",
            },
        };
        var parsed = try parsePreviewArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqual(
            PreviewSize{
                .pixels_and_cells = .{
                    .pixels = .{ .w = 400, .h = 300 },
                    .cells = .{ .cols = 60, .rows = 30 },
                },
            },
            parsed.run.size,
        );
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "--cells", "0x24", "photo.jpg" },
        };
        try testing.expectError(
            error.InvalidPreviewSize,
            parsePreviewArgsIterator(&it, testing.allocator),
        );
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{"--cells"},
        };
        try testing.expectError(
            error.MissingFlagValue,
            parsePreviewArgsIterator(&it, testing.allocator),
        );
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "--protocol", "invalid", "photo.jpg" },
        };
        try testing.expectError(
            error.InvalidProtocol,
            parsePreviewArgsIterator(&it, testing.allocator),
        );
    }
}

test "parsePreviewArgsIterator parses --output flag and frees on errors" {
    const testing = std.testing;

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "-o", "/tmp/out.jpg", "photo.dng" },
        };
        var parsed = try parsePreviewArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqualStrings(
            "/tmp/out.jpg",
            parsed.run.destination.output_file,
        );
        try testing.expectEqualStrings("photo.dng", parsed.run.path);
    }

    // Repeated flags replace prior allocation without leaking.
    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{
                "-o",
                "/tmp/a.jpg",
                "--output",
                "/tmp/b.jpg",
                "photo.jpg",
            },
        };
        var parsed = try parsePreviewArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqualStrings(
            "/tmp/b.jpg",
            parsed.run.destination.output_file,
        );
    }

    // Early --help frees already-parsed output_path without leaking.
    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "-o", "/tmp/a.jpg", "--help" },
        };
        var parsed = try parsePreviewArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqual(PreviewArgs.help, parsed);
    }

    // Subsequent parse error frees output_path via errdefer.
    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{
                "-o",
                "/tmp/a.jpg",
                "--protocol",
                "invalid",
                "photo.jpg",
            },
        };
        try testing.expectError(
            error.InvalidProtocol,
            parsePreviewArgsIterator(&it, testing.allocator),
        );
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{"--output"},
        };
        try testing.expectError(
            error.MissingFlagValue,
            parsePreviewArgsIterator(&it, testing.allocator),
        );
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "--output", "", "photo.jpg" },
        };
        try testing.expectError(
            error.InvalidOutputPath,
            parsePreviewArgsIterator(&it, testing.allocator),
        );
    }
}

test "parseDurationSeconds and --idle-timeout parsing" {
    const testing = std.testing;

    try testing.expectEqual(@as(?u64, 0), parseDurationSeconds("0"));
    try testing.expectEqual(@as(?u64, 300), parseDurationSeconds("300"));
    try testing.expectEqual(@as(?u64, 45), parseDurationSeconds("45s"));
    try testing.expectEqual(@as(?u64, 300), parseDurationSeconds("5m"));
    try testing.expectEqual(@as(?u64, 3600), parseDurationSeconds("1h"));
    try testing.expectEqual(@as(?u64, null), parseDurationSeconds(""));
    try testing.expectEqual(@as(?u64, null), parseDurationSeconds("5x"));
    try testing.expectEqual(@as(?u64, null), parseDurationSeconds("m"));

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{"--server"},
        };
        var parsed = try parseArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqual(
            IdleTimeout.disabled,
            parsed.run.ipc_mode.server.idle_timeout,
        );
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "--server", "--idle-timeout", "10m" },
        };
        var parsed = try parseArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqual(
            IdleTimeout{ .after_seconds = 600 },
            parsed.run.ipc_mode.server.idle_timeout,
        );
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{
                "-s",
                "--idle-timeout",
                "0",
                "preview",
                "-o",
                "/tmp/my dir/out.jpg",
                "photo.jpg",
            },
        };
        var parsed = try parseIpcArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqual(
            SpawnMode{ .enabled = .{ .idle_timeout = .disabled } },
            parsed.send.spawn,
        );
        try testing.expectEqual(@as(usize, 4), parsed.send.command_args.len);
        try testing.expectEqualStrings("preview", parsed.send.command_args[0]);
        try testing.expectEqualStrings("-o", parsed.send.command_args[1]);
        try testing.expectEqualStrings(
            "/tmp/my dir/out.jpg",
            parsed.send.command_args[2],
        );
        try testing.expectEqualStrings(
            "photo.jpg",
            parsed.send.command_args[3],
        );
    }
}

test "parsePreviewArgsIterator tracks PreviewSize with --cells" {
    const testing = std.testing;

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "--cells", "80x24", "photo.jpg" },
        };
        var parsed = try parsePreviewArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expect(!parsed.run.size.hasExplicitPixels());
        try testing.expectEqual(
            PreviewSize{ .cells = .{ .cols = 80, .rows = 24 } },
            parsed.run.size,
        );
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{
                "--cells",
                "80x24",
                "--size",
                "400x300",
                "photo.jpg",
            },
        };
        var parsed = try parsePreviewArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expect(parsed.run.size.hasExplicitPixels());
        try testing.expectEqual(
            PreviewSize{
                .pixels_and_cells = .{
                    .pixels = .{ .w = 400, .h = 300 },
                    .cells = .{ .cols = 80, .rows = 24 },
                },
            },
            parsed.run.size,
        );
    }

    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{
                "--cells",
                "80x24",
                "320",
                "240",
                "photo.jpg",
            },
        };
        var parsed = try parsePreviewArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expect(parsed.run.size.hasExplicitPixels());
        try testing.expectEqual(
            PreviewSize{
                .pixels_and_cells = .{
                    .pixels = .{ .w = 320, .h = 240 },
                    .cells = .{ .cols = 80, .rows = 24 },
                },
            },
            parsed.run.size,
        );
    }
}

test "all config CLI parsers support --flag=value and reject invalid forms" {
    const testing = std.testing;

    // 1. peng: value flags, aliases, paths containing `=`, boolean rejection
    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{
                "--server",
                "--scale=fit",
                "--ipc-socket=/tmp/a=b.sock",
                "--idle-timeout=5m",
                "--thumb-cache=read-only",
                "--thumb-size=x-large",
                "photo.jpg",
            },
        };
        var parsed = try parseArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        const run = parsed.run;
        try testing.expectEqual(ZoomPreset.full, run.default_scale);
        try testing.expectEqualStrings(
            "/tmp/a=b.sock",
            run.ipc_mode.server.socket.custom_socket,
        );
        try testing.expectEqual(
            IdleTimeout{ .after_seconds = 300 },
            run.ipc_mode.server.idle_timeout,
        );
        try testing.expectEqual(ThumbCacheMode.read_only, run.thumb_cache);
        try testing.expectEqual(ThumbTier.x_large, run.thumb_size.?);
        try testing.expectEqualStrings("photo.jpg", run.arg_path.?);
    }
    {
        var it: SliceIterator = .{ .slice = &[_][]const u8{"--headless=true"} };
        try testing.expectError(
            error.UnexpectedFlagValue,
            parseArgsIterator(&it, testing.allocator),
        );
    }
    {
        var it: SliceIterator = .{ .slice = &[_][]const u8{"--help=1"} };
        try testing.expectError(
            error.UnexpectedFlagValue,
            parseArgsIterator(&it, testing.allocator),
        );
    }
    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "--scale=", "fit" },
        };
        try testing.expectError(
            error.InvalidScaleMode,
            parseArgsIterator(&it, testing.allocator),
        );
    }
    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{"-S=/tmp/peng.sock"},
        };
        try testing.expectError(
            error.UnknownFlag,
            parseArgsIterator(&it, testing.allocator),
        );
    }

    // 2. peng-msg: outer --flag=value, boolean rejection, lossless command_args
    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{
                "--spawn",
                "--socket=/tmp/msg.sock",
                "--idle-timeout=2m",
                "preview",
                "--protocol=kitty",
                "--output=/tmp/my dir/out.jpg",
                "photo.jpg",
            },
        };
        var parsed = try parseIpcArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqual(
            SpawnMode{
                .enabled = .{
                    .idle_timeout = .{ .after_seconds = 120 },
                },
            },
            parsed.send.spawn,
        );
        try testing.expectEqualStrings(
            "/tmp/msg.sock",
            parsed.send.socket_path.?,
        );
        try testing.expectEqual(@as(usize, 4), parsed.send.command_args.len);
        try testing.expectEqualStrings("preview", parsed.send.command_args[0]);
        try testing.expectEqualStrings(
            "--protocol=kitty",
            parsed.send.command_args[1],
        );
        try testing.expectEqualStrings(
            "--output=/tmp/my dir/out.jpg",
            parsed.send.command_args[2],
        );
        try testing.expectEqualStrings(
            "photo.jpg",
            parsed.send.command_args[3],
        );
    }
    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "--spawn=true", "quit" },
        };
        try testing.expectError(
            error.UnexpectedFlagValue,
            parseIpcArgsIterator(&it, testing.allocator),
        );
    }
    // Preserve verbatim tokens (spaces, quotes, hyphens, `--`, and aliases)
    // so `peng-msg` parses preview options without lossy string flattening.
    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{
                "preview-clear",
                "--protocol=kitty",
                "--",
                "photo \"1\" -2.jpg",
            },
        };
        var parsed = try parseIpcArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 4), parsed.send.command_args.len);
        try testing.expectEqualStrings(
            "preview-clear",
            parsed.send.command_args[0],
        );
        try testing.expectEqualStrings(
            "--protocol=kitty",
            parsed.send.command_args[1],
        );
        try testing.expectEqualStrings("--", parsed.send.command_args[2]);
        try testing.expectEqualStrings(
            "photo \"1\" -2.jpg",
            parsed.send.command_args[3],
        );
    }
    // Non-preview command preserves both command string and raw args.
    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "open", "--output=a b.jpg" },
        };
        var parsed = try parseIpcArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqualStrings(
            "open --output=a b.jpg\n",
            parsed.send.command,
        );
        try testing.expectEqual(@as(usize, 2), parsed.send.command_args.len);
        try testing.expectEqualStrings(
            "--output=a b.jpg",
            parsed.send.command_args[1],
        );
    }

    // 3. peng-preview: all value flags with `=` + boolean & empty rejection
    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{
                "--protocol=sixel",
                "--size=640x480",
                "--cells=80x24",
                "--thumb-cache=off",
                "photo.jpg",
            },
        };
        var parsed = try parsePreviewArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqual(
            ProtocolMode.sixel,
            parsed.run.destination.terminal.protocol,
        );
        try testing.expectEqual(
            PreviewSize{
                .pixels_and_cells = .{
                    .pixels = .{ .w = 640, .h = 480 },
                    .cells = .{ .cols = 80, .rows = 24 },
                },
            },
            parsed.run.size,
        );
        try testing.expectEqual(ThumbCacheMode.off, parsed.run.thumb_cache);
        try testing.expectEqualStrings("photo.jpg", parsed.run.path);
    }
    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{
                "--size=640x480",
                "--output=/tmp/out=1.jpg",
                "photo.jpg",
            },
        };
        var parsed = try parsePreviewArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expectEqualStrings(
            "/tmp/out=1.jpg",
            parsed.run.destination.output_file,
        );
        try testing.expectEqualStrings("photo.jpg", parsed.run.path);
    }
    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "--clear=yes", "photo.jpg" },
        };
        try testing.expectError(
            error.UnexpectedFlagValue,
            parsePreviewArgsIterator(&it, testing.allocator),
        );
    }
    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "--protocol=", "kitty", "photo.jpg" },
        };
        try testing.expectError(
            error.InvalidProtocol,
            parsePreviewArgsIterator(&it, testing.allocator),
        );
    }
    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{ "--output=", "photo.jpg" },
        };
        try testing.expectError(
            error.InvalidOutputPath,
            parsePreviewArgsIterator(&it, testing.allocator),
        );
    }

    // 4. peng-precache: value flags with `=` + boolean rejection
    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{
                "-R",
                "--thumb-cache=missing",
                "--thumb-size=large",
                "photos",
            },
        };
        var parsed = try parsePrecacheArgsIterator(&it, testing.allocator);
        defer parsed.deinit(testing.allocator);
        try testing.expect(parsed.run.recursive);
        try testing.expectEqual(
            PrecacheWritePolicy.missing_embedded_only,
            parsed.run.write_policy,
        );
        try testing.expectEqual(ThumbTier.large, parsed.run.thumb_size.?);
        try testing.expectEqualStrings("photos", parsed.run.path.?);
    }
    {
        var it: SliceIterator = .{
            .slice = &[_][]const u8{"--recursive=1"},
        };
        try testing.expectError(
            error.UnexpectedFlagValue,
            parsePrecacheArgsIterator(&it, testing.allocator),
        );
    }
}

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
        /// `parseTuiArgs`.
        pub fn deinit(self: *Run, allocator: std.mem.Allocator) void {
            if (self.path) |p| allocator.free(p);
            if (self.log_file) |lf| allocator.free(lf);
            self.* = undefined;
        }
    };

    /// Releases owned `path` and `log_file` strings allocated by
    /// `parseTuiArgs`.
    pub fn deinit(self: *TuiCliArgs, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .help => {},
            .run => |*r| r.deinit(allocator),
        }
        self.* = undefined;
    }
};

fn nextTuiValue(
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
pub fn parseTuiArgs(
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
            const val = try nextTuiValue(tok, args, &i);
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
            const val = try nextTuiValue(tok, args, &i);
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
            const val = try nextTuiValue(tok, args, &i);
            result.infobar = InfobarPosition.parse(val) orelse {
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
            const val = try nextTuiValue(tok, args, &i);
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
            const val = try nextTuiValue(tok, args, &i);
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
            const val = try nextTuiValue(tok, args, &i);
            const secs = std.fmt.parseFloat(f32, val) catch {
                if (!builtin.is_test) {
                    std.log.err(
                        "Invalid --slideshow interval: {s}. " ++
                            "Expected {d:.1}-{d:.0} seconds.",
                        .{
                            val,
                            tui_slideshow_min_interval_s,
                            tui_slideshow_max_interval_s,
                        },
                    );
                }
                return error.InvalidSlideshowInterval;
            };
            if (!std.math.isFinite(secs) or
                secs < tui_slideshow_min_interval_s or
                secs > tui_slideshow_max_interval_s)
            {
                if (!builtin.is_test) {
                    std.log.err(
                        "Invalid --slideshow interval: {s}. " ++
                            "Expected {d:.1}-{d:.0} seconds.",
                        .{
                            val,
                            tui_slideshow_min_interval_s,
                            tui_slideshow_max_interval_s,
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
            const val = try nextTuiValue(tok, args, &i);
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
            const val = try nextTuiValue(tok, args, &i);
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
pub fn printTuiHelp(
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

test "parseTuiArgs parses all flags and positional path" {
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
    var parsed = try parseTuiArgs(allocator, &raw);
    defer parsed.deinit(allocator);
    const run = parsed.run;

    try std.testing.expectEqual(ProtocolMode.halfblocks, run.protocol);
    try std.testing.expectEqual(CompressionMode.always, run.compress);
    try std.testing.expectEqual(InfobarPosition.top, run.infobar);
    try std.testing.expectEqual(ZoomPreset.crop, run.default_scale);
    try std.testing.expectEqual(TextureScaleMode.lanczos3, run.scale_filter);
    try std.testing.expectEqual(@as(?f32, 2.5), run.slideshow_interval_s);
    try std.testing.expect(!run.stack_raw_jpeg);
    try std.testing.expectEqual(ThumbCacheMode.read_only, run.thumb_cache);
    try std.testing.expectEqualStrings("/tmp/peng-tui.log", run.log_file.?);
    try std.testing.expectEqualStrings("testfiles/images/", run.path.?);
}

test "parseTuiArgs rejects invalid flag values without leaking" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(
        error.InvalidProtocol,
        parseTuiArgs(allocator, &.{ "--protocol", "bogus" }),
    );
    try std.testing.expectError(
        error.InvalidCompressMode,
        parseTuiArgs(allocator, &.{ "--compress", "bogus" }),
    );
    try std.testing.expectError(
        error.MissingArgument,
        parseTuiArgs(allocator, &.{"--compress"}),
    );
    try std.testing.expectError(
        error.InvalidScale,
        parseTuiArgs(allocator, &.{ "--scale", "bogus" }),
    );
    try std.testing.expectError(
        error.InvalidFilter,
        parseTuiArgs(allocator, &.{ "--filter", "bogus" }),
    );
    try std.testing.expectError(
        error.InvalidSlideshowInterval,
        parseTuiArgs(allocator, &.{ "--slideshow", "0" }),
    );
    try std.testing.expectError(
        error.MissingArgument,
        parseTuiArgs(allocator, &.{"--log-file"}),
    );
    try std.testing.expectError(
        error.UnknownFlag,
        parseTuiArgs(allocator, &.{ "testfiles/images/", "--nope" }),
    );
    try std.testing.expectError(
        error.InvalidInfobar,
        parseTuiArgs(allocator, &.{ "--infobar", "left" }),
    );
    try std.testing.expectError(
        error.InvalidSlideshowInterval,
        parseTuiArgs(allocator, &.{ "--slideshow", "nan" }),
    );
    try std.testing.expectError(
        error.InvalidSlideshowInterval,
        parseTuiArgs(allocator, &.{ "--slideshow", "inf" }),
    );
    try std.testing.expectError(
        error.InvalidSlideshowInterval,
        parseTuiArgs(allocator, &.{ "--slideshow", "9999" }),
    );
    try std.testing.expectError(
        error.InvalidThumbCacheMode,
        parseTuiArgs(allocator, &.{ "--thumb-cache", "bogus" }),
    );
}

test "parseTuiArgs defaults, help, case-insensitive infobar, and OOM" {
    const allocator = std.testing.allocator;

    var defaults = try parseTuiArgs(allocator, &.{});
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
        InfobarPosition.parse("TOP"),
    );

    var help_parsed = try parseTuiArgs(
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
            var p = try parseTuiArgs(a, &dup_args);
            defer p.deinit(a);
            try std.testing.expectEqualStrings(
                "/tmp/second.log",
                p.run.log_file.?,
            );
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Runner.run, .{});
}

test "parseTuiArgs supports -- end-of-options separator" {
    const allocator = std.testing.allocator;

    var dash_file = try parseTuiArgs(
        allocator,
        &.{ "--protocol", "sixel", "--", "-weird-name.jpg" },
    );
    defer dash_file.deinit(allocator);
    try std.testing.expectEqual(ProtocolMode.sixel, dash_file.run.protocol);
    try std.testing.expectEqualStrings("-weird-name.jpg", dash_file.run.path.?);

    var dash_help = try parseTuiArgs(allocator, &.{ "--", "--help" });
    defer dash_help.deinit(allocator);
    try std.testing.expectEqualStrings("--help", dash_help.run.path.?);

    var trailing = try parseTuiArgs(
        allocator,
        &.{ "--infobar", "none", "--" },
    );
    defer trailing.deinit(allocator);
    try std.testing.expectEqual(InfobarPosition.none, trailing.run.infobar);
    try std.testing.expect(trailing.run.path == null);
}

test "parseTuiArgs supports --flag=value, bare -, and bad inline values" {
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
    var parsed = try parseTuiArgs(allocator, &raw);
    defer parsed.deinit(allocator);
    const run = parsed.run;

    try std.testing.expectEqual(ProtocolMode.kitty, run.protocol);
    try std.testing.expectEqual(CompressionMode.never, run.compress);
    try std.testing.expectEqual(InfobarPosition.top, run.infobar);
    try std.testing.expectEqual(ZoomPreset.crop, run.default_scale);
    try std.testing.expectEqual(TextureScaleMode.mitchell, run.scale_filter);
    try std.testing.expectEqual(@as(?f32, 3.5), run.slideshow_interval_s);
    try std.testing.expectEqual(ThumbCacheMode.missing, run.thumb_cache);
    try std.testing.expectEqualStrings(
        "/tmp/tui=debug.log",
        run.log_file.?,
    );
    try std.testing.expectEqualStrings("-", run.path.?);

    try std.testing.expectError(
        error.UnexpectedFlagValue,
        parseTuiArgs(allocator, &.{"--no-thumb-cache=1"}),
    );
    try std.testing.expectError(
        error.UnexpectedFlagValue,
        parseTuiArgs(allocator, &.{"--help=1"}),
    );
    try std.testing.expectError(
        error.InvalidProtocol,
        parseTuiArgs(allocator, &.{ "--protocol=", "kitty" }),
    );
    try std.testing.expectError(
        error.InvalidLogFile,
        parseTuiArgs(allocator, &.{"--log-file="}),
    );
    try std.testing.expectError(
        error.UnknownFlag,
        parseTuiArgs(allocator, &.{"-s=fit"}),
    );
}
