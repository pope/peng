# palette

Unmanaged command palette, file search, directory navigator, and fuzzy match highlighting state for Peng. This module implements modal lifecycle state, ASCII fuzzy scoring via `fuzzig`, virtualized scroll math, and UTF-8 query editing with zero UI or filesystem dependencies.

## Purpose and non-goals

`palette` owns the data model and fuzzy matching logic shared by the GUI and TUI command palettes.

What this module owns:

- Modal lifecycle state (`PaletteLifecycle`) coupling visibility and active mode across open, closing, and closed transitions.
- Fuzzy search scoring and ranking for actions, media files (including RAW+JPEG pairs), and directory entries.
- Query editing (printable text insertion, UTF-8 codepoint deletion, word deletion, clear) and selection navigation/paging.
- Path history for the directory navigator, arena-backed entry ownership, O(1) worker handoff, and atomic scan generation counters.
- Static modal metadata (`PaletteConfig`), scroll clamping, virtualized viewport slicing (`VirtualWindow`), and match highlight partitioning.

What this module excludes:

- Background directory scanning and filesystem I/O.
- Rendering, text styling, and layout drawing.
- Keystroke polling and intent execution.

## Dependencies and boundaries

`build.zig` declares two internal dependencies (`intents`, `vfs`) and one external Zig package (`fuzzig`). The module is pure Zig with zero SDL, GPU, or C dependencies.

Callers mutate `PaletteState` on a single owner thread. Two atomic fields (`dir_scan_generation` and `active_dir_scans`) synchronize cancellation and active-scan status with background directory scan workers.

## Main public API

| Symbol                                                                 | Role and ownership                                                                                                                                                                                                                  |
| :--------------------------------------------------------------------- | :---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `PaletteLifecycle`                                                     | Tagged union (`.closed`, `.open: ActivePaletteMode`, `.closing: ActivePaletteMode`).                                                                                                                                                |
| `PaletteState`                                                         | Main unmanaged modal state holding query, matches, navigation paths, `dir_items`, `dir_arena`, atomic scan counters, and lazy `fuzzig.Ascii` searcher. Caller passes `allocator` to `init`, `deinit`, and mutating methods.         |
| `PaletteState` lifecycle methods                                       | `isOpen`, `visibleMode`, `openMode`, `isAcceptingInput`, `beginClose`, `reset`, and `shrinkToWarmCapacity`.                                                                                                                         |
| `PaletteState` matching and editing                                    | `rebuildMatches`, `rebuildActionMatches`, `rebuildDirectoryMatches`, `rebuildFileMatches`, `moveSelectionUp`/`Down`, `pageSelectionUp`/`Down`, `appendPrintableText`, `deleteCharBackward`, `deleteWordBackward`, and `clearQuery`. |
| `PaletteState` directory handoff                                       | `beginDirectoryLoad` (returns `DirectoryLoadSpec`), `applyLoadedDirectory` (O(1) arena transfer), `applyFolderScan`, and `clearDirItems`.                                                                                           |
| `PaletteConfig`, `getPaletteConfig`, `palette_viewport_height_logical` | Static titles, placeholders, item heights, and scroll clamping (`resolveScrollOffsetY`).                                                                                                                                            |
| `FuzzyHighlighter`, `PaletteState.initWindowHighlighter`               | Wraps `fuzzig.Ascii` for renderer highlight queries (`matchText`, `matchFileItem`). Caller frees `matchFileItem`'s `ArrayList(usize)` and calls `deinit`.                                                                           |
| `VirtualWindow`                                                        | Computes overscanned `[start_idx, end_idx)` item range for virtualized scrolling via `compute`.                                                                                                                                     |
| `TextChunk`, `partitionHighlightedText`, `remapMiddleTruncatedMatches` | Splits strings into UTF-8-safe matched/unmatched spans and remaps indices across middle truncation (`...`). Caller frees returned slices.                                                                                           |

## Key internals

The entire module lives in `src/palette/root.zig`.

`dir_items` and all its entry strings live inside `dir_arena`. `clearDirItems` resets `dir_arena` while retaining up to 64 KiB; `shrinkToWarmCapacity` frees the arena completely and drops oversized match buffers (> 64 capacity) and searchers (`max_haystack > 64`). `applyLoadedDirectory` swaps a worker's `ArenaAllocator` and `ArrayList(DirectoryEntry)` into `PaletteState` in O(1) and reinitializes the caller's handles so event teardown is a no-op.

Both `beginDirectoryLoad` and `applyLoadedDirectory` copy incoming paths into stack-first temporary buffers (`BufferFirstAllocator`) and pre-reserve target capacities before mutating state. This keeps OOM failures rollback-safe, while `assignSliceOverlapSafe` (`@memmove`) handles aliased subslices. Navigating to a `.cbz` path normalizes to its parent directory; navigating upward from `.` sets `needs_child_resolve = true`.

`getSearcher` lazily allocates `fuzzig.Ascii` (minimum 64 haystack by 16 needle) and independently doubles only the dimension that overflows. Empty queries short-circuit without allocating a searcher. Action search filters out `gui_only` items when `hide_gui_only_actions` is set. File search scores the primary basename, any companion JPEG basename, and the literal `"RAW+JPG"` tag for pairs, keeping the maximum score.

`FuzzyHighlighter.matchFileItem` scores companion JPEG names and `"RAW+JPG"` before calling `scoreMatches(basename, ...)` because `fuzzig` reuses a single traceback buffer. When the companion JPEG scores highest, only indices within the shared case-insensitive stem prefix are highlighted; when the tag wins, no basename characters are highlighted.

`partitionHighlightedText` groups full multi-byte UTF-8 codepoints and merges adjacent chunks with identical match flags. It trims leading and trailing ASCII whitespace from matched runs while keeping internal whitespace. `deleteCharBackward` pops UTF-8 continuation bytes until removing the lead byte; `deleteWordBackward` stops at whitespace, `/`, and `\`. `getPaletteConfig` looks up all 13 `EditParam` prompt configs from a comptime table built from `intents.specs`.

## Testing

Run isolated unit tests with:

```sh
zig build test-palette
```

Unit tests cover lifecycle transitions, empty-query fast paths, and fuzzy scoring for actions, files, pairs, and directories (including `hide_gui_only_actions`). They check searcher growth parity against reference `fuzzig.Ascii`, `PaletteConfig.resolveScrollOffsetY`, and `VirtualWindow.compute`.

Directory tests cover `beginDirectoryLoad` and `applyLoadedDirectory`, including root `/`, `.cbz` paths, subslice aliasing, and O(1) arena transfer. Remaining tests cover `FuzzyHighlighter.matchFileItem`, UTF-8-safe `partitionHighlightedText`, `remapMiddleTruncatedMatches`, selection paging, UTF-8 query editing, `applyFolderScan`, and OOM rollback via `checkAllAllocationFailures` and `FailingAllocator`. No fuzz targets are registered for `palette`.
