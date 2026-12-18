const base64 = @import("base64.zig");
const detect = @import("detect.zig");
const geom = @import("geom");
const std = @import("std");
const transfer = @import("transfer.zig");

const CellDims = detect.CellDims;
const CellPixelSize = detect.CellPixelSize;
const KittyTransferResult = transfer.KittyTransferResult;
const PositiveDimsU32 = geom.PositiveDimsU32;
const TransportMode = detect.TransportMode;
const validateStridedPixels = transfer.validateStridedPixels;

/// UTF-8 encoding of Kitty's Unicode placeholder codepoint `U+10EEEE`.
const placeholder_utf8 = "\xF4\x8E\xBB\xAE";

/// First 100 official Kitty row/column combining diacritics from
/// `kitty/gen/rowcolumn-diacritics.txt`.
const row_diacritics = [_]u21{
    0x0305, 0x030D, 0x030E, 0x0310, 0x0312, 0x033D, 0x033E, 0x033F,
    0x0346, 0x034A, 0x034B, 0x034C, 0x0350, 0x0351, 0x0352, 0x0357,
    0x035B, 0x0363, 0x0364, 0x0365, 0x0366, 0x0367, 0x0368, 0x0369,
    0x036A, 0x036B, 0x036C, 0x036D, 0x036E, 0x036F, 0x0483, 0x0484,
    0x0485, 0x0486, 0x0487, 0x0592, 0x0593, 0x0594, 0x0595, 0x0597,
    0x0598, 0x0599, 0x059C, 0x059D, 0x059E, 0x059F, 0x05A0, 0x05A1,
    0x05A8, 0x05A9, 0x05AB, 0x05AC, 0x05AF, 0x05C4, 0x0610, 0x0611,
    0x0612, 0x0613, 0x0614, 0x0615, 0x0616, 0x0617, 0x0657, 0x0658,
    0x0659, 0x065A, 0x065B, 0x065D, 0x065E, 0x06D6, 0x06D7, 0x06D8,
    0x06D9, 0x06DA, 0x06DB, 0x06DC, 0x06DF, 0x06E0, 0x06E1, 0x06E2,
    0x06E4, 0x06E7, 0x06E8, 0x06EB, 0x06EC, 0x0730, 0x0732, 0x0733,
    0x0735, 0x0736, 0x073A, 0x073D, 0x073F, 0x0740, 0x0741, 0x0743,
    0x0745, 0x0747, 0x0749, 0x074A,
};

/// Fits pixel dimensions `img_dims` inside `max_cells` using `cell_px`
/// (or a standard ~1:2 terminal cell aspect ratio when `cell_px` is `null`).
fn fitCells(
    img_dims: PositiveDimsU32,
    max_cells: CellDims,
    cell_px: ?CellPixelSize,
) CellDims {
    if (img_dims.w == 0 or img_dims.h == 0 or
        max_cells.cols == 0 or max_cells.rows == 0)
    {
        return .{ .cols = 1, .rows = 1 };
    }
    const aspect: f64 = if (cell_px) |px|
        if (px.w > 0 and px.h > 0)
            @as(f64, @floatFromInt(px.h)) / @as(f64, @floatFromInt(px.w))
        else
            2.0
    else
        2.0;
    const w_f: f64 = @floatFromInt(img_dims.w);
    const h_f: f64 = @floatFromInt(img_dims.h);
    const max_c: f64 = @floatFromInt(max_cells.cols);
    const max_r: f64 = @floatFromInt(max_cells.rows);
    const scale = @min(max_c / w_f, (max_r * aspect) / h_f);
    const cols_f = @max(1.0, @min(max_c, @round(w_f * scale)));
    const rows_f = @max(1.0, @min(max_r, @round((h_f * scale) / aspect)));
    return .{
        .cols = @intFromFloat(cols_f),
        .rows = @intFromFloat(rows_f),
    };
}

fn writeUtf8Codepoint(writer: *std.Io.Writer, cp: u21) !void {
    var buf: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(cp, &buf) catch unreachable;
    try writer.writeAll(buf[0..len]);
}

/// Kitty Graphics Protocol pixel data transport medium:
/// - `.temp_file`: local temporary RGBA32 file (`t=t`, unlinked by terminal).
/// - `.shared_memory`: local POSIX shared memory object (`t=s`, unlinked by
///   terminal).
/// - `.direct_rgb`: inline 4096-byte base64 RGB24 chunks (`f=24,t=d`, 25%
///   smaller than RGBA32 for opaque images).
/// - `.direct_rgba`: inline 4096-byte base64 RGBA32 chunks (`f=32,t=d`).
/// - `.direct_png`: inline 4096-byte base64 PNG chunks (`f=100,t=d`, best for
///   SSH).
pub const KittyMedium = union(enum) {
    temp_file: []const u8,
    shared_memory: []const u8,
    direct_rgb: struct {
        rgb_pixels: []const u8,
        pitch: usize,
    },
    direct_rgba: struct {
        rgba_pixels: []const u8,
        pitch: usize,
    },
    direct_png: []const u8,
};

/// Validates `medium`, `dims`, and optional explicit `image_id` before
/// emitting any Kitty escape sequence.
pub fn validateMedium(
    medium: KittyMedium,
    dims: PositiveDimsU32,
    image_id: ?u24,
) !void {
    if (dims.w == 0 or dims.h == 0) return error.InvalidDimensions;
    if (image_id) |id| {
        if (id == 0) return error.InvalidImageId;
    }
    switch (medium) {
        .temp_file => |path| {
            if (path.len == 0) return error.EmptyPayload;
            if (std.base64.standard.Encoder.calcSize(path.len) > 512) {
                return error.PathTooLong;
            }
        },
        .shared_memory => |name| {
            if (name.len == 0) return error.EmptyPayload;
            if (std.base64.standard.Encoder.calcSize(name.len) > 512) {
                return error.PathTooLong;
            }
        },
        .direct_rgb => |d| {
            _ = try validateStridedPixels(d.rgb_pixels, d.pitch, dims, 3, 4096);
        },
        .direct_rgba => |d| {
            _ = try validateStridedPixels(
                d.rgba_pixels,
                d.pitch,
                dims,
                4,
                4096,
            );
        },
        .direct_png => |png| {
            if (png.len == 0) return error.EmptyPayload;
        },
    }
}

/// Derives a deterministic non-zero 24-bit Kitty image ID from `medium` and
/// `dims` so the ID fits directly in an RGB foreground color
/// `\x1b[38;2;r;g;bm`.
fn imageIdFromMedium(medium: KittyMedium, dims: PositiveDimsU32) u24 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(std.mem.asBytes(&dims.w));
    hasher.update(std.mem.asBytes(&dims.h));
    switch (medium) {
        .temp_file => |path| hasher.update(path),
        .shared_memory => |name| hasher.update(name),
        .direct_rgb => |d| {
            const row_bytes: usize = @as(usize, dims.w) * 3;
            const sample_len = @min(row_bytes, 256);
            const h_usize: usize = @intCast(dims.h);
            const sample_rows = [_]usize{ 0, h_usize / 2, h_usize - 1 };
            for (sample_rows) |row| {
                const start = row * d.pitch;
                hasher.update(d.rgb_pixels[start .. start + sample_len]);
            }
        },
        .direct_rgba => |d| {
            const row_bytes: usize = @as(usize, dims.w) * 4;
            const sample_len = @min(row_bytes, 256);
            const h_usize: usize = @intCast(dims.h);
            const sample_rows = [_]usize{ 0, h_usize / 2, h_usize - 1 };
            for (sample_rows) |row| {
                const start = row * d.pitch;
                hasher.update(d.rgba_pixels[start .. start + sample_len]);
            }
        },
        .direct_png => |png| hasher.update(png),
    }
    const id: u24 = @truncate(hasher.final());
    return if (id == 0) 1 else id;
}

fn emitDirectChunk(
    writer: *std.Io.Writer,
    raw_chunk: []const u8,
    first_header: []const u8,
    is_first: bool,
    more: u8,
    tmux_wrap: bool,
) !void {
    // Up to 3072 raw bytes encode to at most 4096 base64 characters.
    var b64_buf: [4096]u8 = undefined;
    const encoded = base64.encode(&b64_buf, raw_chunk);
    if (tmux_wrap) {
        if (is_first) {
            try writer.print(
                "\x1bPtmux;\x1b\x1b_G{s},t=d,m={d};{s}\x1b\x1b\\\x1b\\",
                .{ first_header, more, encoded },
            );
        } else {
            try writer.print(
                "\x1bPtmux;\x1b\x1b_Gm={d};{s}\x1b\x1b\\\x1b\\",
                .{ more, encoded },
            );
        }
    } else {
        if (is_first) {
            try writer.print(
                "\x1b_G{s},t=d,m={d};{s}\x1b\\",
                .{ first_header, more, encoded },
            );
        } else {
            try writer.print(
                "\x1b_Gm={d};{s}\x1b\\",
                .{ more, encoded },
            );
        }
    }
}

fn writeDirectBytesChunks(
    writer: *std.Io.Writer,
    bytes: []const u8,
    first_header: []const u8,
    tmux_wrap: bool,
) !void {
    const chunk_raw_max: usize = 3072;
    var offset: usize = 0;
    var is_first = true;
    while (offset < bytes.len) {
        const end = @min(offset + chunk_raw_max, bytes.len);
        const more: u8 = if (end < bytes.len) 1 else 0;
        try emitDirectChunk(
            writer,
            bytes[offset..end],
            first_header,
            is_first,
            more,
            tmux_wrap,
        );
        offset = end;
        is_first = false;
    }
}

fn writeDirectPixelChunks(
    writer: *std.Io.Writer,
    pixels: []const u8,
    pitch: usize,
    dims: PositiveDimsU32,
    bpp: usize,
    first_header: []const u8,
    tmux_wrap: bool,
) !void {
    const row_bytes: usize = @as(usize, dims.w) * bpp;
    const total_bytes: usize = row_bytes * @as(usize, dims.h);
    var raw_buf: [3072]u8 = undefined;
    var raw_len: usize = 0;
    var emitted_bytes: usize = 0;
    var is_first = true;

    for (0..@as(usize, dims.h)) |row| {
        const row_start = row * pitch;
        var slice = pixels[row_start .. row_start + row_bytes];
        while (slice.len > 0) {
            const take = @min(slice.len, raw_buf.len - raw_len);
            @memcpy(raw_buf[raw_len .. raw_len + take], slice[0..take]);
            raw_len += take;
            slice = slice[take..];

            if (raw_len == raw_buf.len or
                emitted_bytes + raw_len == total_bytes)
            {
                emitted_bytes += raw_len;
                const more: u8 = if (emitted_bytes < total_bytes) 1 else 0;
                try emitDirectChunk(
                    writer,
                    raw_buf[0..raw_len],
                    first_header,
                    is_first,
                    more,
                    tmux_wrap,
                );
                is_first = false;
                raw_len = 0;
            }
        }
    }
}

fn formatIdParam(buf: []u8, image_id: ?u24) []const u8 {
    const id = image_id orelse return "";
    return std.mem.print(buf, ",i={d}", .{id}) catch unreachable;
}

/// Target scope for `writeKittyDelete` (`a=d`).
pub const KittyDeleteTarget = union(enum) {
    all,
    by_id: struct {
        id: u32,
        free_data: bool = false,
    },
};

/// Writes a Kitty Graphics Protocol delete (`a=d`) sequence to `writer`,
/// wrapped in `tmux` DCS passthrough when `transport != .direct`.
pub fn writeKittyDelete(
    writer: *std.Io.Writer,
    target: KittyDeleteTarget,
    transport: TransportMode,
) !void {
    const tmux_wrap = switch (transport) {
        .direct => false,
        .tmux_passthrough, .tmux_unicode_placeholders => true,
    };
    const prefix = if (tmux_wrap) "\x1bPtmux;\x1b\x1b_G" else "\x1b_G";
    const suffix = if (tmux_wrap) "\x1b\x1b\\\x1b\\" else "\x1b\\";
    switch (target) {
        .all => try writer.print("{s}a=d,d=A,q=2{s}", .{ prefix, suffix }),
        .by_id => |t| {
            const d_code: u8 = if (t.free_data) 'I' else 'i';
            try writer.print(
                "{s}a=d,d={c},i={d},q=2{s}",
                .{ prefix, d_code, t.id, suffix },
            );
        },
    }
}

/// Placement parameters for format-aware Kitty `a=T` transmit and `a=p`
/// re-placement escape sequences.
pub const KittyTransmitPlacement = struct {
    image_id: u32,
    placement_id: ?u32 = null,
    z_index: ?i32 = null,
    no_cursor_move: bool = false,
    cell_x_offset: u32 = 0,
    cell_y_offset: u32 = 0,
    cols: ?u32 = null,
    rows: ?u32 = null,
};

fn formatPlacementOptions(
    buf: []u8,
    p: KittyTransmitPlacement,
) []const u8 {
    var len: usize = 0;
    const id_s = std.mem.print(buf[len..], ",i={d}", .{p.image_id}) catch
        unreachable;
    len += id_s.len;
    if (p.placement_id) |pid| {
        const s = std.mem.print(buf[len..], ",p={d}", .{pid}) catch unreachable;
        len += s.len;
    }
    if (p.z_index) |z| {
        const s = std.mem.print(buf[len..], ",z={d}", .{z}) catch unreachable;
        len += s.len;
    }
    if (p.no_cursor_move) {
        const s = std.mem.print(buf[len..], ",C=1", .{}) catch unreachable;
        len += s.len;
    }
    if (p.cell_x_offset > 0) {
        const s = std.mem.print(buf[len..], ",X={d}", .{p.cell_x_offset}) catch
            unreachable;
        len += s.len;
    }
    if (p.cell_y_offset > 0) {
        const s = std.mem.print(buf[len..], ",Y={d}", .{p.cell_y_offset}) catch
            unreachable;
        len += s.len;
    }
    if (p.cols) |c| {
        const s = std.mem.print(buf[len..], ",c={d}", .{c}) catch unreachable;
        len += s.len;
    }
    if (p.rows) |r| {
        const s = std.mem.print(buf[len..], ",r={d}", .{r}) catch unreachable;
        len += s.len;
    }
    return buf[0..len];
}

/// Validates a local `KittyTransferResult` name before opening a synchronized
/// terminal output block.
pub fn validateKittyTransfer(transfer_res: KittyTransferResult) !void {
    const name = transfer_res.name();
    if (name.len == 0) return error.EmptyPayload;
    if (std.base64.standard.Encoder.calcSize(name.len) > 512) {
        return error.PathTooLong;
    }
}

/// Writes a format-aware (`f=24` or `f=32`) Kitty `a=T` transmit+place
/// sequence for a local `KittyTransferResult` (`t=s` or `t=t`).
pub fn writeKittyTransmit(
    writer: *std.Io.Writer,
    transfer_res: KittyTransferResult,
    placement: KittyTransmitPlacement,
) !void {
    try validateKittyTransfer(transfer_res);
    var b64_buf: [512]u8 = undefined;
    const encoded = std.base64.standard.Encoder.encode(
        &b64_buf,
        transfer_res.name(),
    );
    const fmt_num: u8 = switch (transfer_res.format) {
        .rgb => 24,
        .rgba => 32,
    };
    const medium_ch: u8 = switch (transfer_res.kind) {
        .shared_memory => 's',
        .temp_file => 't',
    };
    var opt_buf: [128]u8 = undefined;
    const opts = formatPlacementOptions(&opt_buf, placement);
    try writer.print(
        "\x1b_Ga=T,f={d},s={d},v={d}{s},t={c},q=2;{s}\x1b\\",
        .{
            fmt_num,
            transfer_res.dims.w,
            transfer_res.dims.h,
            opts,
            medium_ch,
            encoded,
        },
    );
}

/// Writes a Kitty `a=p` placement-only sequence for an already-uploaded image.
pub fn writeKittyPlace(
    writer: *std.Io.Writer,
    placement: KittyTransmitPlacement,
) !void {
    var opt_buf: [128]u8 = undefined;
    const opts = formatPlacementOptions(&opt_buf, placement);
    try writer.print("\x1b_Ga=p{s},q=2\x1b\\", .{opts});
}

/// Writes a standard Kitty Graphics Protocol escape sequence (`t=t`, `t=s`, or
/// chunked `t=d`) to `writer` using native pixel dimensions. When `image_id`
/// is non-null, includes `i=<id>` for flicker-free in-place frame replacement.
pub fn writeKittyStandard(
    writer: *std.Io.Writer,
    medium: KittyMedium,
    dims: PositiveDimsU32,
    clear_first: bool,
    image_id: ?u24,
) !void {
    try validateMedium(medium, dims, image_id);
    if (clear_first) {
        try writeKittyDelete(writer, .all, .direct);
    }
    var id_buf: [16]u8 = undefined;
    const id_param = formatIdParam(&id_buf, image_id);
    switch (medium) {
        .temp_file => |temp_path| {
            var b64_buf: [512]u8 = undefined;
            const encoded = std.base64.standard.Encoder.encode(
                &b64_buf,
                temp_path,
            );
            try writer.print(
                "\x1b_Ga=T,f=32,s={d},v={d}{s},t=t,q=2;{s}\x1b\\",
                .{ dims.w, dims.h, id_param, encoded },
            );
        },
        .shared_memory => |shm_name| {
            var b64_buf: [512]u8 = undefined;
            const encoded = std.base64.standard.Encoder.encode(
                &b64_buf,
                shm_name,
            );
            try writer.print(
                "\x1b_Ga=T,f=32,s={d},v={d}{s},t=s,q=2;{s}\x1b\\",
                .{ dims.w, dims.h, id_param, encoded },
            );
        },
        .direct_rgb => |d| {
            var hdr_buf: [112]u8 = undefined;
            const header = std.mem.print(
                &hdr_buf,
                "a=T,f=24,s={d},v={d}{s},q=2",
                .{ dims.w, dims.h, id_param },
            ) catch unreachable;
            try writeDirectPixelChunks(
                writer,
                d.rgb_pixels,
                d.pitch,
                dims,
                3,
                header,
                false,
            );
        },
        .direct_rgba => |d| {
            var hdr_buf: [112]u8 = undefined;
            const header = std.mem.print(
                &hdr_buf,
                "a=T,f=32,s={d},v={d}{s},q=2",
                .{ dims.w, dims.h, id_param },
            ) catch unreachable;
            try writeDirectPixelChunks(
                writer,
                d.rgba_pixels,
                d.pitch,
                dims,
                4,
                header,
                false,
            );
        },
        .direct_png => |png| {
            var hdr_buf: [64]u8 = undefined;
            const header = std.mem.print(
                &hdr_buf,
                "a=T,f=100{s},q=2",
                .{id_param},
            ) catch unreachable;
            try writeDirectBytesChunks(
                writer,
                png,
                header,
                false,
            );
        },
    }
}

/// Writes a Kitty Graphics Protocol Unicode Placeholder (`U=1`) sequence for
/// `tmux`: uploads the virtual placement (`a=T,U=1,i=<id>,c=<cols>,r=<rows>`)
/// wrapped in `tmux` DCS passthrough (per-chunk for `t=d`), then emits plain
/// `U+10EEEE` placeholder text cells so `tmux` tracks placement cleanly.
pub fn writeKittyUnicodePlaceholder(
    writer: *std.Io.Writer,
    medium: KittyMedium,
    dims: PositiveDimsU32,
    cell_dims: ?CellDims,
    cell_px: ?CellPixelSize,
    image_id: ?u24,
) !void {
    try validateMedium(medium, dims, image_id);

    const raw_cells = cell_dims orelse CellDims{ .cols = 80, .rows = 24 };
    const max_cells: CellDims = .{
        .cols = raw_cells.cols,
        .rows = @min(raw_cells.rows, @as(u32, row_diacritics.len)),
    };
    const fit = fitCells(dims, max_cells, cell_px);

    const id = image_id orelse imageIdFromMedium(medium, dims);
    switch (medium) {
        .temp_file => |temp_path| {
            var b64_buf: [512]u8 = undefined;
            const encoded = std.base64.standard.Encoder.encode(
                &b64_buf,
                temp_path,
            );
            try writer.print(
                "\x1bPtmux;\x1b\x1b_Ga=T,U=1,f=32,s={d},v={d}," ++
                    "i={d},c={d},r={d},t=t,q=2;{s}\x1b\x1b\\\x1b\\",
                .{ dims.w, dims.h, id, fit.cols, fit.rows, encoded },
            );
        },
        .shared_memory => |shm_name| {
            var b64_buf: [512]u8 = undefined;
            const encoded = std.base64.standard.Encoder.encode(
                &b64_buf,
                shm_name,
            );
            try writer.print(
                "\x1bPtmux;\x1b\x1b_Ga=T,U=1,f=32,s={d},v={d}," ++
                    "i={d},c={d},r={d},t=s,q=2;{s}\x1b\x1b\\\x1b\\",
                .{ dims.w, dims.h, id, fit.cols, fit.rows, encoded },
            );
        },
        .direct_rgb => |d| {
            var hdr_buf: [128]u8 = undefined;
            const header = std.mem.print(
                &hdr_buf,
                "a=T,U=1,f=24,s={d},v={d},i={d},c={d},r={d},q=2",
                .{ dims.w, dims.h, id, fit.cols, fit.rows },
            ) catch unreachable;
            try writeDirectPixelChunks(
                writer,
                d.rgb_pixels,
                d.pitch,
                dims,
                3,
                header,
                true,
            );
        },
        .direct_rgba => |d| {
            var hdr_buf: [128]u8 = undefined;
            const header = std.mem.print(
                &hdr_buf,
                "a=T,U=1,f=32,s={d},v={d},i={d},c={d},r={d},q=2",
                .{ dims.w, dims.h, id, fit.cols, fit.rows },
            ) catch unreachable;
            try writeDirectPixelChunks(
                writer,
                d.rgba_pixels,
                d.pitch,
                dims,
                4,
                header,
                true,
            );
        },
        .direct_png => |png| {
            var hdr_buf: [128]u8 = undefined;
            const header = std.mem.print(
                &hdr_buf,
                "a=T,U=1,f=100,i={d},c={d},r={d},q=2",
                .{ id, fit.cols, fit.rows },
            ) catch unreachable;
            try writeDirectBytesChunks(
                writer,
                png,
                header,
                true,
            );
        },
    }

    const r: u8 = @intCast((id >> 16) & 0xFF);
    const g: u8 = @intCast((id >> 8) & 0xFF);
    const b: u8 = @intCast(id & 0xFF);
    try writer.print("\x1b[38;2;{d};{d};{d}m", .{ r, g, b });

    for (0..fit.rows) |row| {
        try writer.writeAll(placeholder_utf8);
        try writeUtf8Codepoint(writer, row_diacritics[row]);
        try writeUtf8Codepoint(writer, row_diacritics[0]);
        for (1..fit.cols) |_| {
            try writer.writeAll(placeholder_utf8);
        }
        if (row + 1 < fit.rows) {
            try writer.writeByte('\n');
        }
    }

    try writer.writeAll("\x1b[39m");
}

test "fitCells preserves aspect ratio for landscape and portrait images" {
    const land = fitCells(
        .{ .w = 400, .h = 266 },
        .{ .cols = 60, .rows = 30 },
        null,
    );
    try std.testing.expectEqual(@as(u32, 60), land.cols);
    try std.testing.expectEqual(@as(u32, 20), land.rows);

    const port = fitCells(
        .{ .w = 266, .h = 400 },
        .{ .cols = 60, .rows = 30 },
        null,
    );
    try std.testing.expectEqual(@as(u32, 40), port.cols);
    try std.testing.expectEqual(@as(u32, 30), port.rows);

    // Square 10x10 cells yield 1:1 cell aspect ratio.
    const sq = fitCells(
        .{ .w = 400, .h = 200 },
        .{ .cols = 40, .rows = 40 },
        .{ .w = 10, .h = 10 },
    );
    try std.testing.expectEqual(@as(u32, 40), sq.cols);
    try std.testing.expectEqual(@as(u32, 20), sq.rows);
}

test "writeKittyUnicodePlaceholder emits U=1 upload and U+10EEEE grid" {
    const allocator = std.testing.allocator;
    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();

    try writeKittyUnicodePlaceholder(
        &aw.writer,
        .{ .temp_file = "/dev/shm/a.rgba" },
        .{ .w = 400, .h = 200 },
        .{ .cols = 8, .rows = 4 },
        null,
        null,
    );
    const out = aw.written();
    try std.testing.expect(
        std.mem.startsWith(u8, out, "\x1bPtmux;\x1b\x1b_Ga=T,U=1,f=32,s=400,"),
    );
    try std.testing.expect(std.mem.find(u8, out, "c=8,r=2,t=t,q=2;") != null);
    try std.testing.expect(std.mem.find(u8, out, placeholder_utf8) != null);
    try std.testing.expect(std.mem.endsWith(u8, out, "\x1b[39m"));

    // 1-col / >100-row clamping preserves aspect ratio.
    var aw2 = std.Io.Writer.Allocating.init(allocator);
    defer aw2.deinit();
    try writeKittyUnicodePlaceholder(
        &aw2.writer,
        .{ .temp_file = "/dev/shm/b.rgba" },
        .{ .w = 200, .h = 400 },
        .{ .cols = 1, .rows = 150 },
        null,
        null,
    );
    const out2 = aw2.written();
    try std.testing.expect(
        std.mem.startsWith(u8, out2, "\x1bPtmux;\x1b\x1b_Ga=T,U=1,"),
    );
    try std.testing.expect(std.mem.find(u8, out2, "c=1,r=1,t=t,q=2;") != null);
}

test "writeKittyStandard and U=1 support direct_rgba chunking and pitch" {
    const allocator = std.testing.allocator;

    // 1x2 padded pitch (8 bytes per row, 4 bytes active): strips padding.
    const padded = [_]u8{
        1, 2, 3, 255, 99, 99, 99, 99,
        4, 5, 6, 255, 88, 88, 88, 88,
    };
    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();
    try writeKittyStandard(
        &aw.writer,
        .{ .direct_rgba = .{ .rgba_pixels = &padded, .pitch = 8 } },
        .{ .w = 1, .h = 2 },
        false,
        null,
    );
    // base64({1,2,3,255,4,5,6,255}) = "AQID/wQFBv8="
    try std.testing.expectEqualStrings(
        "\x1b_Ga=T,f=32,s=1,v=2,q=2,t=d,m=0;AQID/wQFBv8=\x1b\\",
        aw.written(),
    );

    // 32x32 RGBA = 4096 bytes -> 2 chunks (3072 bytes m=1, 1024 bytes m=0).
    const big: [32 * 32 * 4]u8 = @splat(0xAA);
    var aw2 = std.Io.Writer.Allocating.init(allocator);
    defer aw2.deinit();
    try writeKittyStandard(
        &aw2.writer,
        .{ .direct_rgba = .{ .rgba_pixels = &big, .pitch = 32 * 4 } },
        .{ .w = 32, .h = 32 },
        false,
        null,
    );
    const out2 = aw2.written();
    try std.testing.expect(
        std.mem.startsWith(u8, out2, "\x1b_Ga=T,f=32,s=32,v=32,q=2,t=d,m=1;"),
    );
    try std.testing.expect(std.mem.find(u8, out2, "\x1b\\\x1b_Gm=0;") != null);

    // U=1 tmux placeholder wraps each direct_rgba chunk in DCS passthrough.
    var aw3 = std.Io.Writer.Allocating.init(allocator);
    defer aw3.deinit();
    try writeKittyUnicodePlaceholder(
        &aw3.writer,
        .{ .direct_rgba = .{ .rgba_pixels = &big, .pitch = 32 * 4 } },
        .{ .w = 32, .h = 32 },
        .{ .cols = 4, .rows = 2 },
        null,
        null,
    );
    const out3 = aw3.written();
    try std.testing.expect(
        std.mem.startsWith(u8, out3, "\x1bPtmux;\x1b\x1b_Ga=T,U=1,f=32,s=32,"),
    );
    try std.testing.expect(
        std.mem.find(u8, out3, "\x1bPtmux;\x1b\x1b_Gm=0;") != null,
    );
    try std.testing.expect(std.mem.endsWith(u8, out3, "\x1b[39m"));

    // Exact 3072-byte chunk boundary (24x32 RGBA = 3072 bytes) emits a single
    // m=0 chunk with no empty trailing chunk.
    const exact: [24 * 32 * 4]u8 = @splat(0x55);
    var aw4 = std.Io.Writer.Allocating.init(allocator);
    defer aw4.deinit();
    try writeKittyStandard(
        &aw4.writer,
        .{ .direct_rgba = .{ .rgba_pixels = &exact, .pitch = 24 * 4 } },
        .{ .w = 24, .h = 32 },
        false,
        null,
    );
    try std.testing.expect(std.mem.startsWith(
        u8,
        aw4.written(),
        "\x1b_Ga=T,f=32,s=24,v=32,q=2,t=d,m=0;",
    ));
    try std.testing.expect(std.mem.find(u8, aw4.written(), "m=1") == null);
}

test "writeKittyStandard and U=1 support direct_png (f=100) chunking" {
    const allocator = std.testing.allocator;

    var aw_empty = std.Io.Writer.Allocating.init(allocator);
    defer aw_empty.deinit();
    try std.testing.expectError(
        error.EmptyPayload,
        writeKittyStandard(
            &aw_empty.writer,
            .{ .direct_png = "" },
            .{ .w = 10, .h = 10 },
            false,
            null,
        ),
    );

    // Small single-chunk PNG bytes
    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();
    try writeKittyStandard(
        &aw.writer,
        .{ .direct_png = "abc" },
        .{ .w = 16, .h = 12 },
        false,
        null,
    );
    try std.testing.expectEqualStrings(
        "\x1b_Ga=T,f=100,q=2,t=d,m=0;YWJj\x1b\\",
        aw.written(),
    );

    // Multi-chunk PNG bytes (> 3072 raw bytes) with U=1 tmux placeholder
    const big_png: [4000]u8 = @splat(0x77);
    var aw2 = std.Io.Writer.Allocating.init(allocator);
    defer aw2.deinit();
    try writeKittyUnicodePlaceholder(
        &aw2.writer,
        .{ .direct_png = &big_png },
        .{ .w = 400, .h = 200 },
        .{ .cols = 8, .rows = 4 },
        null,
        null,
    );
    const out2 = aw2.written();
    try std.testing.expect(
        std.mem.startsWith(u8, out2, "\x1bPtmux;\x1b\x1b_Ga=T,U=1,f=100,i="),
    );
    try std.testing.expect(std.mem.find(u8, out2, ",t=d,m=1;") != null);
    try std.testing.expect(
        std.mem.find(u8, out2, "\x1bPtmux;\x1b\x1b_Gm=0;") != null,
    );
    try std.testing.expect(std.mem.endsWith(u8, out2, "\x1b[39m"));

    // Exact 3072-byte boundary emits a single m=0 chunk.
    const exact_png: [3072]u8 = @splat(0x33);
    var aw3 = std.Io.Writer.Allocating.init(allocator);
    defer aw3.deinit();
    try writeKittyStandard(
        &aw3.writer,
        .{ .direct_png = &exact_png },
        .{ .w = 16, .h = 16 },
        false,
        null,
    );
    try std.testing.expect(
        std.mem.startsWith(u8, aw3.written(), "\x1b_Ga=T,f=100,q=2,t=d,m=0;"),
    );
    try std.testing.expect(std.mem.find(u8, aw3.written(), "m=1") == null);
}

test "writeKittyStandard and U=1 support shared_memory (t=s) and image_id" {
    const allocator = std.testing.allocator;
    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();
    try writeKittyStandard(
        &aw.writer,
        .{ .shared_memory = "/peng-1" },
        .{ .w = 320, .h = 240 },
        false,
        42,
    );
    // base64("/peng-1") = "L3BlbmctMQ=="
    try std.testing.expectEqualStrings(
        "\x1b_Ga=T,f=32,s=320,v=240,i=42,t=s,q=2;L3BlbmctMQ==\x1b\\",
        aw.written(),
    );

    var aw2 = std.Io.Writer.Allocating.init(allocator);
    defer aw2.deinit();
    try writeKittyUnicodePlaceholder(
        &aw2.writer,
        .{ .shared_memory = "/peng-1" },
        .{ .w = 400, .h = 200 },
        .{ .cols = 8, .rows = 4 },
        null,
        7,
    );
    const out2 = aw2.written();
    try std.testing.expect(
        std.mem.startsWith(
            u8,
            out2,
            "\x1bPtmux;\x1b\x1b_Ga=T,U=1,f=32,s=400,v=200,i=7,c=8,r=2,t=s,",
        ),
    );
    try std.testing.expect(std.mem.find(u8, out2, "\x1b[38;2;0;0;7m") != null);

    var aw_bad = std.Io.Writer.Allocating.init(allocator);
    defer aw_bad.deinit();
    try std.testing.expectError(
        error.InvalidImageId,
        writeKittyStandard(
            &aw_bad.writer,
            .{ .shared_memory = "/peng-1" },
            .{ .w = 10, .h = 10 },
            false,
            0,
        ),
    );

    // Explicit image_id on direct_png emits i=<id>.
    var aw3 = std.Io.Writer.Allocating.init(allocator);
    defer aw3.deinit();
    try writeKittyStandard(
        &aw3.writer,
        .{ .direct_png = "abc" },
        .{ .w = 16, .h = 12 },
        false,
        99,
    );
    try std.testing.expectEqualStrings(
        "\x1b_Ga=T,f=100,i=99,q=2,t=d,m=0;YWJj\x1b\\",
        aw3.written(),
    );

    // direct_rgb emits f=24 and strips row padding.
    const rgb_padded = [_]u8{
        1, 2, 3, 99,
        4, 5, 6, 88,
    };
    var aw4 = std.Io.Writer.Allocating.init(allocator);
    defer aw4.deinit();
    try writeKittyStandard(
        &aw4.writer,
        .{ .direct_rgb = .{ .rgb_pixels = &rgb_padded, .pitch = 4 } },
        .{ .w = 1, .h = 2 },
        false,
        null,
    );
    // base64({1,2,3,4,5,6}) = "AQIDBAUG"
    try std.testing.expectEqualStrings(
        "\x1b_Ga=T,f=24,s=1,v=2,q=2,t=d,m=0;AQIDBAUG\x1b\\",
        aw4.written(),
    );
}

test "writeKittyDelete, writeKittyTransmit, and writeKittyPlace formatting" {
    const alloc = std.testing.allocator;
    var aw = std.Io.Writer.Allocating.init(alloc);
    defer aw.deinit();

    // 1. writeKittyDelete: direct vs tmux, all vs by_id (i vs I).
    try writeKittyDelete(&aw.writer, .all, .direct);
    try std.testing.expectEqualStrings("\x1b_Ga=d,d=A,q=2\x1b\\", aw.written());

    aw.clearRetainingCapacity();
    try writeKittyDelete(
        &aw.writer,
        .{ .by_id = .{ .id = 7, .free_data = false } },
        .direct,
    );
    try std.testing.expectEqualStrings(
        "\x1b_Ga=d,d=i,i=7,q=2\x1b\\",
        aw.written(),
    );

    aw.clearRetainingCapacity();
    try writeKittyDelete(
        &aw.writer,
        .{ .by_id = .{ .id = 9, .free_data = true } },
        .tmux_passthrough,
    );
    try std.testing.expectEqualStrings(
        "\x1bPtmux;\x1b\x1b_Ga=d,d=I,i=9,q=2\x1b\x1b\\\x1b\\",
        aw.written(),
    );

    aw.clearRetainingCapacity();
    try writeKittyDelete(&aw.writer, .all, .tmux_unicode_placeholders);
    try std.testing.expectEqualStrings(
        "\x1bPtmux;\x1b\x1b_Ga=d,d=A,q=2\x1b\x1b\\\x1b\\",
        aw.written(),
    );

    // 2. writeKittyTransmit: SHM RGB24 + temp_file RGBA32 + full placement.
    var shm_tr: KittyTransferResult = .{
        .kind = .shared_memory,
        .format = .rgb,
        .dims = .{ .w = 64, .h = 32 },
    };
    const shm_name = "/peng-a";
    @memcpy(shm_tr.name_buf[0..shm_name.len], shm_name);
    shm_tr.name_len = shm_name.len;

    const placement: KittyTransmitPlacement = .{
        .image_id = 42,
        .placement_id = 3,
        .z_index = -5,
        .no_cursor_move = true,
        .cell_x_offset = 2,
        .cell_y_offset = 4,
        .cols = 12,
        .rows = 6,
    };
    aw.clearRetainingCapacity();
    try writeKittyTransmit(&aw.writer, shm_tr, placement);
    try std.testing.expectEqualStrings(
        "\x1b_Ga=T,f=24,s=64,v=32,i=42,p=3,z=-5," ++
            "C=1,X=2,Y=4,c=12,r=6,t=s,q=2;L3BlbmctYQ==\x1b\\",
        aw.written(),
    );

    var tmp_tr: KittyTransferResult = .{
        .kind = .temp_file,
        .format = .rgba,
        .dims = .{ .w = 8, .h = 4 },
    };
    const tmp_name = "/tmp/x";
    @memcpy(tmp_tr.name_buf[0..tmp_name.len], tmp_name);
    tmp_tr.name_len = tmp_name.len;
    aw.clearRetainingCapacity();
    try writeKittyTransmit(&aw.writer, tmp_tr, .{ .image_id = 5 });
    try std.testing.expectEqualStrings(
        "\x1b_Ga=T,f=32,s=8,v=4,i=5,t=t,q=2;L3RtcC94\x1b\\",
        aw.written(),
    );

    // 3. writeKittyPlace emits a=p with placement options.
    aw.clearRetainingCapacity();
    try writeKittyPlace(&aw.writer, placement);
    try std.testing.expectEqualStrings(
        "\x1b_Ga=p,i=42,p=3,z=-5,C=1,X=2,Y=4,c=12,r=6,q=2\x1b\\",
        aw.written(),
    );

    // 4. validateKittyTransfer rejects empty names.
    var empty_tr = shm_tr;
    empty_tr.name_len = 0;
    try std.testing.expectError(
        error.EmptyPayload,
        validateKittyTransfer(empty_tr),
    );
}
