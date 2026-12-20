# geom

`geom` defines 2D coordinate spaces, positive pixel dimensions, DPI scale conversions, immediate-mode `RectCut` rectangle slicing, and canonical float hashing shared across Peng.

## Purpose and non-goals

This module gives every subsystem a shared vocabulary for screen and image geometry. It separates logical UI point space from physical framebuffer pixel space through distinct types (`LogicalDims`, `PhysicalDims`, `LogicalPoint`, `PhysicalPoint`) so callers do not mix units silently. It also provides `PositiveDimsU32` for validated integer sizes and `FRect` for immediate-mode layout slicing. `Rect` represents integer scissor bounds, while `UvRect` holds quad UV and transition descriptors.

`geom` does not perform viewport zoom or pan math, aspect-ratio fitting, matrix transforms, or graphics-API resource conversions. Higher-level callers layer those operations on top of these base types.

## Dependencies and boundaries

`geom` is a pure `std` leaf module declared in `build.zig` with zero internal or C dependencies. All functions are pure value operations with no heap allocation, no I/O, and no mutable global state.

## Main public API

All public symbols live in `src/geom/root.zig`. Every type is a plain stack value with no allocator or teardown contract.

| Symbol                          | Role                                                                                                                                                                                     |
| :------------------------------ | :--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `PositiveDimsU32`               | Positive integer dimensions (`w`, `h`, default `800 x 600`). Provides `initClamped` and `parseWxH` (`<W>x<H>` or `<W>X<H>` with optional axis clamp).                                    |
| `DpiScale`                      | Per-axis display scale (`x`, `y`, default `1.0`). `DpiScale.init` replaces non-positive or non-finite values with `1.0`.                                                                 |
| `LogicalDims`, `PhysicalDims`   | Floating-point 2D sizes in logical points or physical pixels. Convert via `toPhysical` and `toLogical`. `PhysicalDims` adds `initPositive`, `asPositive`, and `toPositiveU32`.           |
| `LogicalPoint`, `PhysicalPoint` | Floating-point 2D coordinates in logical or physical space, converting via `toPhysical` and `toLogical`.                                                                                 |
| `Rect`, `FPoint`                | Integer scissor rectangle (`i32`) and plain 2D screen point (`f32`).                                                                                                                     |
| `FRect`                         | Floating-point rectangle with mutating `RectCut` slicers (`cutLeft`, `cutRight`, `cutTop`, `cutBottom`), `inset`, `insetXy`, `insetEdges`, `center`, `centered`, `contains`, and `hash`. |
| `UvRect`                        | Per-quad UV bounds (`u_min..v_max`), `alpha`, and optional `rotation_angle`, `override_zoom`, `override_pan`, and `source_dims`, with canonical `hash`.                                  |
| `canonicalF32Bits`, `hashF32`   | Normalizes `-0.0` to `+0.0` and all NaN payloads to `0x7fc0_0000`, then feeds canonical bytes into `*std.hash.Wyhash`.                                                                   |

## Key internals

`src/geom/root.zig` holds the entire module. Several invariants keep math and cache keys deterministic:

- Scale sanitization: `toPhysical` and `toLogical` always pass `scale` through `DpiScale.init` before multiplying or dividing, preventing division by zero or NaN propagation.
- Integer clamping in `PhysicalDims.toPositiveU32`: rejects non-positive, non-finite, and sub-pixel (`< 1.0`) axes, and clamps large finite floats to `std.math.maxInt(u24)` (`16_777_215`) so float-to-integer conversion stays exact.
- `FRect` slicing: `cutLeft`, `cutRight`, `cutTop`, and `cutBottom` clamp the cut amount to `[0.0, available]` so widths and heights never go negative and total area is conserved. `contains` uses half-open intervals `[x, x + w)` and `[y, y + h)` and returns `false` for empty rectangles.
- Deterministic hashing: `UvRect.hash` hashes each field with explicit presence tags for optionals instead of hashing struct memory directly. This avoids reading uninitialized padding bytes or stale union payloads when an optional resets to `null`.

## Testing

Run unit tests with:

```bash
zig build test-geom
```

Run the registered fuzz targets with:

```bash
zig build fuzz -Dtest-filter=PositiveDimsU32 -Dtest-filter=FRect --fuzz=10K
```

The test suite covers unit tests for clamping, DPI round-trips, `FRect` cuts and insets, `PhysicalDims` validation, and canonical `-0.0`/NaN hashing. It also runs a deterministic PRNG property loop (256 iterations) and two `std.testing.fuzz` targets registered in `build.zig` (`fuzz PositiveDimsU32.parseWxH` and `fuzz FRect cut sequence invariants` verifying area conservation and bounds).
