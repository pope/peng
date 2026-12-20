# window

`window` provides the Layer 2 adapter for OS window handles, display visibility state, system cursor management, screensaver inhibition, text input toggling, and wake/terminate signals.

## Purpose and non-goals

`window` fences `sdl.Window`, `sdl.Cursor`, screensaver controls, and SDL event wake/signal queries behind a dedicated module so higher layers stay free of direct `sdl` imports. It does not handle GPU rendering, input action decoding, or image loading.

## Dependencies and boundaries

Internal dependencies in `build.zig`: `decode`, `geom`, `intents`, `sdl`, `state`.

Boundary invariants:

- Contains zero `app`, `ui`, `tui`, `gpu`, or `cache` imports.
- `Window` wraps `sdl.Window` with `fromSdl` and `toSdl` helpers for Layer 2 internals.
- `ActiveWindow.deinit` restores the default cursor, re-enables the screensaver, and frees `cached_title`.

## Main public API

| Export                                                    | Location                   | Role and lifetime                                                                                                    |
| :-------------------------------------------------------- | :------------------------- | :------------------------------------------------------------------------------------------------------------------- |
| `Window`                                                  | `root.zig`                 | Opaque wrapper around `sdl.Window` with lifecycle, sizing, fullscreen, borderless, title, and text-input methods.    |
| `CursorKind`                                              | `root.zig`                 | Logical cursor shape enum (`.default`, `.pointer`).                                                                  |
| `DisplayState`, `DisplayBackend`                          | `display.zig` (root alias) | Tracks `.visible`/`.hidden` and `.headless`/`.windowed` state, suspension, and pixel format.                         |
| `ActiveWindow`, `CursorState`                             | `display.zig` (root alias) | Holds the claimed `Window`, cached title, flags, screensaver inhibition state, and lazily created OS cursor handles. |
| `startTextInput`, `stopTextInput`                         | `display.zig` (root alias) | Toggles OS text input when a visible window is active.                                                               |
| `enableScreenSaver`                                       | `root.zig`                 | Re-enables the OS screensaver / idle power manager.                                                                  |
| `pushWakeEvent`, `consumeTerminateSignal`                 | `root.zig`                 | Signals a blocked SDL event loop to wake and reads caught `SIGINT`/`SIGTERM` flags.                                  |
| `FallbackEvent`, `waitFallbackEvent`, `pollFallbackEvent` | `root.zig`                 | Reduced event pump for the host hot-reload fallback loop without exposing `sdl.Event`.                               |
| `SoftwarePresenter`, `SoftwareScene`, `SoftwareSource`    | `software_blit.zig`        | Cold-start software-first frame presenter and scene blitter matching Vulkan pixel-center bounds.                     |

## Testing

Run the isolated module unit suite with:

```bash
zig build test-window
```

Tests verify `DisplayState` visibility, suspension, pixel format, and title cleanup lifecycles.
