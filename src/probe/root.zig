//! Pure Image Header, Format, EXIF, and Camera RAW Probing Module
//! Coordinates format detection, dimension parsing, and intra-module
//! submodules (`io_bytes`, `tiff`) with zero SDL dependencies.

const geom = @import("geom");
const io_bytes = @import("io_bytes.zig");
const std = @import("std");
const tiff = @import("tiff.zig");

const PhysicalDims = geom.PhysicalDims;

/// 4-state orthogonal image orientation enum (0°, 90°, 180°, 270°).
pub const Orientation = tiff.Orientation;
/// Byte offset and length of an embedded JPEG thumbnail inside an image file.
pub const ThumbnailLocation = io_bytes.ThumbnailLocation;
/// Minimal cancellation token that never cancels.
pub const NoCancel = io_bytes.NoCancel;
/// Storage backing for `LocationBytes`: borrowed header slice or owned heap.
pub const LocationStorage = io_bytes.LocationStorage;
/// Extracted byte slice for a thumbnail or preview location.
pub const LocationBytes = io_bytes.LocationBytes;
/// Aggregated probe result for a camera RAW container header.
pub const RawHeaderProbe = tiff.RawHeaderProbe;
/// Sequentially fills `dest` via positional reads with cancellation checks.
pub const readRangePositional = io_bytes.readRangePositional;
/// Reads a full file into `LocationBytes`, reusing `header_slice` if small.
pub const readFileBytesWithHeader = io_bytes.readFileBytesWithHeader;
/// Reads bytes for `loc` from `header_slice` or positionally from `file`.
pub const readLocationBytes = io_bytes.readLocationBytes;
/// Parses EXIF orientation from a JPEG or TIFF byte slice.
pub const parseExifOrientation = tiff.parseExifOrientation;
/// Locates an embedded JPEG thumbnail in IFD1 without allocating.
pub const extractJpegThumbnailLocation = tiff.extractJpegThumbnailLocation;
/// Locates and validates an embedded JPEG thumbnail against `file_size`.
pub const extractValidJpegThumbnailLocation =
    tiff.extractValidJpegThumbnailLocation;
/// Builds a synthetic Sony ARW SubIFD test buffer.
pub const buildSyntheticSubIfdArwAlloc = tiff.buildSyntheticSubIfdArwAlloc;
/// Builds a synthetic Fujifilm RAF test buffer.
pub const buildSyntheticFujiRafAlloc = tiff.buildSyntheticFujiRafAlloc;
/// Builds a synthetic 3-tier Sony ARW test buffer.
pub const buildSynthetic3TierArwAlloc = tiff.buildSynthetic3TierArwAlloc;

/// RAW camera sensor metadata variant eliminating impossible states
/// (e.g. RAW flag without valid dimensions).
pub const RawMetadata = union(enum) {
    none,
    raw: PhysicalDims,

    /// Safely constructs a RawMetadata variant, guaranteeing strictly positive
    /// finite dimensions.
    pub fn init(sensor_w: f32, sensor_h: f32) RawMetadata {
        if (PhysicalDims.initPositive(sensor_w, sensor_h)) |dims| {
            return .{ .raw = dims };
        }
        return .none;
    }

    /// Safely constructs a RawMetadata variant from `PhysicalDims`,
    /// guaranteeing strictly positive finite dimensions.
    pub inline fn fromDims(dims: PhysicalDims) RawMetadata {
        return init(dims.w, dims.h);
    }

    /// Returns `true` if this media entry is a Camera RAW file with valid
    /// embedded preview.
    pub inline fn isRaw(self: RawMetadata) bool {
        return self == .raw;
    }

    /// Returns true sensor dimensions if RAW, or `null` if standard media
    /// format.
    pub inline fn getSensorDims(self: RawMetadata) ?PhysicalDims {
        return switch (self) {
            .none => null,
            .raw => |dims| dims.asPositive(),
        };
    }
};

/// Identified image container format derived from magic bytes or file
/// extension.
pub const ImageFormat = enum {
    png,
    jpeg,
    gif,
    bmp,
    webp,
    tga,
    tiff,
    fuji_raf,
    sony_arw,
    canon_cr2,
    nikon_nef,
    adobe_dng,
    olympus_orf,
    panasonic_rw2,
    pentax_pef,
    unknown,

    /// Returns the canonical MIME type string for this format.
    pub fn mimeType(self: ImageFormat) []const u8 {
        return switch (self) {
            .png => "image/png",
            .jpeg => "image/jpeg",
            .gif => "image/gif",
            .bmp => "image/bmp",
            .webp => "image/webp",
            .tga => "image/x-tga",
            .tiff => "image/tiff",
            .fuji_raf => "image/x-fuji-raf",
            .sony_arw => "image/x-sony-arw",
            .canon_cr2 => "image/x-canon-cr2",
            .nikon_nef => "image/x-nikon-nef",
            .adobe_dng => "image/x-adobe-dng",
            .olympus_orf => "image/x-olympus-orf",
            .panasonic_rw2 => "image/x-panasonic-rw2",
            .pentax_pef => "image/x-pentax-pef",
            .unknown => "unknown",
        };
    }

    /// Returns `true` if this format is a Camera RAW container.
    pub fn isRaw(self: ImageFormat) bool {
        return switch (self) {
            .fuji_raf,
            .sony_arw,
            .canon_cr2,
            .nikon_nef,
            .adobe_dng,
            .olympus_orf,
            .panasonic_rw2,
            .pentax_pef,
            => true,
            .png,
            .jpeg,
            .gif,
            .bmp,
            .webp,
            .tga,
            .tiff,
            .unknown,
            => false,
        };
    }

    /// Returns `true` if this format uses a TIFF/EXIF IFD container header.
    pub fn isTiffBased(self: ImageFormat) bool {
        return switch (self) {
            .tiff,
            .sony_arw,
            .canon_cr2,
            .nikon_nef,
            .adobe_dng,
            .olympus_orf,
            .panasonic_rw2,
            .pentax_pef,
            => true,
            .png,
            .jpeg,
            .gif,
            .bmp,
            .webp,
            .tga,
            .fuji_raf,
            .unknown,
            => false,
        };
    }

    /// Returns the human-readable Camera RAW container label, or `null` for
    /// non-RAW formats.
    pub fn rawContainerName(self: ImageFormat) ?[]const u8 {
        return switch (self) {
            .fuji_raf => "RAW (Fujifilm RAF)",
            .sony_arw => "RAW (Sony ARW)",
            .canon_cr2 => "RAW (Canon CR2)",
            .nikon_nef => "RAW (Nikon NEF)",
            .adobe_dng => "RAW (Adobe DNG)",
            .olympus_orf => "RAW (Olympus ORF)",
            .panasonic_rw2 => "RAW (Panasonic RW2)",
            .pentax_pef => "RAW (Pentax PEF)",
            .png,
            .jpeg,
            .gif,
            .bmp,
            .webp,
            .tga,
            .tiff,
            .unknown,
            => null,
        };
    }

    /// Maps a MIME type string back to its `ImageFormat` variant.
    pub fn fromMimeType(mime: []const u8) ImageFormat {
        if (std.mem.eql(u8, mime, "image/png")) return .png;
        if (std.mem.eql(u8, mime, "image/jpeg")) return .jpeg;
        if (std.mem.eql(u8, mime, "image/gif")) return .gif;
        if (std.mem.eql(u8, mime, "image/bmp")) return .bmp;
        if (std.mem.eql(u8, mime, "image/webp")) return .webp;
        if (std.mem.eql(u8, mime, "image/x-tga")) return .tga;
        if (std.mem.eql(u8, mime, "image/tiff")) return .tiff;
        if (std.mem.eql(u8, mime, "image/x-fuji-raf")) return .fuji_raf;
        if (std.mem.eql(u8, mime, "image/x-sony-arw")) return .sony_arw;
        if (std.mem.eql(u8, mime, "image/x-canon-cr2")) return .canon_cr2;
        if (std.mem.eql(u8, mime, "image/x-nikon-nef")) return .nikon_nef;
        if (std.mem.eql(u8, mime, "image/x-adobe-dng")) return .adobe_dng;
        if (std.mem.eql(u8, mime, "image/x-olympus-orf")) return .olympus_orf;
        if (std.mem.eql(u8, mime, "image/x-panasonic-rw2")) {
            return .panasonic_rw2;
        }
        if (std.mem.eql(u8, mime, "image/x-pentax-pef")) return .pentax_pef;
        return .unknown;
    }

    /// Maps a file extension (including leading `.`, case-insensitive) to its
    /// `ImageFormat` variant.
    pub fn fromExtension(ext: []const u8) ImageFormat {
        if (std.ascii.eqlIgnoreCase(ext, ".png")) return .png;
        if (std.ascii.eqlIgnoreCase(ext, ".jpg") or
            std.ascii.eqlIgnoreCase(ext, ".jpeg"))
        {
            return .jpeg;
        }
        if (std.ascii.eqlIgnoreCase(ext, ".gif")) return .gif;
        if (std.ascii.eqlIgnoreCase(ext, ".bmp")) return .bmp;
        if (std.ascii.eqlIgnoreCase(ext, ".webp")) return .webp;
        if (std.ascii.eqlIgnoreCase(ext, ".tga")) return .tga;
        if (std.ascii.eqlIgnoreCase(ext, ".tif") or
            std.ascii.eqlIgnoreCase(ext, ".tiff"))
        {
            return .tiff;
        }
        if (std.ascii.eqlIgnoreCase(ext, ".raf")) return .fuji_raf;
        if (std.ascii.eqlIgnoreCase(ext, ".arw")) return .sony_arw;
        if (std.ascii.eqlIgnoreCase(ext, ".cr2")) return .canon_cr2;
        if (std.ascii.eqlIgnoreCase(ext, ".nef")) return .nikon_nef;
        if (std.ascii.eqlIgnoreCase(ext, ".dng")) return .adobe_dng;
        if (std.ascii.eqlIgnoreCase(ext, ".orf")) return .olympus_orf;
        if (std.ascii.eqlIgnoreCase(ext, ".rw2")) return .panasonic_rw2;
        if (std.ascii.eqlIgnoreCase(ext, ".pef")) return .pentax_pef;
        return .unknown;
    }

    /// Identifies `ImageFormat` from magic bytes in `header`, falling back to
    /// the file extension of `path` when magic bytes are ambiguous or absent.
    pub fn detect(header: []const u8, path: []const u8) ImageFormat {
        const png_magic = [_]u8{
            0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A,
        };
        if (header.len >= 8 and std.mem.startsWith(u8, header, &png_magic)) {
            return .png;
        }
        if (header.len >= 3 and
            std.mem.startsWith(u8, header, &[_]u8{ 0xFF, 0xD8, 0xFF }))
        {
            return .jpeg;
        }
        if (header.len >= 6 and
            (std.mem.startsWith(u8, header, "GIF87a") or
                std.mem.startsWith(u8, header, "GIF89a")))
        {
            return .gif;
        }
        if (header.len >= 2 and std.mem.startsWith(u8, header, "BM")) {
            return .bmp;
        }
        if (header.len >= 12 and
            std.mem.startsWith(u8, header, "RIFF") and
            std.mem.eql(u8, header[8..12], "WEBP"))
        {
            return .webp;
        }
        if (header.len >= 8 and std.mem.startsWith(u8, header, "FUJIFILM")) {
            return .fuji_raf;
        }
        const ext_fmt = fromExtension(std.Io.Dir.path.extension(path));
        if (header.len >= 4) {
            const is_tiff_le = header[0] == 0x49 and header[1] == 0x49 and
                header[2] == 0x2A and header[3] == 0x00;
            const is_tiff_be = header[0] == 0x4D and header[1] == 0x4D and
                header[2] == 0x00 and header[3] == 0x2A;
            if (is_tiff_le or is_tiff_be) {
                return if (ext_fmt.isTiffBased()) ext_fmt else .tiff;
            }
        }
        return ext_fmt;
    }
};

/// Identifies image MIME container type using magic bytes from header buffer,
/// falling back to file extension matching if magic bytes are ambiguous.
pub fn detectMimeType(header: []const u8, path: []const u8) []const u8 {
    return ImageFormat.detect(header, path).mimeType();
}

/// Returns true when `mime_type` is `"image/x-fuji-raf"` or `header_slice`
/// begins with the `"FUJIFILM"` magic signature.
pub fn isFujiRafHeader(
    header_slice: []const u8,
    mime_type: []const u8,
) bool {
    return ImageFormat.fromMimeType(mime_type) == .fuji_raf or
        (header_slice.len >= 8 and
            std.mem.startsWith(u8, header_slice, "FUJIFILM"));
}

/// Parses image dimensions directly from raw file header bytes
/// (JPEG, PNG, GIF, WebP, BMP, TIFF, RAW) in < 0.05ms without decompression.
///
/// Returns null if header buffer is insufficient or contains unsupported
/// format.
pub fn parseImageDimensions(
    header: []const u8,
    mime_type: []const u8,
) ?PhysicalDims {
    if (isFujiRafHeader(header, mime_type)) {
        if (tiff.extractFujiRafMetadataLocation(header)) |meta_loc| {
            if (meta_loc.file_offset +| meta_loc.length <= header.len) {
                const off: usize = @intCast(meta_loc.file_offset);
                const len: usize = @intCast(meta_loc.length);
                if (tiff.parseFujiRafDimensions(header[off .. off + len])) |d| {
                    return d;
                }
            }
        }
        if (tiff.extractFujiRafPreviewLocation(header)) |prev_loc| {
            if (prev_loc.file_offset +| 32 <= header.len) {
                const off: usize = @intCast(prev_loc.file_offset);
                if (tiff.readJpegDimensions(header[off..])) |d| {
                    return d;
                }
            }
        }
    } else if (ImageFormat.fromMimeType(mime_type).isTiffBased() or
        (header.len >= 4 and ((header[0] == 0x49 and header[1] == 0x49 and
            header[2] == 0x2A and header[3] == 0x00) or
            (header[0] == 0x4D and header[1] == 0x4D and
                header[2] == 0x00 and header[3] == 0x2A))))
    {
        if (tiff.parseExifDimensions(header)) |d| return d;
    } else if (std.mem.eql(u8, mime_type, "image/jpeg") or
        (header.len >= 3 and
            std.mem.startsWith(u8, header, &[_]u8{ 0xFF, 0xD8, 0xFF })))
    {
        if (tiff.readJpegDimensions(header)) |d| return d;
    } else if (std.mem.eql(u8, mime_type, "image/png") or
        (header.len >= 8 and
            std.mem.startsWith(
                u8,
                header,
                &[_]u8{ 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A },
            )))
    {
        const is_png = header.len >= 24 and
            std.mem.startsWith(
                u8,
                header,
                &[_]u8{ 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A },
            ) and
            std.mem.eql(u8, header[12..16], "IHDR");
        if (is_png) {
            const w = std.mem.readInt(u32, header[16..20], .big);
            const h = std.mem.readInt(u32, header[20..24], .big);
            if (w > 0 and h > 0) {
                return .{ .w = @floatFromInt(w), .h = @floatFromInt(h) };
            }
        }
    } else if (std.mem.eql(u8, mime_type, "image/gif") or
        (header.len >= 6 and
            (std.mem.startsWith(u8, header, "GIF87a") or
                std.mem.startsWith(u8, header, "GIF89a"))))
    {
        const is_gif = header.len >= 10 and
            (std.mem.startsWith(u8, header, "GIF87a") or
                std.mem.startsWith(u8, header, "GIF89a"));
        if (is_gif) {
            const w = std.mem.readInt(u16, header[6..8], .little);
            const h = std.mem.readInt(u16, header[8..10], .little);
            if (w > 0 and h > 0) {
                return .{ .w = @floatFromInt(w), .h = @floatFromInt(h) };
            }
        }
    } else if (std.mem.eql(u8, mime_type, "image/webp") or
        (header.len >= 12 and
            std.mem.startsWith(u8, header, "RIFF") and
            std.mem.eql(u8, header[8..12], "WEBP")))
    {
        if (header.len >= 25 and
            std.mem.startsWith(u8, header, "RIFF") and
            std.mem.eql(u8, header[8..12], "WEBP"))
        {
            if (std.mem.eql(u8, header[12..16], "VP8X") and header.len >= 30) {
                const w = 1 + (@as(u32, header[24]) |
                    (@as(u32, header[25]) << 8) |
                    (@as(u32, header[26]) << 16));
                const h = 1 + (@as(u32, header[27]) |
                    (@as(u32, header[28]) << 8) |
                    (@as(u32, header[29]) << 16));
                return .{ .w = @floatFromInt(w), .h = @floatFromInt(h) };
            } else if (std.mem.eql(u8, header[12..16], "VP8L") and
                header.len >= 25 and
                header[20] == 0x2F)
            {
                const b0: u32 = header[21];
                const b1: u32 = header[22];
                const b2: u32 = header[23];
                const b3: u32 = header[24];
                const bits = b0 | (b1 << 8) | (b2 << 16) | (b3 << 24);
                const w = 1 + (bits & 0x3FFF);
                const h = 1 + ((bits >> 14) & 0x3FFF);
                return .{ .w = @floatFromInt(w), .h = @floatFromInt(h) };
            } else if (std.mem.eql(u8, header[12..16], "VP8 ") and
                header.len >= 30)
            {
                if (header[23] == 0x9D and
                    header[24] == 0x01 and
                    header[25] == 0x2A)
                {
                    const w = std.mem.readInt(
                        u16,
                        header[26..28],
                        .little,
                    ) & 0x3FFF;
                    const h = std.mem.readInt(
                        u16,
                        header[28..30],
                        .little,
                    ) & 0x3FFF;
                    if (w > 0 and h > 0) {
                        return .{
                            .w = @floatFromInt(w),
                            .h = @floatFromInt(h),
                        };
                    }
                }
            }
        }
    } else if (std.mem.eql(u8, mime_type, "image/bmp") or
        (header.len >= 2 and std.mem.startsWith(u8, header, "BM")))
    {
        if (header.len >= 26 and std.mem.startsWith(u8, header, "BM")) {
            const dib_size = std.mem.readInt(u32, header[14..18], .little);
            if (dib_size >= 40 and header.len >= 26) {
                const w = std.mem.readInt(i32, header[18..22], .little);
                const h = std.mem.readInt(i32, header[22..26], .little);
                if (w != std.math.minInt(i32) and
                    h != std.math.minInt(i32))
                {
                    const abs_w: u32 = @intCast(if (w < 0) -w else w);
                    const abs_h: u32 = @intCast(if (h < 0) -h else h);
                    if (abs_w > 0 and abs_h > 0) {
                        return .{
                            .w = @floatFromInt(abs_w),
                            .h = @floatFromInt(abs_h),
                        };
                    }
                }
            }
        }
    }
    return null;
}

/// Maximum initial file prefix bytes read during Stage-1 header probing
/// across decode workers, CLI previews, and thumbnail precaching.
pub const header_probe_limit: usize = 256 * 1024;

fn probeFujiPreviewSlice(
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
        res.sensor_dims = tiff.readJpegDimensions(p_slice);
    }
}

/// Probes an in-memory Camera RAW buffer (Fujifilm RAF or TIFF-based RAW)
/// for preview locations, sensor dimensions, and orientation without
/// performing full decompression.
pub fn probeRawBuffer(
    raw_bytes: []const u8,
    mime_type: []const u8,
) RawHeaderProbe {
    if (isFujiRafHeader(raw_bytes, mime_type)) {
        var res = RawHeaderProbe{
            .preview = tiff.extractFujiRafPreviewLocation(raw_bytes),
        };
        if (tiff.extractFujiRafMetadataLocation(raw_bytes)) |mloc| {
            if (mloc.sliceInBounds(raw_bytes)) |m_slice| {
                res.sensor_dims = tiff.parseFujiRafDimensions(m_slice);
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
                probeFujiPreviewSlice(&res, ploc, p_slice);
            }
        }
        return res;
    }

    var res = tiff.probeTiffSource(tiff.TiffSource.init(raw_bytes), true);
    if (res.sensor_dims == null) {
        res.sensor_dims = parseImageDimensions(raw_bytes, mime_type);
    }
    return res;
}

fn probeFujiRafFileHeader(
    io: std.Io,
    file: *std.Io.File,
    file_size: u64,
    header_slice: []const u8,
) RawHeaderProbe {
    var res = RawHeaderProbe{
        .preview = tiff.extractFujiRafPreviewLocation(header_slice),
    };
    const header_n = header_slice.len;
    if (tiff.extractFujiRafMetadataLocation(header_slice)) |meta_loc| {
        if (meta_loc.sliceInBounds(header_slice)) |m_slice| {
            res.sensor_dims = tiff.parseFujiRafDimensions(m_slice);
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
                    res.sensor_dims = tiff.parseFujiRafDimensions(m_buf[0..mn]);
                }
            }
        }
    }
    if (res.preview) |prev_loc| {
        if (prev_loc.file_offset +| 4 * 1024 <= header_n) {
            const p_slice =
                header_slice[@intCast(prev_loc.file_offset)..header_n];
            probeFujiPreviewSlice(&res, prev_loc, p_slice);
        } else {
            var p_hdr: [8 * 1024]u8 = undefined;
            var p_slices = [_][]u8{&p_hdr};
            const pn = file.readPositional(
                io,
                &p_slices,
                prev_loc.file_offset,
            ) catch 0;
            if (pn > 0) {
                probeFujiPreviewSlice(&res, prev_loc, p_hdr[0..pn]);
            }
        }
    }
    return res;
}

fn probeTiffRawFileHeader(
    io: std.Io,
    file: *std.Io.File,
    file_size: u64,
    header_slice: []const u8,
    mime_type: []const u8,
) RawHeaderProbe {
    var tail_buf: [16 * 1024]u8 = undefined;
    const actual_size: u64 = if (file_size > 0)
        file_size
    else if (tiff.probeTiffIfd0Offset(header_slice)) |ifd0_off|
        (if (ifd0_off >= header_slice.len) file.length(io) catch 0 else 0)
    else
        0;
    const tiff_source = tiff.readTiffSource(
        io,
        file,
        actual_size,
        header_slice,
        &tail_buf,
    );
    var res = tiff.probeTiffSource(tiff_source, true);
    if (res.sensor_dims == null) {
        res.sensor_dims = parseImageDimensions(header_slice, mime_type);
    }
    return res;
}

/// Probes a Camera RAW file header via `io` and `file`, streaming tail
/// IFD / metadata segments as needed without loading the full file into memory.
pub fn probeRawFileHeader(
    io: std.Io,
    file: *std.Io.File,
    file_size: u64,
    header_slice: []const u8,
    mime_type: []const u8,
) RawHeaderProbe {
    if (isFujiRafHeader(header_slice, mime_type)) {
        return probeFujiRafFileHeader(io, file, file_size, header_slice);
    }
    return probeTiffRawFileHeader(
        io,
        file,
        file_size,
        header_slice,
        mime_type,
    );
}

test "parseImageDimensions" {
    // PNG test header
    const png_header = [_]u8{
        0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A, // signature
        0x00, 0x00, 0x00, 0x0D, // chunk length 13
        'I', 'H', 'D', 'R', // chunk type
        0x00, 0x00, 0x03, 0x20, // width 800
        0x00, 0x00, 0x02, 0x58, // height 600
        // bit depth, color type, compression, filter, interlace
        0x08, 0x02, 0x00, 0x00,
        0x00,
    };
    const png_dims = parseImageDimensions(&png_header, "image/png");
    try std.testing.expect(png_dims != null);
    try std.testing.expectEqual(@as(f32, 800.0), png_dims.?.w);
    try std.testing.expectEqual(@as(f32, 600.0), png_dims.?.h);

    // GIF test header
    const gif_header = [_]u8{
        'G', 'I', 'F', '8', '9', 'a',
        0x40, 0x01, // width 320
        0xF0, 0x00, // height 240
    };
    const gif_dims = parseImageDimensions(&gif_header, "image/gif");
    try std.testing.expect(gif_dims != null);
    try std.testing.expectEqual(@as(f32, 320.0), gif_dims.?.w);
    try std.testing.expectEqual(@as(f32, 240.0), gif_dims.?.h);

    // WebP VP8X test header
    const webp_vp8x_header = [_]u8{
        'R',  'I',  'F',  'F',
        0x16, 0x00, 0x00, 0x00,
        'W',  'E',  'B',  'P',
        'V',  'P',  '8',  'X',
        0x0A, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, // flags
        0x7F, 0x07, 0x00, // canvas w - 1 (1919 -> 1920)
        0x37, 0x04, 0x00, // canvas h - 1 (1079 -> 1080)
    };
    const vp8x_dims = parseImageDimensions(&webp_vp8x_header, "image/webp");
    try std.testing.expect(vp8x_dims != null);
    try std.testing.expectEqual(@as(f32, 1920.0), vp8x_dims.?.w);
    try std.testing.expectEqual(@as(f32, 1080.0), vp8x_dims.?.h);

    // WebP VP8L test header (25 bytes minimal)
    const webp_vp8l_header = [_]u8{
        'R',  'I',  'F',  'F',
        0x11, 0x00, 0x00, 0x00,
        'W',  'E',  'B',  'P',
        'V',  'P',  '8',  'L',
        0x05, 0x00, 0x00, 0x00,
        0x2F, // 1-byte signature
        0xE7, 0xC3, 0x7C, 0x00, // w: 1000, h: 500
    };
    const vp8l_dims = parseImageDimensions(&webp_vp8l_header, "image/webp");
    try std.testing.expect(vp8l_dims != null);
    try std.testing.expectEqual(@as(f32, 1000.0), vp8l_dims.?.w);
    try std.testing.expectEqual(@as(f32, 500.0), vp8l_dims.?.h);

    // WebP VP8 lossy test header
    const webp_vp8_header = [_]u8{
        'R',  'I',  'F',  'F',
        0x16, 0x00, 0x00, 0x00,
        'W',  'E',  'B',  'P',
        'V',  'P',  '8',  ' ',
        0x0A, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, // frame tag
        0x9D, 0x01, 0x2A, // start code
        0x80, 0x02, // w: 640
        0xE0, 0x01, // h: 480
    };
    const vp8_dims = parseImageDimensions(&webp_vp8_header, "image/webp");
    try std.testing.expect(vp8_dims != null);
    try std.testing.expectEqual(@as(f32, 640.0), vp8_dims.?.w);
    try std.testing.expectEqual(@as(f32, 480.0), vp8_dims.?.h);

    // BMP test header (top-down with negative height)
    const bmp_header = [_]u8{
        'B', 'M',
        0x36, 0x00, 0x0C, 0x00, // file size
        0x00, 0x00, 0x00, 0x00, // reserved
        0x36, 0x00, 0x00, 0x00, // offset to pixels
        40, 0x00, 0x00, 0x00, // DIB size (40)
        0x00, 0x04, 0x00, 0x00, // w: 1024
        0x00, 0xFD, 0xFF, 0xFF, // h: -768 (top-down)
    };
    const bmp_dims = parseImageDimensions(&bmp_header, "image/bmp");
    try std.testing.expect(bmp_dims != null);
    try std.testing.expectEqual(@as(f32, 1024.0), bmp_dims.?.w);
    try std.testing.expectEqual(@as(f32, 768.0), bmp_dims.?.h);
}

test "parseImageDimensions - rejects extreme Fuji RAF offsets" {
    var raf_hdr: [128]u8 = @splat(0);
    @memcpy(raf_hdr[0..16], "FUJIFILMCCD-RAW ");
    // Preview JPEG offset = 0xFFFF_FFF0, length = 0x100
    std.mem.writeInt(u32, raf_hdr[84..88], 0xFFFF_FFF0, .big);
    std.mem.writeInt(u32, raf_hdr[88..92], 0x0000_0100, .big);
    // Metadata offset = 0xFFFF_FFF0, length = 0x100
    std.mem.writeInt(u32, raf_hdr[92..96], 0xFFFF_FFF0, .big);
    std.mem.writeInt(u32, raf_hdr[96..100], 0x0000_0100, .big);

    try std.testing.expect(
        parseImageDimensions(&raf_hdr, "image/x-fuji-raf") == null,
    );

    // Offset = 0 with length > header.len must also be rejected safely
    std.mem.writeInt(u32, raf_hdr[84..88], 0, .big);
    std.mem.writeInt(u32, raf_hdr[88..92], 1000, .big);
    std.mem.writeInt(u32, raf_hdr[92..96], 0, .big);
    std.mem.writeInt(u32, raf_hdr[96..100], 1000, .big);

    try std.testing.expect(
        parseImageDimensions(&raf_hdr, "image/x-fuji-raf") == null,
    );
    try std.testing.expect(
        parseImageDimensions(raf_hdr[0..16], "image/x-fuji-raf") == null,
    );
}

test "detectMimeType - magic bytes and extension fallback" {
    const png_hdr = [_]u8{
        0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A,
    };
    try std.testing.expectEqualStrings(
        "image/png",
        detectMimeType(&png_hdr, "foo.bin"),
    );

    const jpg_hdr = [_]u8{ 0xFF, 0xD8, 0xFF };
    try std.testing.expectEqualStrings(
        "image/jpeg",
        detectMimeType(&jpg_hdr, "photo.dat"),
    );

    const gif_hdr = "GIF89a...";
    try std.testing.expectEqualStrings(
        "image/gif",
        detectMimeType(gif_hdr, "anim.bin"),
    );

    const bmp_hdr = "BM\x00\x00";
    try std.testing.expectEqualStrings(
        "image/bmp",
        detectMimeType(bmp_hdr, "art.bin"),
    );

    const webp_hdr = "RIFF\x00\x00\x00\x00WEBPVP8 ";
    try std.testing.expectEqualStrings(
        "image/webp",
        detectMimeType(webp_hdr, "img.bin"),
    );

    const fuji_hdr = "FUJIFILM\x00\x00";
    try std.testing.expectEqualStrings(
        "image/x-fuji-raf",
        detectMimeType(fuji_hdr, "raw.bin"),
    );

    // Fallback by extension
    const empty_hdr = [_]u8{};
    try std.testing.expectEqualStrings(
        "image/png",
        detectMimeType(&empty_hdr, "pic.png"),
    );
    try std.testing.expectEqualStrings(
        "image/jpeg",
        detectMimeType(&empty_hdr, "pic.jpg"),
    );
    try std.testing.expectEqualStrings(
        "image/x-sony-arw",
        detectMimeType(&empty_hdr, "pic.arw"),
    );
    try std.testing.expectEqualStrings(
        "unknown",
        detectMimeType(&empty_hdr, "pic.xyz"),
    );
}

test "isFujiRafHeader and ThumbnailLocation.sliceInBounds" {
    try std.testing.expect(isFujiRafHeader("test", "image/x-fuji-raf"));
    try std.testing.expect(isFujiRafHeader("FUJIFILM\x00\x00", "unknown"));
    try std.testing.expect(!isFujiRafHeader(
        "RIFF\x00\x00\x00\x00WEBP",
        "image/webp",
    ));
    try std.testing.expect(!isFujiRafHeader("FUJI", "unknown"));

    const buf = "0123456789abcdefghij";
    const valid_loc = ThumbnailLocation{ .file_offset = 5, .length = 4 };
    try std.testing.expectEqualStrings("5678", valid_loc.sliceInBounds(buf).?);

    const empty_loc = ThumbnailLocation{ .file_offset = 5, .length = 0 };
    try std.testing.expectEqual(
        @as(?[]const u8, null),
        empty_loc.sliceInBounds(buf),
    );

    const oob_loc = ThumbnailLocation{ .file_offset = 18, .length = 5 };
    try std.testing.expectEqual(
        @as(?[]const u8, null),
        oob_loc.sliceInBounds(buf),
    );

    const overflow_loc = ThumbnailLocation{
        .file_offset = std.math.maxInt(u64) - 2,
        .length = 10,
    };
    try std.testing.expectEqual(
        @as(?[]const u8, null),
        overflow_loc.sliceInBounds(buf),
    );
}

test "probeRawBuffer - Fuji RAF and TIFF RAW containers" {
    // 1. Fuji RAF buffer in memory
    var raf_buf: [256]u8 = @splat(0);
    @memcpy(raf_buf[0..8], "FUJIFILM");
    // Preview at offset 128, length 64
    std.mem.writeInt(u32, raf_buf[84..88], 128, .big);
    std.mem.writeInt(u32, raf_buf[88..92], 64, .big);
    // Metadata at offset 64, length 24
    std.mem.writeInt(u32, raf_buf[92..96], 64, .big);
    std.mem.writeInt(u32, raf_buf[96..100], 24, .big);
    // Metadata: num_records = 1, tag 0x0111, len = 4, [h: 4000, w: 6000]
    std.mem.writeInt(u32, raf_buf[64..68], 1, .big);
    std.mem.writeInt(u16, raf_buf[68..70], 0x0111, .big);
    std.mem.writeInt(u16, raf_buf[70..72], 4, .big);
    std.mem.writeInt(u16, raf_buf[72..74], 4000, .big);
    std.mem.writeInt(u16, raf_buf[74..76], 6000, .big);
    // Preview at 128: valid SOI and SOF0 marker
    raf_buf[128] = 0xFF;
    raf_buf[129] = 0xD8;
    raf_buf[130] = 0xFF;
    raf_buf[131] = 0xC0; // SOF0
    raf_buf[132] = 0x00; // seg len 11
    raf_buf[133] = 0x0B;
    raf_buf[134] = 0x08; // precision
    std.mem.writeInt(u16, raf_buf[135..137], 200, .big); // h
    std.mem.writeInt(u16, raf_buf[137..139], 300, .big); // w

    const raf_res = probeRawBuffer(&raf_buf, "image/x-fuji-raf");
    try std.testing.expect(raf_res.preview != null);
    try std.testing.expectEqual(@as(u64, 128), raf_res.preview.?.file_offset);
    try std.testing.expectEqual(@as(u32, 64), raf_res.preview.?.length);
    try std.testing.expectEqual(@as(f32, 6000.0), raf_res.sensor_dims.?.w);
    try std.testing.expectEqual(@as(f32, 4000.0), raf_res.sensor_dims.?.h);

    // 2. TIFF RAW buffer in memory (Sony ARW / TIFF layout)
    var tiff_buf: [128]u8 = @splat(0);
    tiff_buf[0] = 'I';
    tiff_buf[1] = 'I';
    std.mem.writeInt(u16, tiff_buf[2..4], 0x002A, .little);
    std.mem.writeInt(u32, tiff_buf[4..8], 8, .little);
    // IFD0 at 8: 3 entries
    std.mem.writeInt(u16, tiff_buf[8..10], 3, .little);
    // Entry 0: 0x0100 (ImageWidth) = 7952
    std.mem.writeInt(u16, tiff_buf[10..12], 0x0100, .little);
    std.mem.writeInt(u16, tiff_buf[12..14], 4, .little);
    std.mem.writeInt(u32, tiff_buf[14..18], 1, .little);
    std.mem.writeInt(u32, tiff_buf[18..22], 7952, .little);
    // Entry 1: 0x0101 (ImageLength) = 5304
    std.mem.writeInt(u16, tiff_buf[22..24], 0x0101, .little);
    std.mem.writeInt(u16, tiff_buf[24..26], 4, .little);
    std.mem.writeInt(u32, tiff_buf[26..30], 1, .little);
    std.mem.writeInt(u32, tiff_buf[30..34], 5304, .little);
    // Entry 2: 0x0112 (Orientation) = 6 (rotate_90)
    std.mem.writeInt(u16, tiff_buf[34..36], 0x0112, .little);
    std.mem.writeInt(u16, tiff_buf[36..38], 3, .little);
    std.mem.writeInt(u32, tiff_buf[38..42], 1, .little);
    std.mem.writeInt(u16, tiff_buf[42..44], 6, .little);
    // Next IFD = 50
    std.mem.writeInt(u32, tiff_buf[46..50], 50, .little);
    // IFD1 at 50: 2 entries (JPEG thumbnail)
    std.mem.writeInt(u16, tiff_buf[50..52], 2, .little);
    std.mem.writeInt(u16, tiff_buf[52..54], 0x0201, .little);
    std.mem.writeInt(u16, tiff_buf[54..56], 4, .little);
    std.mem.writeInt(u32, tiff_buf[56..60], 1, .little);
    std.mem.writeInt(u32, tiff_buf[60..64], 1000, .little);
    std.mem.writeInt(u16, tiff_buf[64..66], 0x0202, .little);
    std.mem.writeInt(u16, tiff_buf[66..68], 4, .little);
    std.mem.writeInt(u32, tiff_buf[68..72], 1, .little);
    std.mem.writeInt(u32, tiff_buf[72..76], 120000, .little);

    const tiff_res = probeRawBuffer(&tiff_buf, "image/x-sony-arw");
    try std.testing.expect(tiff_res.preview != null);
    try std.testing.expectEqual(Orientation.rotate_90, tiff_res.orientation);
    try std.testing.expectEqual(@as(f32, 7952.0), tiff_res.sensor_dims.?.w);
    try std.testing.expectEqual(@as(f32, 5304.0), tiff_res.sensor_dims.?.h);
    try std.testing.expectEqual(@as(u64, 1000), tiff_res.preview.?.file_offset);
    try std.testing.expectEqual(@as(u32, 120000), tiff_res.preview.?.length);
}

test "probeRawFileHeader - Fuji RAF and TIFF RAW file streaming" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // 1. Fuji RAF file
    var raf_buf: [256]u8 = @splat(0);
    @memcpy(raf_buf[0..8], "FUJIFILM");
    std.mem.writeInt(u32, raf_buf[84..88], 128, .big);
    std.mem.writeInt(u32, raf_buf[88..92], 64, .big);
    std.mem.writeInt(u32, raf_buf[92..96], 64, .big);
    std.mem.writeInt(u32, raf_buf[96..100], 24, .big);
    std.mem.writeInt(u32, raf_buf[64..68], 1, .big);
    std.mem.writeInt(u16, raf_buf[68..70], 0x0111, .big);
    std.mem.writeInt(u16, raf_buf[70..72], 4, .big);
    std.mem.writeInt(u16, raf_buf[72..74], 4000, .big);
    std.mem.writeInt(u16, raf_buf[74..76], 6000, .big);

    var raf_file = try tmp.dir.createFile(
        io,
        "sample.raf",
        .{ .read = true },
    );
    defer raf_file.close(io);
    var r_slices = [_][]const u8{&raf_buf};
    _ = try raf_file.writePositional(io, &r_slices, 0);

    const raf_res = probeRawFileHeader(
        io,
        &raf_file,
        raf_buf.len,
        raf_buf[0..100],
        "image/x-fuji-raf",
    );
    try std.testing.expect(raf_res.preview != null);
    try std.testing.expectEqual(@as(u64, 128), raf_res.preview.?.file_offset);
    try std.testing.expectEqual(@as(u32, 64), raf_res.preview.?.length);
    try std.testing.expectEqual(@as(f32, 6000.0), raf_res.sensor_dims.?.w);
    try std.testing.expectEqual(@as(f32, 4000.0), raf_res.sensor_dims.?.h);

    // 2. TIFF RAW file
    var tiff_buf: [128]u8 = @splat(0);
    tiff_buf[0] = 'I';
    tiff_buf[1] = 'I';
    std.mem.writeInt(u16, tiff_buf[2..4], 0x002A, .little);
    std.mem.writeInt(u32, tiff_buf[4..8], 8, .little);
    std.mem.writeInt(u16, tiff_buf[8..10], 3, .little);
    std.mem.writeInt(u16, tiff_buf[10..12], 0x0100, .little);
    std.mem.writeInt(u16, tiff_buf[12..14], 4, .little);
    std.mem.writeInt(u32, tiff_buf[14..18], 1, .little);
    std.mem.writeInt(u32, tiff_buf[18..22], 7952, .little);
    std.mem.writeInt(u16, tiff_buf[22..24], 0x0101, .little);
    std.mem.writeInt(u16, tiff_buf[24..26], 4, .little);
    std.mem.writeInt(u32, tiff_buf[26..30], 1, .little);
    std.mem.writeInt(u32, tiff_buf[30..34], 5304, .little);
    std.mem.writeInt(u16, tiff_buf[34..36], 0x0112, .little);
    std.mem.writeInt(u16, tiff_buf[36..38], 3, .little);
    std.mem.writeInt(u32, tiff_buf[38..42], 1, .little);
    std.mem.writeInt(u16, tiff_buf[42..44], 6, .little);
    std.mem.writeInt(u32, tiff_buf[46..50], 50, .little);
    std.mem.writeInt(u16, tiff_buf[50..52], 2, .little);
    std.mem.writeInt(u16, tiff_buf[52..54], 0x0201, .little);
    std.mem.writeInt(u16, tiff_buf[54..56], 4, .little);
    std.mem.writeInt(u32, tiff_buf[56..60], 1, .little);
    std.mem.writeInt(u32, tiff_buf[60..64], 1000, .little);
    std.mem.writeInt(u16, tiff_buf[64..66], 0x0202, .little);
    std.mem.writeInt(u16, tiff_buf[66..68], 4, .little);
    std.mem.writeInt(u32, tiff_buf[68..72], 1, .little);
    std.mem.writeInt(u32, tiff_buf[72..76], 120000, .little);

    var tiff_file = try tmp.dir.createFile(
        io,
        "sample.arw",
        .{ .read = true },
    );
    defer tiff_file.close(io);
    var t_slices = [_][]const u8{&tiff_buf};
    _ = try tiff_file.writePositional(io, &t_slices, 0);

    const tiff_res = probeRawFileHeader(
        io,
        &tiff_file,
        tiff_buf.len,
        &tiff_buf,
        "image/x-sony-arw",
    );
    try std.testing.expect(tiff_res.preview != null);
    try std.testing.expectEqual(Orientation.rotate_90, tiff_res.orientation);
    try std.testing.expectEqual(@as(f32, 7952.0), tiff_res.sensor_dims.?.w);
    try std.testing.expectEqual(@as(f32, 5304.0), tiff_res.sensor_dims.?.h);
    try std.testing.expectEqual(@as(u64, 1000), tiff_res.preview.?.file_offset);
    try std.testing.expectEqual(@as(u32, 120000), tiff_res.preview.?.length);
}

test "RawMetadata tagged union invariants and constructor" {
    // Valid dimensions
    const valid = RawMetadata.init(6000.0, 4000.0);
    try std.testing.expect(valid.isRaw());
    const dims = valid.getSensorDims().?;
    try std.testing.expectEqual(@as(f32, 6000.0), dims.w);
    try std.testing.expectEqual(@as(f32, 4000.0), dims.h);

    try std.testing.expectEqual(
        valid,
        RawMetadata.fromDims(.{ .w = 6000.0, .h = 4000.0 }),
    );
    try std.testing.expectEqual(
        RawMetadata.none,
        RawMetadata.fromDims(.{ .w = 0.0, .h = 4000.0 }),
    );

    // Invalid zero or negative dimensions return .none
    try std.testing.expectEqual(RawMetadata.none, RawMetadata.init(0.0, 0.0));
    try std.testing.expectEqual(
        RawMetadata.none,
        RawMetadata.init(-100.0, 4000.0),
    );
    try std.testing.expectEqual(
        RawMetadata.none,
        RawMetadata.init(6000.0, 0.0),
    );
    try std.testing.expectEqual(
        RawMetadata.none,
        RawMetadata.init(std.math.nan(f32), 4000.0),
    );
    try std.testing.expectEqual(
        RawMetadata.none,
        RawMetadata.init(std.math.inf(f32), 4000.0),
    );

    // .none variant returns false and null
    const none_meta: RawMetadata = .none;
    try std.testing.expect(!none_meta.isRaw());
    try std.testing.expect(none_meta.getSensorDims() == null);
}

test "ImageFormat, isValid, and synthetic RAW builders" {
    // 1. ImageFormat (.tga must NOT be treated as RAW)
    try std.testing.expect(
        ImageFormat.fromMimeType("image/x-sony-arw").isRaw(),
    );
    try std.testing.expect(!ImageFormat.fromMimeType("image/x-tga").isRaw());
    try std.testing.expect(!ImageFormat.fromMimeType("image/jpeg").isRaw());
    try std.testing.expect(!ImageFormat.fromMimeType("image/png").isRaw());
    try std.testing.expectEqual(
        ImageFormat.tga,
        ImageFormat.detect(&.{}, "sprite.TGA"),
    );
    try std.testing.expect(!ImageFormat.tga.isRaw());
    try std.testing.expect(!ImageFormat.tga.isTiffBased());
    try std.testing.expectEqual(
        @as(?[]const u8, null),
        ImageFormat.tga.rawContainerName(),
    );
    try std.testing.expectEqualStrings(
        "RAW (Sony ARW)",
        ImageFormat.sony_arw.rawContainerName().?,
    );
    const tiff_le_magic = [_]u8{ 0x49, 0x49, 0x2A, 0x00 };
    try std.testing.expectEqual(
        ImageFormat.tiff,
        ImageFormat.detect(&tiff_le_magic, "misnamed.tga"),
    );
    try std.testing.expectEqual(
        ImageFormat.tiff,
        ImageFormat.detect(&tiff_le_magic, "misnamed.raf"),
    );
    try std.testing.expectEqual(
        ImageFormat.sony_arw,
        ImageFormat.detect(&tiff_le_magic, "photo.ARW"),
    );

    // 2. ThumbnailLocation.isValid
    const loc = ThumbnailLocation{ .file_offset = 100, .length = 200 };
    try std.testing.expect(loc.isValid(300, null));
    try std.testing.expect(loc.isValid(300, 200));
    try std.testing.expect(!loc.isValid(300, 199));
    try std.testing.expect(!loc.isValid(299, null));

    const zero_loc = ThumbnailLocation{ .file_offset = 100, .length = 0 };
    try std.testing.expect(!zero_loc.isValid(500, null));

    const ovf_loc = ThumbnailLocation{
        .file_offset = std.math.maxInt(u64) - 50,
        .length = 100,
    };
    try std.testing.expect(!ovf_loc.isValid(std.math.maxInt(u64), null));

    // 3. extractValidJpegThumbnailLocation
    const exif_head = [_]u8{
        0xFF, 0xD8, 0xFF, 0xE1, 0x00, 0x44, 'E',  'x',  'i',  'f',  0x00, 0x00,
        'I',  'I',  0x2A, 0x00, 0x08, 0x00, 0x00, 0x00, 0x01, 0x00, 0x12, 0x01,
        0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x1A, 0x00,
        0x00, 0x00, 0x02, 0x00, 0x01, 0x02, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00,
        0x38, 0x00, 0x00, 0x00, 0x02, 0x02, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00,
        0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    };
    try std.testing.expectEqual(
        @as(?ThumbnailLocation, null),
        extractValidJpegThumbnailLocation(&exif_head, "image/png", 100, null),
    );
    try std.testing.expectEqual(
        @as(?ThumbnailLocation, null),
        extractValidJpegThumbnailLocation(&exif_head, "image/jpeg", 50, null),
    );
    try std.testing.expectEqual(
        @as(?ThumbnailLocation, null),
        extractValidJpegThumbnailLocation(&exif_head, "image/jpeg", 100, 2),
    );
    const valid_jloc = extractValidJpegThumbnailLocation(
        &exif_head,
        "image/jpeg",
        100,
        null,
    );
    try std.testing.expect(valid_jloc != null);
    try std.testing.expectEqual(
        ThumbnailLocation{ .file_offset = 68, .length = 4 },
        valid_jloc.?,
    );

    // 4. RawHeaderProbe.selectPlaceholder
    const probe_both = RawHeaderProbe{
        .thumbnail = .{ .file_offset = 100, .length = 1000 },
        .medium = .{ .file_offset = 2000, .length = 50000 },
    };
    const sel_thumb = probe_both.selectPlaceholder(true, 100_000);
    try std.testing.expectEqual(
        ThumbnailLocation{ .file_offset = 100, .length = 1000 },
        sel_thumb.?,
    );
    const sel_med = probe_both.selectPlaceholder(false, 100_000);
    try std.testing.expectEqual(
        ThumbnailLocation{ .file_offset = 2000, .length = 50000 },
        sel_med.?,
    );

    const big_thumb = RawHeaderProbe{
        .thumbnail = .{ .file_offset = 100, .length = 600 * 1024 },
    };
    try std.testing.expectEqual(
        @as(?ThumbnailLocation, null),
        big_thumb.selectPlaceholder(true, 1024 * 1024),
    );

    // 5. RawHeaderProbe.selectPreviewCandidates
    const p1 = ThumbnailLocation{ .file_offset = 10, .length = 100 };
    const p2 = ThumbnailLocation{ .file_offset = 20, .length = 200 };
    const p3 = ThumbnailLocation{ .file_offset = 30, .length = 300 };
    const probe_3 = RawHeaderProbe{
        .preview = p1,
        .medium = p2,
        .thumbnail = p3,
    };
    const small_cands = probe_3.selectPreviewCandidates(.{
        .w = 200,
        .h = 200,
    });
    try std.testing.expectEqual(p2, small_cands[0].?);
    try std.testing.expectEqual(p1, small_cands[1].?);
    try std.testing.expectEqual(p3, small_cands[2].?);

    const med_cands = probe_3.selectPreviewCandidates(.{
        .w = 800,
        .h = 600,
    });
    try std.testing.expectEqual(p2, med_cands[0].?);
    try std.testing.expectEqual(p1, med_cands[1].?);
    try std.testing.expectEqual(p3, med_cands[2].?);

    const large_cands = probe_3.selectPreviewCandidates(.{
        .w = 2000,
        .h = 1500,
    });
    try std.testing.expectEqual(p1, large_cands[0].?);
    try std.testing.expectEqual(p2, large_cands[1].?);
    try std.testing.expectEqual(p3, large_cands[2].?);

    // 6. Synthetic RAW container builders
    const alloc = std.testing.allocator;
    const mock_jpeg = "\xFF\xD8\xFF\xD9";

    const arw = try buildSyntheticSubIfdArwAlloc(
        alloc,
        4000,
        3000,
        6,
        mock_jpeg,
    );
    defer alloc.free(arw);
    const arw_probe = probeRawBuffer(arw, "image/x-sony-arw");
    try std.testing.expect(arw_probe.preview != null);
    try std.testing.expectEqual(Orientation.rotate_90, arw_probe.orientation);
    try std.testing.expect(arw_probe.sensor_dims != null);
    try std.testing.expectEqual(@as(f32, 4000), arw_probe.sensor_dims.?.w);
    try std.testing.expectEqual(@as(f32, 3000), arw_probe.sensor_dims.?.h);

    const raf = try buildSyntheticFujiRafAlloc(
        alloc,
        6000,
        4000,
        mock_jpeg,
    );
    defer alloc.free(raf);
    const raf_probe = probeRawBuffer(raf, "image/x-fuji-raf");
    try std.testing.expect(raf_probe.preview != null);
    try std.testing.expect(raf_probe.sensor_dims != null);
    try std.testing.expectEqual(@as(f32, 6000), raf_probe.sensor_dims.?.w);
    const mock_thumb = "\xFF\xD8\xFF\xD9" ++ "0123456789";
    const mock_med = "\xFF\xD8\xFF\xD9" ++
        "01234567890123456789012345678901234567890";
    const mock_prev = "\xFF\xD8\xFF\xD9" ++
        "0123456789012345678901234567890123456789012345678901234567890";

    const arw3 = try buildSynthetic3TierArwAlloc(
        alloc,
        8000,
        6000,
        mock_thumb,
        mock_med,
        mock_prev,
    );
    defer alloc.free(arw3);
    const arw3_probe = probeRawBuffer(arw3, "image/x-sony-arw");
    try std.testing.expect(arw3_probe.preview != null);
    try std.testing.expect(arw3_probe.medium != null);
    try std.testing.expect(arw3_probe.thumbnail != null);
    try std.testing.expect(arw3_probe.sensor_dims != null);
    try std.testing.expectEqual(@as(f32, 8000), arw3_probe.sensor_dims.?.w);
    try std.testing.expectEqual(@as(f32, 6000), arw3_probe.sensor_dims.?.h);
}

test {
    _ = io_bytes;
    _ = tiff;
}
