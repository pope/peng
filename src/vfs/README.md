# vfs

`vfs` provides pure-Zig filesystem navigation, CBZ/ZIP archive indexing and decompression, directory scanning, and RAW+JPEG file pair consolidation.

## Purpose and non-goals

This module models the displayable media entries and directory listings that Peng navigates. It handles local image files, stacked RAW+JPEG pairs, and pages stored inside `.cbz` archives through one discriminated union (`MediaEntry`). It also handles directory enumeration, symlink resolution, parent-path computation, and background folder counting.

`vfs` does not decode image pixels, parse EXIF metadata, manage caches, or talk to SDL or GPU APIs. It stops at raw file paths and decompressed archive byte buffers.

## Dependencies and boundaries

`vfs` is a pure `std` leaf module declared in `build.zig` with zero internal or C dependencies. It performs filesystem and archive I/O only through the caller-supplied `std.Io` handle and respects cooperative cancellation through `CancelCheck`, without coupling to worker thread types.

## Main public API

`src/vfs/root.zig` re-exports types and functions from `types.zig`, `cbz.zig`, and `dir_scan.zig`, plus media scanning entrypoints:

| Category                   | Key symbols                                                                                                                                            | Ownership and lifetime                                                                                                                                                         |
| :------------------------- | :----------------------------------------------------------------------------------------------------------------------------------------------------- | :----------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Media identity and entries | `MediaId`, `MediaEntry`, `FilePair`, `PairStreamTarget`, `ArchiveMediaEntry`, `ArchiveSeekInfo`, `ZipSeekOffsets`                                      | `MediaEntry` owns heap-allocated path strings. Clone with `entry.dupe(allocator)` and free with `entry.deinit(allocator)`. `MediaId` is a 4-byte `enum(u32)` with `.none = 0`. |
| Directory listings         | `DirectoryEntry`, `EntryScanState`, `EntryScanCounts`, `UnscannedDirectoryTarget`                                                                      | Callers free each `DirectoryEntry`'s `name` and non-empty `full_path`. Free target slices from `collectUnscannedDirectoryTargets` via `freeUnscannedDirectoryTargets`.         |
| Classification predicates  | `isImageFile`, `isRawFile`, `isCbzFile`                                                                                                                | Borrow input slices and reject AppleDouble (`._*`) basenames.                                                                                                                  |
| Scanning and cancellation  | `scanTargetMediaEntries`, `scanDirectoryMediaEntries`, `scanDirectoryEntries`, `scanFolderContents`, `collectUnscannedDirectoryTargets`, `CancelCheck` | Appends owned entries to caller-provided `ArrayList`s. `scanDirectoryEntries` rolls back newly appended items on OOM.                                                          |
| CBZ archive access         | `scanCbzImageEntries`, `decompressCbzMediaEntry`, `DecompressCbzResult`, `max_cbz_entry_bytes`                                                         | `decompressCbzMediaEntry` allocates `result.bytes` with the caller's allocator; the caller frees `result.bytes`.                                                               |
| Path helpers               | `trimTrailingSeparators`, `getParentDirBuf`, `getStaticChildBasename`, `getChildBasename`, `resolveEntryKind`                                          | Slice into caller input or caller-supplied scratch buffers (`buf`) with zero heap allocation.                                                                                  |

## Key internals

File layout under `src/vfs/`:

- `root.zig`: public facade, `scanDirectoryMediaEntries`, `scanTargetMediaEntries`, and in-place RAW+JPEG pair consolidation.
- `types.zig`: core unions (`MediaEntry`, `DirectoryEntry`, `EntryScanState`), `MediaId`, `CancelCheck`, and case-insensitive extension checks.
- `cbz.zig`: ZIP central-directory indexing, segment-wise natural path sorting, and O(1) indexed or fallback unindexed decompression.
- `dir_scan.zig`: lexical and `realPath`-backed path helpers, symlink resolution, directory listing, and folder/CBZ content counting.

Important invariants and implementation details:

- RAW+JPEG pair consolidation: `scanDirectoryMediaEntries` sorts entries case-insensitively by basename, then scans contiguous same-stem blocks in place. It pairs RAW and JPEG files even when another format (such as `.bmp`) sorts between them, and supports multiple pairs sharing one stem.
- O(1) CBZ indexing: `scanCbzImageEntries` records `ZipSeekOffsets` from central directory headers using a 64 KB stack reader buffer. It sorts pages with `naturalPathLessThanIgnoreCase`, comparing arbitrary-length ASCII digit runs by numeric value. Case-insensitive and raw byte tie-breakers guarantee a strict total order.
- CBZ decompression buffers: `decompressCbzMediaEntry` uses a 128 KB stack file-reader buffer and a 64 KB `flate` history window. It caps entries at `max_cbz_entry_bytes` (256 MB) and supports partial prefix reads via `max_bytes`.
- Symlink and hidden-file policy: `resolveEntryKind` skips hidden symlinks (`.` prefix) and returns `null` for broken or inaccessible links. `scanDirectoryEntries` and `scanFolderContents` exclude hidden subdirectories, and every predicate rejects AppleDouble `._*` files.

## Testing

Run unit tests with:

```bash
zig build test-vfs
```

Run the registered CBZ fuzz target with:

```bash
zig build fuzz -Dtest-filter=vfs --fuzz=10K
```

The test suite uses committed fixtures (`testfiles/sample.cbz`, `testfiles/images/`) and self-cleaning `std.testing.tmpDir` trees, including synthetic ZIP archives built in memory. OOM fault injection via `std.testing.checkAllAllocationFailures` covers `MediaEntry.dupe`, `collectUnscannedDirectoryTargets`, and `scanDirectoryEntries`. Other tests verify symlink handling, corrupt-CBZ error mapping, natural-order total-order invariants, and a 64-iteration PRNG property loop. The registered fuzz target is `fuzz vfs cbz natural path total order and archive split`.
