# ipc

Unix domain socket IPC wire protocol, command parser, JSON response codec, advisory socket locking, and timeout-bounded line I/O for Peng server and client callers.

## Purpose and non-goals

The `ipc` module defines the text-command request format and newline-delimited JSON response contract used for remote control and terminal previews. It owns:

- Resolution of default socket paths from the environment (`resolveDefaultSocketPath`) and `IpcServer` lifecycle handles.
- Exclusive advisory file locks (`SocketLock`) that prevent two servers from binding the same socket or concurrent `--spawn` races.
- Shutdown wakeup helper (`wakeSocketListener`) to unblock a listener thread waiting in `accept`.
- Request parsing (`IpcCommand.parse`), preview token/verb helpers, hidden-window command gating (`isAllowedWhenHidden`), and `IpcCommand.toIntent` conversion.
- JSON response serialization (`writeOkLine`, `writeErrorLine`, `writePreviewLine`, `respondOk`, `respondErrorName`, `respondPreview`) and parsing (`IpcResponse`, `parseResponse`, `isErrorResponse`).
- Deadline-bounded socket line readers (`readLineTimeout`, `readLineTimeoutAlloc`).

It intentionally excludes the server accept loop thread, application state mutation, server auto-spawning, and terminal graphics encoding.

## Dependencies and boundaries

In `build.zig`, `ipc` is a pure Zig package with four internal dependencies and no SDL or C library linkage:

- Internal dependencies: `flagparse` (`FlagToken`), `geom` (`PhysicalPoint`, `PositiveDimsU32`), `intents` (`AppIntent`, `EditParam`, `PaletteMode`, `TextureScaleMode`, `ZoomPreset`, `fromSlug`, `getSpec`), and `triage` (`ViewMode`).
- External dependencies: none (uses `std.Io`, `std.posix.system.getpid`, and `kernel32.GetCurrentProcessId` on Windows).

Parsing and formatting functions are pure and thread-safe. Socket I/O and `SocketLock` operate explicitly on the caller-supplied `std.Io` handle.

## Main public API

Primary symbols live in `src/ipc/root.zig`, with pure preview client subcommand parsing in `src/ipc/preview_client.zig`:

| Symbol                                                                                                                                                      | Role and lifetime contract                                                                                                                                                                                                                    |
| :---------------------------------------------------------------------------------------------------------------------------------------------------------- | :-------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `resolveDefaultSocketPath`, `max_socket_path_len`                                                                                                           | Resolves `$XDG_RUNTIME_DIR/peng.sock`, `/tmp/peng-$UID.sock`, `$TMPDIR/peng.sock` (macOS), or `%TEMP%\peng.sock` (Windows). Caller frees returned `[]u8`. `max_socket_path_len` is `104`.                                                     |
| `SocketLock`, `formatLockPath`                                                                                                                              | Non-blocking exclusive file lock (`tryAcquire`, `release`) over `<socket_path>.lock` or `<socket_path>.spawn.lock`. OS releases the lock on exit.                                                                                             |
| `IpcServer`                                                                                                                                                 | Heap-allocated server handle (`init`, `tryAcquireLock`, `deinit`). `deinit` wakes and joins `thread`, releases `lock`, and frees `socket_path` and `self`.                                                                                    |
| `IpcCommandData`                                                                                                                                            | Queued request pair holding a raw command slice and open client `std.Io.net.Stream`.                                                                                                                                                          |
| `IpcCommand`                                                                                                                                                | Tagged union of 37 remote commands with `parse`, `toIntent`, and `isAllowedWhenHidden`. String payloads (`open`, `screenshot`, `palette.query`, `preview.path`, `preview.destination.output_file`) borrow slices from the input command line. |
| `PreviewRequest`, `PreviewDestination`, `PreviewFormat`, `PreviewPayload`                                                                                   | Preview command options (`rgba` or `encoded` temp file vs `--output` path) and validated response payload (`dims` clamped to `4096`).                                                                                                         |
| `nextPreviewToken`, `isPreviewVerb`, `isPreviewClearVerb`                                                                                                   | Quote-aware tokenizer and verb matchers shared by request parsing and client argument preprocessing.                                                                                                                                          |
| `preview_client` (`ParsedPreviewArgs`, `parseSizePair`, `splitCompositeArgs`, `parsePreviewArgs`, `formatOutputCommandAlloc`, `formatTerminalCommandAlloc`) | Pure preview subcommand flag parsing, composite argument splitting, and canonical command formatting. Caller calls `ParsedPreviewArgs.deinit`.                                                                                                |
| `IpcResponse`, `parseResponse`, `isErrorResponse`                                                                                                           | Structured JSON reply decoder. Caller calls `.deinit()` on the `std.json.Parsed(IpcResponse)` returned by `parseResponse`.                                                                                                                    |
| `respondOk`, `respondErrorName`, `respondPreview`                                                                                                           | Writes a single JSON line (`\n`-terminated) and closes the client `stream`.                                                                                                                                                                   |
| `readLineTimeout`, `readLineTimeoutAlloc`                                                                                                                   | Reads one `\n`-terminated line under a total deadline. `readLineTimeout` borrows caller `buf`; `readLineTimeoutAlloc` returns an owned `[]u8` capped at 16 MiB.                                                                               |
| `wakeSocketListener`                                                                                                                                        | Opens and closes a short-lived Unix socket connection to unblock `accept` during shutdown (no-op on Windows).                                                                                                                                 |

## Key internals

The module splits between `src/ipc/root.zig` (sockets, wire protocol, server/client I/O) and `src/ipc/preview_client.zig` (preview subcommand flag parsing and canonical rewriting). Important wire and parser contracts:

- Socket paths are capped below `max_socket_path_len` (104 bytes) so `sockaddr_un.sun_path` retains space for its NUL terminator on Linux and macOS.
- Request lines are plain UTF-8 command words ending in `\n`. Numeric float arguments reject `NaN`, `Inf`, and tokens longer than 128 bytes.
- Single-parameter grading commands (`brightness`, `contrast`, and all other `EditParam` slugs) dispatch through `intents.fromSlug`, clamp to `ParamSpec` bounds, and reject trailing extra tokens.
- `IpcCommand.toIntent()` maps direct commands to `AppIntent` and returns `null` for server-handled commands (`adjust`, `wait_load`, `screenshot`, `selections`, `preview`).
- `isAllowedWhenHidden` enforces an exhaustive switch allowing only `open`, `preview`, `selections`, `clear_selections`, `close`, and `quit` while a resident server window is hidden.
- `parsePreviewCommand` parses flags (`--clear`/`-c`, `--size`, `--format`, `--output`/`-o`, `--`) using `flagparse.FlagToken`. When `--size` and `--` are absent, it accepts legacy positional `W H <path>` dimensions, clamps sizes to `4096`, and rejects `\r` or `\n` in paths.
- Responses are single-line JSON objects emitted via `std.json.Stringify` so arbitrary paths and error strings are escaped safely.
- `isErrorResponse` scans the reply with `std.json.Scanner` through `.end_of_document` to read top-level `"ok"`, handling arbitrarily large valid JSON replies while rejecting malformed or truncated JSON.
- `readLineTimeout` and `readLineTimeoutAlloc` return `null` on clean initial EOF and `error.EndOfStream` on a mid-line disconnect. They return `error.Timeout` on deadline expiry and `error.BufferOverflow` past the buffer or 16 MiB cap.

## Testing

Run the isolated module tests:

```bash
zig build test-ipc
```

Run the registered fuzz target for command and JSON response parsing:

```bash
zig build fuzz -Dtest-filter="fuzz ipc" --fuzz=10K
```

The test suite covers:

- Parsing, aliases, `toIntent` mapping, and error paths across every `IpcCommand` variant (including `NaN`/`Inf` rejection and spaces in `open`/`screenshot`/`preview` paths).
- Preview flag syntax (`--size`, `--format`, `--output`, `--clear`, `--flag=value`, `--` separator, and positional `W H`).
- Exhaustive `isAllowedWhenHidden` coverage across all `IpcCommand` tags.
- `resolveDefaultSocketPath` precedence (`XDG_RUNTIME_DIR` over `UID`, missing environment error) and `SocketLock` mutual exclusion.
- Live Unix socket `readLineTimeout` and `readLineTimeoutAlloc` timeouts, multi-KB payloads, and mid-line EOF handling (skipped on Windows).
- Seeded property round-trips of `writePreviewLine`/`writeErrorLine` through `parseResponse` and `isErrorResponse`, plus the `std.testing.fuzz` parser target.
