//! Unified Action & Capability Registry
//!
//! Centralized single source of truth for application capabilities, keybindings,
//! UI Command Palette entries, command-line flags, and remote IPC verbs.

const keys = @import("keys.zig");
const std = @import("std");
const types = @import("types.zig");

const AppIntent = types.AppIntent;
const filter_modes_string = types.filter_modes_string;
const Key = keys.Key;
const KeyboardShortcut = keys.KeyboardShortcut;
const KeyModifiers = keys.KeyModifiers;
const PaletteMode = types.PaletteMode;
const scale_modes_string = types.scale_modes_string;

/// Target application scope for a command-line option or command.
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

/// Enumeration of distinct command-line option identifiers.
pub const OptionId = enum {
    help,
    scale,
    blur,
    no_blur,
    title,
    ipc,
    socket,
    server,
    idle_timeout,
    spawn,
    headless,
    test_mode,
    profile_startup,
    windowless,
    stack_raw_jpeg,
    no_stack_raw_jpeg,
    thumb_cache,
    thumb_size,
    no_thumb_cache,
};

/// Declarative schema describing a command-line option, its target app,
/// aliases, placeholder, and description.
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

/// Result of splitting a CLI argument into a flag name and optional inline
/// `--flag=value` payload.
pub const FlagToken = struct {
    name: []const u8,
    inline_value: ?[]const u8 = null,

    /// Splits a `--name=value` long option at the first `'='`. Short flags,
    /// bare `"--"`, `"--=..."`, and positional tokens are returned intact with
    /// `inline_value = null`.
    pub fn split(arg: []const u8) FlagToken {
        if (arg.len > 2 and std.mem.startsWith(u8, arg, "--")) {
            if (std.mem.findScalar(u8, arg, '=')) |eq_idx| {
                if (eq_idx > 2) {
                    return .{
                        .name = arg[0..eq_idx],
                        .inline_value = arg[eq_idx + 1 ..],
                    };
                }
            }
        }
        return .{ .name = arg };
    }

    /// Returns true if `arg` looks like a CLI flag (starts with `'-'` and has
    /// length > 1, so bare `"-"` is treated as a positional argument).
    pub fn isFlag(arg: []const u8) bool {
        return arg.len > 1 and arg[0] == '-';
    }

    /// Returns true if `self.name` equals `flag`.
    pub fn is(self: FlagToken, flag: []const u8) bool {
        return std.mem.eql(u8, self.name, flag);
    }

    /// Returns `self.inline_value` when present, otherwise advances `args_it`.
    pub fn nextValue(self: FlagToken, args_it: anytype) ?[]const u8 {
        if (self.inline_value) |v| return v;
        return args_it.next();
    }
};

/// Declarative schema describing an IPC message command word and its usage.
pub const IpcCommandDesc = struct {
    name: []const u8,
    args: ?[]const u8 = null,
    description: []const u8,
};

/// Metadata describing an action executable from the Command Palette,
/// including its shortcut and intent.
pub const ActionMetadata = struct {
    name: []const u8,
    shortcut_text: []const u8,
    show_in_palette: bool,
    gui_only: bool = false,
    shortcuts: []const KeyboardShortcut,
    intent: AppIntent,
};

/// Flattened keyboard shortcut entry mapping a specific key and modifier
/// combination directly to an AppIntent.
pub const FlatShortcut = struct {
    key: Key,
    mod: KeyModifiers,
    intent: AppIntent,
};

/// Master declaration record uniting UI metadata, shortcuts, intent, CLI flags,
/// and IPC verbs.
pub const ActionDef = struct {
    title: []const u8,
    shortcut_text: []const u8 = "",
    show_in_palette: bool = true,
    gui_only: bool = false,
    shortcuts: []const KeyboardShortcut = &.{},
    intent: ?AppIntent = null,
    cli: []const CliOption = &.{},
    ipc: ?IpcCommandDesc = null,
};

const edit_param_prompt_actions: [types.specs.len]ActionDef = blk: {
    var result: [types.specs.len]ActionDef = undefined;
    for (types.specs, 0..) |spec, i| {
        result[i] = .{
            .title = spec.prompt_label ++ " (Type Value)...",
            .shortcut_text = "",
            .show_in_palette = true,
            .shortcuts = &.{},
            .intent = .{
                .set_palette = .{
                    .mode = .{
                        .prompt = .{ .edit_param = spec.param },
                    },
                },
            },
        };
    }
    break :blk result;
};

/// Master unified capabilities and actions registry.
pub const actions = base_actions_head ++
    edit_param_prompt_actions ++
    base_actions_tail;

const base_actions_head = [_]ActionDef{
    .{
        .title = "Next Image",
        .shortcut_text = "Space / n / ] / Right",
        .show_in_palette = true,
        .shortcuts = &.{
            .{ .key = .space },
            .{ .key = .right },
            .{ .key = .char_n },
            .{ .key = .right_bracket },
        },
        .intent = .next_image,
        .ipc = .{ .name = "next / prev", .description = "Navigate images" },
    },
    .{
        .title = "Previous Image",
        .shortcut_text = "Backspace / p / [ / Left",
        .show_in_palette = true,
        .shortcuts = &.{
            .{ .key = .backspace },
            .{ .key = .left },
            .{ .key = .char_p },
            .{ .key = .left_bracket },
        },
        .intent = .prev_image,
    },
    .{
        .title = "Toggle Image Info",
        .shortcut_text = "D",
        .show_in_palette = true,
        .shortcuts = &.{.{ .key = .char_d }},
        .intent = .toggle_info,
    },
    .{
        .title = "Toggle Manga Mode (RTL)",
        .shortcut_text = "M",
        .show_in_palette = true,
        .shortcuts = &.{.{ .key = .char_m }},
        .intent = .toggle_manga_mode,
        .ipc = .{
            .name = "manga",
            .args = "<true|false>",
            .description = "Toggle RTL manga reading mode",
        },
    },
    .{
        .title = "Toggle Stats for Nerds (Performance Overlay)",
        .shortcut_text = "Shift+D",
        .show_in_palette = true,
        .shortcuts = &.{
            .{ .key = .char_d, .mod = .{ .shift = true } },
        },
        .intent = .toggle_stats,
    },
    .{
        .title = "Toggle Fullscreen",
        .shortcut_text = "F / F11",
        .show_in_palette = true,
        .gui_only = true,
        .shortcuts = &.{ .{ .key = .char_f }, .{ .key = .f11 } },
        .intent = .toggle_fullscreen,
    },
    .{
        .title = "Open File Finder...",
        .shortcut_text = "Ctrl+P",
        .show_in_palette = true,
        .shortcuts = &.{.{ .key = .char_p, .mod = .{ .ctrl = true } }},
        .intent = .{ .set_palette = .{ .mode = .files } },
    },
    .{
        .title = "Navigate Directories...",
        .shortcut_text = "Ctrl+O",
        .show_in_palette = true,
        .shortcuts = &.{.{ .key = .char_o, .mod = .{ .ctrl = true } }},
        .intent = .{ .set_palette = .{ .mode = .directory_navigator } },
    },
    .{
        .title = "Toggle Debug Thumbnail Overlay",
        .shortcut_text = "Ctrl+T",
        .show_in_palette = true,
        .shortcuts = &.{.{ .key = .char_t, .mod = .{ .ctrl = true } }},
        .intent = .toggle_debug_thumb,
        .ipc = .{
            .name = "thumb",
            .args = "<toggle|true|false>",
            .description = "Toggle embedded thumbnail preview",
        },
    },
    .{
        .title = "Quit",
        .shortcut_text = "Q / Esc",
        .show_in_palette = true,
        .shortcuts = &.{ .{ .key = .char_q }, .{ .key = .escape } },
        .intent = .quit,
        .ipc = .{
            .name = "quit",
            .description = "Quit the viewer or stop the server",
        },
    },
    .{
        .title = "First Image",
        .shortcut_text = "Home",
        .show_in_palette = true,
        .shortcuts = &.{.{ .key = .home }},
        .intent = .first_image,
    },
    .{
        .title = "Last Image",
        .shortcut_text = "End",
        .show_in_palette = true,
        .shortcuts = &.{.{ .key = .end }},
        .intent = .last_image,
    },
    .{
        .title = "Zoom In",
        .shortcut_text = "I / = / +",
        .show_in_palette = true,
        .shortcuts = &.{ .{ .key = .char_i }, .{ .key = .equals } },
        .intent = .zoom_in,
    },
    .{
        .title = "Zoom Out",
        .shortcut_text = "O / -",
        .show_in_palette = true,
        .shortcuts = &.{ .{ .key = .char_o }, .{ .key = .minus } },
        .intent = .zoom_out,
    },
    .{
        .title = "Zoom Step In (Predefined)",
        .shortcut_text = "Shift+I",
        .show_in_palette = true,
        .shortcuts = &.{.{ .key = .char_i, .mod = .{ .shift = true } }},
        .intent = .zoom_step_in,
    },
    .{
        .title = "Zoom Step Out (Predefined)",
        .shortcut_text = "Shift+O",
        .show_in_palette = true,
        .shortcuts = &.{.{ .key = .char_o, .mod = .{ .shift = true } }},
        .intent = .zoom_step_out,
    },
    .{
        .title = "Reset Zoom & Pan",
        .shortcut_text = "R / 0",
        .show_in_palette = true,
        .shortcuts = &.{ .{ .key = .char_r }, .{ .key = .char_0 } },
        .intent = .reset_zoom,
        .ipc = .{
            .name = "reset_view / reset",
            .description = "Reset zoom factor and pan offset back to center",
        },
    },
    .{
        .title = "Set Scale Mode: 100% (Actual Size)",
        .shortcut_text = "A",
        .show_in_palette = true,
        .shortcuts = &.{.{ .key = .char_a }},
        .intent = .{ .set_scale = .none },
    },
    .{
        .title = "Set Scale Mode: Fit if Larger (Shrink)",
        .show_in_palette = true,
        .shortcuts = &.{},
        .intent = .{ .set_scale = .shrink },
    },
    .{
        .title = "Set Scale Mode: Fit Window (Full)",
        .show_in_palette = true,
        .shortcuts = &.{},
        .intent = .{ .set_scale = .full },
    },
    .{
        .title = "Set Scale Mode: Fill Window (Crop)",
        .show_in_palette = true,
        .shortcuts = &.{},
        .intent = .{ .set_scale = .crop },
    },
    .{
        .title = "Set Scale Mode: Fit Width",
        .show_in_palette = true,
        .shortcuts = &.{},
        .intent = .{ .set_scale = .fit_width },
    },
    .{
        .title = "Set Scale Mode: Fit Height",
        .show_in_palette = true,
        .shortcuts = &.{},
        .intent = .{ .set_scale = .fit_height },
    },
    .{
        .title = "Rotate Clockwise (90°)",
        .shortcut_text = ">",
        .show_in_palette = true,
        .shortcuts = &.{
            .{ .key = .greater },
            .{ .key = .period, .mod = .{ .shift = true } },
        },
        .intent = .rotate_cw,
    },
    .{
        .title = "Rotate Counter-Clockwise (90°)",
        .shortcut_text = "<",
        .show_in_palette = true,
        .shortcuts = &.{
            .{ .key = .less },
            .{ .key = .comma, .mod = .{ .shift = true } },
        },
        .intent = .rotate_ccw,
    },
    .{
        .title = "Reset Rotation",
        .show_in_palette = true,
        .shortcuts = &.{},
        .intent = .reset_rotation,
    },
    .{
        .title = "Set Scaling Filter: Nearest Neighbor",
        .show_in_palette = true,
        .shortcuts = &.{},
        .intent = .{ .set_filter = .nearest },
    },
    .{
        .title = "Set Scaling Filter: Bilinear (Smooth)",
        .show_in_palette = true,
        .shortcuts = &.{},
        .intent = .{ .set_filter = .linear },
    },
    .{
        .title = "Set Scaling Filter: Pixel Art (Crisp)",
        .show_in_palette = true,
        .shortcuts = &.{},
        .intent = .{ .set_filter = .pixel_art },
    },
    .{
        .title = "Set Scaling Filter: Mitchell-Netravali (HQ Bicubic)",
        .show_in_palette = true,
        .shortcuts = &.{},
        .intent = .{ .set_filter = .mitchell },
    },
    .{
        .title = "Set Scaling Filter: Lanczos3 (Ultra HQ Resampler)",
        .show_in_palette = true,
        .shortcuts = &.{},
        .intent = .{ .set_filter = .lanczos3 },
    },
    .{
        .title = "Set Scaling Filter: AMD FSR 1.0 (EASU + RCAS)",
        .show_in_palette = true,
        .shortcuts = &.{},
        .intent = .{ .set_filter = .fsr },
    },
    .{
        .title = "Set Scaling Filter: Tiny CNN (Neural Super-Resolution)",
        .show_in_palette = true,
        .shortcuts = &.{},
        .intent = .{ .set_filter = .tiny_cnn },
    },
    .{
        .title = "Toggle Edit Panel",
        .shortcut_text = "E",
        .show_in_palette = true,
        .gui_only = true,
        .shortcuts = &.{.{ .key = .char_e }},
        .intent = .toggle_edit_panel,
        .ipc = .{
            .name = "edit",
            .args = "<on|off|toggle|reset>",
            .description = "Image adjustments side panel (on/off/toggle/reset)",
        },
    },
    .{
        .title = "Increase Brightness (+5%)",
        .shortcut_text = "B",
        .show_in_palette = true,
        .shortcuts = &.{.{ .key = .char_b }},
        .intent = .{
            .adjust = .{
                .step = .{ .param = .brightness, .direction = .up },
            },
        },
    },
    .{
        .title = "Decrease Brightness (-5%)",
        .shortcut_text = "Shift+B",
        .show_in_palette = true,
        .shortcuts = &.{.{ .key = .char_b, .mod = .{ .shift = true } }},
        .intent = .{
            .adjust = .{
                .step = .{ .param = .brightness, .direction = .down },
            },
        },
    },
    .{
        .title = "Increase Contrast (+5%)",
        .shortcut_text = "C",
        .show_in_palette = true,
        .shortcuts = &.{.{ .key = .char_c }},
        .intent = .{
            .adjust = .{
                .step = .{ .param = .contrast, .direction = .up },
            },
        },
    },
    .{
        .title = "Decrease Contrast (-5%)",
        .shortcut_text = "Shift+C",
        .show_in_palette = true,
        .shortcuts = &.{.{ .key = .char_c, .mod = .{ .shift = true } }},
        .intent = .{
            .adjust = .{
                .step = .{ .param = .contrast, .direction = .down },
            },
        },
    },
    .{
        .title = "Reset Adjustments",
        .shortcut_text = "Shift+R",
        .show_in_palette = true,
        .shortcuts = &.{.{ .key = .char_r, .mod = .{ .shift = true } }},
        .intent = .{ .adjust = .reset_all },
        .ipc = .{
            .name = "reset_adjustments",
            .description = "Reset all color and tonal adjustments to neutral",
        },
    },
    .{
        .title = "Toggle Before / After (Original vs Adjusted)",
        .shortcut_text = "\\",
        .show_in_palette = true,
        .shortcuts = &.{.{ .key = .backslash }},
        .intent = .{ .adjust = .toggle_compare },
    },
};

const base_actions_tail = [_]ActionDef{
    .{
        .title = "Go to Image...",
        .shortcut_text = "Shift+G",
        .show_in_palette = true,
        .shortcuts = &.{.{ .key = .char_g, .mod = .{ .shift = true } }},
        .intent = .{
            .set_palette = .{
                .mode = .{
                    .prompt = .go_to_image,
                },
            },
        },
    },
    .{
        .title = "Search Actions (Command Palette)",
        .shortcut_text = ": / ? / F1 / Ctrl+Shift+P",
        .show_in_palette = true,
        .shortcuts = &.{
            .{ .key = .f1 },
            .{ .key = .char_p, .mod = .{ .ctrl = true, .shift = true } },
            .{ .key = .colon },
            .{ .key = .semicolon, .mod = .{ .shift = true } },
            .{ .key = .slash },
            .{ .key = .question },
            .{ .key = .slash, .mod = .{ .shift = true } },
        },
        .intent = .{ .set_palette = .{ .mode = .actions } },
    },
    .{
        .title = "Start Slide Show...",
        .show_in_palette = true,
        .shortcuts = &.{},
        .intent = .{
            .set_palette = .{
                .mode = .{
                    .prompt = .slideshow_interval,
                },
            },
        },
    },
    .{
        .title = "Stop Slide Show",
        .show_in_palette = true,
        .shortcuts = &.{},
        .intent = .stop_slideshow,
    },
    .{
        .title = "Toggle Background Blur",
        .show_in_palette = true,
        .gui_only = true,
        .shortcuts = &.{},
        .intent = .toggle_blur,
        .cli = &.{
            .{
                .id = .blur,
                .target = .main,
                .long = "--blur",
                .aliases = &.{"--enable-blur"},
                .description = "Enable glassmorphism background blur behind overlays (default)",
            },
            .{
                .id = .no_blur,
                .target = .main,
                .long = "--no-blur",
                .aliases = &.{"--disable-blur"},
                .description = "Disable glassmorphism background blur behind overlays",
            },
        },
    },
    .{
        .title = "Toggle Title Bar Overlay",
        .shortcut_text = "T",
        .show_in_palette = true,
        .shortcuts = &.{.{ .key = .char_t }},
        .intent = .toggle_title,
        .cli = &.{
            .{
                .id = .title,
                .target = .main,
                .long = "--title",
                .aliases = &.{"--title-overlay"},
                .description = "Show floating title bar overlay on startup",
            },
        },
        .ipc = .{
            .name = "title",
            .args = "<toggle|true|false>",
            .description = "Toggle or set floating title bar overlay",
        },
    },
    .{
        .title = "Toggle Snackbar Notifications",
        .shortcut_text = "",
        .show_in_palette = true,
        .gui_only = true,
        .shortcuts = &.{},
        .intent = .toggle_snackbar,
        .ipc = .{
            .name = "snackbar",
            .args = "<toggle|true|false>",
            .description = "Toggle or set visual snackbar notifications",
        },
    },
    .{
        .title = "Toggle Image Crossfade",
        .shortcut_text = "",
        .show_in_palette = true,
        .gui_only = true,
        .shortcuts = &.{},
        .intent = .toggle_crossfade,
        .ipc = .{
            .name = "crossfade",
            .args = "<on|off|toggle>",
            .description = "Toggle image navigation crossfade dissolve transition",
        },
    },
    .{
        .title = "Cycle Scale Mode",
        .shortcut_text = "S",
        .show_in_palette = true,
        .shortcuts = &.{.{ .key = .char_s }},
        .intent = .cycle_scale_mode,
    },
    .{
        .title = "Cycle Resampling Filter",
        .shortcut_text = "Shift+S",
        .show_in_palette = true,
        .shortcuts = &.{.{ .key = .char_s, .mod = .{ .shift = true } }},
        .intent = .cycle_filter,
    },
    .{
        .title = "Cycle Resampling Filter (Previous)",
        .shortcut_text = "Alt+Shift+S",
        .show_in_palette = true,
        .shortcuts = &.{.{ .key = .char_s, .mod = .{ .shift = true, .alt = true } }},
        .intent = .cycle_filter_prev,
    },
    .{
        .title = "Refresh Directory",
        .shortcut_text = "F5 / Ctrl+R",
        .show_in_palette = true,
        .shortcuts = &.{
            .{ .key = .f5 },
            .{ .key = .char_r, .mod = .{ .ctrl = true } },
        },
        .intent = .refresh_directory,
    },
    .{
        .title = "Toggle Windowless Mode (Borderless)",
        .show_in_palette = true,
        .gui_only = true,
        .shortcuts = &.{},
        .intent = .toggle_windowless,
        .cli = &.{.{
            .id = .windowless,
            .target = .main,
            .short = "-W",
            .long = "--windowless",
            .aliases = &.{ "--borderless", "--undecorated" },
            .description = "Start in borderless/windowless mode (no titlebar chrome)",
        }},
        .ipc = .{
            .name = "windowless / borderless",
            .args = "<toggle|true|false>",
            .description = "Toggle windowless/borderless mode",
        },
    },
    .{
        .title = "Flag as Pick",
        .shortcut_text = "z",
        .show_in_palette = true,
        .shortcuts = &.{.{ .key = .char_z }},
        .intent = .mark_pick,
        .ipc = .{ .name = "pick", .description = "Flag current image as Pick" },
    },
    .{
        .title = "Flag as Reject",
        .shortcut_text = "x",
        .show_in_palette = true,
        .shortcuts = &.{.{ .key = .char_x }},
        .intent = .mark_reject,
        .ipc = .{ .name = "reject", .description = "Flag current image as Reject" },
    },
    .{
        .title = "Unflag Image",
        .shortcut_text = "u",
        .show_in_palette = true,
        .shortcuts = &.{.{ .key = .char_u }},
        .intent = .unflag,
        .ipc = .{ .name = "unflag", .description = "Clear triage flag on current image" },
    },
    .{
        .title = "Cycle View Filter",
        .shortcut_text = "v",
        .show_in_palette = true,
        .shortcuts = &.{.{ .key = .char_v }},
        .intent = .cycle_view_mode,
    },
    .{
        .title = "Toggle RAW+JPEG Stacking",
        .shortcut_text = "Alt+J",
        .show_in_palette = true,
        .shortcuts = &.{.{ .key = .char_j, .mod = .{ .alt = true } }},
        .intent = .toggle_raw_jpeg_stacking,
        .cli = &.{
            .{
                .id = .stack_raw_jpeg,
                .target = .main,
                .long = "--stack-raw-jpeg",
                .description = "Group RAW and companion JPEG files into a single image",
            },
            .{
                .id = .no_stack_raw_jpeg,
                .target = .main,
                .long = "--no-stack-raw-jpeg",
                .description = "Display RAW and companion JPEG files as separate images",
            },
        },
        .ipc = .{
            .name = "stack_raw_jpeg",
            .args = "<true|false|toggle>",
            .description = "Configure or toggle RAW+JPEG file stacking",
        },
    },
    .{
        .title = "Toggle RAW/JPEG Stream",
        .shortcut_text = "J",
        .show_in_palette = true,
        .shortcuts = &.{.{ .key = .char_j }},
        .intent = .toggle_pair_stream,
        .ipc = .{
            .name = "toggle_stream / stream",
            .description = "Toggle active stream between RAW preview and companion JPEG",
        },
    },
    .{
        .title = "Pre-cache Directory Thumbnails",
        .shortcut_text = "",
        .show_in_palette = true,
        .shortcuts = &.{},
        .intent = .precache_directory,
        .ipc = .{
            .name = "precache",
            .description = "Pre-cache Freedesktop thumbnails for current directory",
        },
    },
    .{
        .title = "Toggle Font Atlas Debug Overlay",
        .shortcut_text = "Shift+A",
        .show_in_palette = true,
        .gui_only = true,
        .shortcuts = &.{.{ .key = .char_a, .mod = .{ .shift = true } }},
        .intent = .toggle_atlas,
    },
    .{
        .title = "Quit Server",
        .shortcut_text = "Ctrl+Q",
        .show_in_palette = true,
        .gui_only = true,
        .shortcuts = &.{.{ .key = .char_q, .mod = .{ .ctrl = true } }},
        .intent = .quit_server,
    },

    // --- Non-Palette Capabilities (CLI flags and IPC verbs) ---
    .{
        .title = "Scale Mode Configuration",
        .show_in_palette = false,
        .cli = &.{
            .{
                .id = .scale,
                .target = .main,
                .long = "--scale",
                .arg_name = "<mode>",
                .description = "Default image scaling mode (default: full)\n" ++
                    "                             Modes: " ++ scale_modes_string,
            },
        },
        .ipc = .{
            .name = "scale",
            .args = "<mode>",
            .description = "Set fit mode (" ++ scale_modes_string ++ ")",
        },
    },
    .{
        .title = "Zoom Configuration",
        .show_in_palette = false,
        .ipc = .{
            .name = "zoom",
            .args = "<factor>",
            .description = "Set zoom factor (0.1 - 10.0)",
        },
    },
    .{
        .title = "Pan Configuration",
        .show_in_palette = false,
        .ipc = .{
            .name = "pan",
            .args = "<x> <y>",
            .description = "Set pan offset in pixels",
        },
    },
    .{
        .title = "Color Adjustment Configuration",
        .show_in_palette = false,
        .ipc = .{
            .name = "adjust",
            .args = "<bright> <contrast> [blend]",
            .description = "Adjust brightness, contrast, and contrast blend",
        },
    },
    .{
        .title = "Tone Adjustment Configuration",
        .show_in_palette = false,
        .ipc = .{
            .name = "tone",
            .args = "<hl> <sh> <wh> <bl>",
            .description = "Adjust highlights, shadows, whites, and blacks",
        },
    },
    .{
        .title = "Color Balance Configuration",
        .show_in_palette = false,
        .ipc = .{
            .name = "color",
            .args = "<temp> <tint> <vib> <sat>",
            .description = "Adjust temperature, tint, vibrance, and saturation",
        },
    },
    .{
        .title = "Presence Adjustment Configuration",
        .show_in_palette = false,
        .ipc = .{
            .name = "presence",
            .args = "<clarity> <texture>",
            .description = "Adjust clarity and texture",
        },
    },
    .{
        .title = "Clarity Configuration",
        .show_in_palette = false,
        .ipc = .{
            .name = "clarity",
            .args = "<val>",
            .description = "Set midtone local contrast clarity (-1.0 to 1.0)",
        },
    },
    .{
        .title = "Texture Configuration",
        .show_in_palette = false,
        .ipc = .{
            .name = "texture",
            .args = "<val>",
            .description = "Set fine detail texture (-1.0 to 1.0)",
        },
    },
    .{
        .title = "Compare Mode Configuration",
        .show_in_palette = false,
        .ipc = .{
            .name = "compare",
            .args = "[on|off|toggle]",
            .description = "Toggle Before/After comparison mode",
        },
    },
    .{
        .title = "Resampling Filter Configuration",
        .show_in_palette = false,
        .ipc = .{
            .name = "filter",
            .args = "<name>",
            .description = "Apply resampling shader (" ++ filter_modes_string ++ ")",
        },
    },
    .{
        .title = "Palette Mode Toggle",
        .show_in_palette = false,
        .ipc = .{
            .name = "palette",
            .args = "<action|files|slideshow|none> [query]",
            .description = "Open or close command/file/slideshow palette",
        },
    },
    .{
        .title = "Set View Filter",
        .show_in_palette = false,
        .ipc = .{
            .name = "view",
            .args = "<default|unflagged|picks|rejects|all>",
            .description = "Set active view filter mode",
        },
    },
    .{
        .title = "Open Path",
        .show_in_palette = false,
        .ipc = .{
            .name = "open",
            .args = "[path]",
            .description = "Show window or open an image or directory",
        },
    },
    .{
        .title = "Terminal Image Preview",
        .show_in_palette = false,
        .ipc = .{
            .name = "preview",
            .args = "[--clear|-c] [w h] <filepath>",
            .description = "Render a fast terminal preview via Kitty graphics",
        },
    },
    .{
        .title = "List Selections",
        .show_in_palette = false,
        .ipc = .{
            .name = "selections",
            .description = "Return JSON object of picked and rejected paths",
        },
    },
    .{
        .title = "Clear Selections",
        .show_in_palette = false,
        .intent = .clear_classifications,
        .ipc = .{
            .name = "clear_selections",
            .description = "Clear all pick and reject classifications",
        },
    },
    .{
        .title = "Wait for Load",
        .show_in_palette = false,
        .ipc = .{
            .name = "wait_load",
            .description = "Wait for image decoding to complete",
        },
    },
    .{
        .title = "Capture Screenshot",
        .show_in_palette = false,
        .ipc = .{
            .name = "screenshot",
            .args = "<filepath>",
            .description = "Save rendered frame to a PNG file",
        },
    },
};

/// Comptime-projected table of Command Palette items.
pub const palette_action_items = blk: {
    var count: usize = 0;
    for (actions) |a| {
        if (a.show_in_palette and a.intent != null) count += 1;
    }
    var result: [count]ActionMetadata = undefined;
    var idx: usize = 0;
    for (actions) |a| {
        if (a.show_in_palette) {
            if (a.intent) |intent| {
                result[idx] = .{
                    .name = a.title,
                    .shortcut_text = a.shortcut_text,
                    .show_in_palette = a.show_in_palette,
                    .gui_only = a.gui_only,
                    .shortcuts = a.shortcuts,
                    .intent = intent,
                };
                idx += 1;
            }
        }
    }
    break :blk result;
};

/// Comptime-projected flattened table of keyboard shortcuts directly mapped to AppIntent.
pub const flat_shortcuts = blk: {
    var count: usize = 0;
    for (actions) |a| {
        if (a.intent != null) {
            count += a.shortcuts.len;
        }
    }
    var list: [count]FlatShortcut = undefined;
    var idx: usize = 0;
    for (actions) |a| {
        if (a.intent) |intent| {
            for (a.shortcuts) |sc| {
                list[idx] = .{
                    .key = sc.key,
                    .mod = sc.mod,
                    .intent = intent,
                };
                idx += 1;
            }
        }
    }
    break :blk list;
};

/// Comptime-projected list of CLI options declared across capabilities.
pub const action_cli_options = blk: {
    var count: usize = 0;
    for (actions) |a| {
        count += a.cli.len;
    }
    var list: [count]CliOption = undefined;
    var idx: usize = 0;
    for (actions) |a| {
        for (a.cli) |opt| {
            list[idx] = opt;
            idx += 1;
        }
    }
    break :blk list;
};

/// Comptime-projected list of IPC commands declared across capabilities.
pub const ipc_commands = blk: {
    var count: usize = 0;
    for (actions) |a| {
        if (a.ipc != null) count += 1;
    }
    var list: [count]IpcCommandDesc = undefined;
    var idx: usize = 0;
    for (actions) |a| {
        if (a.ipc) |cmd| {
            list[idx] = cmd;
            idx += 1;
        }
    }
    break :blk list;
};

test "actions registry projections match source table without collisions" {
    const testing = std.testing;

    // 1. Structural projection counts match source `actions` table (no silent
    // drops of palette entries or shortcuts missing an intent).
    var expected_palette: usize = 0;
    var expected_shortcuts: usize = 0;
    var expected_cli: usize = 0;
    var expected_ipc: usize = 0;
    for (actions) |a| {
        if (a.show_in_palette) {
            try testing.expect(a.intent != null);
            expected_palette += 1;
        }
        if (a.shortcuts.len > 0) {
            try testing.expect(a.intent != null);
            expected_shortcuts += a.shortcuts.len;
        }
        expected_cli += a.cli.len;
        if (a.ipc != null) expected_ipc += 1;
    }
    try testing.expectEqual(expected_palette, palette_action_items.len);
    try testing.expectEqual(expected_shortcuts, flat_shortcuts.len);
    try testing.expectEqual(expected_cli, action_cli_options.len);
    try testing.expectEqual(expected_ipc, ipc_commands.len);

    // 2. Shortcut (key, mod) pairs are unique so linear scans never shadow.
    for (flat_shortcuts, 0..) |s1, i| {
        for (flat_shortcuts[i + 1 ..]) |s2| {
            try testing.expect(!(s1.key == s2.key and s1.mod.eql(s2.mod)));
        }
    }

    // 3. CLI option IDs and long flags are unique.
    for (action_cli_options, 0..) |o1, i| {
        for (action_cli_options[i + 1 ..]) |o2| {
            try testing.expect(o1.id != o2.id);
            try testing.expect(!std.mem.eql(u8, o1.long, o2.long));
        }
    }

    // 4. IPC command names are unique.
    for (ipc_commands, 0..) |c1, i| {
        for (ipc_commands[i + 1 ..]) |c2| {
            try testing.expect(!std.mem.eql(u8, c1.name, c2.name));
        }
    }

    // 5. Every EditParam has a prompt action entry.
    for (std.meta.tags(types.EditParam)) |param| {
        const expected_intent: AppIntent = .{
            .set_palette = .{
                .mode = .{
                    .prompt = .{ .edit_param = param },
                },
            },
        };
        var found = false;
        for (edit_param_prompt_actions) |entry| {
            if (std.meta.eql(entry.intent, expected_intent)) {
                found = true;
            }
        }
        try testing.expect(found);
    }
}

test "actions registry invariants and consistency" {
    const testing = std.testing;

    // 1. Verify title uniqueness across all palette actions
    for (palette_action_items, 0..) |a1, i| {
        for (palette_action_items[i + 1 ..]) |a2| {
            try testing.expect(!std.mem.eql(u8, a1.name, a2.name));
        }
    }

    // 2. Verify all palette actions have non-empty titles and valid intents
    for (palette_action_items) |item| {
        try testing.expect(item.name.len > 0);
        try testing.expect(item.show_in_palette);
    }

    // 3. Verify all CLI options have valid prefixes and descriptions
    for (action_cli_options) |opt| {
        try testing.expect(std.mem.startsWith(u8, opt.long, "--"));
        if (opt.short) |s| {
            try testing.expect(std.mem.startsWith(u8, s, "-"));
        }
        for (opt.aliases) |alias| {
            const has_prefix = std.mem.startsWith(u8, alias, "--") or
                std.mem.startsWith(u8, alias, "-");
            try testing.expect(has_prefix);
        }
        try testing.expect(opt.description.len > 0);
    }

    // 4. Verify all IPC command descriptors have valid names and descriptions
    for (ipc_commands) |cmd| {
        try testing.expect(cmd.name.len > 0);
        try testing.expect(cmd.description.len > 0);
    }

    // 5. Verify shortcut resolution for Ctrl+P (File Finder)
    var found_ctrl_p = false;
    for (flat_shortcuts) |sc| {
        if (sc.key == .char_p and sc.mod.eql(.{ .ctrl = true })) {
            found_ctrl_p = true;
            try testing.expectEqual(PaletteMode.files, sc.intent.set_palette.mode);
        }
    }
    try testing.expect(found_ctrl_p);

    // 6. Verify Shift+D (Stats) and Shift+I/O (Zoom Step) shortcuts
    var found_shift_d = false;
    var found_shift_i = false;
    var found_shift_o = false;
    for (flat_shortcuts) |sc| {
        if (sc.key == .char_d and sc.mod.eql(.{ .shift = true })) {
            if (sc.intent == .toggle_stats) found_shift_d = true;
        }
        if (sc.key == .char_i and sc.mod.eql(.{ .shift = true })) {
            if (sc.intent == .zoom_step_in) found_shift_i = true;
        }
        if (sc.key == .char_o and sc.mod.eql(.{ .shift = true })) {
            if (sc.intent == .zoom_step_out) found_shift_o = true;
        }
    }
    try testing.expect(found_shift_d);
    try testing.expect(found_shift_i);
    try testing.expect(found_shift_o);
}

test "FlagToken splits --flag=value and classifies flags consistently" {
    const testing = std.testing;

    const kv = FlagToken.split("--protocol=kitty");
    try testing.expectEqualStrings("--protocol", kv.name);
    try testing.expectEqualStrings("kitty", kv.inline_value.?);
    try testing.expect(kv.is("--protocol"));
    try testing.expect(!kv.is("--scale"));

    const empty_val = FlagToken.split("--protocol=");
    try testing.expectEqualStrings("--protocol", empty_val.name);
    try testing.expectEqualStrings("", empty_val.inline_value.?);

    const multi_eq = FlagToken.split("--socket=/tmp/a=b=c.sock");
    try testing.expectEqualStrings("--socket", multi_eq.name);
    try testing.expectEqualStrings("/tmp/a=b=c.sock", multi_eq.inline_value.?);

    // Malformed `--=foo`, bare `--`, and short `-s=fit` are not split.
    const empty_name = FlagToken.split("--=foo");
    try testing.expectEqualStrings("--=foo", empty_name.name);
    try testing.expectEqual(@as(?[]const u8, null), empty_name.inline_value);

    const sep = FlagToken.split("--");
    try testing.expectEqualStrings("--", sep.name);
    try testing.expectEqual(@as(?[]const u8, null), sep.inline_value);

    const short_eq = FlagToken.split("-s=fit");
    try testing.expectEqualStrings("-s=fit", short_eq.name);
    try testing.expectEqual(@as(?[]const u8, null), short_eq.inline_value);

    try testing.expect(!FlagToken.isFlag(""));
    try testing.expect(!FlagToken.isFlag("-"));
    try testing.expect(!FlagToken.isFlag("photo.jpg"));
    try testing.expect(FlagToken.isFlag("-h"));
    try testing.expect(FlagToken.isFlag("--protocol=kitty"));

    const Iter = struct {
        items: []const []const u8,
        idx: usize = 0,
        fn next(self: *@This()) ?[]const u8 {
            if (self.idx >= self.items.len) return null;
            const out = self.items[self.idx];
            self.idx += 1;
            return out;
        }
    };
    var it: Iter = .{ .items = &.{"next_arg"} };
    try testing.expectEqualStrings("kitty", kv.nextValue(&it).?);
    try testing.expectEqual(@as(usize, 0), it.idx);
    try testing.expectEqualStrings("", empty_val.nextValue(&it).?);
    try testing.expectEqual(@as(usize, 0), it.idx);
    try testing.expectEqualStrings(
        "next_arg",
        FlagToken.split("--protocol").nextValue(&it).?,
    );
    try testing.expectEqual(@as(usize, 1), it.idx);
    try testing.expectEqual(
        @as(?[]const u8, null),
        FlagToken.split("--protocol").nextValue(&it),
    );
}
