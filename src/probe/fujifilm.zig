//! Fujifilm RAF Camera RAW Container Probing
//! Parses Fujifilm `"FUJIFILM"` container headers, big-endian CFA metadata
//! dimension tables, embedded JPEG preview locations, and EXIF orientation.

const geom = @import("geom");
const io_bytes = @import("io_bytes.zig");
const std = @import("std");
const tiff = @import("tiff.zig");

const extractJpegThumbnailLocation = tiff.extractJpegThumbnailLocation;
const parseExifOrientation = tiff.parseExifOrientation;
const PhysicalDims = geom.PhysicalDims;
const RawHeaderProbe = tiff.RawHeaderProbe;
const readJpegDimensions = tiff.readJpegDimensions;
const ThumbnailLocation = io_bytes.ThumbnailLocation;

/// Reads the embedded preview JPEG byte offset and length from a
/// Fujifilm RAF file header.
fn extractPreviewLocation(
    header_bytes: []const u8,
) ?ThumbnailLocation {
    if (header_bytes.len < 92) return null;
    if (!std.mem.startsWith(u8, header_bytes, "FUJIFILM")) return null;
    const off = std.mem.readInt(u32, header_bytes[84..88], .big);
    const len = std.mem.readInt(u32, header_bytes[88..92], .big);
    if (off == 0 or len == 0) return null;
    return .{
        .file_offset = off,
        .length = len,
    };
}

/// Reads the metadata block byte offset and length from a Fujifilm RAF
/// file header.
fn extractMetadataLocation(
    header_bytes: []const u8,
) ?ThumbnailLocation {
    if (header_bytes.len < 100) return null;
    if (!std.mem.startsWith(u8, header_bytes, "FUJIFILM")) return null;
    const off = std.mem.readInt(u32, header_bytes[92..96], .big);
    const len = std.mem.readInt(u32, header_bytes[96..100], .big);
    if (off == 0 or len == 0) return null;
    return .{
        .file_offset = off,
        .length = len,
    };
}

/// Parses full camera sensor dimensions from the Fujifilm RAF metadata
/// records block.
fn parseDimensions(meta_bytes: []const u8) ?PhysicalDims {
    if (meta_bytes.len < 4) return null;
    const num_records = std.mem.readInt(u32, meta_bytes[0..4], .big);
    var pos: usize = 4;

    var cropped_size: ?PhysicalDims = null;
    var image_size: ?PhysicalDims = null;
    var full_size: ?PhysicalDims = null;

    var i: usize = 0;
    while (i < num_records) : (i += 1) {
        if (pos + 4 > meta_bytes.len) break;
        const tag_id = std.mem.readInt(u16, meta_bytes[pos..][0..2], .big);
        const tag_len = std.mem.readInt(
            u16,
            meta_bytes[pos + 2 ..][0..2],
            .big,
        );
        pos += 4;

        if (pos + tag_len > meta_bytes.len) break;
        const tag_data = meta_bytes[pos .. pos + tag_len];
        pos += tag_len;

        if (tag_len >= 4) {
            const h = std.mem.readInt(u16, tag_data[0..2], .big);
            const w = std.mem.readInt(u16, tag_data[2..4], .big);
            if (w > 0 and h > 0) {
                const dims: PhysicalDims = .{
                    .w = @floatFromInt(w),
                    .h = @floatFromInt(h),
                };
                if (tag_id == 0x0111) {
                    cropped_size = dims;
                } else if (tag_id == 0x0121) {
                    image_size = dims;
                } else if (tag_id == 0x0100) {
                    full_size = dims;
                }
            }
        }
    }

    return cropped_size orelse (image_size orelse full_size);
}

/// Parses sensor or preview dimensions directly from a Fujifilm RAF header
/// slice without streaming from disk.
pub fn parseHeaderDimensions(header: []const u8) ?PhysicalDims {
    if (extractMetadataLocation(header)) |meta_loc| {
        if (meta_loc.file_offset +| meta_loc.length <= header.len) {
            const off: usize = @intCast(meta_loc.file_offset);
            const len: usize = @intCast(meta_loc.length);
            if (parseDimensions(header[off .. off + len])) |d| {
                return d;
            }
        }
    }
    if (extractPreviewLocation(header)) |prev_loc| {
        if (prev_loc.file_offset +| 32 <= header.len) {
            const off: usize = @intCast(prev_loc.file_offset);
            if (readJpegDimensions(header[off..])) |d| {
                return d;
            }
        }
    }
    return null;
}

fn probePreviewSlice(
    res: *RawHeaderProbe,
    prev_loc: ThumbnailLocation,
    p_slice: []const u8,
) void {
    res.orientation = parseExifOrientation(p_slice) orelse .normal;
    if (extractJpegThumbnailLocation(p_slice)) |j_thumb| {
        res.thumbnail = .{
            .file_offset = prev_loc.file_offset +| j_thumb.file_offset,
            .length = j_thumb.length,
        };
    }
    if (res.sensor_dims == null) {
        res.sensor_dims = readJpegDimensions(p_slice);
    }
}

/// Probes an in-memory Fujifilm RAF buffer for preview, thumbnail, sensor
/// dimensions, and EXIF orientation.
pub fn probeBuffer(raw_bytes: []const u8) RawHeaderProbe {
    var res: RawHeaderProbe = .{
        .preview = extractPreviewLocation(raw_bytes),
    };
    if (extractMetadataLocation(raw_bytes)) |mloc| {
        if (mloc.sliceInBounds(raw_bytes)) |m_slice| {
            res.sensor_dims = parseDimensions(m_slice);
        }
    }
    if (res.preview) |ploc| {
        const maybe_p_slice: ?[]const u8 =
            if (ploc.sliceInBounds(raw_bytes)) |s|
                s
            else if (ploc.file_offset < raw_bytes.len)
                raw_bytes[@intCast(ploc.file_offset)..]
            else
                null;
        if (maybe_p_slice) |p_slice| {
            probePreviewSlice(&res, ploc, p_slice);
        }
    }
    return res;
}

/// Probes a Fujifilm RAF file header via `io` and `file`, streaming the CFA
/// metadata block and embedded preview EXIF header positionally when they lie
/// past `header_slice`.
pub fn probeFileHeader(
    io: std.Io,
    file: *std.Io.File,
    file_size: u64,
    header_slice: []const u8,
) RawHeaderProbe {
    var res: RawHeaderProbe = .{
        .preview = extractPreviewLocation(header_slice),
    };
    const header_n = header_slice.len;
    if (extractMetadataLocation(header_slice)) |meta_loc| {
        if (meta_loc.sliceInBounds(header_slice)) |m_slice| {
            res.sensor_dims = parseDimensions(m_slice);
        } else if (meta_loc.length > 0 and meta_loc.length <= 64 * 1024) {
            const actual_size = if (file_size > 0)
                file_size
            else
                (file.length(io) catch 0);
            if (actual_size == 0 or
                meta_loc.file_offset +| meta_loc.length <= actual_size)
            {
                var m_buf: [64 * 1024]u8 = undefined;
                const read_target: usize = @intCast(
                    @min(meta_loc.length, m_buf.len),
                );
                var m_slices = [_][]u8{m_buf[0..read_target]};
                const mn = file.readPositional(
                    io,
                    &m_slices,
                    meta_loc.file_offset,
                ) catch 0;
                if (mn >= 4) {
                    res.sensor_dims = parseDimensions(m_buf[0..mn]);
                }
            }
        }
    }
    if (res.preview) |prev_loc| {
        if (prev_loc.file_offset +| 4 * 1024 <= header_n) {
            const p_slice =
                header_slice[@intCast(prev_loc.file_offset)..header_n];
            probePreviewSlice(&res, prev_loc, p_slice);
        } else {
            var p_hdr: [8 * 1024]u8 = undefined;
            var p_slices = [_][]u8{&p_hdr};
            const pn = file.readPositional(
                io,
                &p_slices,
                prev_loc.file_offset,
            ) catch 0;
            if (pn > 0) {
                probePreviewSlice(&res, prev_loc, p_hdr[0..pn]);
            }
        }
    }
    return res;
}

/// Builds a synthetic Fujifilm RAF container in memory for testing.
/// Header defines preview JPEG at offset 200 and metadata block at offset 120.
pub fn buildSyntheticFujiRafAlloc(
    allocator: std.mem.Allocator,
    width: u16,
    height: u16,
    preview_jpeg: []const u8,
) ![]u8 {
    const total_len = 200 + preview_jpeg.len;
    const raf_buf = try allocator.alloc(u8, total_len);
    errdefer allocator.free(raf_buf);
    @memset(raf_buf, 0);

    @memcpy(raf_buf[0..8], "FUJIFILM");
    std.mem.writeInt(u32, raf_buf[84..88], 200, .big);
    std.mem.writeInt(u32, raf_buf[88..92], @intCast(preview_jpeg.len), .big);
    std.mem.writeInt(u32, raf_buf[92..96], 120, .big);
    std.mem.writeInt(u32, raf_buf[96..100], 12, .big);

    // Metadata block at 120:
    std.mem.writeInt(u32, raf_buf[120..124], 1, .big);
    std.mem.writeInt(u16, raf_buf[124..126], 0x0111, .big);
    std.mem.writeInt(u16, raf_buf[126..128], 4, .big);
    std.mem.writeInt(u16, raf_buf[128..130], height, .big);
    std.mem.writeInt(u16, raf_buf[130..132], width, .big);

    // Copy preview JPEG at 200
    @memcpy(raf_buf[200 .. 200 + preview_jpeg.len], preview_jpeg);
    return raf_buf;
}

test "Fujifilm RAF header and metadata dimension parsing" {
    var raf_header: [120]u8 = @splat(0);
    @memcpy(raf_header[0..8], "FUJIFILM");

    // Preview offset = 2048, length = 1500000
    std.mem.writeInt(u32, raf_header[84..88], 2048, .big);
    std.mem.writeInt(u32, raf_header[88..92], 1500000, .big);

    // Metadata offset = 100, length = 40
    std.mem.writeInt(u32, raf_header[92..96], 100, .big);
    std.mem.writeInt(u32, raf_header[96..100], 40, .big);

    const prev_loc = extractPreviewLocation(&raf_header);
    try std.testing.expect(prev_loc != null);
    try std.testing.expectEqual(@as(u64, 2048), prev_loc.?.file_offset);
    try std.testing.expectEqual(@as(u32, 1500000), prev_loc.?.length);

    const meta_loc = extractMetadataLocation(&raf_header);
    try std.testing.expect(meta_loc != null);
    try std.testing.expectEqual(@as(u64, 100), meta_loc.?.file_offset);
    try std.testing.expectEqual(@as(u32, 40), meta_loc.?.length);

    // Mock RAF metadata block:
    // num_records = 1
    // record 0: tag_id = 0x0111 (cropped), tag_len = 4,
    // data = [height: 4160, width: 6240]
    var meta_buf: [32]u8 = @splat(0);
    std.mem.writeInt(u32, meta_buf[0..4], 1, .big);
    std.mem.writeInt(u16, meta_buf[4..6], 0x0111, .big);
    std.mem.writeInt(u16, meta_buf[6..8], 4, .big);
    std.mem.writeInt(u16, meta_buf[8..10], 4160, .big); // height
    std.mem.writeInt(u16, meta_buf[10..12], 6240, .big); // width

    const fuji_dims = parseDimensions(&meta_buf);
    try std.testing.expect(fuji_dims != null);
    try std.testing.expectEqual(@as(f32, 6240.0), fuji_dims.?.w);
    try std.testing.expectEqual(@as(f32, 4160.0), fuji_dims.?.h);
}

fn checkRafProbeInvariants(input: []const u8) !void {
    if (parseHeaderDimensions(input)) |dims| {
        try std.testing.expect(dims.asPositive() != null);
    }
    const probe = probeBuffer(input);
    if (probe.sensor_dims) |dims| {
        try std.testing.expect(dims.asPositive() != null);
    }
    if (probe.preview) |loc| {
        try std.testing.expect(loc.length > 0);
    }
    if (probe.thumbnail) |loc| {
        try std.testing.expect(loc.length > 0);
    }
}

fn fuzzFujiRafProbing(_: void, smith: *std.testing.Smith) !void {
    var buf: [512]u8 = undefined;
    const prefix_magic = smith.value(bool);
    const input: []const u8 = if (prefix_magic) blk: {
        @memcpy(buf[0..8], "FUJIFILM");
        const tail_len = smith.slice(buf[8..]);
        break :blk buf[0 .. 8 + tail_len];
    } else blk: {
        const len = smith.slice(&buf);
        break :blk buf[0..len];
    };
    try checkRafProbeInvariants(input);
}

test "fuzz fujifilm RAF probing" {
    try std.testing.fuzz({}, fuzzFujiRafProbing, .{});
}

test "property fujifilm synthetic RAF round-trip and mutation safety" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x50454e47_72616631);
    const rng = prng.random();
    const mock_jpeg = "\xFF\xD8\xFF\xD9" ++ "0123456789";

    for (0..128) |_| {
        const w = rng.intRangeAtMost(u16, 1, 65535);
        const h = rng.intRangeAtMost(u16, 1, 65535);
        const raf = try buildSyntheticFujiRafAlloc(alloc, w, h, mock_jpeg);
        defer alloc.free(raf);

        const dims = parseHeaderDimensions(raf).?;
        try std.testing.expectEqual(@as(f32, @floatFromInt(w)), dims.w);
        try std.testing.expectEqual(@as(f32, @floatFromInt(h)), dims.h);

        const probe = probeBuffer(raf);
        try std.testing.expectEqual(dims, probe.sensor_dims.?);
        try std.testing.expectEqual(@as(u64, 200), probe.preview.?.file_offset);
        try std.testing.expectEqual(
            @as(u32, mock_jpeg.len),
            probe.preview.?.length,
        );

        // Truncation and byte-mutation safety
        const trunc_len = rng.uintLessThan(usize, raf.len);
        try checkRafProbeInvariants(raf[0..trunc_len]);

        const flips = rng.intRangeAtMost(usize, 1, 8);
        for (0..flips) |_| {
            const idx = rng.uintLessThan(usize, raf.len);
            raf[idx] ^= rng.int(u8);
        }
        try checkRafProbeInvariants(raf);
    }
}
