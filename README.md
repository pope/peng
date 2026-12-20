# Peng

Peng is a GPU-accelerated image viewer and triage tool, written in Zig with
SDL3. It runs on desktop and in the terminal, and opens raster images, Camera
RAW files, and comic archives.

______________________________________________________________________

## Features

- Renders images on Vulkan and Metal GPUs with high-DPI support.
- Opens Camera RAW files (`.arw`, `.raf`, `.cr2`, `.nef`, `.dng`, `.orf`,
  `.rw2`, `.pef`) with fast thumbnail scrubbing and automatic RAW+JPEG stacking.
- Reads `.cbz` comic archives with direct page jumps and Right-to-Left (RTL)
  manga mode (`m`).
- Resamples images with seven GPU filters: Nearest, Bilinear, Pixel Art
  (AA-Nearest), Mitchell-Netravali, Lanczos3, AMD FSR 1.0, and Tiny CNN (ESPCN).
- Searches commands (`F1` or `Ctrl+Shift+P`), files (`Ctrl+P`), and directories
  (`Ctrl+O`) from built-in palettes.
- Adjusts tone, white balance, color, and presence live in a docked edit panel
  (`e`), with before/after toggle (`\`) and reset (`Shift+R`).
- Flags photos as Pick (`z`), Reject (`x`), or Unflagged (`u`), filters views
  (`v`), and prints tab-separated results to `stdout` on exit.
- Runs interactively in the terminal (`peng-tui`) over Kitty and Ghostty
  (including `tmux`), iTerm2 and WezTerm, Sixel, or Unicode halfblocks.
- Runs offscreen without X11 or Wayland (`--headless`) and accepts live commands
  from `peng-msg` for scripting and CI.

______________________________________________________________________

## Supported formats

| Category            | Formats and extensions                                         | Highlights                                                                     |
| :------------------ | :------------------------------------------------------------- | :----------------------------------------------------------------------------- |
| **Standard raster** | `.png`, `.jpg`, `.jpeg`, `.webp`, `.bmp`, `.tga`, `.gif`       | High-DPI mipmapped GPU rendering                                               |
| **Comic archives**  | `.cbz`                                                         | Direct page jumping and RTL manga mode                                         |
| **Camera RAW**      | `.arw`, `.raf`, `.cr2`, `.nef`, `.dng`, `.orf`, `.rw2`, `.pef` | Instant thumbnail scrubbing, embedded previews, RAW+JPEG stacking, sensor info |

______________________________________________________________________

## Build and quick start

Enter the Nix development shell (which provides Zig 0.17.0 and SDL3
dependencies) and build all targets:

```bash
# Enter the Nix development shell
direnv allow
# OR: nix develop

# Build all executables
zig build
```

This builds five binaries under `./zig-out/bin/`:

1. `peng`: Primary GUI image viewer and resident `--server`.
2. `peng-tui`: Interactive GPU-accelerated terminal image viewer and triage
   tool.
3. `peng-msg`: CLI client for sending IPC commands to a running `peng` instance.
4. `peng-preview`: Standalone terminal image previewer (Kitty, Sixel, iTerm2,
   halfblocks, or file output).
5. `peng-precache`: Standalone parallel Freedesktop thumbnail generator.

Open a single image or a directory with `peng`:

```bash
# View a specific image
./zig-out/bin/peng path/to/image.png

# View a directory of images
./zig-out/bin/peng path/to/images_dir/
```

______________________________________________________________________

## Running the viewer

### Desktop viewer (`peng`) CLI flags

| Flag                  | Argument                                                    | Description                                                      |
| :-------------------- | :---------------------------------------------------------- | :--------------------------------------------------------------- |
| `-h`, `--help`        | None                                                        | Displays the help message and available options.                 |
| `-W`, `--windowless`  | None                                                        | Runs in borderless/windowless mode (no titlebar chrome).         |
| `--scale`             | `none`, `shrink`, `full`, `crop`, `fit_width`, `fit_height` | Sets default image scaling / zoom preset.                        |
| `--blur`              | None                                                        | Enables background glassmorphism blur effect (default).          |
| `--no-blur`           | None                                                        | Disables background glassmorphism blur effect.                   |
| `--title`             | None                                                        | Shows floating title bar overlay on startup.                     |
| `--headless`          | None                                                        | Runs without opening an OS display window.                       |
| `--profile-startup`   | None                                                        | Logs cold-start milestone timings in milliseconds.               |
| `--stack-raw-jpeg`    | None                                                        | Group RAW and companion JPEG files into a single image.          |
| `--no-stack-raw-jpeg` | None                                                        | Display RAW and companion JPEG files as separate images.         |
| `--thumb-cache`       | `all`, `missing`, `read_only`, `off`                        | Sets the XDG shared thumbnail cache policy.                      |
| `--thumb-size`        | `normal`, `large`, `x-large`, `xx-large`                    | Overrides the XDG thumbnail write tier (auto-DPI by default).    |
| `--no-thumb-cache`    | None                                                        | Disables the Freedesktop XDG shared thumbnail cache.             |
| `--server`            | None                                                        | Runs as a resident background server (`q` hides window).         |
| `--idle-timeout`      | `<DUR>`                                                     | Auto-shuts down an idle `--server` (e.g., `5m`, `300`; `0`=off). |
| `--ipc`               | None                                                        | Enables the IPC UNIX Domain Socket server.                       |
| `-S`, `--socket`      | `<PATH>`                                                    | Enables the IPC server bound to an explicit socket path.         |

Aliases:

- `--windowless` also accepts `--borderless` or `--undecorated`.
- `--scale` accepts `fit` (`full`), `fill` (`crop`), `1:1` or `actual`
  (`none`), `width` (`fit_width`), and `height` (`fit_height`).
- `--blur` accepts `--enable-blur`, `--no-blur` accepts `--disable-blur`, and
  `--title` accepts `--title-overlay`.
- `--server` accepts `--daemon`, `--ipc` accepts `--enable-ipc`, and `--socket`
  accepts `--ipc-socket`.

### Terminal viewer (`peng-tui`)

`peng-tui` runs Peng's GPU shader pipeline, RAW+JPEG stacking, CBZ reader,
palettes, and photo triage inside your terminal.

```bash
# View and triage a directory (auto-detects terminal graphics protocol)
./zig-out/bin/peng-tui path/to/photos/

# Force a specific protocol and place the infobar at the top
./zig-out/bin/peng-tui --protocol sixel --infobar top path/to/photos/

# Export picked photos via stdout TSV on exit
./zig-out/bin/peng-tui path/to/photos/ | awk -F'\t' '$1 == "PICK" { print $2 }'
```

#### Supported graphics protocols

| Protocol     | Terminals and behavior                                                                                                              |
| :----------- | :---------------------------------------------------------------------------------------------------------------------------------- |
| `kitty`      | Native Kitty and Ghostty graphics via shared memory (`t=s`), temp files (`t=t`), base64 (`t=d`), or `tmux` DCS passthrough (`U=1`). |
| `iterm2`     | OSC 1337 inline images (WezTerm, iTerm2) encoded as JPEG with PNG fallback.                                                         |
| `sixel`      | 256-color dithered Sixel output for Sixel-capable terminals.                                                                        |
| `halfblocks` | 24-bit truecolor Unicode `▀`/`▄` fallback for any terminal.                                                                         |

#### `peng-tui` CLI flags

| Flag                  | Argument                                                                                                  | Description                                                       |
| :-------------------- | :-------------------------------------------------------------------------------------------------------- | :---------------------------------------------------------------- |
| `--protocol`          | `auto`, `kitty`, `kitty-shm`, `kitty-temp`, `kitty-direct`, `kitty-rgba`, `sixel`, `iterm2`, `halfblocks` | Terminal graphics protocol (default: `auto`).                     |
| `--compress`          | `auto`, `always`, `never`                                                                                 | Payload compression override (default: `auto`).                   |
| `--infobar`           | `bottom`, `top`, `none`                                                                                   | Infobar placement (default: `bottom`).                            |
| `-s`, `--scale`       | `fit`, `fill`, `shrink`, `1:1`, `width`, `height`                                                         | Default image scale mode (default: `fit`).                        |
| `--filter`            | `nearest`, `linear`, `pixel_art`, `mitchell`, `lanczos3`, `fsr`, `tiny_cnn`                               | GPU resampling filter (default: `linear`).                        |
| `--slideshow`         | `<SECONDS>`                                                                                               | Start slideshow with the given interval in seconds.               |
| `--stack-raw-jpeg`    | None                                                                                                      | Group RAW and companion JPEG files into a single entry (default). |
| `--no-stack-raw-jpeg` | None                                                                                                      | Display RAW and companion JPEG files separately.                  |
| `--thumb-cache`       | `all`, `missing`, `read_only`, `off`                                                                      | XDG shared thumbnail cache policy (default: `all`).               |
| `--no-thumb-cache`    | None                                                                                                      | Disable the Freedesktop XDG shared thumbnail cache.               |
| `--log-file`          | `<PATH>`                                                                                                  | Write debug logs to a file instead of muting stderr.              |
| `-h`, `--help`        | None                                                                                                      | Show help message.                                                |

`peng-tui` shares `peng`'s keyboard shortcuts for navigation, zoom, pan,
rotation, triage, palettes, and overlays. It adds these terminal-specific
bindings:

- `f`: Open the File Search palette (replaces GUI fullscreen).
- `V` (`Shift+v`): Cycle infobar placement (`bottom` → `top` → `none`).
- `Ctrl+C`: Exit cleanly.
- Hold two direction keys (`h`/`j`/`k`/`l` or arrows) while zoomed in to pan
  diagonally. This requires Kitty keyboard events (`report_events`, supported in
  Kitty and Ghostty).

### Standalone CLI utilities (`peng-preview` and `peng-precache`)

```bash
# Render a standalone Kitty terminal preview (no server or GUI window needed)
./zig-out/bin/peng-preview -c 800 600 /path/to/photo.RAF
./zig-out/bin/peng-preview --clear --size 800x600 /path/to/photo.RAF

# Use peng-preview directly with fzf
fd . -e jpg -e raf | fzf --preview './zig-out/bin/peng-preview -c 800 600 {}'

# Pre-generate Freedesktop thumbnails in parallel across CPU cores
./zig-out/bin/peng-precache -r /path/to/photos/
./zig-out/bin/peng-precache --thumb-size large -r /path/to/photos/
```

______________________________________________________________________

## Keyboard shortcuts

| Shortcut                                | Action                                                              |
| :-------------------------------------- | :------------------------------------------------------------------ |
| `n` / `]` / `Space` / `Right`           | Next Image                                                          |
| `p` / `[` / `Backspace` / `Left`        | Previous Image                                                      |
| `Home` / `End`                          | Jump to First / Last Image                                          |
| `Shift+G`                               | Go to Image Dialog (Numeric Jump)                                   |
| `i` / `=` / Keypad `+`                  | Zoom In                                                             |
| `o` / `-`                               | Zoom Out                                                            |
| `Shift+I` / `Shift+O`                   | Zoom Step In / Out (predefined levels: fit, fill, 100%, 200%, 400%) |
| `a`                                     | Actual Size (1:1 / 100% Universal Pixel Zoom)                       |
| `r` / `0`                               | Reset Zoom & Pan                                                    |
| `h` / `j` / `k` / `l`                   | Pan Left / Down / Up / Right (when zoomed)                          |
| `>`                                     | Rotate Clockwise (90°)                                              |
| `<`                                     | Rotate Counter-Clockwise (90°)                                      |
| `e`                                     | Toggle Edit Side Panel (Image Adjustments)                          |
| `Alt+J`                                 | Toggle RAW+JPEG Stacking (Group / Separate Files)                   |
| `j`                                     | Toggle RAW / Companion JPEG Stream (when pair is active)            |
| `s`                                     | Cycle Scale Mode (Shrink, Full, Crop, Actual, Fit W/H)              |
| `S` (Shift+s)                           | Cycle Resampling Filter Forward (Nearest, Linear, Mitchell, etc)    |
| `Alt+Shift+S`                           | Cycle Resampling Filter Backward                                    |
| `b` / `B` (Shift+b)                     | Increase / Decrease Brightness                                      |
| `c` / `C` (Shift+c)                     | Increase / Decrease Contrast                                        |
| `\`                                     | Toggle Before / After (Original vs Adjusted)                        |
| `Shift+R`                               | Reset All Image Adjustments                                         |
| `d`                                     | Toggle Image Info Overlay                                           |
| `Shift+D`                               | Toggle Stats for Nerds / Performance Overlay                        |
| `Shift+A`                               | Toggle Font Atlas Debug Overlay                                     |
| `Ctrl+T`                                | Toggle Embedded Thumbnail Debug Overlay                             |
| `t`                                     | Toggle Title Bar Overlay                                            |
| `m`                                     | Toggle Manga Mode (Right-to-Left)                                   |
| `f` / `F11`                             | Toggle Borderless Fullscreen                                        |
| `F5` / `Ctrl+R`                         | Refresh / Rescan Directory                                          |
| `z`                                     | Flag Current Image as Pick                                          |
| `x`                                     | Flag Current Image as Reject                                        |
| `u`                                     | Unflag Classification on Current Image                              |
| `v`                                     | Cycle View Mode (Default, Picks, Rejects, Unflagged, All)           |
| `:` / `?` / `/` / `F1` / `Ctrl+Shift+P` | Open Command Palette (Actions)                                      |
| `Ctrl+P`                                | Open File Search Palette                                            |
| `Ctrl+O`                                | Open Directory Navigator Palette                                    |
| `q` / `Esc`                             | Close Palette / Dismiss Dialogs / Hide Window (`--server`) / Exit   |
| `Ctrl+Q`                                | Quit Server / Exit Application Unconditionally                      |

### Command palette and line editor navigation

When a search or input palette is open:

- `Down` / `Ctrl+N` / `Ctrl+J`: Select next candidate
- `Up` / `Ctrl+P`: Select previous candidate
- `PageDown` / `Ctrl+V`: Page list down
- `PageUp` / `Alt+V`: Page list up
- `Tab` / `Right`: In Directory Navigator, enter selected folder
- `Shift+Tab` / `Left` / `Backspace`: In Directory Navigator, step out to parent
  folder
- `Ctrl+W` / `Alt+Backspace`: Delete word backward
- `Ctrl+U`: Clear entire search query
- `Enter`: Confirm selection
- `Esc` / `Ctrl+G`: Dismiss palette

______________________________________________________________________

## Remote IPC control (`peng-msg`) and resident server mode

Start `peng` with `--server`, `--ipc` (default `/tmp/peng-$PID.sock`), or
`--socket <path>` to enable the UNIX Domain Socket (UDS) server. Peng prints the
active socket path to `stdout`.

In `--server` mode (or when auto-spawned with `peng-msg --spawn`), `peng` keeps
its GPU device and compiled shaders warm in the background. Without `--socket`,
both `peng --server` and `peng-msg` use `$XDG_RUNTIME_DIR/peng.sock` first. If
unset, they use `/tmp/peng-$UID.sock` when `$UID` is set, then fall back to
`$TMPDIR/peng.sock` on macOS or `%TEMP%\peng.sock` (`%TMP%\peng.sock`) on
Windows.

Pressing `q` or `Esc`, closing the window, or sending `peng-msg close` hides the
window and unloads the active cache and playlist. Only the GPU device, compiled
shaders, and triage selections stay resident. While hidden, view and navigation
commands return `{"ok":false,"error":"WindowHidden"}`, while `open`, `preview`,
`selections`, `clear_selections`, `close`, and `quit` remain available.

Sending bare `peng-msg --spawn open` shows the window and opens the Directory
Navigator palette when no media is loaded. To stop the server, press `Ctrl+Q`,
pick **Quit Server** in the Command Palette, or run `peng-msg quit`.

Each `peng-msg` command writes a single-line JSON reply to `stdout`
(`{"ok":true}` on success, or `{"ok":false,"error":"<reason>"}` with exit code
`1`). On success, `preview` and `clear-and-preview` instead write terminal
graphics escape sequences (Kitty, Sixel, iTerm2, or halfblocks), or JSON when
writing to `-o`/`--output`.

```bash
# General Usage:
./zig-out/bin/peng-msg [-s|--spawn|--autospawn] [--idle-timeout <DUR>] [-S|--socket <path>] [socket_path] <command_words...>

# Resident Server Workflow (auto-spawns peng --server on default socket if not running):
./zig-out/bin/peng-msg --spawn open
./zig-out/bin/peng-msg --spawn open /path/to/photo.jpg
./zig-out/bin/peng-msg close
./zig-out/bin/peng-msg quit

# Examples with explicit socket path:
# Open a new image file, directory, or .cbz archive in the running instance
./zig-out/bin/peng-msg /tmp/peng-1234.sock open /path/to/photo.jpg
# Adjust zoom factor (min 0.001, max 100.0)
./zig-out/bin/peng-msg /tmp/peng-1234.sock zoom 2.5

# Pan coordinates (x, y)
./zig-out/bin/peng-msg /tmp/peng-1234.sock pan 100 -50

# Set Scale Mode / Preset (none, shrink, full, crop, fit_width, fit_height, fit, fill, 1:1, actual, width, height)
./zig-out/bin/peng-msg /tmp/peng-1234.sock scale fit
./zig-out/bin/peng-msg /tmp/peng-1234.sock scale fill
./zig-out/bin/peng-msg /tmp/peng-1234.sock scale 1:1

# Set Manga Mode (true, false)
./zig-out/bin/peng-msg /tmp/peng-1234.sock manga true

# Toggle Windowless / Borderless Mode (toggle, true, false, on, off)
./zig-out/bin/peng-msg /tmp/peng-1234.sock windowless toggle
./zig-out/bin/peng-msg /tmp/peng-1234.sock borderless true

# Toggle Floating Title Bar Overlay (toggle, true, false)
./zig-out/bin/peng-msg /tmp/peng-1234.sock title toggle

# Adjust brightness, contrast, and optional contrast blend (0.0 to 1.0)
./zig-out/bin/peng-msg /tmp/peng-1234.sock adjust 0.2 1.4 1.0

# Batch adjust tonal quad (highlights, shadows, whites, blacks)
./zig-out/bin/peng-msg /tmp/peng-1234.sock tone 0.15 -0.10 0.05 -0.05

# Batch adjust color (temperature, tint, vibrance, saturation)
./zig-out/bin/peng-msg /tmp/peng-1234.sock color 0.10 0.00 0.25 0.10

# Batch adjust presence (clarity, texture)
./zig-out/bin/peng-msg /tmp/peng-1234.sock presence 0.20 0.15

# Single parameter adjustments (all 13 photographic grading slugs supported:
# brightness, contrast, contrast_blend, highlights, shadows, whites, blacks,
# temperature, tint, vibrance, saturation, texture, clarity)
./zig-out/bin/peng-msg /tmp/peng-1234.sock brightness 0.15
./zig-out/bin/peng-msg /tmp/peng-1234.sock clarity 0.30
./zig-out/bin/peng-msg /tmp/peng-1234.sock texture 0.10
./zig-out/bin/peng-msg /tmp/peng-1234.sock contrast_blend 0.85

# Reset all image adjustments or reset viewport transform
./zig-out/bin/peng-msg /tmp/peng-1234.sock reset_adjustments
./zig-out/bin/peng-msg /tmp/peng-1234.sock reset_view

# Toggle navigation crossfade transition (on, off, toggle)
./zig-out/bin/peng-msg /tmp/peng-1234.sock crossfade on

# Toggle status snackbar notification (true, false, toggle)
./zig-out/bin/peng-msg /tmp/peng-1234.sock snackbar true

# Capture high-resolution screenshot to file
./zig-out/bin/peng-msg /tmp/peng-1234.sock screenshot /path/to/output.png

# Toggle Before / After Comparison (toggle, on, off)
./zig-out/bin/peng-msg /tmp/peng-1234.sock compare toggle

# Toggle or set Edit Side Panel visibility (toggle, on, off, reset)
./zig-out/bin/peng-msg /tmp/peng-1234.sock edit toggle
./zig-out/bin/peng-msg /tmp/peng-1234.sock edit on
./zig-out/bin/peng-msg /tmp/peng-1234.sock edit reset

# Apply Resampling Filter (nearest, linear, pixel_art, mitchell, lanczos3, fsr, tiny_cnn)
./zig-out/bin/peng-msg /tmp/peng-1234.sock filter mitchell
./zig-out/bin/peng-msg /tmp/peng-1234.sock filter lanczos3
./zig-out/bin/peng-msg /tmp/peng-1234.sock filter fsr
./zig-out/bin/peng-msg /tmp/peng-1234.sock filter tiny_cnn

# Navigation
./zig-out/bin/peng-msg /tmp/peng-1234.sock next
./zig-out/bin/peng-msg /tmp/peng-1234.sock prev

# Image Classification (pick, reject, unflag, selections, clear_selections)
./zig-out/bin/peng-msg /tmp/peng-1234.sock pick
./zig-out/bin/peng-msg /tmp/peng-1234.sock reject
./zig-out/bin/peng-msg /tmp/peng-1234.sock unflag

# Query current picks and rejects as JSON (`{"ok":true,"picks":[...],...}`)
./zig-out/bin/peng-msg /tmp/peng-1234.sock selections | jq -r '.picks[]'

# Clear all picks and rejects in the current session
./zig-out/bin/peng-msg /tmp/peng-1234.sock clear_selections

# Set Active View Mode (default, unflagged, picks, rejects, all)
./zig-out/bin/peng-msg /tmp/peng-1234.sock view picks
./zig-out/bin/peng-msg /tmp/peng-1234.sock view rejects
./zig-out/bin/peng-msg /tmp/peng-1234.sock view default

# Toggle UI Palettes (action/actions, files, slideshow, none; optional [query])
./zig-out/bin/peng-msg /tmp/peng-1234.sock palette action
./zig-out/bin/peng-msg /tmp/peng-1234.sock palette none

# RAW+JPEG Pairing Controls
./zig-out/bin/peng-msg /tmp/peng-1234.sock stack_raw_jpeg toggle
./zig-out/bin/peng-msg /tmp/peng-1234.sock toggle_stream

# Toggle Thumbnail Preview (true, false, toggle)
./zig-out/bin/peng-msg /tmp/peng-1234.sock thumb toggle

# Pre-cache Freedesktop thumbnails for the active directory in the background
./zig-out/bin/peng-msg /tmp/peng-1234.sock precache

# Render a fast terminal image preview via the Kitty Graphics Protocol
# (Kitty, Ghostty, WezTerm, Konsole)
./zig-out/bin/peng-msg -s preview 800 600 /path/to/photo.RAF
fd . testfiles/images -e jpg | \
  fzf --preview './zig-out/bin/peng-msg -s preview --clear 800 600 {}'

# Wait for background image decoder to finish loading
./zig-out/bin/peng-msg /tmp/peng-1234.sock wait_load

# Close/hide the window (in --server mode, keeps the server resident)
./zig-out/bin/peng-msg /tmp/peng-1234.sock close

# Quit the app / terminate the resident server
./zig-out/bin/peng-msg /tmp/peng-1234.sock quit
```

______________________________________________________________________

## Architecture and implementation details

Peng runs a unidirectional game-engine frame pipeline (`src/viewer.zig`,
`src/app/systems/root.zig`) over an acyclic 23-package Zig module graph
(`build.zig`) and a custom immediate-mode UI engine. See
[src/README.md](src/README.md) for the layer map, dependency graph, composition
roots, and per-module documentation.

```text
Phase 1: Ingest          Phase 2a: Reduce Intents      Phase 2b: Sync Hardware & Workers    Phase 3: Render Snapshot
┌─────────────────────┐  ┌──────────────────────────┐  ┌─────────────────────────────────┐  ┌──────────────────────────┐
│ • pollFrameInput    │─▶│ • IPC / Palette / Keys   │─▶│ • sysSyncWindow                 │─▶│ • buildUiViewModel       │
│ • drainWorkerEvents │  │ • Pointer Hits & Motion  │  │ • sysProcessAssetUploads (GPU)  │  │   (*const AppState)      │
│   (O(1) MPSC swap,  │  │ • sysExecuteIntents      │  │ • sysUpdateCache (DecodeMode &  │  │ • ui.layout.buildFrame   │
│    CPU staging)     │  │   (single-pass reducer)  │  │   DecodePriority workers)       │  │ • 2-pass RenderPacket    │
└─────────────────────┘  └──────────────────────────┘  └─────────────────────────────────┘  └──────────────────────────┘
```

### Engine design choices

#### Lock-free main-thread state (`ViewerState`)

`ViewerState` lives on the main thread with no GPU handles, worker mutexes, or
stored allocators. Background `std.Io` workers push results through an
O(1)-swapped MPSC queue and cancel work using 3-tier generation counters and
per-slot atomic `job_epochs`.

#### Decoupled simulation and UI (`app` and `ui`)

`app` and `ui` are sibling modules. `app` never imports `ui`, and `ui` has zero
SDL, GPU, cache, or shader dependencies. `src/viewer.zig` bridges them with an
immutable `UiViewModel` snapshot (`*const AppState`) and explicit
`*InteractionState` hit rects.

#### Same-frame GPU uploads

`sysProcessAssetUploads` and `sysUpdateCache` run at the end of Phase 2, right
before `buildFrame` and `executeFrame`. CPU-staged thumbnails and full surfaces
upload to VRAM and draw on the same frame without an extra frame of latency.

#### Control-plane and data-plane separation

Control inputs (keyboard, mouse, palette, and UDS IPC commands) reduce through
pure value-typed `AppIntent` values. Worker completions (`sdl.Surface` pixels
and directory scans) stage directly onto CPU cache unions
(`ThumbnailState.staged_cpu`, `ResidentAsset.loaded_cpu`, and `.promoting_gpu`)
with zero render-thread disk I/O.

#### Cold-start overlap and idle sleep

Startup `openPath` starts file and directory workers before window and Vulkan
pipeline creation to hide cold-start latency. Once settled,
`computeFrameWaitStrategy` drops from display refresh rate to blocking
`waitEvent` (0% CPU). Staging buffers up to `96 MiB` stay warm across frames,
while oversized buffers above `96 MiB` decay after 30 seconds idle.

### Media pipelines and acceleration

#### Camera RAW streaming and RAW+JPEG stacking

Camera RAW files load without full-file allocations in RAM. Background workers
read initial 256 KB headers for sub-0.1 ms metadata probing and use
range-limited positional reads for embedded preview JPEGs.

Sibling RAW and JPEG files with matching stems (such as `DSC00941.ARW` and
`DSC00941.JPG`) collapse into one photo entry. A 4-tier pipeline shows the RAW
header thumbnail during fast scrubbing and switches to the embedded preview once
settled. It promotes lazily to the companion JPEG on `j`, or when zoom exceeds
preview resolution (1.05x zoomed, 1.15x fit).

#### Comic archives, triage, and adjustments

- `.cbz` archives parse the ZIP Central Directory upfront for O(1) page seeking
  without scanning earlier entries.
- Triage filtering and visible counts run on 256-bit SIMD vectors
  (`@Vector(32, u8)`) with hardware `POPCNT`, filtering 10,000+ photos in under
  a microsecond.
- On exit, triage flags print to `stdout` as tab-separated rows
  (`PICK\t/path/to/image.jpg` or `REJECT\t/path/to/image.jpg`) for `awk`,
  `xargs`, `cp`, and `mv`.
- The docked edit panel drives a 13-parameter GPU color pipeline in three
  groups. Light & Tone covers Exposure, Contrast, Contrast Blend, Highlights,
  Shadows, Whites, and Blacks. Color & Balance covers Temperature, Tint,
  Vibrance, and Saturation; Presence & Detail covers Clarity and Texture.
- `peng-tui` pairs headless SDL3 GPU rendering with `libvaxis`, using
  `libturbojpeg` (with PNG fallback) for iTerm2 and a 256-color median-cut
  palette with Bayer dithering for Sixel.

______________________________________________________________________

## Performance telemetry ("Stats for Nerds")

Press `Shift+D` (or pick `Toggle Stats for Nerds (Performance Overlay)` in the
Command Palette) to open the draggable performance overlay. Snapshots are
collected in `buildUiViewModel` only while the panel is visible, adding zero
overhead during normal viewing.

### Cache and worker residency

| Metric               | What it represents                                                                                                          |
| :------------------- | :-------------------------------------------------------------------------------------------------------------------------- |
| **Source Mode**      | *(Camera RAW only)* Active RAW stream (`RAW Embedded Preview`).                                                             |
| **RAW Sensor**       | *(Camera RAW only)* Native sensor pixel dimensions and megapixel count parsed from RAW headers.                             |
| **Cache Hit**        | `Yes` if the current slide's texture was already resident in the VRAM LRU cache upon navigation; `No` if decoded on demand. |
| **Memory Size**      | GPU VRAM footprint of the currently displayed texture (including mipmap pyramid levels when enabled).                       |
| **Total Cache VRAM** | Aggregate GPU VRAM across all resident cached slots vs. the `1024 MB` cache budget, plus resident slot count.               |
| **Decode Workers**   | Active background decode tasks vs. maximum worker concurrency (`active / max`).                                             |

### Active image decode and GPU upload

| Metric                 | What it represents                                                                                                                                                                                                                   |
| :--------------------- | :----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Disk Read Time**     | Background worker I/O time spent reading compressed file or positional range bytes from storage.                                                                                                                                     |
| **CBZ Extract Time**   | *(`.cbz` pages only)* Worker time spent inflating the compressed page entry from the ZIP archive.                                                                                                                                    |
| **Compressed Size**    | *(`.cbz` pages only)* Compressed byte size of the page inside the `.cbz` archive.                                                                                                                                                    |
| **Decode Time**        | Worker CPU image decompression duration (`SDL_image` / format decoder).                                                                                                                                                              |
| **Convert Time**       | Worker CPU pixel-format conversion duration (e.g., SIMD `RGB24`/`BGR24` to `RGBA32` when GPU compute unpack is unavailable, or high-bit-depth conversion).                                                                           |
| **GPU Upload**         | Main-thread staging transfer, optional `RGB24` compute unpack, and mipmap command recording duration for the active texture.                                                                                                         |
| **GPU Upload Mode**    | `Direct VRAM` when uploaded at full resolution; `CPU Downscale Fallback` when GPU texture allocation fails for the decoded surface size (scaling down in `8192` / `4096` / `2048 px` steps; decoded CPU surfaces cap at `16384 px`). |
| **CPU Fallback Time**  | *(Fallback mode only)* CPU box/bilinear pre-downscale duration prior to GPU upload.                                                                                                                                                  |
| **Thumb Load Time**    | Progressive thumbnail load + GPU upload duration, tagged by source (`Header` = initial 256 KB EXIF read, `Positional` = range read beyond 256 KB, `XDG Cache` = `$XDG_CACHE_HOME/thumbnails/`).                                      |
| **Thumb Hit Ratio**    | Session thumbnail lookup counts across tiers (`Hdr` / `Pos` / `Cache` / `Miss`).                                                                                                                                                     |
| **Thumb Cache Writes** | Completed (and currently `Queued`) background PNG writes to the Freedesktop shared thumbnail cache.                                                                                                                                  |
| **Mipmap Status**      | Whether trilinear mipmaps are enabled for the active texture and the allocated mip level count.                                                                                                                                      |
| **Mipmap Gen**         | GPU mipmap-generation pass recording time during texture upload.                                                                                                                                                                     |

### Frame pacing, phase CPU, and UI geometry (rolling 60-frame window)

| Metric              | What it represents                                                                                                                                                                                                                               |
| :------------------ | :----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Frame Rate**      | GPU swapchain presentation rate measured directly at `cmd_buf.submit()`, latched every `500 ms` (`100 ms` initial bootstrap, skipping cold-wake scanout) and settling to `Idle` / `Idle (last X FPS)` after `1.0 s` without contiguous presents. |
| **Frame CPU**       | Total **active** main-thread CPU time per rendered frame (`mean ± stdev` and 60-frame `max` spike), summing Phases `1` through `3b` while **excluding** idle OS event-wait sleep and VSync swapchain wait.                                       |
| **1. Ingest**       | Active CPU spent draining the MPSC worker queue, computing wait strategy, pumping SDL input events (excluding blocking `waitEvent` / `waitEventTimeout` sleep), and syncing pointer hit state.                                                   |
| **2a. Intents**     | Active CPU spent ticking animations, running IPC/palette/keyboard/pointer/slideshow systems, and reducing `AppIntent`s (`sysExecuteIntents`).                                                                                                    |
| **2b. Sync/Upload** | Active CPU spent syncing window state, promoting staged CPU surfaces/thumbnails to GPU VRAM (`sysProcessAssetUploads`), and running cache eviction + prefetch dispatch (`sysUpdateCache`).                                                       |
| **3a. UI Layout**   | Active CPU spent building the read-only `UiViewModel` snapshot and immediate-mode `RectCut` `UiDrawList` commands.                                                                                                                               |
| **3b. GPU Encode**  | Active CPU spent rasterizing/packing uncached glyphs into `TextCache`, batching UI vertices (`buildRenderPacket`), uploading per-frame vertex data, encoding Vulkan/Metal passes, and submitting `cmd_buf` (excluding swapchain wait).           |
| **Swapchain Wait**  | Blocking duration inside `waitAndAcquireSwapchainTexture` waiting on display VSync or GPU backpressure (excluded from `Frame CPU`).                                                                                                              |
| **UI Batches**      | Number of GPU draw batches emitted in the most recent frame.                                                                                                                                                                                     |
| **UI Vertices**     | Total UI quad vertices uploaded in the most recent frame.                                                                                                                                                                                        |

Tip: Press `Shift+A` (or run `Toggle Font Atlas Debug Overlay` in the Command
Palette) to inspect the `1024x1024` glyph shelf cursor, active font-size pages,
and cached glyph counts.

______________________________________________________________________

## Running the automated test suite

Peng includes a visual regression suite that runs the viewer in headless mode,
drives it over UDS IPC, and diffs screenshots against golden baselines.

```bash
# Run all unit tests and visual integration tests
zig build test

# Run an isolated module's unit tests (optionally filtered)
zig build test-geom -Dtest-filter="FRect"

# Run coverage-guided fuzzing across all registered std.testing.fuzz targets
# (optionally filter with -Dtest-filter="..."; omit =10K for the live web UI)
zig build fuzz --fuzz=10K

# Overwrite golden baseline screenshots with the current run's outputs
zig build test-integration -- --update-baselines
```

Mismatched pixels appear in red inside `testfiles/current-run/diff_*.png`.

______________________________________________________________________

## License

This project is licensed under the [GNU General Public License v3.0](LICENSE)
(GPLv3).
