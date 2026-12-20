# ui

The `ui` module implements Peng's immediate-mode interface layout, widget composition, draw-list hashing, and 2-pass render packet translation.

## Purpose and non-goals

This module turns a read-only frame snapshot (`UiViewModel`) into immediate-mode draw commands (`UiDrawList`). It computes a whole-frame visual hash and builds GPU vertices, instanced SDF quads, and draw batches (`RenderPacket`). It lays out the image viewport, crossfades, docked adjustment panel, floating HUD cards (`info`, `stats`, `atlas`), bottom title and snackbar bar, and command palette modal.

This module excludes direct SDL calls, wall-clock reads (time enters via `UiViewModel.current_time_ms`), input polling, GPU device initialization, and application state mutation. During layout, it writes only next-frame hit rectangles and scroll bounds onto `*state.InteractionState`.

## Dependencies and boundaries

Internal dependencies in `build.zig`: `geom`, `gpu`, `intents`, `palette`, `probe`, `state`, `triage`, and `vfs`.

Boundary invariants:

- `src/ui/` contains zero direct SDL imports and zero C-library imports.
- Layout functions read an immutable `UiViewModel` snapshot and write hit regions solely to `*state.InteractionState`.
- Textures cross from `ui` to `gpu` as `gpu.TextureRef` values paired with `state.TextureUploadId`, never raw SDL pointers or `*anyopaque`.
- `ui` reads no clock; grace periods and animations use pre-computed values (`current_time_ms` and `anim_values`) from `UiViewModel`.
- Transitive dependencies on SDL and compiled shaders enter through `gpu` (for `FontMeasurer`, `RenderResources`, `PacketBuildContext`, and `executeFrame`).

## Main public API

| Export                                                                                                                | Location                           | Role and lifetime                                                                                                                                                             |
| :-------------------------------------------------------------------------------------------------------------------- | :--------------------------------- | :---------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `UiViewModel`, `UiImageSnapshot`, `UiAssetView`, `UiThumbnailSnapshot`, `CanvasTransition`, `ActiveImageDissolve`     | `view_model.zig` (root re-exports) | Immutable per-frame presentation snapshot, read-only image projection, and mutually exclusive transition state. Borrows slices and `*const PaletteState` valid for the frame. |
| `renderFrame`                                                                                                         | `layout.zig`                       | Top-level entry point. Lays out panels, hashes the draw list, and calls `gpu.pass.executeFrame`. Returns `gpu.pass.FramePassResult`.                                          |
| `UiDrawList`, `UiCommand`, `CommandPayload`, `buildRenderPacket`, `hasBlurredSurface`                                 | `renderer.zig`                     | Flat immediate-mode command buffer and Pass 1 packet builder. Commands and `RenderPacket` slices allocate from `frame_allocator`.                                             |
| `renderEditPanel`, `renderSlider`, `panel_width`                                                                      | `edit_panel.zig`                   | Docked photographic adjustment panel and slider rows with track, neutral notch, fill bar, thumb knob, and value reset.                                                        |
| `renderPalette`                                                                                                       | `palette.zig`                      | Centered command palette modal for file search, action search, directory navigation with scan badges, and numeric prompts.                                                    |
| `renderStatsOverlay`                                                                                                  | `stats.zig`                        | Floating translucent HUD cards for image metadata (`info`), per-phase frame metrics (`stats`), and glyph atlas inspection (`atlas`).                                          |
| `MeasureTextUserData`, `measureText`, `truncateFilename`, `truncateFilenameMiddle`, `truncateDirectory`, `formatSize` | `text_utils.zig`                   | Logical-pixel text measurement and path truncation backed by `gpu.text_cache.FontMeasurer`.                                                                                   |
| `Color`, `withAlpha`, Catppuccin Mocha palette constants                                                              | `theme.zig`                        | Shared RGBA float colors (`0.0..255.0`) and alpha scaling helper.                                                                                                             |

Per-frame strings, fuzzy highlight spans, `UiDrawList` commands, and `RenderPacket` arrays allocate from `frame_allocator`, which the caller resets each frame. `gpa_allocator` is forwarded to `gpu.pass.executeFrame` only for persistent glyph entries in `TextCache`.

## Key internals

File layout:

- `root.zig`: Module facade and root re-exports for `UiViewModel`, `UiImageSnapshot`, `UiAssetView`, `UiThumbnailSnapshot`, `CanvasTransition`, and `ActiveImageDissolve`.
- `view_model.zig`: Read-only snapshot helpers (`anim`, `currentIndex`, `currentMediaEntry`, `currentClassification`).
- `layout.zig`: Top-level `renderFrame`, viewport canvas, dissolve quads, empty and loading states, and bottom title and snackbar bar.
- `renderer.zig`: `UiDrawList` command API and Pass 1 translation to `RenderPacket`.
- `hash.zig`: Private whole-frame Wyhash (`computeDrawListHash`) over layout inputs, commands, and `ViewportParams`.
- `edit_panel.zig`: Docked side panel driven by `intents.EditDomain` and `intents.specs` with clipped scroll hit rects.
- `palette.zig`: Virtualized list rendering (`palette.VirtualWindow`), fuzzy match highlighting, and prompt validation feedback.
- `stats.zig`: `HudCard` deferred-background builder for `info`, `stats`, and `atlas` overlays.
- `widgets.zig`, `text_utils.zig`, `theme.zig`: Private pill badge and frosted surface helpers (`PillBadgeStyle`, `renderPillBadge`, `renderPillBadgeRight`, `renderFrostedSurface`), text truncation, and theme colors.

### Immediate-mode layout and hit registration

`renderFrame` calls `interaction.beginFrameLayout()` to clear prior hit rects. It computes docked edit panel width from `anim(.edit_panel)` and lays out panels in logical points using `geom.FRect` `RectCut` helpers (`cutLeft`, `cutRight`, `centered`).

Each panel records its logical hit bounds back onto `interaction`. Sliders clip hit rects to the scroll viewport, and a closing palette sets `captures_pointer = false` so clicks pass through. Floating HUD cards call `UiDrawList.reserve` before emitting rows, then call `set` afterward with the measured height.

### Canvas transitions and loading states

`CanvasTransition` keeps thumbnail crossfades and image dissolves mutually exclusive. During `.image_dissolve`, `renderDissolvePrevQuad` draws the outgoing full GPU texture with alpha `1 - p^2` under the incoming texture at alpha `p`. When no texture is resident, loading text stays hidden until `current_time_ms - start_time_ms` exceeds `state.loading_grace_period_ms`.

### 2-pass `RenderPacket` translation

`buildRenderPacket` scales logical command rects by `DpiScale` to physical pixels. It maintains a nested scissor stack clipped to viewport bounds and skips invisible scissored commands early. Rectangles, borders, drop shadows, and analytic close icons emit 64-byte `UiQuadInstance` records for the SDF shader.

Text runs read ASCII glyphs from direct `FontSizePage` tables and rasterize misses into the open `CopyPass` via `gpu.glyph_upload`. If an atlas reset bumps `reset_epoch`, the text loop refreshes its cached page pointer. Runs with `optical_center` shift glyph vertices vertically using ink bounds, and contiguous compatible draws merge via `gpu.pass.addBatch`.

### Deterministic draw-list hashing

`computeDrawListHash` computes a 64-bit Wyhash over logical window size, DPI scale, and `ViewportParams` (pan, zoom, rotation, fit and scale modes, compare flag, and all edits). It then hashes every `UiCommand`, canonicalizing `-0.0` floats, texture raw handles, and `upload_id`. When `.atlas_preview` is present, it also mixes in `atlas_revision`.

`renderFrame` passes the resulting `FrameHash` to `gpu.pass.executeFrame` as `.skip_if_matching` (or `.force_and_record` when `force_present` is true). Identical frames skip GPU submission.

## Testing

Run the module unit suite with:

```bash
zig build test-ui
```

`test-ui` depends on `shaders` because three tests create headless GPU textures and execute `buildRenderPacket` and `executeFrame`.

Pure tests cover:

- draw-list accumulation and blur detection (`renderer.zig`)
- draw-list hash sensitivity to color, edits, `-0.0`, and atlas revisions (`hash.zig`)
- pill badge alignment and frosted surfaces (`widgets.zig`)
- scissor balance in the edit panel, slider and header hit-testing, and NaN safety (`edit_panel.zig`)
- palette click routing, closing passthrough, and file, action, and prompt modes (`palette.zig`)
- info, stats, and atlas overlay formatting and RAW container lookup (`stats.zig`)
- loading text formatting and grace periods (`layout.zig`)
- font-free truncation and byte-size formatting (`text_utils.zig`)

GPU-backed tests in `layout.zig` and `renderer.zig` verify crossfade, dissolve, and `TextureRef` batch emission. They skip cleanly when no GPU device is available.
