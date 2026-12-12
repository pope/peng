const app_config = @import("config");
const core = @import("core");
const deflate = @import("deflate");
const std = @import("std");
const termgfx = @import("termgfx");
const thumbcache = @import("thumbcache");

const NoCancel = core.preview.NoCancel;
const PreviewSurface = core.preview.PreviewSurface;
const renderPreviewSurface = core.preview.renderPreviewSurface;
const renderPreviewToOutputFile = core.preview.renderPreviewToOutputFile;
const ThumbCacheConfig = thumbcache.ThumbCacheConfig;
const writeSurfaceKittyLocal = core.preview.writeSurfaceKittyLocal;
const writeSurfaceKittyShm = core.preview.writeSurfaceKittyShm;
const writeSurfaceKittyTempFile = core.preview.writeSurfaceKittyTempFile;

fn renderSurfaceOrExit(
    gpa: std.mem.Allocator,
    io: std.Io,
    thumb_cfg: ThumbCacheConfig,
    target_path: []const u8,
    max_dims: anytype,
) PreviewSurface {
    return renderPreviewSurface(
        gpa,
        io,
        thumb_cfg,
        target_path,
        max_dims,
        NoCancel{},
    ) catch |err| {
        std.log.err(
            "Failed to render preview for '{s}': {s}",
            .{ target_path, @errorName(err) },
        );
        std.process.exit(1);
    };
}

const SurfaceRgbaView = struct {
    pixels: []const u8,
    pitch: usize,
};

fn surfaceRgbaView(preview: PreviewSurface) SurfaceRgbaView {
    const pitch: usize = @intCast(preview.surface.pitch());
    const h_usize: usize = @intCast(preview.dims.h);
    return .{
        .pixels = preview.surface.pixels()[0 .. pitch * h_usize],
        .pitch = pitch,
    };
}

/// Standalone CLI entry point for rendering a terminal image preview
/// (Kitty Graphics Protocol `t=t`, VT340 Sixel, iTerm2 Inline Images, or
/// ANSI truecolor Unicode half-blocks) without a GUI window, Vulkan device, or
/// server.
pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var parsed = app_config.cli.parsePreviewArgs(init, gpa) catch {
        std.process.exit(1);
    };
    defer parsed.deinit(gpa);

    if (parsed.help) {
        app_config.cli.printPreviewHelp(io, init.environ_map);
        return;
    }

    const target_path = parsed.path orelse {
        std.log.err("Missing image path. Use --help for usage.", .{});
        std.process.exit(1);
    };

    var thumb_cfg = ThumbCacheConfig.initFromEnviron(
        gpa,
        init.environ_map,
        parsed.thumb_cache.toWritePolicy(),
        .normal,
    );
    defer thumb_cfg.deinit(gpa);

    const target = parsed.protocol.resolve(init.environ_map);
    if (parsed.output_path == null) {
        if (target.unsupportedKittyReason()) |msg| {
            std.log.err("{s}", .{msg});
            std.process.exit(1);
        }
    }
    const term_target: ?termgfx.ResolvedTarget = if (parsed.output_path == null)
        target
    else
        null;
    const cell_px = if (parsed.size.needsCellPixelSize(term_target))
        termgfx.queryCellPixelSize(io)
    else
        null;
    const max_dims = parsed.size.resolveMaxPixels(cell_px);

    if (parsed.output_path) |out_path| {
        _ = renderPreviewToOutputFile(
            gpa,
            io,
            thumb_cfg,
            target_path,
            out_path,
            max_dims,
            NoCancel{},
        ) catch |err| {
            std.log.err(
                "Failed to render preview for '{s}' to '{s}': {s}",
                .{ target_path, out_path, @errorName(err) },
            );
            std.process.exit(1);
        };
        return;
    }

    const preview_opts: termgfx.PreviewOptions = .{
        .transport = target.transport,
        .cell_dims = parsed.size.cellDims(),
        .cell_px = cell_px,
    };

    switch (target.protocol) {
        .kitty => |kitty_cfg| {
            const preview = renderSurfaceOrExit(
                gpa,
                io,
                thumb_cfg,
                target_path,
                max_dims,
            );
            defer preview.deinit();

            switch (kitty_cfg.transfer) {
                .shm, .temp_file => {
                    const res = (switch (kitty_cfg.transfer) {
                        .shm => writeSurfaceKittyShm(
                            io,
                            preview.surface,
                            preview.dims,
                        ),
                        .temp_file => writeSurfaceKittyTempFile(
                            io,
                            preview.surface,
                            preview.dims,
                        ),
                        .auto, .direct, .direct_rgba => unreachable,
                    }) catch |err| {
                        std.log.err(
                            "Failed to write Kitty preview for '{s}': {s}",
                            .{ target_path, @errorName(err) },
                        );
                        std.process.exit(1);
                    };
                    const medium: termgfx.KittyMedium = switch (res.kind) {
                        .shared_memory => .{ .shared_memory = res.name() },
                        .temp_file => .{ .temp_file = res.name() },
                    };
                    if (!termgfx.writePreviewToStdout(io, .{
                        .kitty = .{
                            .medium = medium,
                            .dims = res.dims,
                            .clear_first = parsed.clear_first,
                        },
                    }, preview_opts)) {
                        res.cleanup(io);
                        std.process.exit(1);
                    }
                    return;
                },
                .direct_rgba => {
                    const rgba = surfaceRgbaView(preview);
                    const is_opaque = termgfx.isRgbaOpaque(
                        rgba.pixels,
                        rgba.pitch,
                        preview.dims,
                    );
                    if (is_opaque) {
                        const w: usize = @intCast(preview.dims.w);
                        const h: usize = @intCast(preview.dims.h);
                        const rgb_row = w * 3;
                        const rgb_buf = gpa.alloc(u8, rgb_row * h) catch |err| {
                            std.log.err(
                                "Failed to allocate RGB24 buffer for '{s}': " ++
                                    "{s}",
                                .{ target_path, @errorName(err) },
                            );
                            std.process.exit(1);
                        };
                        defer gpa.free(rgb_buf);
                        const rgb = termgfx.packRgbaToRgb24(
                            rgb_buf,
                            rgba.pixels,
                            rgba.pitch,
                            preview.dims,
                        );
                        if (!termgfx.writePreviewToStdout(io, .{
                            .kitty = .{
                                .medium = .{
                                    .direct_rgb = .{
                                        .rgb_pixels = rgb,
                                        .pitch = rgb_row,
                                    },
                                },
                                .dims = preview.dims,
                                .clear_first = parsed.clear_first,
                            },
                        }, preview_opts)) {
                            std.process.exit(1);
                        }
                    } else if (!termgfx.writePreviewToStdout(io, .{
                        .kitty = .{
                            .medium = .{
                                .direct_rgba = .{
                                    .rgba_pixels = rgba.pixels,
                                    .pitch = rgba.pitch,
                                },
                            },
                            .dims = preview.dims,
                            .clear_first = parsed.clear_first,
                        },
                    }, preview_opts)) {
                        std.process.exit(1);
                    }
                    return;
                },
                .direct => {},
                .auto => {
                    if (!target.is_remote) {
                        if (writeSurfaceKittyLocal(
                            io,
                            preview.surface,
                            preview.dims,
                        )) |res| {
                            const medium: termgfx.KittyMedium =
                                switch (res.kind) {
                                    .shared_memory => .{
                                        .shared_memory = res.name(),
                                    },
                                    .temp_file => .{ .temp_file = res.name() },
                                };
                            if (!termgfx.writePreviewToStdout(io, .{
                                .kitty = .{
                                    .medium = medium,
                                    .dims = res.dims,
                                    .clear_first = parsed.clear_first,
                                },
                            }, preview_opts)) {
                                res.cleanup(io);
                                std.process.exit(1);
                            }
                            return;
                        } else |err| {
                            std.log.debug(
                                "Local Kitty transfer unavailable ({s}); " ++
                                    "falling back to direct PNG",
                                .{@errorName(err)},
                            );
                        }
                    }
                },
            }

            const rgba = surfaceRgbaView(preview);
            const png_backend: ?termgfx.PngZlibBackend =
                if (deflate.available) .{
                    .compress_zlib = deflate.zlibCompressAlloc,
                    .crc32_chunk = deflate.crc32Chunk,
                    .level = 1,
                } else null;
            const png_bytes = termgfx.encodePngParallelAlloc(
                gpa,
                io,
                .{
                    .rgba = .{
                        .pixels = rgba.pixels,
                        .pitch = rgba.pitch,
                        .dims = preview.dims,
                    },
                },
                .level_1,
                if (target.is_remote) .paeth else .sub,
                png_backend,
            ) catch |err| {
                std.log.err(
                    "Failed to encode Kitty PNG preview for '{s}': {s}",
                    .{ target_path, @errorName(err) },
                );
                std.process.exit(1);
            };
            defer gpa.free(png_bytes);

            if (!termgfx.writePreviewToStdout(io, .{
                .kitty = .{
                    .medium = .{ .direct_png = png_bytes },
                    .dims = preview.dims,
                    .clear_first = parsed.clear_first,
                },
            }, preview_opts)) {
                std.process.exit(1);
            }
        },
        .sixel => {
            const preview = renderSurfaceOrExit(
                gpa,
                io,
                thumb_cfg,
                target_path,
                max_dims,
            );
            defer preview.deinit();
            const rgba = surfaceRgbaView(preview);
            if (!termgfx.writePreviewToStdout(io, .{
                .sixel = .{
                    .allocator = gpa,
                    .io = io,
                    .dims = preview.dims,
                    .source = .{
                        .rgba = .{
                            .pixels = rgba.pixels,
                            .pitch = rgba.pitch,
                            .dims = preview.dims,
                        },
                    },
                },
            }, preview_opts)) {
                std.process.exit(1);
            }
        },
        .iterm2 => {
            const preview = renderSurfaceOrExit(
                gpa,
                io,
                thumb_cfg,
                target_path,
                max_dims,
            );
            defer preview.deinit();

            const image_bytes = preview.surface.encodePreviewImageAlloc(
                gpa,
                85,
            ) catch |err| {
                std.log.err(
                    "Failed to encode iTerm2 preview for '{s}': {s}",
                    .{ target_path, @errorName(err) },
                );
                std.process.exit(1);
            };
            defer gpa.free(image_bytes);

            if (!termgfx.writePreviewToStdout(io, .{
                .iterm2 = .{
                    .image_bytes = image_bytes,
                    .dims = preview.dims,
                },
            }, preview_opts)) {
                std.process.exit(1);
            }
        },
        .halfblocks => {
            const preview = renderSurfaceOrExit(
                gpa,
                io,
                thumb_cfg,
                target_path,
                max_dims,
            );
            defer preview.deinit();
            const rgba = surfaceRgbaView(preview);

            var hb_opts = preview_opts;
            if (hb_opts.cell_px == null) {
                hb_opts.cell_px = termgfx.default_cell_px;
            }
            if (!termgfx.writePreviewToStdout(io, .{
                .halfblocks = .{
                    .rgba_pixels = rgba.pixels,
                    .pitch = rgba.pitch,
                    .dims = preview.dims,
                },
            }, hb_opts)) {
                std.process.exit(1);
            }
        },
    }
}
