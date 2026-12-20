# Systems Architecture & Execution Patterns Reference

For module boundaries, file layouts, and public APIs, see
[`src/README.md`](../../../../src/README.md) and the per-module READMEs linked
below. This reference captures non-obvious execution, memory, and SIMD recipes.

## System Pass Pipeline & Isolation

See [`src/app/README.md`](../../../../src/app/README.md) for the full Phase 2a
/ Phase 2b pass order inside `runUpdatePhase` (`src/app/systems/root.zig`).

- **Zero Inter-System Calls**: Systems never call each other directly; they
  communicate strictly by mutating `AppState` or pushing `AppIntent` values to
  `state.pending_intents`.
- **Phase Timing Split**: `runUpdatePhase` returns `UpdatePhaseTimings`
  (`intents_ms` for Phase 2a ingestion + intent reduction, `sync_ms` for Phase
  2b window/upload/cache sync + post-update settle).
- **System Docstrings**: Prefix every public system entry point (`pub fn sysXxx`)
  with a concise `/// System Pass: ...` docstring; keep internal helpers private.

______________________________________________________________________

## Frame Arena Lifetimes & `UiDrawList` String Invariants

- **LIFO Intra-Frame Rewinding**: Systems use `ctx.frame_allocator` for
  transient allocations and release scratch buffers via
  `defer ctx.frame_allocator.free(slice)` or
  `defer list.deinit(ctx.frame_allocator)`. Zig's `std.heap.ArenaAllocator`
  rewinds its bump pointer when the latest allocation is freed, letting later
  systems reuse that space without arena block growth.
- **Frame-Arena Strings for `UiDrawList`**: `list.addText` and
  `list.addTextRuns` store slice references (`[]const u8`) read later during
  `buildRenderPacket`. NEVER format dynamic labels into local stack buffers
  (`var buf: [32]u8 = undefined`) that expire before packet building; always
  format into `frame_allocator` (`try frame_allocator.print(...)`).
- **Capacity Retention**: Interactive resets (`clearIntents()`,
  `PaletteState.reset()`) retain unmanaged capacities via
  `clearRetainingCapacity()`, while directory arenas reset with fixed warm caps
  (`64 KiB` in [`src/palette/README.md`](../../../../src/palette/README.md),
  `256 KiB` in [`src/state/README.md`](../../../../src/state/README.md)).

______________________________________________________________________

## `ImageCache` `SlotBound` & `swapRemove` Safety

See [`src/cache/README.md`](../../../../src/cache/README.md) for `ImageCache`
SoA storage, `MediaId` keys, and job epochs.

- **Key-Return Envelope Invariant**: `SlotBound(T).resolve(&state.cache)`
  returns a validated `ImageCacheKey` rather than a raw `*CacheEntry` pointer
  because `enforceVramBudget` uses `swapRemove`, which relocates the tail slot
  and invalidates interior pointers.
- Read slot state by value via `state.cache.getEntry(key)` and scope mutable
  pointer borrows (`state.cache.get(key)`) to leaf blocks with no intervening
  evictions or removals.

______________________________________________________________________

## Read-Only View Snapshots & Phase 3 Timing Math

See [`src/ui/README.md`](../../../../src/ui/README.md) and
[`src/gpu/README.md`](../../../../src/gpu/README.md) for `UiViewModel`,
`computeDrawListHash`, and `executeFrame`.

- **Clock-Free UI & Timing Subtraction**: `src/ui/` reads no OS clock.
  `executeFrame` brackets `win.waitAndAcquireSwapchainTexture` as
  `swapchain_wait_ms`, derives active CPU
  `gpu_encode_ms = total_pass_ms -| swapchain_wait_ms`, and stamps
  `swapchain_present_ts` on swapchain `cmd_buf.submit()`.
- `updateFrame` (`src/viewer.zig`) measures total Phase 3 duration with
  `std.Io.Clock.awake.now(app_state.io)`, derives
  `ui_layout_ms = @max(0.0, phase3_total_ms - pass_timings.total_pass_ms)`,
  and records all phases into `frame_metrics` (`FrameSample.totalMs()` excludes
  `swapchain_wait_ms`).
- Call `app_state.frame_metrics.present.settle(input.now_ms)` before
  `buildUiViewModel`, and only gather `snapshotStats()` / `snapshotMetrics()`
  when HUD panels are visible.

______________________________________________________________________

## Branchless Orthogonal Orientation (`enum(u2)`)

See [`src/probe/README.md`](../../../../src/probe/README.md) for EXIF probing.
Collapse the 8 TIFF orientation tags into a 1-byte `enum(u2)` for branchless
arithmetic and single-bit dimension swaps:

```zig
pub const Orientation = enum(u2) {
    normal = 0,
    rotate_90 = 1,
    rotate_180 = 2,
    rotate_270 = 3,

    pub fn fromTiff(val: u16) Orientation {
        return switch (val) {
            6, 7 => .rotate_90,
            3, 4 => .rotate_180,
            8, 5 => .rotate_270,
            else => .normal,
        };
    }

    pub inline fn toDegrees(self: Orientation) f32 {
        return @as(f32, @floatFromInt(@backingInt(self))) * 90.0;
    }

    pub inline fn isDimensionSwapped(self: Orientation) bool {
        return (@backingInt(self) & 1) != 0;
    }
};
```

______________________________________________________________________

## Resident `--server` Mode & Hidden-Window Invariants

See [`src/intents/README.md`](../../../../src/intents/README.md) for the
`actions.zig` 4-way capability projection and
[`src/thumbencode/README.md`](../../../../src/thumbencode/README.md) and [`src/preview/README.md`](../../../../src/preview/README.md) for
`DisplayState` / `DisplayBackend`.

- In resident `--server` mode, `AppState.hideWindow()` transitions `display` to
  `.hidden`, clears `ImageCache`, shrinks `directory_arena` and
  `PaletteState.dir_arena`, cancels pending screenshots, and sleeps via
  `.wait_indefinite` while keeping the GPU device, pipelines, and
  `path_classifications` warm.
- While `.hidden`, `sysExecuteIpcCommands` rejects non-whitelisted commands
  with `{"ok":false,"error":"WindowHidden"}` and permits only
  `IpcCommand.isAllowedWhenHidden()` (`open`, `preview`, `selections`,
  `clear_selections`, `close`, `quit`).

______________________________________________________________________

## 256-Bit SIMD Triage Scanning & `posOfId` Fast Path

See [`src/triage/README.md`](../../../../src/triage/README.md) for `TriageMap`
and [`src/state/README.md`](../../../../src/state/README.md) for
`MultiArrayList(MediaItem)` snapshot slices (`MediaItemSlice`).

- **Forward Search (`findNextVisibleInRange`)**: Scan 32-byte chunks of
  `[]const Classification` with `@Vector(32, u8)`, bitcast the match mask to
  `u32` (`@as(u32, @bitCast(matches))`), and resolve the lowest lane via
  `@ctz(mask)` (single `TZCNT`/`BSF`).
- **Backward Search Underflow Guard (`findPrevVisibleInRange`)**: In reverse
  chunk loops (`while (cur >= 32)`), return `null` immediately when
  `chunk_start == 0` has no matches — never fall through to a scalar tail over
  elements already verified by SIMD:
  ```zig
  if (chunk_start == 0) return null;
  cur -= 32;
  ```
- **Hardware Popcount (`countVisibleInRangeSimd`)**: Accumulate visible counts
  via `@popCount(@as(u32, @bitCast(matches)))` (< 350 CPU cycles for 10,000
  items).
- **O(1) `posOfId` Hints + SIMD Fallback**: `NavigationState.posOfId` checks
  `out_of_order_slot`, then sequential (`id -% first_seq_id`) and single-file
  shifted (`delta +| 1`) probes before falling back to an 8-wide
  `@Vector(8, u32)` scan (`@bitCast` to `u8`, `@ctz(mask)`).

______________________________________________________________________

## Declarative Snackbar Rules (`src/state/snackbar.zig`)

See [`src/state/README.md`](../../../../src/state/README.md) for `SnackbarState`
(`max_snackbar_len = 64` fixed buffer, zero heap allocations) and
`default_snackbar_rules`.

- **Action-Aware & Advance-Aware Classification Feedback**: When marking Reject
  in Default view filters out the active image and advances the cursor, NEVER
  derive snackbar text by inspecting the post-advance active image. Derive it
  from the executed intent and `classification_advanced`:
  - Advanced away: `"Previous image flagged as rejected"`
  - Remained on screen: `"Flagged as Pick"` / `"Flagged as Reject"`
  - Action in 0-item filter: `"No image to classify"`

______________________________________________________________________

## Tagged Union Hierarchy & Prompt Collapse

See [`src/intents/README.md`](../../../../src/intents/README.md) and
[`src/palette/README.md`](../../../../src/palette/README.md) for `AdjustIntent`,
`EditParam`, `specs`, `PaletteMode`, `PromptKind`, and `PaletteLifecycle`.

- Group multi-parameter domains into nested tagged unions (`AdjustIntent`,
  `PromptKind.edit_param`) and query `intents.getSpec(param)` as the single
  source of truth for clamping, snapping, and formatting instead of duplicating
  13-arm switches across `intents`, `palette`, `ui`, and `app`.
- Format nested `.set_palette` literals with trailing commas on outer levels so
  closing braces never stack (`} } },` is forbidden).

______________________________________________________________________

## Overlapped I/O & Software-First Boot (`src/main.zig`, `src/viewer.zig`)

See [`src/sdl/README.md`](../../../../src/sdl/README.md) for
`SoftwarePresenter` (`wl_shm` / `SDL_WindowSurface`) and
[`src/gpu/README.md`](../../../../src/gpu/README.md) for lazy pipeline init.

1. **Core SDL Init First**: `gpu.graphics.initSdlCore` initializes
   `SDL_INIT_VIDEO | SDL_INIT_EVENTS` and `TTF_Init` before state construction
   so early workers can build surfaces and call `workers.wakeMainThread`.
2. **Pinned In-Place State Before Spawning**: `AppGraphicsAndState.init` pins
   `self.state` at its final stack address before `openPath` / `readPipedStdin`
   spawns workers (preventing by-value returns from invalidating worker pointers
   to `workers`, `cache.generation`, and `active_file_scans`).
3. **`GpuState.deferred` Intent**: Starts `state.gpu_state = .deferred`
   (`isEnabled() == true`, `device() == null`) so early decode workers keep raw
   RGB24 surfaces for GPU compute unpack while ensuring `state.deinit()` never
   touches unowned GPU handles on startup failure.
4. **Software-First Window Presentation & Async GPU Handoff**: Interactive
   windowed launches present slot 0 via `sdl.SoftwarePresenter` (~11.5 ms on
   Wayland) while `AsyncGpuInit` runs `SDL_CreateGPUDevice` (`PREFERLOWPOWER`)
   off-thread. On completion, `sdl.events.pushUserEvent()` wakes the loop so
   `tryCompleteAsyncGpuInit` tears down `SoftwarePresenter`, claims the window,
   runs `initGpuResources`, and transitions `.software_boot` -> `.gpu_ready`.
