# intents

Pure, data-driven schema for Peng application intents, photographic grading parameters, normalized keyboard keys, and the unified capability registry. Other modules project UI palette entries, keyboard shortcuts, startup CLI flags, and IPC help descriptions from this single package.

## Purpose and non-goals

The `intents` module defines Peng's command vocabulary, grading parameter metadata, and capability registry for windowed, terminal, CLI, and remote-control callers. It owns:

- The `AppIntent` and `AdjustIntent` tagged unions for discrete user actions.
- Scaling presets (`ZoomPreset`), GPU resampling filters (`TextureScaleMode`), and palette mode unions (`PaletteMode`, `ActivePaletteMode`, `PromptKind`).
- Compile-time metadata, clamping, snapping, slug lookup, and display formatting for all 13 photographic adjustments (`EditParam`, `ParamSpec`, `specs`).
- Backend-agnostic keyboard primitives (`Key`, `KeyModifiers`, `KeyboardShortcut`).
- The master capability table (`actions.actions`) and its compile-time projections (`palette_action_items`, `flat_shortcuts`, `action_cli_options`, `ipc_commands`).

It intentionally excludes intent execution, mutable application state, window-system or terminal event decoding, socket I/O, and CLI argument parsing.

## Dependencies and boundaries

In `build.zig`, `intents` is a pure Zig package with two internal dependencies and no external or C libraries:

- Internal dependencies: `geom` (`PhysicalPoint`) and `triage` (`ViewMode`).
- External dependencies: none (pure `std`, zero SDL, zero libc).

Every type in `intents` is immutable value data or a pure function. All functions are thread-safe and perform no I/O.

## Main public API

`src/intents/root.zig` exports the `actions`, `keys`, and `types` submodules and re-exports core types and helpers at the package root:

| Symbol                                                                    | Role and lifetime contract                                                                                                                                                                                                                                                                  |
| :------------------------------------------------------------------------ | :------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `AppIntent`, `AdjustIntent`                                               | Tagged unions describing discrete commands; `.open_path` (`OpenPathTarget`) and `.set_palette.query` borrow caller-owned slices.                                                                                                                                                            |
| `ZoomPreset`                                                              | Viewport fit presets (`none`, `shrink`, `full`, `crop`, `fit_width`, `fit_height`) with `parse`, `label`, `shortLabel`, and `isFill`.                                                                                                                                                       |
| `InfobarPosition`                                                         | Terminal status bar placement (`bottom`, `top`, `none`) with `next` and `parse`.                                                                                                                                                                                                            |
| `TextureScaleMode`                                                        | `enum(i32)` GPU filter modes (`0..6`) with `shaderInt`, `label`, and `shortLabel`.                                                                                                                                                                                                          |
| `EditParam`, `EditDomain`, `DisplayKind`, `ParamSpec`, `specs`            | 13 grading parameters grouped into `tone`, `color`, and `presence`, with `getSpec`, `fromSlug`, `ParamSpec.clamp`, and `ParamSpec.snap`.                                                                                                                                                    |
| `formatEditParamValue`, `formatEditParamValueAlloc`, `max_edit_value_len` | Display formatters for grading readouts. `formatEditParamValue` writes active values into caller `buf` and returns static literals for neutral defaults or non-finite inputs. `formatEditParamValueAlloc` returns static literals for defaults and allocates active values via `allocator`. |
| `PaletteMode`, `ActivePaletteMode`, `PromptKind`                          | Palette targets and active dialog states with `toActive` and `isTextInputDialog`.                                                                                                                                                                                                           |
| `Key`, `KeyModifiers`, `KeyboardShortcut`                                 | Platform-independent key codes, 4-flag modifier masks (`eql`), and shortcut pairs.                                                                                                                                                                                                          |
| `actions.actions`                                                         | Master `ActionDef` array projected at comptime into `palette_action_items`, `flat_shortcuts`, `action_cli_options`, and `ipc_commands`.                                                                                                                                                     |
| `scale_modes_string`, `filter_modes_string`                               | Comptime comma-separated lists of `ZoomPreset` and `TextureScaleMode` tag names for help text.                                                                                                                                                                                              |

## Key internals

The package splits cleanly into three files under `src/intents/`:

- `keys.zig`: defines `Key`, `KeyModifiers`, and `KeyboardShortcut`.
- `types.zig`: defines `AppIntent`, `AdjustIntent`, `ZoomPreset`, `TextureScaleMode`, `EditParam`, `ParamSpec`, `specs`, and formatting helpers.
- `actions.zig`: defines `ActionDef` and builds the master registry and projections.

Key compile-time and numerical invariants:

- `TextureScaleMode` uses stable backing `i32` discriminants (`0` through `6`) exposed via `shaderInt` for shader uniform dispatch.
- A `comptime` block in `types.zig` checks that `specs.len == EditParam.count`, every `specs[i].param` matches `@fromBackingInt(i)`, `min < max`, `default` lies within `[min, max]`, and `step > 0`.
- `ParamSpec.clamp` maps `NaN` and `Inf` inputs back to `default`. `ParamSpec.snap` snaps values within `snap_radius` of `default` before clamping.
- `formatEditParamValue` guards against non-finite floats, clamps extreme magnitudes to `[-1000, 1000]` before integer rounding, and returns a neutral static literal if `buf` is too small.
- `actions.zig` synthesizes 13 `edit_param_prompt_actions` at compile time from `types.specs` and concatenates them between `base_actions_head` and `base_actions_tail`.
- Four comptime blocks project `actions.actions` into `palette_action_items` (items with `show_in_palette` and non-null `intent`), `flat_shortcuts` (expanded key/modifier pairs), `action_cli_options`, and `ipc_commands`.

## Testing

Run the module unit suite, optionally narrowed with `-Dtest-filter`:

```bash
zig build test-intents
```

The unit tests verify:

- `ParamSpec` bounds, `NaN`/`Inf` clamping, snap radii (including `contrast_blend` where `default == max`), and all 13 `fromSlug` lookups.
- `formatEditParamValue` and `formatEditParamValueAlloc` neutral defaults, clamping, negative zero handling, and undersized buffer fallbacks.
- `ZoomPreset.parse` canonical names, aliases (`fit`, `fill`, `1:1`, `actual`, `width`, `height`), labels, and invalid inputs.
- `PaletteMode.toActive`, `ActivePaletteMode.isTextInputDialog`, and `KeyModifiers.eql`.
- `actions.zig` projection counts, shortcut `(key, mod)` collision freedom, unique CLI option IDs covering every `ActionOptionId`, unique palette titles, and unique IPC command names.
