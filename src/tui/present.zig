//! Terminal Presentation State & Sync Framing (`peng-tui`)
//!
//! Owns the active terminal graphics presentation state (`PresentationState`,
//! `KittyVaxisState`, `CachedHalfblocks`, `PostRenderState`), atomic
//! Synchronized Output (`BSU`..`ESU`) post-render framing for Sixel/iTerm2/
//! Kitty-fallback payloads, and committing off-thread `EncodedFrame`s onto
//! `vaxis.Vaxis`. Zero SDL, GPU, or `app` dependencies.

const canvas = @import("canvas.zig");
const encoder = @import("encoder.zig");
const geom = @import("geom");
const std = @import("std");
const termgfx = @import("termgfx");
const vaxis = @import("vaxis");

const EncodedFrame = encoder.EncodedFrame;
const ImageCellCrop = canvas.ImageCellCrop;
const KittyPixelOffset = encoder.KittyPixelOffset;
const KittyTransferResult = termgfx.KittyTransferResult;
const PositiveDimsU32 = geom.PositiveDimsU32;
const RgbaView = termgfx.RgbaView;

/// Retained CPU RGBA32 pixel copy used to paint Unicode half-block cells
/// during `vaxis` UI frames without re-reading from the GPU.
pub const CachedHalfblocks = struct {
    pixels: std.ArrayList(u8) = .empty,
    pitch: usize = 0,
    dims: PositiveDimsU32 = .{ .w = 1, .h = 1 },
    crop: ImageCellCrop = .{
        .col_off = 0,
        .row_off = 0,
        .cols = 1,
        .rows = 1,
        .px = .{ .w = 1, .h = 1 },
    },

    /// Releases the retained pixel buffer.
    pub fn deinit(self: *CachedHalfblocks, gpa: std.mem.Allocator) void {
        self.pixels.deinit(gpa);
    }

    /// Replaces the retained pixel copy with `rgba` and its placement `crop`.
    pub fn update(
        self: *CachedHalfblocks,
        gpa: std.mem.Allocator,
        rgba: RgbaView,
        crop: ImageCellCrop,
    ) !void {
        try self.pixels.resize(gpa, rgba.pixels.len);
        @memcpy(self.pixels.items, rgba.pixels);
        self.pitch = rgba.pitch;
        self.dims = rgba.dims;
        self.crop = crop;
    }
};

/// Buffered terminal escape payload (Sixel, iTerm2, or Kitty fallback) emitted
/// inside Synchronized Output after `vaxis` renders UI cells.
pub const CachedPostRenderPayload = struct {
    bytes: std.ArrayList(u8) = .empty,
    dirty: bool = false,
    is_one_shot: bool = false,
    pending_transfer: ?KittyTransferResult = null,

    /// Cleans up any undelivered SHM/temp file and frees the payload buffer.
    pub fn deinit(
        self: *CachedPostRenderPayload,
        gpa: std.mem.Allocator,
        io: std.Io,
    ) void {
        if (self.pending_transfer) |tr| {
            tr.cleanup(io);
            self.pending_transfer = null;
        }
        self.bytes.deinit(gpa);
    }

    /// Discards the buffered payload while retaining heap capacity for reuse.
    pub fn clear(self: *CachedPostRenderPayload, io: std.Io) void {
        if (self.pending_transfer) |tr| {
            tr.cleanup(io);
            self.pending_transfer = null;
        }
        self.bytes.clearRetainingCapacity();
        self.dirty = false;
        self.is_one_shot = false;
    }

    /// Marks the payload as written to the TTY, releasing one-shot SHM/temp
    /// ownership to the terminal.
    pub fn markDelivered(self: *CachedPostRenderPayload) void {
        self.pending_transfer = null;
        self.dirty = false;
        if (self.is_one_shot) {
            self.bytes.clearRetainingCapacity();
        }
    }
};

/// Summary of the currently presented image geometry used to key UI redraws.
pub const UiImageState = union(enum) {
    none,
    kitty: struct {
        id: u32,
        crop: ImageCellCrop,
    },
    other: ImageCellCrop,
};

/// Active `vaxis`-managed Kitty image placement state, including deferred free
/// of the previous image ID until after `vx.render()` places the replacement.
pub const KittyVaxisState = struct {
    image: vaxis.Image,
    crop: ImageCellCrop,
    half_res: bool = false,
    pixel_offset: ?KittyPixelOffset = null,
    pending_free_id: ?u32 = null,
};

/// Active post-render graphics state (Sixel, iTerm2, or Kitty fallback).
pub const PostRenderState = struct {
    payload: CachedPostRenderPayload = .{},
    crop: ImageCellCrop,
    pixel_dims: PositiveDimsU32,
    kitty_fallback: ?termgfx.TransportMode = null,
};

/// Active terminal presentation backend state.
pub const PresentationContent = union(enum) {
    none,
    kitty_vaxis: KittyVaxisState,
    halfblocks: CachedHalfblocks,
    post_render: PostRenderState,
};

/// Manages the currently displayed terminal image, render-key invalidation,
/// and deferred Kitty image freeing across protocol switches.
pub fn PresentationState(comptime Key: type, comptime UiKey: type) type {
    return struct {
        const Self = @This();

        last_key: ?Key = null,
        last_ui_key: ?UiKey = null,
        content: PresentationContent = .none,
        warned_local_kitty_fallback: bool = false,
        needs_retransmit: bool = false,

        /// Frees any active terminal graphics resources and buffers.
        pub fn deinit(
            self: *Self,
            gpa: std.mem.Allocator,
            io: std.Io,
            vx: *vaxis.Vaxis,
            tty_writer: *std.Io.Writer,
        ) void {
            self.clearImage(gpa, io, vx, tty_writer);
        }

        /// Emits `vx.freeImage` for any Kitty image deferred during an
        /// in-place replacement once `vx.render()` has placed the new frame.
        pub fn flushPendingKittyFree(
            self: *Self,
            vx: *vaxis.Vaxis,
            tty_writer: *std.Io.Writer,
        ) void {
            switch (self.content) {
                .kitty_vaxis => |*kv| {
                    if (kv.pending_free_id) |old_id| {
                        vx.freeImage(tty_writer, old_id);
                        kv.pending_free_id = null;
                    }
                },
                .none, .halfblocks, .post_render => {},
            }
        }

        /// Releases active presentation content without clearing `last_key`.
        pub fn clearContent(
            self: *Self,
            gpa: std.mem.Allocator,
            io: std.Io,
            vx: *vaxis.Vaxis,
            tty_writer: *std.Io.Writer,
        ) void {
            switch (self.content) {
                .none => {},
                .kitty_vaxis => |*kv| {
                    if (kv.pending_free_id) |old_id| {
                        vx.freeImage(tty_writer, old_id);
                    }
                    vx.freeImage(tty_writer, kv.image.id);
                },
                .halfblocks => |*hb| hb.deinit(gpa),
                .post_render => |*pr| {
                    if (pr.kitty_fallback) |tr| {
                        emitKittyDeleteFallback(tty_writer, tr);
                    }
                    pr.payload.deinit(gpa, io);
                },
            }
            self.content = .none;
        }

        /// Clears both the displayed image content and cached render keys.
        pub fn clearImage(
            self: *Self,
            gpa: std.mem.Allocator,
            io: std.Io,
            vx: *vaxis.Vaxis,
            tty_writer: *std.Io.Writer,
        ) void {
            self.last_key = null;
            self.needs_retransmit = false;
            self.clearContent(gpa, io, vx, tty_writer);
        }

        /// Returns `true` if any image content is currently retained.
        pub fn hasActiveContent(self: *const Self) bool {
            return switch (self.content) {
                .none => false,
                .kitty_vaxis, .halfblocks, .post_render => true,
            };
        }

        /// Returns the compact `UiImageState` describing the active image for
        /// UI redraw keying.
        pub fn uiImageState(self: *const Self, has_quad: bool) UiImageState {
            if (!has_quad) return .none;
            return switch (self.content) {
                .none => .none,
                .kitty_vaxis => |kv| .{
                    .kitty = .{ .id = kv.image.id, .crop = kv.crop },
                },
                .halfblocks => |hb| .{ .other = hb.crop },
                .post_render => |pr| .{ .other = pr.crop },
            };
        }

        /// Marks the active post-render payload dirty (or requests a
        /// retransmit for consumed one-shot SHM/temp-file payloads).
        pub fn markPostRenderDirty(self: *Self) void {
            switch (self.content) {
                .post_render => |*pr| {
                    if (pr.payload.is_one_shot and
                        pr.payload.bytes.items.len == 0)
                    {
                        self.last_key = null;
                        self.needs_retransmit = true;
                    } else {
                        pr.payload.dirty = true;
                    }
                },
                .none, .kitty_vaxis, .halfblocks => {},
            }
        }

        /// Transitions `self.content` to `.halfblocks`, reusing any existing
        /// allocation.
        pub fn ensureHalfblocks(
            self: *Self,
            gpa: std.mem.Allocator,
            io: std.Io,
            vx: *vaxis.Vaxis,
            tty_writer: *std.Io.Writer,
        ) *CachedHalfblocks {
            switch (self.content) {
                .halfblocks => |*hb| return hb,
                .none, .kitty_vaxis, .post_render => {
                    self.clearContent(gpa, io, vx, tty_writer);
                    self.content = .{ .halfblocks = .{} };
                    return &self.content.halfblocks;
                },
            }
        }

        /// Transitions `self.content` to `.post_render`, clearing stale
        /// margins via `vx.queueRefresh()` if the crop shifted or shrunk.
        pub fn ensurePostRender(
            self: *Self,
            gpa: std.mem.Allocator,
            io: std.Io,
            vx: *vaxis.Vaxis,
            tty_writer: *std.Io.Writer,
            crop: ImageCellCrop,
            pixel_dims: PositiveDimsU32,
            kitty_fallback: ?termgfx.TransportMode,
        ) *CachedPostRenderPayload {
            switch (self.content) {
                .post_render => |*pr| {
                    const shrunk = pixel_dims.w < pr.pixel_dims.w or
                        pixel_dims.h < pr.pixel_dims.h;
                    if (!pr.crop.eql(crop) or shrunk) {
                        // Wipe stale Sixel/iTerm2/Kitty-fallback margins when
                        // the cropped cell rectangle shifts or pixel extents
                        // shrink.
                        if (pr.kitty_fallback) |tr| {
                            emitKittyDeleteFallback(tty_writer, tr);
                        }
                        vx.queueRefresh();
                    }
                    pr.crop = crop;
                    pr.pixel_dims = pixel_dims;
                    pr.kitty_fallback = kitty_fallback;
                    pr.payload.clear(io);
                    return &pr.payload;
                },
                .none, .kitty_vaxis, .halfblocks => {
                    self.clearContent(gpa, io, vx, tty_writer);
                    self.content = .{
                        .post_render = .{
                            .crop = crop,
                            .pixel_dims = pixel_dims,
                            .kitty_fallback = kitty_fallback,
                        },
                    };
                    return &self.content.post_render.payload;
                },
            }
        }

        /// Replaces the active `vaxis` Kitty image, deferring deletion of the
        /// previous image ID until `flushPendingKittyFree`.
        pub fn setKittyImage(
            self: *Self,
            gpa: std.mem.Allocator,
            io: std.Io,
            vx: *vaxis.Vaxis,
            tty_writer: *std.Io.Writer,
            new_img: vaxis.Image,
            crop: ImageCellCrop,
            half_res: bool,
            pixel_offset: ?KittyPixelOffset,
        ) void {
            switch (self.content) {
                .kitty_vaxis => |*kv| {
                    // Defer freeing the previous Kitty image until after
                    // `vx.render()` places `new_img` inside Synchronized
                    // Output, preventing a black flash between `a=d` and
                    // `a=p`.
                    if (kv.pending_free_id) |old_id| {
                        vx.freeImage(tty_writer, old_id);
                    }
                    kv.pending_free_id = kv.image.id;
                    kv.image = new_img;
                    kv.crop = crop;
                    kv.half_res = half_res;
                    kv.pixel_offset = pixel_offset;
                },
                .none, .halfblocks, .post_render => {
                    self.clearContent(gpa, io, vx, tty_writer);
                    self.content = .{
                        .kitty_vaxis = .{
                            .image = new_img,
                            .crop = crop,
                            .half_res = half_res,
                            .pixel_offset = pixel_offset,
                        },
                    };
                },
            }
        }
    };
}

/// Strips surrounding `BSU` (`sync_set`) and `ESU` (`sync_reset`) sequences
/// when `bytes` is already wrapped in a single Synchronized Output frame.
fn stripSyncWrapper(bytes: []const u8) []const u8 {
    const sync_set = vaxis.ctlseqs.sync_set;
    const sync_reset = vaxis.ctlseqs.sync_reset;
    if (bytes.len >= sync_set.len + sync_reset.len and
        std.mem.startsWith(u8, bytes, sync_set) and
        std.mem.endsWith(u8, bytes, sync_reset))
    {
        return bytes[sync_set.len .. bytes.len - sync_reset.len];
    }
    return bytes;
}

/// Writes `ui_bytes`, a cursor-positioned raw graphics `payload` (Sixel,
/// iTerm2, or Kitty fallback), and optional modal `post_ui_bytes` inside one
/// atomic Synchronized Output (`BSU`..`ESU`) frame.
pub fn writePostRenderSync(
    tty_writer: *std.Io.Writer,
    ui_bytes: []const u8,
    image_row: u16,
    crop: ImageCellCrop,
    payload: []const u8,
    post_ui_bytes: []const u8,
) !void {
    const sync_set = vaxis.ctlseqs.sync_set;
    const sync_reset = vaxis.ctlseqs.sync_reset;
    const pre_body = stripSyncWrapper(ui_bytes);
    const post_body = stripSyncWrapper(post_ui_bytes);

    // Keep vaxis's UI diff (including any full-screen refresh clear), the raw
    // Sixel/iTerm2/Kitty-fallback payload, and any modal cells drawn on top
    // inside one atomic Synchronized Output frame (BSU..ESU) so terminals
    // never paint a blank intermediate frame or partial Sixel bands.
    var sync_open = false;
    errdefer if (sync_open) {
        tty_writer.writeAll(sync_reset) catch {};
        tty_writer.flush() catch {};
    };

    sync_open = true;
    try tty_writer.writeAll(sync_set);
    if (pre_body.len > 0) {
        try tty_writer.writeAll(pre_body);
    }

    // Save/restore cursor via DECSC/DECRC so raw post-render graphics never
    // desync vaxis's tracked cursor state.
    const row_1based: u32 = @as(u32, image_row) + @as(u32, crop.row_off) + 1;
    const col_1based: u32 = @as(u32, crop.col_off) + 1;
    try tty_writer.print(
        "\x1b7\x1b[{d};{d}H",
        .{ row_1based, col_1based },
    );
    try tty_writer.writeAll(payload);
    try tty_writer.writeAll("\x1b8");
    if (post_body.len > 0) {
        try tty_writer.writeAll(post_body);
    }
    try tty_writer.writeAll(sync_reset);
    sync_open = false;
    try tty_writer.flush();
}

/// Emits a Kitty delete-image (`a=d,d=i,i=1,q=2`) escape sequence for the
/// fallback post-render Kitty path, wrapped in `tmux` passthrough when needed.
pub fn emitKittyDeleteFallback(
    tty_writer: *std.Io.Writer,
    transport: termgfx.TransportMode,
) void {
    const seq = switch (transport) {
        .direct => "\x1b_Ga=d,d=i,i=1,q=2\x1b\\",
        .tmux_passthrough,
        .tmux_unicode_placeholders,
        => "\x1bPtmux;\x1b\x1b_Ga=d,d=i,i=1,q=2\x1b\x1b\\\x1b\\",
    };
    tty_writer.writeAll(seq) catch {};
    tty_writer.flush() catch {};
}

/// Transmits a local Kitty SHM or temp-file transfer through `vaxis`, cleaning
/// up the OS object on error (the terminal unlinks it on success).
fn transmitVaxisKittyTransfer(
    frame_allocator: std.mem.Allocator,
    io: std.Io,
    vx: *vaxis.Vaxis,
    tty_writer: *std.Io.Writer,
    transfer: KittyTransferResult,
    w_u16: u16,
    h_u16: u16,
) !vaxis.Image {
    errdefer transfer.cleanup(io);
    const med: vaxis.Image.TransmitMedium = switch (transfer.kind) {
        .shared_memory => .shared_mem,
        .temp_file => .temp_file,
    };
    const fmt: vaxis.Image.TransmitFormat = switch (transfer.format) {
        .rgba => .rgba,
        .rgb => .rgb,
    };
    return vx.transmitLocalImagePath(
        frame_allocator,
        tty_writer,
        transfer.name(),
        w_u16,
        h_u16,
        med,
        fmt,
    );
}

/// Commits an off-thread `EncodedFrame(Key)` into `pres`, transmitting Kitty
/// payloads through `vx` or installing post-render bytes for the next sync
/// frame.
pub fn commitEncodedFrame(
    comptime Key: type,
    comptime UiKey: type,
    gpa: std.mem.Allocator,
    frame_allocator: std.mem.Allocator,
    io: std.Io,
    vx: *vaxis.Vaxis,
    tty_writer: *std.Io.Writer,
    pres: *PresentationState(Key, UiKey),
    frame: *EncodedFrame(Key),
) !void {
    if (frame.local_kitty_fallback_err) |err| {
        if (!pres.warned_local_kitty_fallback) {
            pres.warned_local_kitty_fallback = true;
            std.log.warn(
                "Local Kitty transfer unavailable ({s}); falling back to " ++
                    "direct",
                .{@errorName(err)},
            );
        }
    }
    switch (frame.payload) {
        .vaxis_kitty_pre_encoded => |k| {
            const img = try vx.transmitPreEncodedImage(
                tty_writer,
                k.b64,
                k.w,
                k.h,
                k.format,
            );
            pres.setKittyImage(
                gpa,
                io,
                vx,
                tty_writer,
                img,
                frame.crop,
                frame.half_res,
                frame.pixel_offset,
            );
        },
        .vaxis_kitty_transfer => |*t| {
            const transfer = t.transfer orelse return;
            // Ownership transfers to `transmitVaxisKittyTransfer` (cleans up
            // on error; terminal unlinks on success) before the call so
            // `frame.deinit` never double-cleans or unlinks `""`.
            t.transfer = null;
            const img = try transmitVaxisKittyTransfer(
                frame_allocator,
                io,
                vx,
                tty_writer,
                transfer,
                t.w,
                t.h,
            );
            pres.setKittyImage(
                gpa,
                io,
                vx,
                tty_writer,
                img,
                frame.crop,
                frame.half_res,
                frame.pixel_offset,
            );
        },
        .post_render => |*pr| {
            const payload = pres.ensurePostRender(
                gpa,
                io,
                vx,
                tty_writer,
                frame.crop,
                pr.display_dims,
                pr.kitty_fallback,
            );
            // Swap buffers so the previous frame's allocation stays attached
            // to `frame` for `FrameEncoder.recycleCompletedFrame` reuse.
            std.mem.swap(std.ArrayList(u8), &payload.bytes, &pr.bytes);
            payload.pending_transfer = pr.pending_transfer;
            pr.pending_transfer = null;
            payload.is_one_shot = pr.is_one_shot;
            payload.dirty = true;
        },
    }
}

test "writePostRenderSync wraps pre-UI, cursor-positioned payload, and modal" {
    const gpa = std.testing.allocator;
    var aw = std.Io.Writer.Allocating.init(gpa);
    defer aw.deinit();

    const pre = vaxis.ctlseqs.sync_set ++ "PRE" ++ vaxis.ctlseqs.sync_reset;
    const post = vaxis.ctlseqs.sync_set ++ "POST" ++ vaxis.ctlseqs.sync_reset;
    const crop: ImageCellCrop = .{
        .col_off = 3,
        .row_off = 2,
        .cols = 4,
        .rows = 4,
        .px = .{ .w = 32, .h = 64 },
    };
    try writePostRenderSync(&aw.writer, pre, 1, crop, "SIXEL", post);

    const expected = vaxis.ctlseqs.sync_set ++
        "PRE" ++
        "\x1b7\x1b[4;4H" ++
        "SIXEL" ++
        "\x1b8" ++
        "POST" ++
        vaxis.ctlseqs.sync_reset;
    try std.testing.expectEqualStrings(expected, aw.written());
}
