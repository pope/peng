# ui

The `ui` module implements Peng's immediate-mode interface layout, widget composition, and deterministic draw-list hashing.

## Purpose and non-goals

This module turns a read-only frame snapshot (`UiViewModel`) into a pure-Zig immediate-mode draw list (`state.draw_list.UiDrawList`) and computes a whole-frame visual hash (`state.FrameHash`). It lays out the image viewport, crossfades, docked adjustment panel, floating HUD cards (`info`, `stats`, `atlas`), bottom title and snackbar bar, and command palette modal.

This module excludes direct or transitive SDL calls, shader compilation, GPU device initialization, wall-clock reads (time enters via `UiViewModel.current_time_ms`), input polling, and application state mutation. During layout, it writes only next-frame hit rectangles and scroll bounds onto `*state.InteractionState`.

## Dependencies and boundaries

Internal dependencies in `build.zig`: `geom`, `intents`, `palette`, `probe`, `state`, `triage`, and `vfs`.

Boundary invariants:

- `src/ui/` contains zero direct or transitive `gpu`, `sdl`, shader, or C-library imports.
- Layout functions read an immutable `UiViewModel` snapshot and write hit regions solely to `*state.InteractionState`.
- Textures are referenced as pure-Zig `state.TextureHandle` values paired with `state.TextureUploadId`, never raw SDL pointers or `*anyopaque`.
- Text measurement enters through the backend-agnostic `TextMeasurer` callback table in `text_utils.zig`.
- `ui` reads no clock; grace periods and animations use pre-computed values (`current_time_ms` and `anim_values`) from `UiViewModel`.

## Main public API

| Export                                                                                                                                                | Location                           | Role and lifetime                                                                                                                                                             |
| :---------------------------------------------------------------------------------------------------------------------------------------------------- | :--------------------------------- | :---------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `UiViewModel`, `UiImageSnapshot`, `UiAssetView`, `UiThumbnailSnapshot`, `CanvasTransition`, `ActiveImageDissolve`                                     | `view_model.zig` (root re-exports) | Immutable per-frame presentation snapshot, read-only image projection, and mutually exclusive transition state. Borrows slices and `*const PaletteState` valid for the frame. |
| `buildFrame`, `BuiltFrame`                                                                                                                            | `layout.zig`                       | Top-level entry point. Lays out panels, computes `frame_hash` and `needs_blur`, and returns the `state.draw_list.UiDrawList`.                                                 |
| `renderEditPanel`, `renderSlider`, `panel_width`                                                                                                      | `edit_panel.zig`                   | Docked photographic adjustment panel and slider rows with track, neutral notch, fill bar, thumb knob, and value reset.                                                        |
| `renderPalette`                                                                                                                                       | `palette.zig`                      | Centered command palette modal for file search, action search, directory navigation with scan badges, and numeric prompts.                                                    |
| `renderStatsOverlay`                                                                                                                                  | `stats.zig`                        | Floating translucent HUD cards for image metadata (`info`), per-phase frame metrics (`stats`), and glyph atlas inspection (`atlas`).                                          |
| `TextMeasurer`, `MeasuredSpan`, `MeasureTextUserData`, `measureText`, `truncateFilename`, `truncateFilenameMiddle`, `truncateDirectory`, `formatSize` | `text_utils.zig`                   | Logical-pixel text measurement and path truncation backed by the `TextMeasurer` callback table.                                                                               |
| `Color`, `withAlpha`, Catppuccin Mocha palette constants                                                                                              | `theme.zig`                        | Shared RGBA float colors (`0.0..255.0`) and alpha scaling helper.                                                                                                             |

Per-frame strings, fuzzy highlight spans, and `UiDrawList` commands allocate from `frame_allocator`, which the caller resets each frame.

## Key internals

File layout:

- `root.zig`: Module facade and root re-exports for `UiViewModel`, `UiImageSnapshot`, `UiAssetView`, `UiThumbnailSnapshot`, `CanvasTransition`, and `ActiveImageDissolve`.
- `view_model.zig`: Read-only snapshot helpers (`anim`, `currentIndex`, `currentMediaEntry`, `currentClassification`).
- `layout.zig`: Top-level `buildFrame`, viewport canvas, dissolve quads, empty and loading states, and bottom title and snackbar bar.
- `hash.zig`: Private whole-frame Wyhash (`computeDrawListHash`) over layout inputs, commands, and `ViewportParams`.
- `edit_panel.zig`: Docked side panel driven by `intents.EditDomain` and `intents.specs` with clipped scroll hit rects.
- `palette.zig`: Virtualized list rendering (`palette.VirtualWindow`), fuzzy match highlighting, and prompt validation feedback.
- `stats.zig`: `HudCard` deferred-background builder for `info`, `stats`, and `atlas` overlays.
- `widgets.zig`, `text_utils.zig`, `theme.zig`: Private pill badge and frosted surface helpers (`PillBadgeStyle`, `renderPillBadge`, `renderPillBadgeRight`, `renderFrostedSurface`), text truncation, and theme colors.

### Immediate-mode layout and hit registration

`buildFrame` calls `interaction.beginFrameLayout()` to clear prior hit rects. It computes docked edit panel width from `anim(.edit_panel)` and lays out panels in logical points using `geom.FRect` `RectCut` helpers (`cutLeft`, `cutRight`, `centered`).

Each panel records its logical hit bounds back onto `interaction`. Sliders clip hit rects to the scroll viewport, and a closing palette sets `captures_pointer = false` so clicks pass through. Floating HUD cards call `UiDrawList.reserve` before emitting rows, then call `set` afterward with the measured height.

### Canvas transitions and loading states

`CanvasTransition` keeps thumbnail crossfades and image dissolves mutually exclusive. During `.image_dissolve`, `renderDissolvePrevQuad` draws the outgoing full GPU texture with alpha `1 - p^2` under the incoming texture at alpha `p`. When no texture is resident, loading text stays hidden until `current_time_ms - start_time_ms` exceeds `state.loading_grace_period_ms`.

### Deterministic draw-list hashing

`computeDrawListHash` computes a 64-bit Wyhash over logical window size, DPI scale, and `ViewportParams` (pan, zoom, rotation, fit and scale modes, compare flag, and all edits). It then hashes every `UiCommand`, canonicalizing `-0.0` floats, texture raw handles, and `upload_id`. When `.atlas_preview` is present, it also mixes in `atlas_revision`.

`buildFrame` returns the resulting `FrameHash`, `needs_blur`, and `UiDrawList` for the host to translate into a `RenderPacket` and execute.

## Testing

Run the module unit suite with:

```bash
zig build test-ui
```

`test-ui` is pure Zig with zero SDL, GPU, or shader dependencies.

Pure tests cover:

- draw-list hash sensitivity to color, edits, `-0.0`, and atlas revisions (`hash.zig`)
- pill badge alignment and frosted surfaces (`widgets.zig`)
- scissor balance in the edit panel, slider and header hit-testing, and NaN safety (`edit_panel.zig`)
- palette click routing, closing passthrough, and file, action, and prompt modes (`palette.zig`)
- info, stats, and atlas overlay formatting and RAW container lookup (`stats.zig`)
- loading text formatting, grace periods, and crossfade/dissolve `TextureHandle` emission (`layout.zig`)
- font-free truncation and byte-size formatting (`text_utils.zig`)
