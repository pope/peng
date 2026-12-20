# triage

Pure photo triage classification, 256-bit SIMD visibility filtering, and persistent selection export for Peng. This module tracks pick and reject flags across directories, RAW+JPEG pairs, and CBZ archives.

## Purpose and non-goals

`triage` manages pick and reject flags, filtered navigation queries, and selection serialization.

What this module owns:

- Compact 1-byte `Classification` flags (`.unflagged`, `.pick`, `.reject`) and five `ViewMode` filters.
- 256-bit SIMD scanning for forward search, backward search, visible position counting, and circular neighbor lookup.
- Persistent path-keyed classification storage in `TriageMap` across directory reloads and archive visits.
- JSON and tab-separated (TSV) selection export including selections made outside the active playlist.

What this module excludes:

- Filesystem deletion, moving, or copying of picked or rejected files.
- Playlist ownership, image indexing, and UI rendering.
- Keyboard shortcut bindings and IPC transport framing.

## Dependencies and boundaries

`build.zig` declares one internal dependency (`vfs` for `MediaEntry`) and zero external or C libraries. The module performs no filesystem I/O and has no SDL or GPU imports.

`TriageMap` holds no internal locks and expects single-threaded access from its owner.

## Main public API

| Symbol                                                                                                                             | Role and ownership                                                                                                                                                                                                         |
| :--------------------------------------------------------------------------------------------------------------------------------- | :------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `Classification`                                                                                                                   | `enum(u2)` (`.unflagged`, `.pick`, `.reject`), stored as 1 byte per element in flat arrays. Provides `label` and `exportPrefix`.                                                                                           |
| `ViewMode`                                                                                                                         | `enum(u8)` (`.default`, `.unflagged`, `.picks`, `.rejects`, `.all`). Provides `matches`, `cycle`, `label`, and `badgeText`.                                                                                                |
| `NavDirection`                                                                                                                     | Travel direction hint (`.forward` or `.backward`) used to order prefetch candidates.                                                                                                                                       |
| `VisibleNeighbors`                                                                                                                 | Circular visible indices (`current`, `next_1`, `prev_1`, `next_2`, `prev_2`). Provides `fromRawIndex`, `stepDistance`, and `collectUnique`.                                                                                |
| `TriageMap`                                                                                                                        | Persistent triage store holding `path_classifications`, `classification_arena`, `view_mode`, `pick_count`, and `reject_count`. Caller passes `allocator` to `init`, `deinit`, `registerEntry`, and `updateClassification`. |
| `TriageMap.lookupEntry`, `registerEntry`, `updateClassification`                                                                   | Synchronizes active playlist slots, `pick_count`/`reject_count`, and persisted arena-backed path keys.                                                                                                                     |
| `TriageMap.clearAll`, `resetActiveCounts`                                                                                          | Clears all active and persisted flags (retaining up to 64 KiB in the arena), or zeroes active counters during playlist reloads.                                                                                            |
| `TriageMap.visibleCount`, `visiblePosition`, `findClosestVisible`, `peekNextVisible`, `peekPrevVisible`, `computeVisibleNeighbors` | O(1) visible count and SIMD-accelerated filtered navigation over a caller-provided `[]const Classification` slice.                                                                                                         |
| `TriageMap.writeSelectionsJson`, `writeSelectionsTsv`                                                                              | Streams active and external pick/reject paths to `*std.Io.Writer` as JSON (`{"ok":true,"picks":[...],"rejects":[...]}\n`) or TSV rows (`PICK\t<path>\n`).                                                                  |

## Key internals

The entire module lives in `src/triage/root.zig`.

All visibility scans operate directly on a flat `[]const Classification` slice cast to `[]const u8`. Forward search (`findNextVisibleInRange`), backward search (`findPrevVisibleInRange`), and prefix counting (`countVisibleInRangeSimd`) process 32 bytes per step using `@Vector(32, u8)`. Each comparison bitcasts to a `u32` mask and resolves matches with `@ctz`, `@clz`, or `@popCount`, falling back to scalar loops for remainders.

`.default` checks inequality against `.reject`, while `.picks`, `.rejects`, and `.unflagged` check equality. `.all` returns in O(1), and `visibleCount` runs in O(1) via saturating subtraction on `pick_count` and `reject_count`.

`TriageMap` persists classifications in a `StringArrayHashMapUnmanaged(Classification)` whose string keys live in `classification_arena`. Key mapping depends on the `MediaEntry` variant:

- `.filesystem` stores a single path key.
- `.pair` stores both `raw_path` and `jpeg_path` so flags persist even if pairing changes. Lookups check `raw_path` first, then `jpeg_path`.
- `.archive_entry` stores `"<archive_path>#<entry_name>"`. Lookups and removals use `ArchiveKeyAdapter` with Wyhash to avoid heap allocation on the query path.

Clearing a flag removes its key from the hash map with `orderedRemove`, while `clearAll` resets the arena with a 64 KiB retention limit.

When exporting JSON or TSV, active playlist entries emit first, followed by persisted external keys from other directories or archives. `ExternalKeyFilter` skips active keys using a 4096-bit `std.StaticBitSet` when the map holds at most 4096 keys and archive keys fit in a 1024-byte stack buffer. Otherwise it falls back to linear matching against active entries.

## Testing

Run isolated unit and property tests with:

```sh
zig build test-triage
```

Unit tests cover 32-byte SIMD boundaries (`0`, `31`, `32`, `33`, `63`, `64`, `65`), `TriageMap` lifecycle operations, and the 64 KiB arena reset cap. They also cover pair and archive key sync, JSON escaping, TSV export, oversized archive keys (> 1024 bytes), `VisibleNeighbors` deduplication, and `ViewMode` transitions.

A deterministic property test runs 256 seeded iterations across edge lengths (`0`..`97`) and biased distributions, checking every SIMD scanner and full circular walk against scalar oracles. One fuzz target is registered in `build.zig` under `zig build fuzz --fuzz=10K`:

- `fuzz triage SIMD filter vs scalar oracle`
