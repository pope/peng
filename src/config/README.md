# config

Command-line option definitions, compile-time help generation, and typed argument parsers for the `peng`, `peng-msg`, `peng-preview`, and `peng-precache` command-line interfaces.

## Purpose and non-goals

The `config` module validates startup flags and positional arguments into strongly typed tagged unions for CLI entrypoints. It owns:

- The declarative `CliOption` registry for the `peng` and `peng-msg` CLI schemas, combining `process_flags` with startup flags projected from `intents.actions.action_cli_options`.
- Compile-time generation of help text (`generateHelp`, `main_help_text`, `ipc_help_text`) and streaming stdout writers (`printHelp`, `printIpcHelp`, `printPreviewHelp`, `printPrecacheHelp`).
- Typed argument parsers and owned-memory wrappers for each supported CLI schema (`ParsedArgs`, `ParsedIpcArgs`, `PreviewArgs`, `PrecacheArgs`).
- Shared value parsers for idle timeout durations (`parseDurationSeconds`), socket path heuristics (`looksLikeSocketPath`), and `WxH` dimensions (`parsePreviewSize`).

It intentionally excludes terminal-UI CLI parsing, environment variable lookup, socket I/O, and runtime state mutation.

## Dependencies and boundaries

In `build.zig`, `config` is a pure Zig package (no SDL linkage) with five internal dependencies:

- Internal dependencies: `flagparse` (`FlagToken`), `geom` (`PositiveDimsU32`), `intents` (`ActionOptionId`, `ZoomPreset`, `actions.action_cli_options`, `actions.ipc_commands`, `scale_modes_string`), `termgfx` (`PreviewSize`, `ProtocolMode`, `protocolModesString`, `protocol_modes_string`), and `thumbcache` (`ThumbCacheMode`, `ThumbTier`, `ThumbWritePolicy`, `thumb_cache_modes_string`, `thumb_tiers_string`).
- External dependencies: none (note that `termgfx` sets `link_libc = true` on non-Windows).

Parsers are pure functions of an argument iterator and an allocator. Only the `print*Help` helpers perform stdout writes via `std.Io`.

## Main public API

`src/config/root.zig` exports a single submodule namespace, `pub const cli = @import("cli.zig")`. Primary entrypoints in `config.cli`:

| Symbol                                                                                                          | Role and lifetime contract                                                                                                                                                           |
| :-------------------------------------------------------------------------------------------------------------- | :----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `parseCommandLineArgs`, `ParsedArgs`, `IpcMode`, `ServerSocket`, `IdleTimeout`                                  | Parses `peng` flags and optional path. Returns `.help` or `.run`; caller must call `parsed.deinit(gpa)` to free duplicated `arg_path` and custom socket paths.                       |
| `parseIpcCommandLineArgs`, `ParsedIpcArgs`, `SpawnMode`                                                         | Parses `peng-msg` outer flags, optional socket path, and command tokens. Returns `.help` or `.send`; `parsed.deinit(gpa)` frees `socket_path`, joined `command`, and `command_args`. |
| `parsePreviewArgs`, `PreviewArgs`, `PreviewDestination`                                                         | Parses `peng-preview` flags, optional positional `W H`, and required image path. Caller calls `parsed.deinit(gpa)` to free `path` and `.output_file`.                                |
| `parsePrecacheArgs`, `PrecacheArgs`, `PrecacheWritePolicy`                                                      | Parses `peng-precache` flags and optional directory path. Caller calls `parsed.deinit(gpa)` to free `path`.                                                                          |
| `printHelp`, `printIpcHelp`, `printPreviewHelp`, `printPrecacheHelp`                                            | Streams formatted usage text to `stdout` using `.writerStreaming`.                                                                                                                   |
| `parseDurationSeconds`, `parsePreviewSize`, `looksLikeSocketPath`                                               | Parses duration strings (optional `s`, `m`, or `h` suffix), `<W>x<H>` sizes, and Unix socket path heuristics without heap allocation.                                                |
| `CliTarget`, `ProcessOptionId`, `OptionId`, `CliOption`, `options`, `findOptionFor`, `HelpSpec`, `generateHelp` | Declarative flag schema and compile-time help generator backing `peng` and `peng-msg`.                                                                                               |

## Key internals

The module consists of `src/config/root.zig` and `src/config/cli.zig`:

- `options` merges `process_flags` (`help`, thumbnail cache, IPC/server lifecycle, `headless`, `test_mode`, `profile_startup`) with `intents.actions.action_cli_options` at compile time.
- Every parser splits tokens with `flagparse.FlagToken.split`, supporting `--flag=value` on value-taking long flags and rejecting inline `=` values on boolean flags with `error.UnexpectedFlagValue`.
- All four parsers honor `--` as an end-of-options separator so filenames starting with `-` parse as positional paths.
- `parseArgsIterator` resolves `--ipc`, `--socket`, and `--server` into `IpcMode` (`.disabled`, `.pid_socket`, `.custom_socket`, or `.server`). It rejects socket paths at or above 104 bytes.
- `parseIpcArgsIterator` stops parsing flags once the first IPC command word begins. Negative numbers (`adjust -0.25 1.2`) and subcommand flags pass verbatim into `command` (`\n`-terminated) and `command_args`.
- When `-h` or `--help` appears after earlier options, every parser frees allocated strings before returning `.help`. Error paths rely on `errdefer` to avoid leaks.
- `parsePreviewArgsIterator` accepts either 1 positional argument (`<path>`) or 3 (`<W> <H> <path>`) when `--size` was not given, and combines `--size` and `--cells` through `termgfx.PreviewSize`.
- `parsePrecacheArgsIterator` rejects read-only and disabled thumbnail cache modes (`read_only`, `off`) and narrows valid modes into `PrecacheWritePolicy`.

## Testing

`config` runs as part of `zig build test-unit` (there is no standalone `test-config` step in `build.zig`). Filter its tests by name:

```bash
zig build test-unit -Dtest-filter=parseArgsIterator -Dtest-filter=parsePreviewArgsIterator -Dtest-filter=parsePrecacheArgsIterator -Dtest-filter=parseIpcArgsIterator -Dtest-filter=CliTarget -Dtest-filter=findOptionFor -Dtest-filter=help_text -Dtest-filter=parseDurationSeconds -Dtest-filter="all config CLI parsers"
```

The unit tests use `SliceIterator` with `std.testing.allocator` (verifying zero leaks on normal runs, early `--help`, repeated flags, and parse errors) to cover:

- `CliTarget.appliesTo`, `findOptionFor` scope filtering, and `process_flags` uniqueness against `ProcessOptionId`.
- Visibility of options and IPC commands in `main_help_text` and `ipc_help_text` (ensuring hidden `--test-mode` stays out of help output).
- All `peng`, `peng-msg`, `peng-preview`, and `peng-precache` flags, aliases, `--flag=value` forms, `--` separators, and error cases.
- `parseDurationSeconds` suffixes (`s`, `m`, `h`, bare seconds, `0`, and invalid inputs).
