//! GPU Glyph Rasterization and Atlas Upload Module
//! Manages lazy creation of the unified R8 UI/glyph atlas texture, per-size
//! font metric pages, and tight-cropped glyph rasterization into the atlas.
//! INVARIANT: Code in `src/gpu/glyph_upload.zig` MUST NOT depend on `src/ui/`,
//! `src/core/`, or `src/app/`.

const pass = @import("pass.zig");
const sdl = @import("sdl");
const text_cache = @import("text_cache.zig");

const FontSizePage = text_cache.FontSizePage;
const GlyphCacheKey = text_cache.GlyphCacheKey;
const GlyphCacheValue = text_cache.GlyphCacheValue;
const PacketBuildContext = pass.PacketBuildContext;

/// Ensures the unified `1024x1024` UI and font glyph atlas texture exists on
/// `build_ctx.gpu_res.text_cache`, initializing its top-left `4x4` white
/// block on first creation. Falls back to `build_ctx.gpu_res.white_texture`
/// if texture allocation fails.
pub fn ensureUiAtlasTexture(
    build_ctx: PacketBuildContext,
) sdl.gpu.Texture {
    const gpu_res = build_ctx.gpu_res;
    if (gpu_res.text_cache.atlas_texture) |tex| return tex;

    const dev = gpu_res.device;
    const tex_info: sdl.gpu.TextureCreateInfo = .{
        .type = .type_2d,
        .format = .r8_unorm,
        .usage = sdl.gpu.TextureUsage.sampler,
        .width = text_cache.atlas_size,
        .height = text_cache.atlas_size,
        .layer_count_or_depth = 1,
        .num_levels = 1,
        .sample_count = .count_1,
        .props = 0,
    };
    const tex = dev.createTexture(&tex_info) orelse
        return gpu_res.white_texture;

    const wb_size = text_cache.white_block_size;
    const wb_bytes = wb_size * wb_size;
    const upload = gpu_res.text_cache.acquireGlyphUpload(
        dev,
        wb_bytes,
        build_ctx.frame_allocator,
        build_ctx.temp_buffers,
    ) orelse {
        dev.releaseTexture(tex);
        return gpu_res.white_texture;
    };

    const mapped_raw = dev.mapTransferBuffer(
        upload.buffer,
        upload.cycle,
    ) orelse {
        dev.releaseTexture(tex);
        return gpu_res.white_texture;
    };
    @memset(mapped_raw[upload.offset .. upload.offset + wb_bytes], 255);
    dev.unmapTransferBuffer(upload.buffer);

    build_ctx.copy_pass.uploadToTexture(&sdl.gpu.TextureTransferInfo{
        .transfer_buffer = upload.buffer,
        .offset = @intCast(upload.offset),
        .pixels_per_row = wb_size,
        .rows_per_layer = wb_size,
    }, &sdl.gpu.TextureRegion{
        .texture = tex,
        .x = 0,
        .y = 0,
        .w = wb_size,
        .h = wb_size,
        .d = 1,
    }, false);

    gpu_res.text_cache.atlas_texture = tex;
    gpu_res.text_cache.packer.reset();
    return tex;
}

/// Returns or initializes the direct-indexed `FontSizePage` for
/// `(font_id, target_font_size_u16)`, querying `font.getHeight()` only when
/// the page is first created.
pub fn ensureFontSizePage(
    build_ctx: PacketBuildContext,
    font_id: u16,
    target_font_size: f32,
    target_font_size_u16: u16,
) ?*FontSizePage {
    if (build_ctx.gpu_res.text_cache.findPageMut(
        font_id,
        target_font_size_u16,
    )) |page| {
        if (page.line_height > 0.0) return page;
    }

    const fonts = build_ctx.gpu_res.fonts[0..];
    if (font_id >= fonts.len) return null;
    const font = fonts[font_id] orelse return null;
    if (font.getFontSize() != target_font_size) {
        _ = font.setFontSize(target_font_size);
    }
    const line_h: f32 = @floatFromInt(@max(0, font.getHeight()));
    return build_ctx.gpu_res.text_cache.getOrCreatePage(
        font_id,
        target_font_size_u16,
        line_h,
    );
}

/// Retrieves a cached glyph entry from the unified atlas or rasterizes and
/// uploads `codepoint` into the atlas on a cache miss. Color and alpha are
/// modulated dynamically at draw time via GPU vertex color attributes.
pub fn getOrRasterizeGlyph(
    build_ctx: PacketBuildContext,
    font_id: u16,
    target_font_size: f32,
    target_font_size_u16: u16,
    codepoint: u32,
) !?GlyphCacheValue {
    const gpu_res = build_ctx.gpu_res;
    const key: GlyphCacheKey = .{
        .font_id = font_id,
        .font_size = target_font_size_u16,
        .codepoint = codepoint,
    };

    if (gpu_res.text_cache.getGlyph(key)) |cached| {
        return cached;
    }

    const fonts = gpu_res.fonts[0..];
    if (font_id >= fonts.len) return null;
    if (codepoint >= 0x80) {
        gpu_res.ensureFallbackFont(font_id);
    }
    const font = fonts[font_id] orelse return null;

    if (font.getFontSize() != target_font_size) {
        _ = font.setFontSize(target_font_size);
    }

    const metrics = font.getGlyphMetrics(codepoint) orelse return null;
    const advance: f32 = @floatFromInt(metrics.advance);
    const offset_x: f32 = @floatFromInt(@min(0, metrics.minx));

    if (metrics.maxx <= metrics.minx or metrics.maxy <= metrics.miny) {
        const val: GlyphCacheValue = .{ .advance = advance };
        try gpu_res.text_cache.putGlyph(build_ctx.gpa_allocator, key, val);
        return val;
    }

    const atlas_tex = ensureUiAtlasTexture(build_ctx);
    if (atlas_tex.eql(gpu_res.white_texture)) return null;

    const surf = font.renderGlyphBlended(
        codepoint,
        .{ .r = 255, .g = 255, .b = 255, .a = 255 },
    ) orelse return null;
    defer surf.destroy();

    const converted = surf.convert(sdl.PixelFormat.rgba32) orelse
        return null;
    defer converted.destroy();

    const surf_w: u32 = @intCast(@max(0, converted.w()));
    const surf_h: u32 = @intCast(@max(0, converted.h()));
    if (surf_w == 0 or surf_h == 0) {
        const val: GlyphCacheValue = .{ .advance = advance };
        try gpu_res.text_cache.putGlyph(build_ctx.gpa_allocator, key, val);
        return val;
    }

    // Scan alpha channel to crop to tight ink bounds (eliminates empty
    // ascender/descender padding inside the R8 glyph atlas).
    const pitch: usize = @intCast(converted.pitch());
    const pixels = converted.pixels();
    var min_x: u32 = surf_w;
    var max_x: u32 = 0;
    var min_y: u32 = surf_h;
    var max_y: u32 = 0;
    var scan_y: u32 = 0;
    while (scan_y < surf_h) : (scan_y += 1) {
        const row_base = @as(usize, scan_y) * pitch;
        var scan_x: u32 = 0;
        while (scan_x < surf_w) : (scan_x += 1) {
            if (pixels[row_base + @as(usize, scan_x) * 4 + 3] != 0) {
                min_x = @min(min_x, scan_x);
                max_x = @max(max_x, scan_x);
                min_y = @min(min_y, scan_y);
                max_y = @max(max_y, scan_y);
            }
        }
    }
    if (min_x > max_x or min_y > max_y) {
        const val: GlyphCacheValue = .{ .advance = advance };
        try gpu_res.text_cache.putGlyph(build_ctx.gpa_allocator, key, val);
        return val;
    }

    const tight_w = max_x - min_x + 1;
    const tight_h = max_y - min_y + 1;
    const alloc_w = tight_w + 2;
    const alloc_h = tight_h + 2;
    const pos = gpu_res.text_cache.packer.allocate(alloc_w, alloc_h) orelse
        blk: {
            gpu_res.text_cache.resetAtlas();
            break :blk gpu_res.text_cache.packer.allocate(
                alloc_w,
                alloc_h,
            ) orelse return null;
        };

    const dev = gpu_res.device;
    const size: usize = @as(usize, alloc_w) * @as(usize, alloc_h);
    const upload = gpu_res.text_cache.acquireGlyphUpload(
        dev,
        size,
        build_ctx.frame_allocator,
        build_ctx.temp_buffers,
    ) orelse return null;

    const mapped_raw = dev.mapTransferBuffer(
        upload.buffer,
        upload.cycle,
    ) orelse return null;
    const dst_slice = mapped_raw[upload.offset .. upload.offset + size];
    @memset(dst_slice, 0);

    var row_y: u32 = 0;
    while (row_y < tight_h) : (row_y += 1) {
        const src_row = @as(usize, min_y + row_y) * pitch;
        const dst_row = @as(usize, row_y + 1) * @as(usize, alloc_w) + 1;
        var col_x: u32 = 0;
        while (col_x < tight_w) : (col_x += 1) {
            dst_slice[dst_row + col_x] =
                pixels[src_row + @as(usize, min_x + col_x) * 4 + 3];
        }
    }
    dev.unmapTransferBuffer(upload.buffer);

    build_ctx.copy_pass.uploadToTexture(&sdl.gpu.TextureTransferInfo{
        .transfer_buffer = upload.buffer,
        .offset = @intCast(upload.offset),
        .pixels_per_row = alloc_w,
        .rows_per_layer = alloc_h,
    }, &sdl.gpu.TextureRegion{
        .texture = atlas_tex,
        .x = pos.x,
        .y = pos.y,
        .w = alloc_w,
        .h = alloc_h,
        .d = 1,
    }, false);

    const atlas_f: f32 = @floatFromInt(text_cache.atlas_size);
    const inner_x = pos.x + 1;
    const inner_y = pos.y + 1;
    const val: GlyphCacheValue = .{
        .bitmap = .{
            .u1 = @as(f32, @floatFromInt(inner_x)) / atlas_f,
            .v1 = @as(f32, @floatFromInt(inner_y)) / atlas_f,
            .u2 = @as(f32, @floatFromInt(inner_x + tight_w)) / atlas_f,
            .v2 = @as(f32, @floatFromInt(inner_y + tight_h)) / atlas_f,
            .w = @floatFromInt(tight_w),
            .h = @floatFromInt(tight_h),
            .offset_x = offset_x + @as(f32, @floatFromInt(min_x)),
            .offset_y = @floatFromInt(min_y),
        },
        .advance = advance,
    };

    try gpu_res.text_cache.putGlyph(build_ctx.gpa_allocator, key, val);
    return val;
}
