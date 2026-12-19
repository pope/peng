//! Off-Thread Terminal Frame Encoder (`peng-tui`)
//!
//! Pure, zero-SDL, zero-GPU background encoder pipeline (`FrameEncoder`) that
//! decouples CPU-heavy terminal protocol encoding (PNG, JPEG via injected
//! `NativeCodecs`, Sixel, Base64, Kitty `t=s`/`t=t`) from the main event/GPU
//! loop with 1-deep latest-wins coalescing and staging buffer reuse.

const canvas = @import("canvas.zig");
const geom = @import("geom");
const quality_mod = @import("quality.zig");
const state = @import("state");
const std = @import("std");
const termgfx = @import("termgfx");
const vaxis = @import("vaxis");

const CompressionMode = termgfx.CompressionMode;
const ImageCellCrop = canvas.ImageCellCrop;
const KittyTransferResult = termgfx.KittyTransferResult;
const NativeCodecs = termgfx.NativeCodecs;
const PositiveDimsU32 = geom.PositiveDimsU32;
const Quality = quality_mod.Quality;
const ResolvedTarget = termgfx.ResolvedTarget;
const ViewportLayout = canvas.ViewportLayout;

/// Sub-cell pixel offset (`X=` / `Y=` in Kitty placement) applied when a
/// sub-rect GPU readback trims leading transparent letterbox padding inside
/// the first cell.
pub const KittyPixelOffset = struct {
    x: u16,
    y: u16,
};

/// Pixel buffer representation stored inside a `CpuReadback` / `EncodeJob`.
pub const ReadbackPayloadFormat = union(enum) {
    rgba,
    rgb24,
    png_filtered: bool,
    sixel_keys,
};

/// Pure CPU pixel view passed to off-thread terminal protocol encoders (zero
/// GPU handle fields). `format` distinguishes raw RGBA32 pixels, GPU-filtered
/// PNG scanlines (`png_filtered`), and GPU-quantized Sixel 15-bit RGB555 keys
/// (`sixel_keys`).
const CpuReadback = struct {
    pixels: []const u8,
    pitch: usize,
    dims: PositiveDimsU32,
    format: ReadbackPayloadFormat = .rgba,
};

/// Delivery lifecycle for a buffered post-render terminal graphics payload.
pub const PostRenderDelivery = union(enum) {
    /// Reusable escape sequence (Sixel, iTerm2, or inline Kitty `t=d`) that
    /// remains buffered for subsequent redraws.
    reusable,
    /// Undelivered one-shot Kitty `t=s`/`t=t` transfer whose SHM/temp backing
    /// must be cleaned up if discarded before TTY emission.
    one_shot_pending: KittyTransferResult,
    /// Consumed one-shot transfer whose bytes were already sent to the TTY
    /// (requiring a fresh encode + transfer on the next redraw).
    one_shot_consumed,
};

/// Owned off-thread encoded terminal graphics payload ready for main-thread
/// transmission or post-render emission.
pub const EncodedPayload = union(enum) {
    vaxis_kitty_pre_encoded: struct {
        b64: std.ArrayList(u8),
        w: u16,
        h: u16,
        format: vaxis.Image.TransmitFormat,
    },
    vaxis_kitty_transfer: struct {
        transfer: ?KittyTransferResult,
        w: u16,
        h: u16,
    },
    post_render: struct {
        bytes: std.ArrayList(u8),
        display_dims: PositiveDimsU32,
        kitty_fallback: ?termgfx.TransportMode,
        delivery: PostRenderDelivery = .reusable,
    },

    /// Releases heap buffers and cleans up any untransferred SHM/temp files.
    pub fn deinit( // ziglint-ignore: Z030
        self: *EncodedPayload,
        gpa: std.mem.Allocator,
        io: std.Io,
    ) void {
        switch (self.*) {
            .vaxis_kitty_pre_encoded => |*k| {
                k.b64.deinit(gpa);
                k.b64 = .empty;
            },
            .vaxis_kitty_transfer => |*t| {
                if (t.transfer) |tr| {
                    tr.cleanup(io);
                    t.transfer = null;
                }
            },
            .post_render => |*pr| {
                switch (pr.delivery) {
                    .one_shot_pending => |tr| tr.cleanup(io),
                    .reusable, .one_shot_consumed => {},
                }
                pr.delivery = .reusable;
                pr.bytes.deinit(gpa);
                pr.bytes = .empty;
            },
        }
    }
};

/// Parameterized off-thread encoding job owning a staging pixel buffer from
/// `FrameEncoder.acquireStagingBuf`.
pub fn EncodeJob(comptime Key: type) type {
    return struct {
        const Self = @This();

        pixels_buf: []u8,
        pixels_len: usize,
        pitch: u32,
        dims: PositiveDimsU32,
        format: ReadbackPayloadFormat = .rgba,
        crop: ImageCellCrop,
        pixel_offset: ?KittyPixelOffset = null,
        layout: ViewportLayout,
        key: Key,
        quality: Quality,
        half_res: bool,
        target: ResolvedTarget,
        compress: CompressionMode,
        vaxis_kitty_direct: bool,
        generation: u64 = 0,
        gpu_pass_ms: f64,

        /// Borrows the job's populated pixel slice as a `CpuReadback`.
        fn readback(self: *const Self) CpuReadback {
            return .{
                .pixels = self.pixels_buf[0..self.pixels_len],
                .pitch = self.pitch,
                .dims = self.dims,
                .format = self.format,
            };
        }

        /// Frees the owned staging pixel buffer using `gpa`.
        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            gpa.free(self.pixels_buf);
            self.pixels_buf = &.{};
            self.pixels_len = 0;
        }
    };
}

/// Completed off-thread encoded frame produced by `FrameEncoder(Key)`.
pub fn EncodedFrame(comptime Key: type) type {
    return struct {
        const Self = @This();

        payload: EncodedPayload,
        crop: ImageCellCrop,
        key: Key,
        quality: Quality,
        half_res: bool,
        pixel_offset: ?KittyPixelOffset = null,
        generation: u64,
        encode_ms: f64,
        gpu_pass_ms: f64,
        local_kitty_fallback_err: ?anyerror = null,

        /// Releases the encoded payload and any associated transfer resources.
        pub fn deinit(self: *Self, gpa: std.mem.Allocator, io: std.Io) void {
            self.payload.deinit(gpa, io);
        }
    };
}

/// Callback invoked from the encoder worker thread when a completed frame is
/// published, waking the main event loop without coupling to `TuiEvent`.
pub const NotifyFn = *const fn (ctx: *anyopaque) void;

/// Dedicated 1-deep latest-wins background encoder pipeline for `peng-tui`.
///
/// Decouples CPU-heavy terminal protocol encoding (PNG, JPEG, Sixel, Base64)
/// from the main event/GPU loop and pipelines encoding of frame `N+1` while
/// `PresentFence` waits for frame `N`'s terminal acknowledgement.
pub fn FrameEncoder(comptime Key: type) type {
    return struct {
        const Self = @This();
        pub const Job = EncodeJob(Key);
        pub const Frame = EncodedFrame(Key);

        gpa: std.mem.Allocator,
        io: std.Io,
        codecs: NativeCodecs = .{},
        on_complete: NotifyFn,
        on_complete_ctx: *anyopaque,
        mutex: std.Io.Mutex = .init,
        cond: std.Io.Condition = .init,
        pending: ?Job = null,
        completed: ?Frame = null,
        in_flight_key: ?Key = null,
        // Two-slot pool allows the main thread to stage frame N+1 while the
        // worker still holds frame N's buffer without alloc/memset churn.
        recycle_bufs: [2]?[]u8 = .{ null, null },
        // Two-slot pool for post-render and `.vaxis_kitty_pre_encoded` base64
        // output payloads so steady-state frames avoid multi-MB mmap churn.
        recycle_out_bufs: [2]std.ArrayList(u8) = .{ .empty, .empty },
        generation: u64 = 0,
        stopping: bool = false,
        worker: ?std.Io.Future(void) = null,

        /// Spawns the background encoder task on `self.io`.
        pub fn start(self: *Self) !void {
            self.worker = try self.io.concurrent(workerMain, .{self});
        }

        /// Stops the background encoder, joins the worker, and frees all
        /// pending, completed, and recycled buffers.
        pub fn deinit(self: *Self) void {
            self.mutex.lockUncancelable(self.io);
            self.stopping = true;
            if (self.pending) |*p| {
                p.deinit(self.gpa);
                self.pending = null;
            }
            if (self.completed) |*c| {
                c.deinit(self.gpa, self.io);
                self.completed = null;
            }
            self.in_flight_key = null;
            self.cond.signal(self.io);
            self.mutex.unlock(self.io);

            if (self.worker) |*w| {
                w.await(self.io);
                self.worker = null;
            }

            // Safe after worker join: release any remaining recycled/completed
            // buffers.
            if (self.completed) |*c| {
                c.deinit(self.gpa, self.io);
                self.completed = null;
            }
            for (&self.recycle_bufs) |*slot| {
                if (slot.*) |buf| {
                    self.gpa.free(buf);
                    slot.* = null;
                }
            }
            for (&self.recycle_out_bufs) |*slot| {
                slot.deinit(self.gpa);
                slot.* = .empty;
            }
        }

        /// Advances the epoch and drops any queued or completed frames so
        /// stale in-flight results are discarded upon completion.
        pub fn invalidate(self: *Self) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.generation +%= 1;
            if (self.pending) |*p| {
                self.recyclePixelsLocked(p.pixels_buf);
                self.pending = null;
            }
            if (self.completed) |*c| {
                self.recycleFrameLocked(c);
                self.completed = null;
            }
            self.in_flight_key = null;
        }

        /// Returns `true` if `key` matches the pending, in-flight, or
        /// completed frame.
        pub fn hasKey(self: *Self, key: Key) bool {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.pending) |p| {
                if (keysEqual(Key, p.key, key)) return true;
            }
            if (self.in_flight_key) |k| {
                if (keysEqual(Key, k, key)) return true;
            }
            if (self.completed) |c| {
                if (keysEqual(Key, c.key, key)) return true;
            }
            return false;
        }

        /// Returns `true` if a completed frame is ready for `takeCompleted`.
        pub fn hasCompleted(self: *Self) bool {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            return self.completed != null;
        }

        /// Returns `true` if any frame is pending, encoding in flight, or
        /// awaiting consumption in `completed`.
        pub fn hasWork(self: *Self) bool {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            return self.pending != null or
                self.in_flight_key != null or
                self.completed != null;
        }

        /// Moves and returns the latest completed frame, if any.
        pub fn takeCompleted(self: *Self) ?Frame {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const frame = self.completed;
            self.completed = null;
            return frame;
        }

        /// Publishes an already-encoded frame directly into `completed`,
        /// advancing the generation and cancelling any older pending or
        /// in-flight worker job so a stale fallback encode cannot overwrite it.
        pub fn publishCompleted(self: *Self, frame_in: Frame) void {
            var frame = frame_in;
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.generation +%= 1;
            if (self.pending) |*p| {
                self.recyclePixelsLocked(p.pixels_buf);
                self.pending = null;
            }
            self.in_flight_key = null;
            frame.generation = self.generation;
            if (self.completed) |*old| {
                self.recycleFrameLocked(old);
            }
            self.completed = frame;
        }

        /// Acquires a staging pixel buffer of at least `min_len` bytes,
        /// reusing a recycled buffer when large enough.
        pub fn acquireStagingBuf(self: *Self, min_len: usize) ![]u8 {
            self.mutex.lockUncancelable(self.io);
            var best_idx: ?usize = null;
            var fallback_idx: ?usize = null;
            for (self.recycle_bufs, 0..) |slot, i| {
                const buf = slot orelse continue;
                if (buf.len >= min_len) {
                    if (best_idx == null or
                        buf.len < self.recycle_bufs[best_idx.?].?.len)
                    {
                        best_idx = i;
                    }
                } else if (fallback_idx == null) {
                    fallback_idx = i;
                }
            }
            const reused: ?[]u8 = if (best_idx) |idx| blk: {
                const buf = self.recycle_bufs[idx].?;
                self.recycle_bufs[idx] = null;
                break :blk buf;
            } else if (fallback_idx) |idx| blk: {
                const buf = self.recycle_bufs[idx].?;
                self.recycle_bufs[idx] = null;
                break :blk buf;
            } else null;
            self.mutex.unlock(self.io);

            if (reused) |buf| {
                if (buf.len >= min_len) return buf;
                self.gpa.free(buf);
            }
            return self.gpa.alloc(u8, min_len);
        }

        /// Enqueues `job_in` as the latest pending job, replacing and
        /// recycling any superseded unstarted job.
        pub fn submit(self: *Self, job_in: Job) void {
            var job = job_in;
            self.mutex.lockUncancelable(self.io);
            job.generation = self.generation;
            if (self.pending) |*old| {
                self.recyclePixelsLocked(old.pixels_buf);
            }
            self.pending = job;
            self.cond.signal(self.io);
            self.mutex.unlock(self.io);
        }

        /// Releases `frame`, recycling any retained `.post_render` or
        /// `.vaxis_kitty_pre_encoded` output buffer capacity back into
        /// `self.recycle_out_bufs` for reuse.
        pub fn recycleCompletedFrame(self: *Self, frame: *Frame) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.recycleFrameLocked(frame);
        }

        fn takeOutputBufLocked(self: *Self) std.ArrayList(u8) {
            var best_idx: ?usize = null;
            for (self.recycle_out_bufs, 0..) |slot, i| {
                if (slot.capacity == 0) continue;
                if (best_idx == null or
                    slot.capacity > self.recycle_out_bufs[best_idx.?].capacity)
                {
                    best_idx = i;
                }
            }
            if (best_idx) |idx| {
                var buf = self.recycle_out_bufs[idx];
                self.recycle_out_bufs[idx] = .empty;
                buf.clearRetainingCapacity();
                return buf;
            }
            return .empty;
        }

        fn recycleOutputBufLocked(self: *Self, buf: *std.ArrayList(u8)) void {
            if (buf.capacity == 0) {
                buf.* = .empty;
                return;
            }
            buf.clearRetainingCapacity();
            for (&self.recycle_out_bufs) |*slot| {
                if (slot.capacity == 0) {
                    slot.* = buf.*;
                    buf.* = .empty;
                    return;
                }
            }
            var min_idx: usize = 0;
            if (self.recycle_out_bufs[1].capacity <
                self.recycle_out_bufs[0].capacity)
            {
                min_idx = 1;
            }
            if (buf.capacity > self.recycle_out_bufs[min_idx].capacity) {
                self.recycle_out_bufs[min_idx].deinit(self.gpa);
                self.recycle_out_bufs[min_idx] = buf.*;
            } else {
                buf.deinit(self.gpa);
            }
            buf.* = .empty;
        }

        fn recycleFrameLocked(self: *Self, frame: *Frame) void {
            switch (frame.payload) {
                .post_render => |*pr| self.recycleOutputBufLocked(&pr.bytes),
                .vaxis_kitty_pre_encoded => |*k| self.recycleOutputBufLocked(
                    &k.b64,
                ),
                .vaxis_kitty_transfer => {},
            }
            frame.deinit(self.gpa, self.io);
        }

        fn recyclePixelsLocked(self: *Self, buf: []u8) void {
            for (&self.recycle_bufs) |*slot| {
                if (slot.* == null) {
                    slot.* = buf;
                    return;
                }
            }
            // Both slots occupied: replace the smallest slot if `buf` is
            // larger, otherwise free `buf`.
            var min_idx: usize = 0;
            if (self.recycle_bufs[1].?.len < self.recycle_bufs[0].?.len) {
                min_idx = 1;
            }
            const existing = self.recycle_bufs[min_idx].?;
            if (buf.len > existing.len) {
                self.gpa.free(existing);
                self.recycle_bufs[min_idx] = buf;
            } else {
                self.gpa.free(buf);
            }
        }

        fn workerMain(self: *Self) void {
            var encode_arena = std.heap.ArenaAllocator.init(self.gpa);
            defer encode_arena.deinit();

            while (true) {
                self.mutex.lockUncancelable(self.io);
                while (self.pending == null and !self.stopping) {
                    self.cond.waitUncancelable(self.io, &self.mutex);
                }
                if (self.stopping) {
                    self.mutex.unlock(self.io);
                    return;
                }
                const job = self.pending.?;
                self.pending = null;
                self.in_flight_key = job.key;
                var out_buf = self.takeOutputBufLocked();
                self.mutex.unlock(self.io);

                _ = encode_arena.reset(.{
                    .retain_with_limit = 8 * 1024 * 1024,
                });
                const encoded_opt: ?Frame = encodeJobOffThread(
                    Key,
                    self.gpa,
                    encode_arena.allocator(),
                    self.io,
                    self.codecs,
                    &job,
                    &out_buf,
                ) catch |err| blk: {
                    std.log.warn("Off-thread frame encode failed: {s}", .{
                        @errorName(err),
                    });
                    break :blk null;
                };

                var should_notify = false;
                self.mutex.lockUncancelable(self.io);
                self.recyclePixelsLocked(job.pixels_buf);
                self.recycleOutputBufLocked(&out_buf);
                if (self.in_flight_key) |k| {
                    if (keysEqual(Key, k, job.key)) self.in_flight_key = null;
                }
                if (encoded_opt) |enc_val| {
                    var enc = enc_val;
                    if (!self.stopping and enc.generation == self.generation) {
                        if (self.completed) |*old| {
                            self.recycleFrameLocked(old);
                        }
                        self.completed = enc;
                        should_notify = true;
                    } else {
                        self.recycleFrameLocked(&enc);
                    }
                }
                self.mutex.unlock(self.io);

                if (should_notify) {
                    self.on_complete(self.on_complete_ctx);
                }
            }
        }
    };
}

/// Encodes one `EncodeJob(Key)` into an `EncodedFrame(Key)` on a worker
/// thread using `codecs` (`libdeflate` PNG backend and optional JPEG encoder).
fn encodeJobOffThread(
    comptime Key: type,
    gpa: std.mem.Allocator,
    encode_alloc: std.mem.Allocator,
    io: std.Io,
    codecs: NativeCodecs,
    job: *const EncodeJob(Key),
    out_buf: *std.ArrayList(u8),
) !EncodedFrame(Key) {
    const enc_start = std.Io.Clock.awake.now(io);
    const readback = job.readback();
    const compressed = job.compress.isCompressed(job.target.is_remote);
    var fallback_err: ?anyerror = null;

    const payload: EncodedPayload = switch (job.target.protocol) {
        .halfblocks => unreachable,
        .kitty => |kitty_cfg| blk: {
            const eff_transfer = termgfx.resolveKittyTransfer(
                kitty_cfg,
                job.target.is_remote,
                job.compress,
            );
            if (job.vaxis_kitty_direct and
                readback.dims.w <= std.math.maxInt(u16) and
                readback.dims.h <= std.math.maxInt(u16))
            {
                const w_u16: u16 = @intCast(readback.dims.w);
                const h_u16: u16 = @intCast(readback.dims.h);
                break :blk switch (eff_transfer) {
                    .direct_rgba => try encodeVaxisKittyRawPayload(
                        encode_alloc,
                        gpa,
                        io,
                        readback,
                        w_u16,
                        h_u16,
                        out_buf,
                    ),
                    .direct => try encodeVaxisKittyPngPayload(
                        gpa,
                        io,
                        codecs,
                        readback,
                        job.quality,
                        compressed,
                        w_u16,
                        h_u16,
                        out_buf,
                    ),
                    .shm, .temp_file => local_blk: {
                        const transfer_fmt: termgfx.KittyTransferFormat =
                            switch (readback.format) {
                                .rgb24 => .rgb,
                                .rgba => .rgba,
                                .png_filtered, .sixel_keys => unreachable,
                            };
                        const method: termgfx.KittyLocalMethod =
                            switch (eff_transfer) {
                                .shm => .shm,
                                .temp_file => .temp_file,
                                .auto, .direct, .direct_rgba => unreachable,
                            };
                        const transfer = try termgfx.writePixelsKitty(
                            io,
                            readback.pixels,
                            readback.pitch,
                            readback.dims,
                            transfer_fmt,
                            method,
                        );
                        break :local_blk .{
                            .vaxis_kitty_transfer = .{
                                .transfer = transfer,
                                .w = w_u16,
                                .h = h_u16,
                            },
                        };
                    },
                    .auto => auto_blk: {
                        if (job.target.is_remote) {
                            break :auto_blk try encodeVaxisKittyPngPayload(
                                gpa,
                                io,
                                codecs,
                                readback,
                                job.quality,
                                compressed,
                                w_u16,
                                h_u16,
                                out_buf,
                            );
                        }
                        const transfer_fmt: termgfx.KittyTransferFormat =
                            switch (readback.format) {
                                .rgb24 => .rgb,
                                .rgba => .rgba,
                                .png_filtered, .sixel_keys => unreachable,
                            };
                        const local_res = termgfx.writePixelsKitty(
                            io,
                            readback.pixels,
                            readback.pitch,
                            readback.dims,
                            transfer_fmt,
                            .auto,
                        );
                        if (local_res) |transfer| {
                            break :auto_blk .{
                                .vaxis_kitty_transfer = .{
                                    .transfer = transfer,
                                    .w = w_u16,
                                    .h = h_u16,
                                },
                            };
                        } else |err| {
                            fallback_err = err;
                            const use_raw = switch (readback.format) {
                                .rgb24 => true,
                                .rgba => switch (job.compress) {
                                    .never => true,
                                    .auto, .always => false,
                                },
                                .png_filtered, .sixel_keys => unreachable,
                            };
                            break :auto_blk if (use_raw)
                                try encodeVaxisKittyRawPayload(
                                    encode_alloc,
                                    gpa,
                                    io,
                                    readback,
                                    w_u16,
                                    h_u16,
                                    out_buf,
                                )
                            else
                                try encodeVaxisKittyPngPayload(
                                    gpa,
                                    io,
                                    codecs,
                                    readback,
                                    job.quality,
                                    compressed,
                                    w_u16,
                                    h_u16,
                                    out_buf,
                                );
                        }
                    },
                };
            }

            const display_dims = if (job.half_res)
                job.crop.px
            else
                readback.dims;
            var aw = std.Io.Writer.Allocating.fromArrayList(gpa, out_buf);
            errdefer aw.deinit();
            var delivery: PostRenderDelivery = .reusable;
            errdefer switch (delivery) {
                .one_shot_pending => |tr| tr.cleanup(io),
                .reusable, .one_shot_consumed => {},
            };

            const opts: termgfx.PreviewOptions = .{
                .transport = job.target.transport,
                .cell_dims = .{
                    .cols = job.crop.cols,
                    .rows = job.crop.rows,
                },
                .cell_px = job.layout.cell_px,
            };
            switch (eff_transfer) {
                .direct => {
                    const png = try encodeReadbackPng(
                        gpa,
                        io,
                        codecs,
                        readback,
                        job.quality,
                        compressed,
                    );
                    defer gpa.free(png);
                    try termgfx.writePreview(&aw.writer, .{
                        .kitty = .{
                            .medium = .{ .direct_png = png },
                            .dims = readback.dims,
                            .image_id = 1,
                        },
                    }, opts);
                },
                .direct_rgba => try writePostRenderKittyRaw(
                    encode_alloc,
                    &aw.writer,
                    readback,
                    opts,
                ),
                .shm, .temp_file => {
                    const method: termgfx.KittyLocalMethod =
                        switch (eff_transfer) {
                            .shm => .shm,
                            .temp_file => .temp_file,
                            .auto, .direct, .direct_rgba => unreachable,
                        };
                    const transfer = try termgfx.writePixelsKitty(
                        io,
                        readback.pixels,
                        readback.pitch,
                        readback.dims,
                        .rgba,
                        method,
                    );
                    delivery = .{ .one_shot_pending = transfer };
                    const medium: termgfx.KittyMedium = switch (transfer.kind) {
                        .shared_memory => .{
                            .shared_memory = transfer.name(),
                        },
                        .temp_file => .{ .temp_file = transfer.name() },
                    };
                    try termgfx.writePreview(&aw.writer, .{
                        .kitty = .{
                            .medium = medium,
                            .dims = readback.dims,
                            .image_id = 1,
                        },
                    }, opts);
                },
                .auto => if (job.target.is_remote) {
                    const png = try encodeReadbackPng(
                        gpa,
                        io,
                        codecs,
                        readback,
                        job.quality,
                        compressed,
                    );
                    defer gpa.free(png);
                    try termgfx.writePreview(&aw.writer, .{
                        .kitty = .{
                            .medium = .{ .direct_png = png },
                            .dims = readback.dims,
                            .image_id = 1,
                        },
                    }, opts);
                } else {
                    try writePostRenderKittyRaw(
                        encode_alloc,
                        &aw.writer,
                        readback,
                        opts,
                    );
                },
            }
            try aw.writer.flush();
            break :blk .{
                .post_render = .{
                    .bytes = aw.toArrayList(),
                    .display_dims = display_dims,
                    .kitty_fallback = job.target.transport,
                    .delivery = delivery,
                },
            };
        },
        .sixel => blk: {
            const est_out = @min(
                @as(usize, 16 * 1024 * 1024),
                @as(usize, readback.dims.w) *|
                    @as(usize, readback.dims.h) *| 2,
            );
            try out_buf.ensureTotalCapacity(gpa, est_out);
            var aw = std.Io.Writer.Allocating.fromArrayList(gpa, out_buf);
            errdefer aw.deinit();
            const sixel_payload: termgfx.SixelPixelsPayload =
                switch (readback.format) {
                    .sixel_keys => blk_sk: {
                        const keys_bytes_u64: u64 =
                            @as(u64, readback.dims.w) *|
                            @as(u64, readback.dims.h) *| 2;
                        const has_hist =
                            keys_bytes_u64 +| termgfx.sixel_hist_byte_len <=
                            readback.pixels.len;
                        const keys_len: usize = @intCast(@min(
                            keys_bytes_u64,
                            @as(u64, readback.pixels.len),
                        ));
                        const hist_opt: ?[]const u8 = if (has_hist)
                            readback.pixels[keys_len..][0..termgfx
                                .sixel_hist_byte_len]
                        else
                            null;
                        const keys_slice = readback.pixels[0..keys_len];
                        break :blk_sk .{
                            .allocator = gpa,
                            .io = io,
                            .source = .{
                                .pre_quantized_keys = .{
                                    .keys_le_bytes = keys_slice,
                                    .hist_le_bytes = hist_opt,
                                    .dims = readback.dims,
                                },
                            },
                        };
                    },
                    .rgba => .{
                        .allocator = gpa,
                        .io = io,
                        .source = .{
                            .rgba = .{
                                .pixels = readback.pixels,
                                .pitch = readback.pitch,
                                .dims = readback.dims,
                            },
                        },
                    },
                    .rgb24, .png_filtered => unreachable,
                };
            try termgfx.writePreview(
                &aw.writer,
                .{ .sixel = sixel_payload },
                .{ .transport = job.target.transport },
            );
            try aw.writer.flush();
            break :blk .{
                .post_render = .{
                    .bytes = aw.toArrayList(),
                    .display_dims = readback.dims,
                    .kitty_fallback = null,
                },
            };
        },
        .iterm2 => blk: {
            const display_dims = if (job.half_res)
                job.crop.px
            else
                readback.dims;
            const use_jpeg = job.compress.isCompressed(job.target.is_remote);
            const img_bytes = try encodeReadbackIterm2(
                gpa,
                io,
                codecs,
                readback,
                job.quality,
                use_jpeg,
            );
            defer gpa.free(img_bytes);
            var aw = std.Io.Writer.Allocating.fromArrayList(gpa, out_buf);
            errdefer aw.deinit();
            try termgfx.writePreview(
                &aw.writer,
                .{
                    .iterm2 = .{
                        .image_bytes = img_bytes,
                        .dims = display_dims,
                    },
                },
                .{ .transport = job.target.transport },
            );
            try aw.writer.flush();
            break :blk .{
                .post_render = .{
                    .bytes = aw.toArrayList(),
                    .display_dims = display_dims,
                    .kitty_fallback = null,
                },
            };
        },
    };

    const enc_end = std.Io.Clock.awake.now(io);
    return .{
        .payload = payload,
        .crop = job.crop,
        .key = job.key,
        .quality = job.quality,
        .half_res = job.half_res,
        .pixel_offset = job.pixel_offset,
        .generation = job.generation,
        .encode_ms = state.durationToMs(enc_start.durationTo(enc_end)),
        .gpu_pass_ms = job.gpu_pass_ms,
        .local_kitty_fallback_err = fallback_err,
    };
}

fn keysEqual(comptime Key: type, a: Key, b: Key) bool {
    if (@typeInfo(Key) == .@"struct" and @hasDecl(Key, "eql")) {
        return a.eql(b);
    }
    return std.meta.eql(a, b);
}

fn encodeReadbackPng(
    gpa: std.mem.Allocator,
    io: std.Io,
    codecs: NativeCodecs,
    readback: CpuReadback,
    quality: Quality,
    compressed: bool,
) ![]u8 {
    const mode: termgfx.FastPngMode = if (compressed)
        .level_1
    else switch (quality) {
        .full => .level_1,
        .interactive => .huffman,
    };
    const source: termgfx.PngSource = switch (readback.format) {
        .png_filtered => |opaque_rgb24| .{
            .pre_filtered = .{
                .scanlines = readback.pixels,
                .dims = readback.dims,
                .opaque_rgb24 = opaque_rgb24,
            },
        },
        .rgba => .{
            .rgba = .{
                .pixels = readback.pixels,
                .pitch = readback.pitch,
                .dims = readback.dims,
            },
        },
        .rgb24, .sixel_keys => unreachable,
    };
    const filter: termgfx.PngFilter = if (compressed) .paeth else .sub;
    return termgfx.encodePngParallelAlloc(
        gpa,
        io,
        source,
        mode,
        filter,
        codecs.png_zlib,
    );
}

fn encodeBase64IntoBuf(
    gpa: std.mem.Allocator,
    io: std.Io,
    out_buf: *std.ArrayList(u8),
    raw: []const u8,
) !std.ArrayList(u8) {
    try out_buf.resize(gpa, termgfx.base64.calcSize(raw.len));
    _ = termgfx.base64.encodeParallel(io, out_buf.items, raw);
    const owned = out_buf.*;
    out_buf.* = .empty;
    return owned;
}

fn encodeVaxisKittyPngPayload(
    gpa: std.mem.Allocator,
    io: std.Io,
    codecs: NativeCodecs,
    readback: CpuReadback,
    quality: Quality,
    compressed: bool,
    w_u16: u16,
    h_u16: u16,
    out_buf: *std.ArrayList(u8),
) !EncodedPayload {
    const png = try encodeReadbackPng(
        gpa,
        io,
        codecs,
        readback,
        quality,
        compressed,
    );
    defer gpa.free(png);
    const b64 = try encodeBase64IntoBuf(gpa, io, out_buf, png);
    return .{
        .vaxis_kitty_pre_encoded = .{
            .b64 = b64,
            .w = w_u16,
            .h = h_u16,
            .format = .png,
        },
    };
}

fn encodeVaxisKittyRawPayload(
    encode_alloc: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    readback: CpuReadback,
    w_u16: u16,
    h_u16: u16,
    out_buf: *std.ArrayList(u8),
) !EncodedPayload {
    if (w_u16 == 0 or h_u16 == 0) return error.InvalidDimensions;
    const h_usize: usize = h_u16;
    switch (readback.format) {
        .rgb24 => {
            const rgb_row_bytes: usize = @as(usize, w_u16) * 3;
            if (readback.pitch < rgb_row_bytes) return error.InvalidPitch;
            const total_bytes = std.math.mul(
                usize,
                rgb_row_bytes,
                h_usize,
            ) catch return error.DimensionsTooLarge;
            const required_bytes: u64 =
                @as(u64, h_usize - 1) *| @as(u64, readback.pitch) +|
                @as(u64, rgb_row_bytes);
            if (required_bytes > readback.pixels.len) {
                return error.BufferTooSmall;
            }
            const b64 = if (readback.pitch == rgb_row_bytes)
                try encodeBase64IntoBuf(
                    gpa,
                    io,
                    out_buf,
                    readback.pixels[0..total_bytes],
                )
            else blk: {
                const packed_rgb = try encode_alloc.alloc(u8, total_bytes);
                defer encode_alloc.free(packed_rgb);
                for (0..h_usize) |row| {
                    const src_start = row * readback.pitch;
                    const dst_start = row * rgb_row_bytes;
                    @memcpy(
                        packed_rgb[dst_start .. dst_start + rgb_row_bytes],
                        readback.pixels[src_start .. src_start + rgb_row_bytes],
                    );
                }
                break :blk try encodeBase64IntoBuf(
                    gpa,
                    io,
                    out_buf,
                    packed_rgb,
                );
            };
            return .{
                .vaxis_kitty_pre_encoded = .{
                    .b64 = b64,
                    .w = w_u16,
                    .h = h_u16,
                    .format = .rgb,
                },
            };
        },
        .rgba => {},
        .png_filtered, .sixel_keys => unreachable,
    }
    const row_bytes: usize = @as(usize, w_u16) * 4;
    if (readback.pitch < row_bytes) return error.InvalidPitch;
    const required_bytes: u64 =
        @as(u64, h_usize - 1) *| @as(u64, readback.pitch) +|
        @as(u64, row_bytes);
    if (required_bytes > readback.pixels.len) return error.BufferTooSmall;

    const is_opaque = termgfx.isRgbaOpaque(
        readback.pixels,
        readback.pitch,
        readback.dims,
    );
    if (is_opaque) {
        const rgb_row_bytes: usize = @as(usize, w_u16) * 3;
        const rgb_bytes = std.math.mul(usize, rgb_row_bytes, h_usize) catch
            return error.DimensionsTooLarge;
        const packed_rgb = try encode_alloc.alloc(u8, rgb_bytes);
        defer encode_alloc.free(packed_rgb);
        const rgb = termgfx.packRgbaToRgb24(
            packed_rgb,
            readback.pixels,
            readback.pitch,
            readback.dims,
        );
        const b64 = try encodeBase64IntoBuf(gpa, io, out_buf, rgb);
        return .{
            .vaxis_kitty_pre_encoded = .{
                .b64 = b64,
                .w = w_u16,
                .h = h_u16,
                .format = .rgb,
            },
        };
    }

    const total_bytes = std.math.mul(usize, row_bytes, h_usize) catch
        return error.DimensionsTooLarge;
    const b64 = if (readback.pitch == row_bytes)
        try encodeBase64IntoBuf(
            gpa,
            io,
            out_buf,
            readback.pixels[0..total_bytes],
        )
    else blk: {
        const packed_rgba = try encode_alloc.alloc(u8, total_bytes);
        defer encode_alloc.free(packed_rgba);
        for (0..h_usize) |row| {
            const src_start = row * readback.pitch;
            const dst_start = row * row_bytes;
            @memcpy(
                packed_rgba[dst_start .. dst_start + row_bytes],
                readback.pixels[src_start .. src_start + row_bytes],
            );
        }
        break :blk try encodeBase64IntoBuf(gpa, io, out_buf, packed_rgba);
    };
    return .{
        .vaxis_kitty_pre_encoded = .{
            .b64 = b64,
            .w = w_u16,
            .h = h_u16,
            .format = .rgba,
        },
    };
}

fn encodeReadbackIterm2(
    gpa: std.mem.Allocator,
    io: std.Io,
    codecs: NativeCodecs,
    readback: CpuReadback,
    quality: Quality,
    use_jpeg: bool,
) ![]u8 {
    const mode: termgfx.FastPngMode = if (use_jpeg)
        .level_1
    else switch (quality) {
        .full => .level_1,
        .interactive => .huffman,
    };
    switch (readback.format) {
        .png_filtered => |opaque_rgb24| return termgfx
            .encodeFilteredPngParallelAlloc(
            gpa,
            io,
            readback.pixels,
            readback.dims,
            opaque_rgb24,
            mode,
            codecs.png_zlib,
        ),
        .rgba => {},
        .rgb24, .sixel_keys => unreachable,
    }
    const is_opaque = termgfx.isRgbaOpaque(
        readback.pixels,
        readback.pitch,
        readback.dims,
    );
    if (use_jpeg and is_opaque) {
        if (codecs.encode_jpeg) |encode_jpeg| {
            const jpeg_quality: u8 = switch (quality) {
                .full => 85,
                .interactive => 70,
            };
            if (try encode_jpeg(gpa, .{
                .pixels = readback.pixels,
                .pitch = readback.pitch,
                .dims = readback.dims,
            }, jpeg_quality)) |jpeg| {
                return jpeg;
            }
        }
    }
    const filter: termgfx.PngFilter = if (use_jpeg) .paeth else .sub;
    return termgfx.encodeFastPngParallelAlloc(
        gpa,
        io,
        readback.pixels,
        readback.pitch,
        readback.dims,
        is_opaque,
        mode,
        filter,
        codecs.png_zlib,
    );
}

fn writePostRenderKittyRaw(
    frame_allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    readback: CpuReadback,
    opts: termgfx.PreviewOptions,
) !void {
    switch (readback.format) {
        .rgb24 => {
            try termgfx.writePreview(writer, .{
                .kitty = .{
                    .medium = .{
                        .direct_rgb = .{
                            .rgb_pixels = readback.pixels,
                            .pitch = readback.pitch,
                        },
                    },
                    .dims = readback.dims,
                    .image_id = 1,
                },
            }, opts);
            return;
        },
        .rgba => {},
        .png_filtered, .sixel_keys => unreachable,
    }
    if (termgfx.isRgbaOpaque(readback.pixels, readback.pitch, readback.dims)) {
        const w: usize = @intCast(readback.dims.w);
        const h: usize = @intCast(readback.dims.h);
        const rgb_row = w * 3;
        const rgb_buf = try frame_allocator.alloc(u8, rgb_row * h);
        defer frame_allocator.free(rgb_buf);
        const rgb = termgfx.packRgbaToRgb24(
            rgb_buf,
            readback.pixels,
            readback.pitch,
            readback.dims,
        );
        try termgfx.writePreview(writer, .{
            .kitty = .{
                .medium = .{
                    .direct_rgb = .{
                        .rgb_pixels = rgb,
                        .pitch = rgb_row,
                    },
                },
                .dims = readback.dims,
                .image_id = 1,
            },
        }, opts);
    } else {
        try termgfx.writePreview(writer, .{
            .kitty = .{
                .medium = .{
                    .direct_rgba = .{
                        .rgba_pixels = readback.pixels,
                        .pitch = readback.pitch,
                    },
                },
                .dims = readback.dims,
                .image_id = 1,
            },
        }, opts);
    }
}

test "FrameEncoder encodes Kitty direct PNG, notifies, and recycles staging" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const NotifyState = struct {
        const Self = @This();
        io: std.Io,
        mutex: std.Io.Mutex = .init,
        cond: std.Io.Condition = .init,
        count: usize = 0,

        fn onComplete(ctx: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.mutex.lockUncancelable(self.io);
            self.count += 1;
            self.cond.signal(self.io);
            self.mutex.unlock(self.io);
        }

        fn waitForCount(self: *Self, target: usize) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            while (self.count < target) {
                self.cond.waitUncancelable(self.io, &self.mutex);
            }
        }
    };

    var notify: NotifyState = .{ .io = io };
    const TestEncoder = FrameEncoder(u64);
    var enc: TestEncoder = .{
        .gpa = gpa,
        .io = io,
        .on_complete = NotifyState.onComplete,
        .on_complete_ctx = @ptrCast(&notify),
    };
    try enc.start();
    defer enc.deinit();

    const w: u32 = 4;
    const h: u32 = 4;
    const pitch: u32 = w * 4;
    const buf = try enc.acquireStagingBuf(@as(usize, pitch) * h);
    const staging_ptr = buf.ptr;
    @memset(buf, 0xFF);

    const crop: ImageCellCrop = .{
        .col_off = 0,
        .row_off = 0,
        .cols = 1,
        .rows = 1,
        .px = .{ .w = w, .h = h },
    };
    const layout: ViewportLayout = .{
        .cols = 10,
        .rows = 10,
        .image_row = 0,
        .image_cols = 10,
        .image_rows = 9,
        .infobar_row = 9,
        .cell_px = .{ .w = 8, .h = 16 },
        .image_px = .{ .w = 80, .h = 144 },
    };
    enc.submit(.{
        .pixels_buf = buf,
        .pixels_len = @as(usize, pitch) * h,
        .pitch = pitch,
        .dims = .{ .w = w, .h = h },
        .crop = crop,
        .layout = layout,
        .key = 42,
        .quality = .full,
        .half_res = false,
        .target = .{
            .protocol = .{ .kitty = .{ .transfer = .direct } },
            .transport = .direct,
            .is_remote = true,
        },
        .compress = .auto,
        .vaxis_kitty_direct = true,
        .gpu_pass_ms = 0.5,
    });

    notify.waitForCount(1);
    try std.testing.expect(enc.hasCompleted());
    try std.testing.expect(enc.hasKey(42));

    const b64_ptr = blk: {
        var frame = enc.takeCompleted().?;
        errdefer frame.deinit(gpa, io);
        try std.testing.expectEqual(@as(u64, 42), frame.key);
        switch (frame.payload) {
            .vaxis_kitty_pre_encoded => |k| {
                try std.testing.expectEqual(@as(u16, 4), k.w);
                try std.testing.expectEqual(@as(u16, 4), k.h);
                try std.testing.expectEqual(
                    vaxis.Image.TransmitFormat.png,
                    k.format,
                );
                try std.testing.expect(k.b64.items.len > 0);
                const dec_len =
                    try std.base64.standard.Decoder.calcSizeForSlice(
                        k.b64.items,
                    );
                const png = try gpa.alloc(u8, dec_len);
                defer gpa.free(png);
                try std.base64.standard.Decoder.decode(png, k.b64.items);
                try std.testing.expectEqualStrings(
                    "\x89PNG\r\n\x1a\n",
                    png[0..8],
                );
            },
            .vaxis_kitty_transfer, .post_render => {
                return error.UnexpectedPayload;
            },
        }
        const ptr = frame.payload.vaxis_kitty_pre_encoded.b64.items.ptr;
        enc.recycleCompletedFrame(&frame);
        break :blk ptr;
    };

    // Recycling a .vaxis_kitty_pre_encoded frame returns its b64 buffer to the
    // output pool for reuse.
    enc.mutex.lockUncancelable(io);
    var reused = enc.takeOutputBufLocked();
    enc.mutex.unlock(io);
    defer reused.deinit(gpa);
    try std.testing.expectEqual(b64_ptr, reused.items.ptr);

    // Staging buffer was recycled and can be reacquired without reallocating.
    const buf2 = try enc.acquireStagingBuf(@as(usize, pitch) * h);
    try std.testing.expectEqual(staging_ptr, buf2.ptr);
    gpa.free(buf2);

    // Two-slot pool retains two distinct buffers across back-to-back recycles.
    const a = try gpa.alloc(u8, 64);
    const b = try gpa.alloc(u8, 128);
    enc.mutex.lockUncancelable(io);
    enc.recyclePixelsLocked(a);
    enc.recyclePixelsLocked(b);
    enc.mutex.unlock(io);
    const r1 = try enc.acquireStagingBuf(64);
    const r2 = try enc.acquireStagingBuf(64);
    try std.testing.expectEqual(@as(usize, 64), r1.len);
    try std.testing.expectEqual(@as(usize, 128), r2.len);
    gpa.free(r1);
    gpa.free(r2);
}

test "encodeJobOffThread handles RGB24 direct_rgba and temp_file transfers" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const w: u32 = 3;
    const h: u32 = 2;
    const pitch: u32 = 12; // 3 * 3 = 9 bytes + 3 padding bytes per row
    const rgb_padded = [_]u8{
        1,  2,  3,  4,  5,  6,  7,  8,  9,  99, 99, 99,
        10, 11, 12, 13, 14, 15, 16, 17, 18, 88, 88, 88,
    };
    const expected_rgb = [_]u8{
        1,  2,  3,  4,  5,  6,  7,  8,  9,
        10, 11, 12, 13, 14, 15, 16, 17, 18,
    };
    const crop: ImageCellCrop = .{
        .col_off = 0,
        .row_off = 0,
        .cols = 1,
        .rows = 1,
        .px = .{ .w = w, .h = h },
    };
    const layout: ViewportLayout = .{
        .cols = 10,
        .rows = 10,
        .image_row = 0,
        .image_cols = 10,
        .image_rows = 9,
        .infobar_row = 9,
        .cell_px = .{ .w = 8, .h = 16 },
        .image_px = .{ .w = 80, .h = 144 },
    };

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    // 1. Strided RGB24 -> vaxis direct_rgba (.rgb base64 payload)
    const buf = try gpa.dupe(u8, &rgb_padded);
    defer gpa.free(buf);
    const direct_job: EncodeJob(u64) = .{
        .pixels_buf = buf,
        .pixels_len = buf.len,
        .pitch = pitch,
        .dims = .{ .w = w, .h = h },
        .format = .rgb24,
        .crop = crop,
        .layout = layout,
        .key = 1,
        .quality = .full,
        .half_res = false,
        .target = .{
            .protocol = .{ .kitty = .{ .transfer = .direct_rgba } },
            .transport = .direct,
            .is_remote = false,
        },
        .compress = .never,
        .vaxis_kitty_direct = true,
        .gpu_pass_ms = 0.1,
    };
    var out_buf: std.ArrayList(u8) = .empty;
    defer out_buf.deinit(gpa);
    var direct_frame = try encodeJobOffThread(
        u64,
        gpa,
        arena.allocator(),
        io,
        .{},
        &direct_job,
        &out_buf,
    );
    defer direct_frame.deinit(gpa, io);
    switch (direct_frame.payload) {
        .vaxis_kitty_pre_encoded => |k| {
            try std.testing.expectEqual(
                vaxis.Image.TransmitFormat.rgb,
                k.format,
            );
            var decoded: [expected_rgb.len]u8 = undefined;
            try std.base64.standard.Decoder.decode(&decoded, k.b64.items);
            try std.testing.expectEqualSlices(u8, &expected_rgb, &decoded);
        },
        .vaxis_kitty_transfer, .post_render => {
            return error.UnexpectedPayload;
        },
    }

    // 2. Strided RGB24 -> vaxis temp_file (.rgb transfer)
    const tmp_job: EncodeJob(u64) = .{
        .pixels_buf = buf,
        .pixels_len = buf.len,
        .pitch = pitch,
        .dims = .{ .w = w, .h = h },
        .format = .rgb24,
        .crop = crop,
        .layout = layout,
        .key = 2,
        .quality = .full,
        .half_res = false,
        .target = .{
            .protocol = .{ .kitty = .{ .transfer = .temp_file } },
            .transport = .direct,
            .is_remote = false,
        },
        .compress = .never,
        .vaxis_kitty_direct = true,
        .gpu_pass_ms = 0.1,
    };
    var tmp_frame = try encodeJobOffThread(
        u64,
        gpa,
        arena.allocator(),
        io,
        .{},
        &tmp_job,
        &out_buf,
    );
    defer tmp_frame.deinit(gpa, io);
    switch (tmp_frame.payload) {
        .vaxis_kitty_transfer => |t| {
            const tr = t.transfer orelse return error.MissingTransfer;
            try std.testing.expectEqual(
                termgfx.KittyTransferFormat.rgb,
                tr.format,
            );
        },
        .vaxis_kitty_pre_encoded, .post_render => {
            return error.UnexpectedPayload;
        },
    }
}

test "encodeJobOffThread covers Sixel, iTerm2 JPEG/PNG, and post-render Kitty" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const w: u32 = 4;
    const h: u32 = 6;
    const pitch: u32 = w * 4;
    var rgba_opaque: [@as(usize, pitch) * h]u8 = @splat(0xFF);
    rgba_opaque[0] = 0xE0;
    rgba_opaque[1] = 0x20;
    rgba_opaque[2] = 0x10;
    var rgba_alpha = rgba_opaque;
    rgba_alpha[3] = 0x80;

    const crop: ImageCellCrop = .{
        .col_off = 0,
        .row_off = 0,
        .cols = 2,
        .rows = 1,
        .px = .{ .w = w, .h = h },
    };
    const layout: ViewportLayout = .{
        .cols = 10,
        .rows = 10,
        .image_row = 0,
        .image_cols = 10,
        .image_rows = 9,
        .infobar_row = 9,
        .cell_px = .{ .w = 8, .h = 16 },
        .image_px = .{ .w = 80, .h = 144 },
    };

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var out_buf: std.ArrayList(u8) = .empty;
    defer out_buf.deinit(gpa);

    // 1. Sixel RGBA -> post_render DCS sequence
    const sixel_job: EncodeJob(u64) = .{
        .pixels_buf = &rgba_opaque,
        .pixels_len = rgba_opaque.len,
        .pitch = pitch,
        .dims = .{ .w = w, .h = h },
        .crop = crop,
        .layout = layout,
        .key = 10,
        .quality = .full,
        .half_res = false,
        .target = .{
            .protocol = .sixel,
            .transport = .direct,
            .is_remote = false,
        },
        .compress = .auto,
        .vaxis_kitty_direct = false,
        .gpu_pass_ms = 0.2,
    };
    var sixel_frame = try encodeJobOffThread(
        u64,
        gpa,
        arena.allocator(),
        io,
        .{},
        &sixel_job,
        &out_buf,
    );
    defer sixel_frame.deinit(gpa, io);
    switch (sixel_frame.payload) {
        .post_render => |pr| {
            try std.testing.expect(pr.kitty_fallback == null);
            try std.testing.expect(std.mem.startsWith(
                u8,
                pr.bytes.items,
                "\x1bP0;1;0q\"1;1;4;6",
            ));
            try std.testing.expect(std.mem.endsWith(
                u8,
                pr.bytes.items,
                "\x1b\\",
            ));
            switch (pr.delivery) {
                .reusable => {},
                .one_shot_pending, .one_shot_consumed => {
                    return error.TestUnexpectedResult;
                },
            }
        },
        .vaxis_kitty_pre_encoded, .vaxis_kitty_transfer => {
            return error.UnexpectedPayload;
        },
    }

    // 2. iTerm2 with spy JPEG codec: opaque compressed uses JPEG (q=85 full,
    // q=70 interactive), while translucent pixels fall back to PNG.
    const JpegSpy = struct {
        var calls: usize = 0;
        var last_quality: u8 = 0;
        fn encode(
            alloc: std.mem.Allocator,
            _: termgfx.RgbaView,
            quality: u8,
        ) anyerror!?[]u8 {
            calls += 1;
            last_quality = quality;
            return try alloc.dupe(u8, "\xFF\xD8\xFF\xE0FAKEJPG");
        }
    };
    JpegSpy.calls = 0;
    JpegSpy.last_quality = 0;
    const spy_codecs: NativeCodecs = .{ .encode_jpeg = JpegSpy.encode };

    var iterm_job = sixel_job;
    iterm_job.target = .{
        .protocol = .iterm2,
        .transport = .direct,
        .is_remote = true,
    };
    iterm_job.quality = .interactive;
    var iterm_jpg = try encodeJobOffThread(
        u64,
        gpa,
        arena.allocator(),
        io,
        spy_codecs,
        &iterm_job,
        &out_buf,
    );
    defer iterm_jpg.deinit(gpa, io);
    try std.testing.expectEqual(@as(usize, 1), JpegSpy.calls);
    try std.testing.expectEqual(@as(u8, 70), JpegSpy.last_quality);
    switch (iterm_jpg.payload) {
        .post_render => |pr| {
            try std.testing.expect(std.mem.startsWith(
                u8,
                pr.bytes.items,
                "\x1b]1337;File=",
            ));
            try std.testing.expect(std.mem.endsWith(
                u8,
                pr.bytes.items,
                "\x07",
            ));
        },
        .vaxis_kitty_pre_encoded, .vaxis_kitty_transfer => {
            return error.UnexpectedPayload;
        },
    }

    // Translucent RGBA bypasses JPEG spy and encodes PNG
    iterm_job.pixels_buf = &rgba_alpha;
    iterm_job.quality = .full;
    var iterm_png = try encodeJobOffThread(
        u64,
        gpa,
        arena.allocator(),
        io,
        spy_codecs,
        &iterm_job,
        &out_buf,
    );
    defer iterm_png.deinit(gpa, io);
    try std.testing.expectEqual(@as(usize, 1), JpegSpy.calls);
    switch (iterm_png.payload) {
        .post_render => |pr| {
            const colon = std.mem.findScalar(u8, pr.bytes.items, ':') orelse
                return error.TestUnexpectedResult;
            const b64_slice =
                pr.bytes.items[colon + 1 .. pr.bytes.items.len - 1];
            const dec_len = try std.base64.standard.Decoder.calcSizeForSlice(
                b64_slice,
            );
            const raw = try gpa.alloc(u8, dec_len);
            defer gpa.free(raw);
            try std.base64.standard.Decoder.decode(raw, b64_slice);
            try std.testing.expectEqualStrings("\x89PNG\r\n\x1a\n", raw[0..8]);
        },
        .vaxis_kitty_pre_encoded, .vaxis_kitty_transfer => {
            return error.UnexpectedPayload;
        },
    }

    // 3. Post-render Kitty (vaxis_kitty_direct = false): direct_rgba opaque
    // packs RGB24 (f=24), translucent sends RGBA32 (f=32), and temp_file
    // tracks .one_shot_pending and unlinks on deinit.
    var kitty_pr_job = sixel_job;
    kitty_pr_job.target = .{
        .protocol = .{ .kitty = .{ .transfer = .direct_rgba } },
        .transport = .direct,
        .is_remote = false,
    };
    var k_rgb = try encodeJobOffThread(
        u64,
        gpa,
        arena.allocator(),
        io,
        .{},
        &kitty_pr_job,
        &out_buf,
    );
    defer k_rgb.deinit(gpa, io);
    switch (k_rgb.payload) {
        .post_render => |pr| {
            try std.testing.expectEqual(
                @as(?termgfx.TransportMode, .direct),
                pr.kitty_fallback,
            );
            try std.testing.expect(
                std.mem.find(u8, pr.bytes.items, "f=24") != null,
            );
        },
        .vaxis_kitty_pre_encoded, .vaxis_kitty_transfer => {
            return error.UnexpectedPayload;
        },
    }

    kitty_pr_job.pixels_buf = &rgba_alpha;
    var k_rgba = try encodeJobOffThread(
        u64,
        gpa,
        arena.allocator(),
        io,
        .{},
        &kitty_pr_job,
        &out_buf,
    );
    defer k_rgba.deinit(gpa, io);
    switch (k_rgba.payload) {
        .post_render => |pr| {
            try std.testing.expect(
                std.mem.find(u8, pr.bytes.items, "f=32") != null,
            );
        },
        .vaxis_kitty_pre_encoded, .vaxis_kitty_transfer => {
            return error.UnexpectedPayload;
        },
    }

    // Post-render Kitty temp_file creates real file and cleans it up on deinit.
    kitty_pr_job.pixels_buf = &rgba_opaque;
    kitty_pr_job.target.protocol = .{ .kitty = .{ .transfer = .temp_file } };
    var tmp_path_buf: [termgfx.max_kitty_path_len]u8 = undefined;
    var tmp_path_len: usize = 0;
    {
        var k_tmp = try encodeJobOffThread(
            u64,
            gpa,
            arena.allocator(),
            io,
            .{},
            &kitty_pr_job,
            &out_buf,
        );
        defer k_tmp.deinit(gpa, io);
        switch (k_tmp.payload) {
            .post_render => |pr| switch (pr.delivery) {
                .one_shot_pending => |tr| {
                    const name = tr.name();
                    try std.testing.expect(name.len > 0);
                    @memcpy(tmp_path_buf[0..name.len], name);
                    tmp_path_len = name.len;
                    const f = try std.Io.Dir.openFileAbsolute(io, name, .{});
                    f.close(io);
                },
                .reusable, .one_shot_consumed => {
                    return error.TestUnexpectedResult;
                },
            },
            .vaxis_kitty_pre_encoded, .vaxis_kitty_transfer => {
                return error.UnexpectedPayload;
            },
        }
    }
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.openFileAbsolute(io, tmp_path_buf[0..tmp_path_len], .{}),
    );
}

test "FrameEncoder invalidate, publishCompleted, coalescing, and pools" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const DummyNotify = struct {
        fn onComplete(_: *anyopaque) void {}
    };
    var dummy_ctx: u8 = 0;
    const TestEncoder = FrameEncoder(u64);
    var enc: TestEncoder = .{
        .gpa = gpa,
        .io = io,
        .on_complete = DummyNotify.onComplete,
        .on_complete_ctx = @ptrCast(&dummy_ctx),
    };
    defer enc.deinit();

    const crop: ImageCellCrop = .{
        .col_off = 0,
        .row_off = 0,
        .cols = 1,
        .rows = 1,
        .px = .{ .w = 2, .h = 2 },
    };
    const layout: ViewportLayout = .{
        .cols = 10,
        .rows = 10,
        .image_row = 0,
        .image_cols = 10,
        .image_rows = 9,
        .infobar_row = 9,
        .cell_px = .{ .w = 8, .h = 16 },
        .image_px = .{ .w = 80, .h = 144 },
    };

    // 1. Coalescing: submitting job 2 before worker starts replaces job 1
    // and recycles job 1's staging buffer without leaks.
    const buf1 = try enc.acquireStagingBuf(16);
    const buf1_ptr = buf1.ptr;
    const base_job: EncodeJob(u64) = .{
        .pixels_buf = buf1,
        .pixels_len = 16,
        .pitch = 8,
        .dims = .{ .w = 2, .h = 2 },
        .crop = crop,
        .layout = layout,
        .key = 1,
        .quality = .full,
        .half_res = false,
        .target = .{
            .protocol = .sixel,
            .transport = .direct,
            .is_remote = false,
        },
        .compress = .auto,
        .vaxis_kitty_direct = false,
        .gpu_pass_ms = 0.1,
    };
    enc.submit(base_job);
    try std.testing.expect(enc.hasWork());
    try std.testing.expect(enc.hasKey(1));

    var job2 = base_job;
    job2.pixels_buf = try enc.acquireStagingBuf(16);
    job2.key = 2;
    enc.submit(job2);
    try std.testing.expect(!enc.hasKey(1));
    try std.testing.expect(enc.hasKey(2));
    // Job 1's buffer was returned to the staging pool.
    {
        const reclaimed = try enc.acquireStagingBuf(16);
        defer gpa.free(reclaimed);
        try std.testing.expectEqual(buf1_ptr, reclaimed.ptr);
    }

    // 2. publishCompleted advances generation, drops pending job, and installs
    // completed frame.
    const gen_before = enc.generation;
    var out1: std.ArrayList(u8) = .empty;
    try out1.appendSlice(gpa, "FRAME1");
    enc.publishCompleted(.{
        .payload = .{
            .post_render = .{
                .bytes = out1,
                .display_dims = .{ .w = 2, .h = 2 },
                .kitty_fallback = null,
            },
        },
        .crop = crop,
        .key = 99,
        .quality = .full,
        .half_res = false,
        .generation = 0,
        .encode_ms = 0.1,
        .gpu_pass_ms = 0.1,
    });
    try std.testing.expectEqual(gen_before + 1, enc.generation);
    try std.testing.expect(!enc.hasKey(2));
    try std.testing.expect(enc.hasKey(99));
    try std.testing.expect(enc.hasCompleted());

    // 3. invalidate drops completed frame, advances generation, clears work.
    enc.invalidate();
    try std.testing.expectEqual(gen_before + 2, enc.generation);
    try std.testing.expect(!enc.hasCompleted());
    try std.testing.expect(!enc.hasWork());
    try std.testing.expect(!enc.hasKey(99));

    // 4. Pool eviction retains the two largest buffers and frees smaller ones.
    // Clear existing pool first via deinit + re-init semantics.
    enc.deinit();
    enc = .{
        .gpa = gpa,
        .io = io,
        .on_complete = DummyNotify.onComplete,
        .on_complete_ctx = @ptrCast(&dummy_ctx),
    };
    {
        const p64 = try gpa.alloc(u8, 64);
        errdefer gpa.free(p64);
        const p128 = try gpa.alloc(u8, 128);
        errdefer gpa.free(p128);
        const p256 = try gpa.alloc(u8, 256);
        errdefer gpa.free(p256);
        const p32 = try gpa.alloc(u8, 32);

        enc.mutex.lockUncancelable(io);
        defer enc.mutex.unlock(io);
        enc.recyclePixelsLocked(p64);
        enc.recyclePixelsLocked(p128);
        enc.recyclePixelsLocked(p256); // evicts p64
        enc.recyclePixelsLocked(p32); // smaller than 128 -> freed immediately
    }

    const g1 = try enc.acquireStagingBuf(64); // picks smallest >= 64 -> 128
    defer gpa.free(g1);
    const g2 = try enc.acquireStagingBuf(64); // picks remaining -> 256
    defer gpa.free(g2);
    try std.testing.expectEqual(@as(usize, 128), g1.len);
    try std.testing.expectEqual(@as(usize, 256), g2.len);

    // Output pool retains the two largest capacities and hands out largest.
    var t1: std.ArrayList(u8) = .empty;
    defer t1.deinit(gpa);
    var t2: std.ArrayList(u8) = .empty;
    defer t2.deinit(gpa);
    {
        var o32: std.ArrayList(u8) = try .initCapacity(gpa, 32);
        errdefer o32.deinit(gpa);
        var o128: std.ArrayList(u8) = try .initCapacity(gpa, 128);
        errdefer o128.deinit(gpa);
        var o512: std.ArrayList(u8) = try .initCapacity(gpa, 512);
        errdefer o512.deinit(gpa);
        var o16: std.ArrayList(u8) = try .initCapacity(gpa, 16);

        enc.mutex.lockUncancelable(io);
        defer enc.mutex.unlock(io);
        enc.recycleOutputBufLocked(&o32);
        enc.recycleOutputBufLocked(&o128);
        enc.recycleOutputBufLocked(&o512); // evicts o32
        enc.recycleOutputBufLocked(&o16); // freed immediately
        t1 = enc.takeOutputBufLocked();
        t2 = enc.takeOutputBufLocked();
    }
    try std.testing.expect(t1.capacity >= 512);
    try std.testing.expect(t2.capacity >= 128);
}

test "encodeVaxisKittyRawPayload packs opaque/translucent and guards bounds" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var out_buf: std.ArrayList(u8) = .empty;
    defer out_buf.deinit(gpa);

    // Translucent 2x2 RGBA with padded pitch (12 bytes per row, 4 pad bytes)
    const rgba_padded = [_]u8{
        1, 2, 3, 255, 4,  5,  6,  128, 99, 99, 99, 99,
        7, 8, 9, 64,  10, 11, 12, 255, 88, 88, 88, 88,
    };
    const expected_rgba = [_]u8{
        1, 2, 3, 255, 4,  5,  6,  128,
        7, 8, 9, 64,  10, 11, 12, 255,
    };
    var payload = try encodeVaxisKittyRawPayload(
        gpa,
        gpa,
        io,
        .{
            .pixels = &rgba_padded,
            .pitch = 12,
            .dims = .{ .w = 2, .h = 2 },
            .format = .rgba,
        },
        2,
        2,
        &out_buf,
    );
    defer payload.deinit(gpa, io);
    switch (payload) {
        .vaxis_kitty_pre_encoded => |k| {
            try std.testing.expectEqual(
                vaxis.Image.TransmitFormat.rgba,
                k.format,
            );
            var dec: [expected_rgba.len]u8 = undefined;
            try std.base64.standard.Decoder.decode(&dec, k.b64.items);
            try std.testing.expectEqualSlices(u8, &expected_rgba, &dec);
        },
        .vaxis_kitty_transfer, .post_render => {
            return error.UnexpectedPayload;
        },
    }

    // Error bounds: zero dims, short pitch, truncated buffer
    try std.testing.expectError(
        error.InvalidDimensions,
        encodeVaxisKittyRawPayload(
            gpa,
            gpa,
            io,
            .{
                .pixels = &rgba_padded,
                .pitch = 12,
                .dims = .{ .w = 2, .h = 2 },
            },
            0,
            2,
            &out_buf,
        ),
    );
    try std.testing.expectError(
        error.InvalidPitch,
        encodeVaxisKittyRawPayload(
            gpa,
            gpa,
            io,
            .{
                .pixels = &rgba_padded,
                .pitch = 4,
                .dims = .{ .w = 2, .h = 2 },
            },
            2,
            2,
            &out_buf,
        ),
    );
    try std.testing.expectError(
        error.BufferTooSmall,
        encodeVaxisKittyRawPayload(
            gpa,
            gpa,
            io,
            .{
                .pixels = rgba_padded[0..10],
                .pitch = 12,
                .dims = .{ .w = 2, .h = 2 },
            },
            2,
            2,
            &out_buf,
        ),
    );
}
