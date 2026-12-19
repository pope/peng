---
trigger: glob
globs: '**/src/config/**, **/src/flagparse/**, **/src/ipc/**, **/src/intents/actions.zig, **/src/tui/cli.zig, **/src/*main.zig'
description: CLI flag tokenization, --flag=value validation, lossless argv-to-IPC round-tripping, end-of-options (--) handling, and parse-error exits across Peng binaries. Use when modifying CLI option parsers, IPC command parsing, or binary entry points; skip for GUI/GPU rendering or image decoding work.
---

# CLI & IPC Command Parsing Rules

## 1. Consistent `--flag=value` & Boolean Flag Parsing

- **Shared Tokenization (`flagparse.FlagToken`)**:
  - Keep CLI tokenization in `src/flagparse/root.zig` (`std`-only) so binaries
    that do not use runtime intents (`peng-msg`, `peng-test-runner`) never
    import `intents` just to split flags.
  - Split long options via `FlagToken.split(arg)` across all binaries (`peng`,
    `peng-msg`, `peng-preview`, `peng-precache`, `peng-tui`,
    `peng-test-runner`) and server-side `IpcCommand.parsePreviewCommand`
    (`src/ipc/root.zig`).
  - Only `--name=value` with `eq_idx > 2` splits on `'='`; malformed
    `--=value` and short `-f=value` forms stay unsplit and fall into unknown
    flag rejection.
  - Reject inline values (`tok.inline_value != null`) on every boolean flag via
    `rejectInlineValue` or an explicit check. Also reject empty inline values
    (`--flag=`) for flags expecting non-empty paths, enums, or numbers.
- **Option Schemas & Typed Results**:
  - Keep `intents.ActionOptionId` limited to action-backed startup flags and
    keep process lifecycle flags (`ProcessOptionId`, `ProcessCliOption`,
    `CliTarget`, `CliOption`) in `src/config/cli.zig`. Match
    `CliOption.arg_name` with every parser switch so `CliOption.takesValue()`
    stays accurate.
  - Model mutually exclusive CLI/IPC results and destinations as tagged unions
    (`ParsedArgs`, `ParsedIpcArgs`, `PreviewArgs`, `PrecacheArgs`,
    `TuiCliArgs`, `config.cli.PreviewDestination`, `ipc.PreviewDestination`).
  - Use narrow enums or tagged unions (`IpcMode`, `ServerSocket`, `SpawnMode`,
    `IdleTimeout`, `PrecacheWritePolicy`) rather than flat `help: bool`,
    `?[]u8`, or `0` sentinels.

## 2. Lossless Argv-to-IPC Round-Tripping

- **Never Flatten and Re-Tokenize Argv**:
  - Pass raw argv tokens (`ParsedIpcArgs.Send.command_args`) from
    `src/config/cli.zig` to `src/msg_main.zig`. Do not quote arguments into a
    space-delimited string and re-split them with `ipc.nextPreviewToken`.
  - When supporting legacy single-string invocations (`peng-msg "preview ..."`),
    reject `\r` and `\n` before splitting tokens so whitespace-class
    mismatches (`" \t"` vs `" \t\r\n"`) cannot inject options such as
    `--output`.
  - Keep preview verb classification single-sourced in `ipc.isPreviewVerb` and
    `ipc.isPreviewClearVerb` (`src/ipc/root.zig`); never copy verb lists into
    `src/config/`.
  - Emit `--` before the source path on rewritten server `preview` commands
    (`src/msg_main.zig`). Reject `\r` and `\n` in source paths, and reject
    `\r`, `\n`, and `"` in `-o`/`--output` values.

## 3. End-of-Options (`--`), Unknown Flags & Positional Guards

- **Uniform Flag Classification**:
  - Classify flag-like tokens with `FlagToken.isFlag(arg)` (`len > 1` and
    leading `'-'`) so bare `"-"` remains a positional argument.
  - Handle `--` as end-of-options in every CLI and IPC preview parser,
    including zero-positional tools like `src/test_runner_main.zig`.
  - Reject unknown flags, including unsplit short `=` forms like `-c=1`, in
    both `src/msg_main.zig` and `src/ipc/root.zig` instead of falling through
    to a filepath.
  - Reject unexpected positional arguments in zero-positional binaries
    (`src/test_runner_main.zig`) with an explicit `else` branch, and bound
    percentage flags like `--tolerance` to finite `0..100` values.

## 4. Parse-Error Logging & Exit Hygiene

- Free prior heap allocations explicitly on early `.help` returns in CLI
  parsers (`src/config/cli.zig`, `src/tui/cli.zig`), because `errdefer` does
  not run on normal returns.
- Gate `std.log.err` inside pure parser functions on `if (!builtin.is_test)`
  and log per-flag diagnostics once at the parse site.
- In binary entry points (`src/*main.zig`), propagate `error.OutOfMemory` or
  log unexpected errors instead of swallowing them before
  `std.process.exit(1)`.
