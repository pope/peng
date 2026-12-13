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

/// Retained pre-blitted Unicode half-block cell grid used to paint `vaxis`
/// UI frames in O(cols * rows) without retaining raw RGBA32 pixels or
/// re-running pixel box-averaging.
pub const CachedHalfblocks = struct {
    cells: std.ArrayList(vaxis.Cell) = .empty,
    crop: ImageCellCrop = .{
        .col_off = 0,
        .row_off = 0,
        .cols = 1,
        .rows = 1,
        .px = .{ .w = 1, .h = 1 },
    },

    /// Releases the retained cell grid buffer.
    pub fn deinit(self: *CachedHalfblocks, gpa: std.mem.Allocator) void {
        self.cells.deinit(gpa);
    }

    /// Quantizes `rgba` into `crop.cols x crop.rows` Unicode half-block cells,
    /// replacing the retained cell grid.
    pub fn update(
        self: *CachedHalfblocks,
        gpa: std.mem.Allocator,
        rgba: RgbaView,
        crop: ImageCellCrop,
    ) !void {
        const total = @as(usize, crop.cols) * @as(usize, crop.rows);
        try self.cells.resize(gpa, total);
        self.crop = crop;
        if (!canvas.blitHalfblocksToCells(
            self.cells.items,
            crop.cols,
            crop.rows,
            rgba.pixels,
            rgba.pitch,
            rgba.dims,
        )) {
            self.cells.clearRetainingCapacity();
        }
    }

    /// Copies the cached half-block cells into `win`, clamped to `win` bounds.
    pub fn blitToWindow(self: *const CachedHalfblocks, win: vaxis.Window) void {
        const cols: usize = self.crop.cols;
        const rows: usize = self.crop.rows;
        if (cols == 0 or rows == 0 or self.cells.items.len < cols * rows) {
            return;
        }
        const draw_cols: u16 = @min(win.width, self.crop.cols);
        const draw_rows: u16 = @min(win.height, self.crop.rows);
        var r: u16 = 0;
        while (r < draw_rows) : (r += 1) {
            const row_base = @as(usize, r) * cols;
            var c: u16 = 0;
            while (c < draw_cols) : (c += 1) {
                win.writeCell(c, r, self.cells.items[row_base + c]);
            }
        }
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

/// High reserved Kitty image ID for in-place `a=T` replacement so it never
/// collides with `vaxis.Vaxis.next_img_id` (which starts at `1`) or the
/// post-render fallback ID (`1`).
const kitty_reuse_image_id: u32 = 0x7fff_fffe;

/// Active in-place Kitty image state (`i=kitty_reuse_image_id,p=1`) updated
/// atomically via `a=T` without `vaxis` image-ID churn or full-grid redraws.
pub const KittyReuseState = struct {
    crop: ImageCellCrop,
    half_res: bool = false,
    pixel_offset: ?KittyPixelOffset = null,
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
    kitty_reuse: KittyReuseState,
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
                .none, .kitty_reuse, .halfblocks, .post_render => {},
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
                .kitty_reuse => emitKittyReuseDelete(tty_writer),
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
                .kitty_vaxis, .kitty_reuse, .halfblocks, .post_render => true,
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
                .kitty_reuse => |kr| .{ .other = kr.crop },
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
                .none, .kitty_vaxis, .kitty_reuse, .halfblocks => {},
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
                .none, .kitty_vaxis, .kitty_reuse, .post_render => {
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
                .none, .kitty_vaxis, .kitty_reuse, .halfblocks => {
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
                .none, .kitty_reuse, .halfblocks, .post_render => {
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

        /// Records an active in-place Kitty (`i=kitty_reuse_image_id,p=1`)
        /// placement, clearing any non-reuse presentation state first.
        pub fn setKittyReuse(
            self: *Self,
            gpa: std.mem.Allocator,
            io: std.Io,
            vx: *vaxis.Vaxis,
            tty_writer: *std.Io.Writer,
            crop: ImageCellCrop,
            half_res: bool,
            pixel_offset: ?KittyPixelOffset,
        ) void {
            switch (self.content) {
                .kitty_reuse => |*kr| {
                    kr.crop = crop;
                    kr.half_res = half_res;
                    kr.pixel_offset = pixel_offset;
                },
                .none, .kitty_vaxis, .halfblocks, .post_render => {
                    self.clearContent(gpa, io, vx, tty_writer);
                    self.content = .{
                        .kitty_reuse = .{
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

/// Emits optional `ui_bytes` followed by a single atomic in-place Kitty
/// Graphics Protocol `a=T` (when `transfer_opt` is non-null) or `a=p`
/// re-placement (`i=kitty_reuse_image_id,p=1,z=-1073741825,C=1,q=2`) inside
/// Synchronized Output (`BSU`..`ESU`), cleaning up the OS transfer object on
/// failure.
pub fn writeKittyReuseSync(
    io: std.Io,
    tty_writer: *std.Io.Writer,
    ui_bytes: []const u8,
    image_row: u16,
    crop: ImageCellCrop,
    half_res: bool,
    pixel_offset: ?KittyPixelOffset,
    transfer_opt: ?KittyTransferResult,
) !void {
    errdefer if (transfer_opt) |tr| tr.cleanup(io);
    const row_1based: u32 = @as(u32, image_row) + @as(u32, crop.row_off) + 1;
    const col_1based: u32 = @as(u32, crop.col_off) + 1;

    // Validate and encode transfer metadata before opening Synchronized Output
    // so validation errors never flush a partial `BSU..ESU` block to the TTY.
    var b64_buf: [512]u8 = undefined;
    var b64_slice: []const u8 = "";
    var fmt_num: u8 = 0;
    var medium_ch: u8 = 0;
    if (transfer_opt) |transfer| {
        const name = transfer.name();
        if (name.len == 0) return error.EmptyPayload;
        if (std.base64.standard.Encoder.calcSize(name.len) > b64_buf.len) {
            return error.PathTooLong;
        }
        b64_slice = std.base64.standard.Encoder.encode(&b64_buf, name);
        fmt_num = switch (transfer.format) {
            .rgb => 24,
            .rgba => 32,
        };
        medium_ch = switch (transfer.kind) {
            .shared_memory => 's',
            .temp_file => 't',
        };
    }

    var opt_buf: [64]u8 = undefined;
    var opt_len: usize = 0;
    if (pixel_offset) |off| {
        if (off.x > 0) {
            const s = std.mem.print(
                opt_buf[opt_len..],
                ",X={d}",
                .{off.x},
            ) catch unreachable;
            opt_len += s.len;
        }
        if (off.y > 0) {
            const s = std.mem.print(
                opt_buf[opt_len..],
                ",Y={d}",
                .{off.y},
            ) catch unreachable;
            opt_len += s.len;
        }
    }
    if (half_res) {
        const s = std.mem.print(
            opt_buf[opt_len..],
            ",c={d},r={d}",
            .{ crop.cols, crop.rows },
        ) catch unreachable;
        opt_len += s.len;
    }

    const sync_set = vaxis.ctlseqs.sync_set;
    const sync_reset = vaxis.ctlseqs.sync_reset;
    const ui_body = stripSyncWrapper(ui_bytes);
    var sync_open = false;
    errdefer if (sync_open) {
        tty_writer.writeAll(sync_reset) catch {};
        tty_writer.flush() catch {};
    };
    sync_open = true;
    try tty_writer.writeAll(sync_set);
    if (ui_body.len > 0) {
        try tty_writer.writeAll(ui_body);
    }
    if (transfer_opt) |transfer| {
        try tty_writer.print(
            "\x1b7\x1b[{d};{d}H\x1b_Ga=T,f={d},s={d},v={d}," ++
                "i={d},p=1,z=-1073741825,C=1{s},t={c},q=2;{s}\x1b\\\x1b8",
            .{
                row_1based,
                col_1based,
                fmt_num,
                transfer.dims.w,
                transfer.dims.h,
                kitty_reuse_image_id,
                opt_buf[0..opt_len],
                medium_ch,
                b64_slice,
            },
        );
    } else {
        try tty_writer.print(
            "\x1b7\x1b[{d};{d}H\x1b_Ga=p," ++
                "i={d},p=1,z=-1073741825,C=1{s},q=2\x1b\\\x1b8",
            .{
                row_1based,
                col_1based,
                kitty_reuse_image_id,
                opt_buf[0..opt_len],
            },
        );
    }
    try tty_writer.writeAll(sync_reset);
    sync_open = false;
    try tty_writer.flush();
}

/// Deletes both the placement and stored pixel data (`d=I`) for the reserved
/// in-place Kitty image ID so nothing leaks in terminal memory on clear/exit.
fn emitKittyReuseDelete(tty_writer: *std.Io.Writer) void {
    tty_writer.print(
        "\x1b_Ga=d,d=I,i={d},q=2\x1b\\",
        .{kitty_reuse_image_id},
    ) catch {};
    tty_writer.flush() catch {};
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
                k.b64.items,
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

test "writeKittyReuseSync fuses UI bytes with a=T transmit and a=p re-place" {
    const gpa = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const crop: ImageCellCrop = .{
        .col_off = 2,
        .row_off = 1,
        .cols = 10,
        .rows = 5,
        .px = .{ .w = 100, .h = 100 },
    };

    var tr: KittyTransferResult = .{
        .kind = .shared_memory,
        .format = .rgb,
        .dims = .{ .w = 40, .h = 20 },
    };
    const shm_name = "/peng-1";
    @memcpy(tr.name_buf[0..shm_name.len], shm_name);
    tr.name_len = shm_name.len;

    // Image-only a=T with half_res + pixel_offset.
    var aw1 = std.Io.Writer.Allocating.init(gpa);
    defer aw1.deinit();
    try writeKittyReuseSync(
        io,
        &aw1.writer,
        "",
        1,
        crop,
        true,
        .{ .x = 3, .y = 4 },
        tr,
    );
    const exp1 = vaxis.ctlseqs.sync_set ++
        "\x1b7\x1b[3;3H\x1b_Ga=T,f=24,s=40,v=20," ++
        "i=2147483646,p=1,z=-1073741825,C=1,X=3,Y=4,c=10,r=5,t=s,q=2;" ++
        "L3BlbmctMQ==\x1b\\\x1b8" ++
        vaxis.ctlseqs.sync_reset;
    try std.testing.expectEqualStrings(exp1, aw1.written());

    // UI-only fused a=p strips nested BSU..ESU from ui_bytes.
    var aw2 = std.Io.Writer.Allocating.init(gpa);
    defer aw2.deinit();
    const ui = vaxis.ctlseqs.sync_set ++ "UI" ++ vaxis.ctlseqs.sync_reset;
    try writeKittyReuseSync(io, &aw2.writer, ui, 0, crop, false, null, null);
    const exp2 = vaxis.ctlseqs.sync_set ++
        "UI" ++
        "\x1b7\x1b[2;3H\x1b_Ga=p,i=2147483646,p=1,z=-1073741825,C=1,q=2" ++
        "\x1b\\\x1b8" ++
        vaxis.ctlseqs.sync_reset;
    try std.testing.expectEqualStrings(exp2, aw2.written());

    // Empty transfer name fails before emitting any BSU/UI bytes.
    var empty_tr: KittyTransferResult = .{
        .kind = .shared_memory,
        .format = .rgb,
        .dims = .{ .w = 40, .h = 20 },
    };
    empty_tr.name_len = 0;
    var aw3 = std.Io.Writer.Allocating.init(gpa);
    defer aw3.deinit();
    try std.testing.expectError(
        error.EmptyPayload,
        writeKittyReuseSync(
            io,
            &aw3.writer,
            ui,
            0,
            crop,
            false,
            null,
            empty_tr,
        ),
    );
    try std.testing.expectEqual(@as(usize, 0), aw3.written().len);
}

test "CachedHalfblocks caches cells, blits clamped, and clears on invalid" {
    const gpa = std.testing.allocator;
    var hb: CachedHalfblocks = .{};
    defer hb.deinit(gpa);

    const pixels = [_]u8{
        // Row 0: red, green
        255, 0, 0,   255, 0,   255, 0,   255,
        // Row 1: blue, white
        0,   0, 255, 255, 255, 255, 255, 255,
    };
    const crop: ImageCellCrop = .{
        .col_off = 0,
        .row_off = 0,
        .cols = 2,
        .rows = 1,
        .px = .{ .w = 2, .h = 2 },
    };
    try hb.update(gpa, .{
        .pixels = &pixels,
        .pitch = 8,
        .dims = .{ .w = 2, .h = 2 },
    }, crop);
    try std.testing.expectEqual(@as(usize, 2), hb.cells.items.len);

    var screen = try vaxis.Screen.init(gpa, .{
        .cols = 1,
        .rows = 1,
        .x_pixel = 10,
        .y_pixel = 20,
    });
    defer screen.deinit(gpa);
    const win: vaxis.Window = .{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = 1,
        .height = 1,
        .screen = &screen,
    };
    hb.blitToWindow(win);
    const cell = screen.readCell(0, 0).?;
    try std.testing.expectEqual(
        vaxis.Color{ .rgb = .{ 255, 0, 0 } },
        cell.style.fg,
    );
    try std.testing.expectEqual(
        vaxis.Color{ .rgb = .{ 0, 0, 255 } },
        cell.style.bg,
    );

    // Invalid source buffer clears cached cells instead of exposing undefined.
    try hb.update(gpa, .{
        .pixels = &.{},
        .pitch = 8,
        .dims = .{ .w = 2, .h = 2 },
    }, crop);
    try std.testing.expectEqual(@as(usize, 0), hb.cells.items.len);
}
