//! Zero-Dependency CLI & IPC Flag Tokenization
//!
//! Provides POSIX/GNU long-option splitting (`--flag=value`), flag-like token
//! classification, and value retrieval for iterator- and slice-based parsers.

const std = @import("std");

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

    /// Returns `self.inline_value` when present, otherwise advances `index.*`
    /// and returns `args[index.*]`, or `null` when no next argument remains.
    pub fn nextSliceValue(
        self: FlagToken,
        args: []const []const u8,
        index: *usize,
    ) ?[]const u8 {
        if (self.inline_value) |v| return v;
        if (index.* + 1 >= args.len) return null;
        index.* += 1;
        return args[index.*];
    }

    /// Returns `error.UnexpectedFlagValue` when `self.inline_value` is set.
    pub fn expectNoValue(self: FlagToken) error{UnexpectedFlagValue}!void {
        if (self.inline_value != null) return error.UnexpectedFlagValue;
    }
};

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
        const Self = @This();
        items: []const []const u8,
        idx: usize = 0,
        fn next(self: *Self) ?[]const u8 {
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

    const slice_args = [_][]const u8{ "--protocol", "sixel" };
    var idx: usize = 0;
    try testing.expectEqualStrings(
        "kitty",
        kv.nextSliceValue(&slice_args, &idx).?,
    );
    try testing.expectEqual(@as(usize, 0), idx);
    try testing.expectEqualStrings(
        "",
        empty_val.nextSliceValue(&slice_args, &idx).?,
    );
    try testing.expectEqual(@as(usize, 0), idx);
    try testing.expectEqualStrings(
        "sixel",
        FlagToken.split("--protocol").nextSliceValue(&slice_args, &idx).?,
    );
    try testing.expectEqual(@as(usize, 1), idx);
    try testing.expectEqual(
        @as(?[]const u8, null),
        FlagToken.split("--protocol").nextSliceValue(&slice_args, &idx),
    );
    try testing.expectEqual(@as(usize, 1), idx);

    try FlagToken.split("--help").expectNoValue();
    try testing.expectError(
        error.UnexpectedFlagValue,
        FlagToken.split("--help=1").expectNoValue(),
    );
    try testing.expectError(
        error.UnexpectedFlagValue,
        FlagToken.split("--help=").expectNoValue(),
    );
}
