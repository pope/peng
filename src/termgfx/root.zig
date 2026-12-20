//! Terminal Graphics Protocol Encoders & Detection
//!
//! Pure, zero-SDL encoders and environment-based protocol detection for
//! rendering image previews directly in terminal emulators (Kitty Graphics
//! Protocol `t=t`, VT340 Sixel, iTerm2 Inline Images OSC 1337, and ANSI
//! truecolor Unicode half-blocks).

const base64_mod = @import("base64.zig");
const detect = @import("detect.zig");
const fast_png = @import("fast_png.zig");
const geom = @import("geom");
const halfblocks = @import("halfblocks.zig");
const iterm2 = @import("iterm2.zig");
const kitty = @import("kitty.zig");
const parallel_mod = @import("parallel.zig");
const sixel = @import("sixel.zig");
const std = @import("std");
const transfer = @import("transfer.zig");

const PositiveDimsU32 = geom.PositiveDimsU32;

pub const base64 = base64_mod;
pub const CellDims = detect.CellDims;
pub const CellPixelSize = detect.CellPixelSize;
pub const cellsToPixels = detect.cellsToPixels;
pub const CompressionMode = detect.CompressionMode;
pub const createTempPreviewFile = transfer.createTempPreviewFile;
pub const default_cell_px = detect.default_cell_px;
pub const encodeFastPngParallelAlloc = fast_png.encodeFastPngParallelAlloc;
pub const encodeFilteredPngParallelAlloc =
    fast_png.encodeFilteredPngParallelAlloc;
pub const encodePngParallelAlloc = fast_png.encodePngParallelAlloc;
pub const FastPngMode = fast_png.FastPngMode;
pub const HalfblockColor = halfblocks.ColorState;
pub const HalfblockRgb = halfblocks.Rgb;
pub const isRgbaOpaque = fast_png.isRgbaOpaque;
pub const JpegEncodeFn = fast_png.JpegEncodeFn;
pub const KittyConfig = detect.KittyConfig;
pub const KittyDeleteTarget = kitty.KittyDeleteTarget;
pub const KittyLocalMethod = transfer.KittyLocalMethod;
pub const KittyMedium = kitty.KittyMedium;
pub const KittyTransferFormat = transfer.KittyTransferFormat;
pub const KittyTransferKind = transfer.KittyTransferKind;
pub const KittyTransferMode = detect.KittyTransferMode;
pub const KittyTransferResult = transfer.KittyTransferResult;
pub const KittyTransmitPlacement = kitty.KittyTransmitPlacement;
pub const max_kitty_path_len = transfer.max_kitty_path_len;
pub const NativeCodecs = fast_png.NativeCodecs;
pub const packRgbaToRgb24 = fast_png.packRgbaToRgb24;
pub const parallel = parallel_mod;
pub const PngFilter = fast_png.PngFilter;
pub const PngSource = fast_png.PngSource;
pub const PngZlibBackend = fast_png.PngZlibBackend;
pub const PreFilteredScanlines = fast_png.PreFilteredScanlines;
pub const PreviewRenderResult = transfer.PreviewRenderResult;
pub const PreviewSize = detect.PreviewSize;
pub const Protocol = detect.Protocol;
pub const protocolDisplayLabel = detect.protocolDisplayLabel;
pub const ProtocolMode = detect.ProtocolMode;
pub const queryCellPixelSize = detect.queryCellPixelSize;
pub const ResolvedProtocol = detect.ResolvedProtocol;
pub const ResolvedTarget = detect.ResolvedTarget;
pub const resolveKittyTransfer = detect.resolveKittyTransfer;
pub const RgbaView = fast_png.RgbaView;
pub const sampleHalfblockBox = halfblocks.sampleBox;
pub const sixel_hist_byte_len = sixel.hist_byte_len;
pub const TempPreviewFile = transfer.TempPreviewFile;
pub const TransportMode = detect.TransportMode;
pub const validateKittyTransfer = kitty.validateKittyTransfer;
pub const writeKittyDelete = kitty.writeKittyDelete;
pub const writeKittyPlace = kitty.writeKittyPlace;
pub const writeKittyTransmit = kitty.writeKittyTransmit;
pub const writePixelsKitty = transfer.writePixelsKitty;
pub const protocol_modes_string = detect.protocol_modes_string;
pub const protocolModesString = detect.protocolModesString;

/// Options controlling terminal graphics framing (`TransportMode` and
/// optional target cell grid / cell pixel size for Kitty `U=1` placeholders).
pub const PreviewOptions = struct {
    transport: TransportMode = .direct,
    cell_dims: ?CellDims = null,
    cell_px: ?CellPixelSize = null,
};

/// Payload for Kitty Graphics Protocol emission (`t=t` temp file, `t=s` POSIX
/// shared memory, or chunked `t=d` direct RGBA32 / PNG). Optional `image_id`
/// enables flicker-free in-place frame replacement.
pub const KittyPayload = struct {
    medium: KittyMedium,
    dims: PositiveDimsU32,
    clear_first: bool = false,
    image_id: ?u24 = null,
};

/// Pre-quantized little-endian 15-bit RGB555 Bayer-dithered Sixel keys
/// (`dims.w * dims.h * 2` bytes) paired with an optional GPU-accumulated
/// 32,768-bin little-endian `u32` histogram (`sixel_hist_byte_len` bytes).
pub const PreQuantizedSixel = struct {
    keys_le_bytes: []const u8,
    hist_le_bytes: ?[]const u8 = null,
    dims: PositiveDimsU32,
};

/// Input pixel source for VT340 Sixel encoding: either raw CPU RGBA32 pixels
/// (histogrammed and Bayer-dithered on CPU) or GPU pre-quantized little-endian
/// 15-bit RGB555 keys (`PreQuantizedSixel`).
pub const SixelSource = union(enum) {
    rgba: RgbaView,
    pre_quantized_keys: PreQuantizedSixel,
};

/// Payload for VT340 Sixel emission from either CPU RGBA32 pixels or GPU
/// pre-quantized RGB555 keys. Fans dithering/mapping and 6-row band encoding
/// across CPU cores via `io` (`allocator` **MUST** be thread-safe).
pub const SixelPixelsPayload = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    source: SixelSource,
};

/// Payload for iTerm2 Inline Images (OSC 1337) emission from encoded PNG or
/// JPEG bytes.
pub const Iterm2Payload = struct {
    image_bytes: []const u8,
    dims: PositiveDimsU32,
};

/// Payload for ANSI 24-bit truecolor Unicode half-blocks emission directly
/// from in-memory RGBA32 pixels.
pub const HalfblocksPixelsPayload = struct {
    rgba_pixels: []const u8,
    pitch: usize,
    dims: PositiveDimsU32,
};

/// Protocol-tagged payload for terminal graphics preview emission.
pub const PreviewPayload = union(Protocol) {
    kitty: KittyPayload,
    sixel: SixelPixelsPayload,
    iterm2: Iterm2Payload,
    halfblocks: HalfblocksPixelsPayload,
};

/// Writes an in-memory RGBA32 preview to stdout using either Sixel or ANSI
/// half-blocks, supplying `default_cell_px` when `opts.cell_px` is unset.
pub fn writeRgbaProtocolPreviewToStdout(
    gpa: std.mem.Allocator,
    io: std.Io,
    protocol: enum { sixel, halfblocks },
    rgba: RgbaView,
    opts: PreviewOptions,
) bool {
    return switch (protocol) {
        .sixel => writePreviewToStdout(io, .{
            .sixel = .{
                .allocator = gpa,
                .io = io,
                .source = .{ .rgba = rgba },
            },
        }, opts),
        .halfblocks => blk: {
            var hb_opts = opts;
            if (hb_opts.cell_px == null) {
                hb_opts.cell_px = default_cell_px;
            }
            break :blk writePreviewToStdout(io, .{
                .halfblocks = .{
                    .rgba_pixels = rgba.pixels,
                    .pitch = rgba.pitch,
                    .dims = rgba.dims,
                },
            }, hb_opts);
        },
    };
}

/// Zero-allocation `std.Io.Writer` wrapper that escapes `\x1b` as `\x1b\x1b`
/// for `tmux` DCS passthrough (`\x1bPtmux;...\x1b\\`).
const TmuxPassthroughWriter = struct {
    inner: *std.Io.Writer,
    interface: std.Io.Writer,

    fn init(inner: *std.Io.Writer, buf: []u8) TmuxPassthroughWriter {
        return .{
            .inner = inner,
            .interface = .{
                .vtable = &.{ .drain = drain },
                .buffer = buf,
            },
        };
    }

    fn writeEscaped(
        inner: *std.Io.Writer,
        bytes: []const u8,
    ) std.Io.Writer.Error!void {
        var rest = bytes;
        while (std.mem.findScalar(u8, rest, '\x1b')) |esc_idx| {
            if (esc_idx > 0) try inner.writeAll(rest[0..esc_idx]);
            try inner.writeAll("\x1b\x1b");
            rest = rest[esc_idx + 1 ..];
        }
        if (rest.len > 0) try inner.writeAll(rest);
    }

    fn drain(
        w: *std.Io.Writer,
        data: []const []const u8,
        splat: usize,
    ) std.Io.Writer.Error!usize {
        const self: *TmuxPassthroughWriter = @fieldParentPtr("interface", w);
        if (w.end > 0) {
            try writeEscaped(self.inner, w.buffer[0..w.end]);
            w.end = 0;
        }
        var consumed: usize = 0;
        for (data[0 .. data.len - 1]) |slice| {
            try writeEscaped(self.inner, slice);
            consumed += slice.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            try writeEscaped(self.inner, last);
            consumed += last.len;
        }
        return consumed;
    }
};

fn writePayloadRaw(
    writer: *std.Io.Writer,
    payload: PreviewPayload,
    cell_px: ?CellPixelSize,
) !void {
    return switch (payload) {
        .kitty => |k| kitty.writeKittyStandard(
            writer,
            k.medium,
            k.dims,
            k.clear_first,
            k.image_id,
        ),
        .sixel => |s| switch (s.source) {
            .pre_quantized_keys => |pq| sixel.writeSixelPreviewFromKeys(
                s.allocator,
                s.io,
                writer,
                pq.keys_le_bytes,
                pq.hist_le_bytes,
                pq.dims,
            ),
            .rgba => |v| sixel.writeSixelPreview(
                s.allocator,
                s.io,
                writer,
                v.pixels,
                v.pitch,
                v.dims,
            ),
        },
        .iterm2 => |it| iterm2.writeIterm2Preview(
            writer,
            it.image_bytes,
            it.dims,
        ),
        .halfblocks => |hb| halfblocks.writeHalfblocksPreview(
            writer,
            hb.rgba_pixels,
            hb.pitch,
            hb.dims,
            cell_px,
        ),
    };
}

fn validatePayload(payload: PreviewPayload) !void {
    switch (payload) {
        .kitty => |k| try kitty.validateMedium(k.medium, k.dims, k.image_id),
        .iterm2 => |it| {
            if (it.dims.w == 0 or it.dims.h == 0) {
                return error.InvalidDimensions;
            }
            if (it.image_bytes.len == 0) return error.EmptyPayload;
        },
        .sixel => |s| switch (s.source) {
            .pre_quantized_keys => |pq| {
                if (pq.dims.w == 0 or pq.dims.h == 0) {
                    return error.InvalidDimensions;
                }
                if (pq.dims.w > 4096 or pq.dims.h > 4096) {
                    return error.DimensionsTooLarge;
                }
                const req = @as(u64, pq.dims.w) * @as(u64, pq.dims.h) * 2;
                if (req > pq.keys_le_bytes.len) return error.BufferTooSmall;
                if (pq.hist_le_bytes) |hb| {
                    if (hb.len < sixel_hist_byte_len) {
                        return error.BufferTooSmall;
                    }
                }
            },
            .rgba => |v| {
                _ = try transfer.validateStridedPixels(
                    v.pixels,
                    v.pitch,
                    v.dims,
                    4,
                    4096,
                );
            },
        },
        .halfblocks => |hb| {
            _ = try transfer.validateStridedPixels(
                hb.rgba_pixels,
                hb.pitch,
                hb.dims,
                4,
                4096,
            );
        },
    }
}

/// Encodes and writes `payload` to `writer` using its tagged terminal
/// graphics protocol, applying `opts` (Kitty `U=1` Unicode placeholders and
/// `tmux` DCS passthrough wrapping).
// TODO(termgfx): For `.iterm2` inside `tmux`, query cell pixel height via
// `TIOCGWINSZ` (`ws_ypixel / ws_row`) to advance `tmux`'s cursor by the
// exact image row height after passthrough without over-scrolling.
pub fn writePreview(
    writer: *std.Io.Writer,
    payload: PreviewPayload,
    opts: PreviewOptions,
) !void {
    switch (opts.transport) {
        .direct => return writePayloadRaw(writer, payload, opts.cell_px),
        .tmux_unicode_placeholders => switch (payload) {
            .kitty => |k| return kitty.writeKittyUnicodePlaceholder(
                writer,
                k.medium,
                k.dims,
                opts.cell_dims,
                opts.cell_px,
                k.image_id,
            ),
            .sixel, .iterm2 => return writeTmuxPassthrough(
                writer,
                payload,
                opts.cell_px,
            ),
            .halfblocks => return writePayloadRaw(
                writer,
                payload,
                opts.cell_px,
            ),
        },
        .tmux_passthrough => switch (payload) {
            .kitty, .sixel, .iterm2 => return writeTmuxPassthrough(
                writer,
                payload,
                opts.cell_px,
            ),
            .halfblocks => return writePayloadRaw(
                writer,
                payload,
                opts.cell_px,
            ),
        },
    }
}

fn protocolLabel(payload: PreviewPayload) []const u8 {
    return switch (payload) {
        .kitty => "Kitty",
        .sixel => "Sixel",
        .iterm2 => "iTerm2",
        .halfblocks => "halfblocks",
    };
}

fn writePreviewToFile(
    io: std.Io,
    file: std.Io.File,
    payload: PreviewPayload,
    opts: PreviewOptions,
) !void {
    var buf: [16 * 1024]u8 = undefined;
    var file_writer = file.writerStreaming(io, &buf);
    const write_res: ?anyerror = blk: {
        writePreview(&file_writer.interface, payload, opts) catch |err|
            break :blk err;
        file_writer.interface.flush() catch |err| break :blk err;
        break :blk null;
    };
    if (write_res) |err| {
        return file_writer.err orelse err;
    }
}

/// Encodes and streams `payload` to `stdout`, logging non-`BrokenPipe` write
/// failures and returning `true` on success.
pub fn writePreviewToStdout(
    io: std.Io,
    payload: PreviewPayload,
    opts: PreviewOptions,
) bool {
    writePreviewToFile(io, std.Io.File.stdout(), payload, opts) catch |err| {
        if (err != error.BrokenPipe) {
            std.log.err("Failed to write {s} preview: {s}", .{
                protocolLabel(payload),
                @errorName(err),
            });
        }
        return false;
    };
    return true;
}

fn writeTmuxPassthrough(
    writer: *std.Io.Writer,
    payload: PreviewPayload,
    cell_px: ?CellPixelSize,
) !void {
    try validatePayload(payload);
    try writer.writeAll("\x1bPtmux;");
    var tmux_buf: [4 * 1024]u8 = undefined;
    var tmux_w = TmuxPassthroughWriter.init(writer, &tmux_buf);
    try writePayloadRaw(&tmux_w.interface, payload, cell_px);
    try tmux_w.interface.flush();
    try writer.writeAll("\x1b\\");
}

test "writePreview formats Kitty t=t, Sixel, iTerm2, and tmux passthrough" {
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writePreview(&w, .{
        .kitty = .{
            .medium = .{ .temp_file = "/dev/shm/a.rgba" },
            .dims = .{ .w = 320, .h = 240 },
            .clear_first = false,
        },
    }, .{});
    try std.testing.expectEqualStrings(
        "\x1b_Ga=T,f=32,s=320,v=240,t=t,q=2;L2Rldi9zaG0vYS5yZ2Jh\x1b\\",
        w.buffered(),
    );

    var w2 = std.Io.Writer.fixed(&buf);
    try writePreview(&w2, .{
        .kitty = .{
            .medium = .{ .temp_file = "/dev/shm/a.rgba" },
            .dims = .{ .w = 320, .h = 240 },
            .clear_first = true,
        },
    }, .{});
    try std.testing.expectEqualStrings(
        "\x1b_Ga=d,d=A,q=2\x1b\\" ++
            "\x1b_Ga=T,f=32,s=320,v=240,t=t,q=2;L2Rldi9zaG0vYS5yZ2Jh\x1b\\",
        w2.buffered(),
    );

    const long_path: [400]u8 = @splat('a');
    var w3 = std.Io.Writer.fixed(&buf);
    try std.testing.expectError(
        error.PathTooLong,
        writePreview(&w3, .{
            .kitty = .{
                .medium = .{ .temp_file = &long_path },
                .dims = .{ .w = 10, .h = 10 },
                .clear_first = false,
            },
        }, .{}),
    );

    var px: [4]u8 = .{ 255, 0, 0, 255 };
    var aw = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer aw.deinit();
    try writePreview(&aw.writer, .{
        .sixel = .{
            .allocator = std.testing.allocator,
            .io = std.testing.io,
            .source = .{
                .rgba = .{
                    .pixels = &px,
                    .pitch = 4,
                    .dims = .{ .w = 1, .h = 1 },
                },
            },
        },
    }, .{});
    try std.testing.expect(
        std.mem.startsWith(u8, aw.written(), "\x1bP0;1;0q\"1;1;1;1"),
    );

    var w4 = std.Io.Writer.fixed(&buf);
    try writePreview(&w4, .{
        .iterm2 = .{
            .image_bytes = "abc",
            .dims = .{ .w = 16, .h = 12 },
        },
    }, .{});
    try std.testing.expectEqualStrings(
        "\x1b]1337;File=inline=1;size=3;width=16px;height=12px;" ++
            "preserveAspectRatio=1:YWJj\x07",
        w4.buffered(),
    );

    // tmux DCS passthrough wraps payload and doubles every inner ESC byte.
    var w5 = std.Io.Writer.fixed(&buf);
    try writePreview(&w5, .{
        .iterm2 = .{
            .image_bytes = "abc",
            .dims = .{ .w = 16, .h = 12 },
        },
    }, .{ .transport = .tmux_passthrough });
    try std.testing.expectEqualStrings(
        "\x1bPtmux;\x1b\x1b]1337;File=inline=1;size=3;" ++
            "width=16px;height=12px;preserveAspectRatio=1:YWJj\x07\x1b\\",
        w5.buffered(),
    );

    // Halfblocks render natively without tmux DCS passthrough.
    var w6 = std.Io.Writer.fixed(&buf);
    try writePreview(&w6, .{
        .halfblocks = .{
            .rgba_pixels = &px,
            .pitch = 4,
            .dims = .{ .w = 1, .h = 1 },
        },
    }, .{ .transport = .tmux_passthrough });
    try std.testing.expectEqualStrings(
        "\x1b[38;2;255;0;0m\xe2\x96\x80\x1b[0m",
        w6.buffered(),
    );
}

test "writePreview tmux_unicode_placeholders and pre-DCS validation errors" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    // 1. Kitty under tmux_unicode_placeholders emits U=1 + U+10EEEE grid.
    var aw = std.Io.Writer.Allocating.init(alloc);
    defer aw.deinit();
    try writePreview(&aw.writer, .{
        .kitty = .{
            .medium = .{ .temp_file = "/tmp/p.rgba" },
            .dims = .{ .w = 16, .h = 32 },
            .image_id = 3,
        },
    }, .{
        .transport = .tmux_unicode_placeholders,
        .cell_dims = .{ .cols = 2, .rows = 2 },
        .cell_px = .{ .w = 8, .h = 16 },
    });
    try std.testing.expect(std.mem.find(u8, aw.written(), "U=1") != null);
    try std.testing.expect(
        std.mem.find(u8, aw.written(), "\xf4\x8e\xbb\xae") != null,
    );

    // 2. Sixel under tmux_unicode_placeholders falls back to tmux passthrough.
    const px = [_]u8{ 0, 255, 0, 255 };
    aw.clearRetainingCapacity();
    try writePreview(&aw.writer, .{
        .sixel = .{
            .allocator = alloc,
            .io = io,
            .source = .{
                .rgba = .{
                    .pixels = &px,
                    .pitch = 4,
                    .dims = .{ .w = 1, .h = 1 },
                },
            },
        },
    }, .{ .transport = .tmux_unicode_placeholders });
    try std.testing.expect(std.mem.startsWith(u8, aw.written(), "\x1bPtmux;"));
    try std.testing.expect(std.mem.endsWith(u8, aw.written(), "\x1b\\"));

    // 3. Pre-DCS validation errors leave zero bytes written to writer.
    aw.clearRetainingCapacity();
    try std.testing.expectError(
        error.EmptyPayload,
        writePreview(&aw.writer, .{
            .iterm2 = .{
                .image_bytes = "",
                .dims = .{ .w = 10, .h = 10 },
            },
        }, .{ .transport = .tmux_passthrough }),
    );
    try std.testing.expectEqual(@as(usize, 0), aw.written().len);

    try std.testing.expectError(
        error.InvalidDimensions,
        writePreview(&aw.writer, .{
            .iterm2 = .{
                .image_bytes = "abc",
                .dims = .{ .w = 0, .h = 10 },
            },
        }, .{ .transport = .tmux_passthrough }),
    );
    try std.testing.expectEqual(@as(usize, 0), aw.written().len);

    try std.testing.expectError(
        error.DimensionsTooLarge,
        writePreview(&aw.writer, .{
            .sixel = .{
                .allocator = alloc,
                .io = io,
                .source = .{
                    .pre_quantized_keys = .{
                        .keys_le_bytes = &px,
                        .dims = .{ .w = 4097, .h = 1 },
                    },
                },
            },
        }, .{ .transport = .tmux_passthrough }),
    );
    try std.testing.expectEqual(@as(usize, 0), aw.written().len);

    try std.testing.expectError(
        error.BufferTooSmall,
        writePreview(&aw.writer, .{
            .sixel = .{
                .allocator = alloc,
                .io = io,
                .source = .{
                    .pre_quantized_keys = .{
                        .keys_le_bytes = px[0..2],
                        .hist_le_bytes = px[0..4],
                        .dims = .{ .w = 1, .h = 1 },
                    },
                },
            },
        }, .{ .transport = .tmux_passthrough }),
    );
    try std.testing.expectEqual(@as(usize, 0), aw.written().len);
}

test {
    _ = base64_mod;
    _ = detect;
    _ = fast_png;
    _ = halfblocks;
    _ = iterm2;
    _ = kitty;
    _ = parallel_mod;
    _ = sixel;
    _ = transfer;
}
