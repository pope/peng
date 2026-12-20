# flagparse

`flagparse` splits GNU-style `--flag=value` CLI arguments, classifies flag-like tokens, and retrieves option payloads across Peng's command-line and IPC parsers.

## Purpose and non-goals

This module owns one narrow task: turning raw argument slices into structured `FlagToken` values and reading their associated option values. Every binary and parser that handles command flags shares the same splitting and classification rules through this package.

`flagparse` does not define schemas, parse numeric or enum option values, interpret `--` end-of-options markers, print help text, or report errors. Callers keep full control over flag definitions, boolean flag validation, positional argument collection, and error formatting.

## Dependencies and boundaries

`flagparse` is a pure `std` leaf module declared in `build.zig` with zero internal or external dependencies. It performs no heap allocation, no I/O, and no global state mutation, so callers can invoke it from any thread.

## Main public API

The module exports a single value type from `src/flagparse/root.zig`:

| Symbol                                        | Contract                                                                                                                                                         |
| :-------------------------------------------- | :--------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `FlagToken`                                   | Value struct holding `name: []const u8` and `inline_value: ?[]const u8 = null`. Both slices borrow directly from the input argument slice.                       |
| `FlagToken.split(arg)`                        | Splits `--name=value` at the first `'='` when the flag name has at least one byte after `"--"`. Returns `arg` unchanged with `inline_value = null` otherwise.    |
| `FlagToken.isFlag(arg)`                       | Returns `true` when `arg.len > 1` and `arg[0] == '-'`. Treats empty strings and bare `"-"` as positional tokens.                                                 |
| `FlagToken.is(self, flag)`                    | Compares `self.name` against `flag` for exact byte equality.                                                                                                     |
| `FlagToken.nextValue(self, args_it)`          | Returns `self.inline_value` if present, without advancing `args_it`. Otherwise calls `args_it.next()`.                                                           |
| `FlagToken.nextSliceValue(self, args, index)` | Returns `self.inline_value` if present, leaving `index.*` unchanged. Otherwise increments `index.*` and returns `args[index.*]`, or `null` at the end of `args`. |
| `FlagToken.expectNoValue(self)`               | Returns `error.UnexpectedFlagValue` when `self.inline_value` is non-null.                                                                                        |

All returned slices borrow from the caller's argument storage. Callers do not free any memory returned by `flagparse`.

## Key internals

`src/flagparse/root.zig` contains the entire implementation and unit test block in a single file.

Splitting rules in `FlagToken.split`:

- Only long options starting with `"--"` and containing `'='` at byte index `> 2` are split.
- Splitting stops at the first `'='`, so values containing `'='` (such as `--socket=/tmp/a=b=c.sock`) remain intact.
- An empty payload after `'='` (such as `--protocol=`) produces `inline_value = ""`, distinct from `null`.
- Malformed tokens like `"--=foo"`, bare `"--"`, and short options like `"-s=fit"` stay unsplit with `inline_value = null`.

Boolean flag callers use `tok.expectNoValue()` when they need to reject unexpected inline values.

## Testing

Run the isolated module suite with:

```bash
zig build test-flagparse
```

The test suite verifies `--flag=value` splitting, empty inline values, and values with multiple `'='` characters. It also checks that malformed tokens and short flags (`--=foo`, `--`, `-s=fit`) stay unsplit. Finally, it tests `isFlag` edge cases along with both `nextValue` and `nextSliceValue`.
