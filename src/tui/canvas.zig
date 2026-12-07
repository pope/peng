//! Terminal Viewport Layout & Halfblocks Window Blitter
//!
//! Pure, zero-SDL layout math mapping `vaxis.Winsize` and `InfobarPosition` to
//! image/infobar cell rectangles and pixel dimensions, plus a cell-level
//! Unicode half-block (`▀`) blitter targeting `vaxis.Window`.

const geom = @import("geom");
const std = @import("std");
const termgfx = @import("termgfx");
const vaxis = @import("vaxis");

const CellPixelSize = termgfx.CellPixelSize;
const FRect = geom.FRect;
const PositiveDimsU32 = geom.PositiveDimsU32;

const upper_half_block = "\xe2\x96\x80";
const lower_half_block = "\xe2\x96\x84";

/// Placement of the 1-row status bar inside the terminal viewport.
pub const InfobarPosition = enum {
    bottom,
    top,
    none,

    /// Cycles infobar placement (`bottom` -> `top` -> `none` -> `bottom`).
    pub fn next(self: InfobarPosition) InfobarPosition {
        return switch (self) {
            .bottom => .top,
            .top => .none,
            .none => .bottom,
        };
    }
};

/// Cell-aligned sub-rectangle of `ViewportLayout`'s image area, used to crop
/// offscreen GPU readbacks and terminal graphics transfers to the visible
/// image bounds (excluding empty letterbox margins).
pub const ImageCellCrop = struct {
    col_off: u16,
    row_off: u16,
    cols: u16,
    rows: u16,
    px: PositiveDimsU32,

    /// Pixel X offset of `col_off` within the full image viewport.
    pub fn pxOffsetX(self: ImageCellCrop, cell_px: CellPixelSize) f32 {
        return @floatFromInt(@as(u32, self.col_off) * @as(u32, cell_px.w));
    }

    /// Pixel Y offset of `row_off` within the full image viewport.
    pub fn pxOffsetY(self: ImageCellCrop, cell_px: CellPixelSize) f32 {
        return @floatFromInt(@as(u32, self.row_off) * @as(u32, cell_px.h));
    }

    /// Returns the child `vaxis.Window` inside `image_win` corresponding to
    /// this cropped cell rectangle.
    pub fn subWindow(
        self: ImageCellCrop,
        image_win: vaxis.Window,
    ) vaxis.Window {
        return image_win.child(.{
            .x_off = self.col_off,
            .y_off = self.row_off,
            .width = self.cols,
            .height = self.rows,
        });
    }

    /// Returns the pixel-space axis-aligned bounding box of a centered quad
    /// (`base_w` x `base_h` before rotation) rotated by `rotation_deg` and
    /// translated by `(pan_x, pan_y)` around `(center_x, center_y)`.
    pub fn rotatedAabb(
        center_x: f32,
        center_y: f32,
        base_w: f32,
        base_h: f32,
        rotation_deg: f32,
        pan_x: f32,
        pan_y: f32,
    ) FRect {
        const rad = rotation_deg * (std.math.pi / 180.0);
        const cos_abs = @abs(@cos(rad));
        const sin_abs = @abs(@sin(rad));
        const aabb_w = base_w * cos_abs + base_h * sin_abs;
        const aabb_h = base_w * sin_abs + base_h * cos_abs;
        const cx = center_x + pan_x;
        const cy = center_y + pan_y;
        return .{
            .x = cx - aabb_w * 0.5,
            .y = cy - aabb_h * 0.5,
            .w = aabb_w,
            .h = aabb_h,
        };
    }

    /// Pixel sub-rectangle inside a `render_crop`-sized offscreen texture for
    /// GPU-side readback trimming, paired with its adjusted placement `crop`
    /// and sub-cell top-left pixel offsets (`x_off < cell_px.w`,
    /// `y_off < cell_px.h`).
    pub const ReadbackSubRect = struct {
        x: u32,
        y: u32,
        dims: PositiveDimsU32,
        crop: ImageCellCrop,
        x_off: u32 = 0,
        y_off: u32 = 0,

        /// Trims `dims.w` down symmetrically by `0..3` pixels to a multiple of
        /// 4 (`dims.w >= 4`) so packed RGB24 (`f=24`) scanlines stay 4-byte
        /// aligned without pulling in transparent letterbox pixels outside the
        /// original sub-rectangle.
        pub fn alignWidthDown4(
            self: ReadbackSubRect,
            render_crop: ImageCellCrop,
            cell_px: CellPixelSize,
        ) ReadbackSubRect {
            if (cell_px.w == 0 or self.dims.w < 4) return self;
            const rem: u32 = self.dims.w & 3;
            if (rem == 0) return self;

            const trim_left: u32 = rem >> 1;
            const x0 = std.math.add(u32, self.x, trim_left) catch return self;
            const aligned_w: u32 = self.dims.w - rem;
            const dx_cells = x0 / cell_px.w;
            if (dx_cells >= render_crop.cols) return self;
            const rem_x = x0 % cell_px.w;
            const dx_u16: u16 = @intCast(dx_cells);
            const max_cols: u16 = render_crop.cols - dx_u16;
            const end_x = std.math.add(u32, rem_x, aligned_w) catch return self;
            const span_cols = @max(
                @as(u32, 1),
                @divCeil(end_x, cell_px.w),
            );
            const cols: u16 = @intCast(@min(span_cols, @as(u32, max_cols)));
            const px_w = std.math.mul(u32, @as(u32, cols), cell_px.w) catch
                return self;

            var out = self;
            out.x = x0;
            out.dims.w = aligned_w;
            out.crop.col_off = render_crop.col_off +| dx_u16;
            out.crop.cols = cols;
            out.crop.px.w = px_w;
            out.x_off = rem_x;
            return out;
        }
    };

    /// Computes the checked cell-aligned pixel sub-rectangle of `present_crop`
    /// inside a `render_crop`-sized offscreen texture. Returns `null` if
    /// `present_crop` does not fit cleanly inside `render_crop` or if any
    /// arithmetic overflows.
    pub fn cellAlignedSubRect(
        render_crop: ImageCellCrop,
        present_crop: ImageCellCrop,
        cell_px: CellPixelSize,
    ) ?ReadbackSubRect {
        if (cell_px.w == 0 or cell_px.h == 0) return null;
        if (present_crop.col_off < render_crop.col_off or
            present_crop.row_off < render_crop.row_off)
        {
            return null;
        }
        if (present_crop.px.w == 0 or present_crop.px.h == 0) return null;

        const dcol: u32 = present_crop.col_off - render_crop.col_off;
        const drow: u32 = present_crop.row_off - render_crop.row_off;
        const dx_px = std.math.mul(u32, dcol, cell_px.w) catch return null;
        const dy_px = std.math.mul(u32, drow, cell_px.h) catch return null;
        const end_x = std.math.add(u32, dx_px, present_crop.px.w) catch
            return null;
        const end_y = std.math.add(u32, dy_px, present_crop.px.h) catch
            return null;
        if (end_x > render_crop.px.w or end_y > render_crop.px.h) return null;

        return .{
            .x = dx_px,
            .y = dy_px,
            .dims = present_crop.px,
            .crop = present_crop,
        };
    }

    /// Computes the exact pixel sub-rectangle of `visible_rect` (in
    /// full-viewport pixel space) inside a `render_crop`-sized offscreen
    /// texture, together with the adjusted cell anchor `crop` and sub-cell
    /// top-left pixel offsets (`x_off`, `y_off`). Returns `null` when
    /// `visible_rect` is invalid/empty or falls outside `render_crop`.
    pub fn visiblePixelSubRect(
        render_crop: ImageCellCrop,
        visible_rect: FRect,
        cell_px: CellPixelSize,
    ) ?ReadbackSubRect {
        if (cell_px.w == 0 or cell_px.h == 0) return null;
        if (!std.math.isFinite(visible_rect.x) or
            !std.math.isFinite(visible_rect.y) or
            !std.math.isFinite(visible_rect.w) or
            !std.math.isFinite(visible_rect.h) or
            visible_rect.w <= 0.0 or visible_rect.h <= 0.0)
        {
            return null;
        }
        const origin_x: f64 = @floatFromInt(@as(u64, render_crop.col_off) *
            @as(u64, cell_px.w));
        const origin_y: f64 = @floatFromInt(@as(u64, render_crop.row_off) *
            @as(u64, cell_px.h));
        const max_w_f: f64 = @floatFromInt(render_crop.px.w);
        const max_h_f: f64 = @floatFromInt(render_crop.px.h);
        const vx: f64 = visible_rect.x;
        const vy: f64 = visible_rect.y;
        const vw: f64 = visible_rect.w;
        const vh: f64 = visible_rect.h;

        const rel_x0 = std.math.clamp(vx - origin_x, 0.0, max_w_f);
        const rel_x1 = std.math.clamp(vx + vw - origin_x, 0.0, max_w_f);
        const rel_y0 = std.math.clamp(vy - origin_y, 0.0, max_h_f);
        const rel_y1 = std.math.clamp(vy + vh - origin_y, 0.0, max_h_f);

        const x0: u32 = @intFromFloat(@ceil(rel_x0));
        const x1: u32 = @intFromFloat(@floor(rel_x1));
        const y0: u32 = @intFromFloat(@ceil(rel_y0));
        const y1: u32 = @intFromFloat(@floor(rel_y1));
        if (x1 <= x0 or y1 <= y0) return null;
        if (x1 > render_crop.px.w or y1 > render_crop.px.h) return null;

        const trim_w: u32 = x1 - x0;
        const trim_h: u32 = y1 - y0;
        const dx_cells = x0 / cell_px.w;
        const dy_cells = y0 / cell_px.h;
        if (dx_cells >= render_crop.cols or dy_cells >= render_crop.rows) {
            return null;
        }
        const rem_x = x0 % cell_px.w;
        const rem_y = y0 % cell_px.h;
        const dx_u16: u16 = @intCast(dx_cells);
        const dy_u16: u16 = @intCast(dy_cells);
        const max_cols: u16 = render_crop.cols - dx_u16;
        const max_rows: u16 = render_crop.rows - dy_u16;
        const span_cols = @max(
            @as(u32, 1),
            @divCeil(rem_x + trim_w, cell_px.w),
        );
        const span_rows = @max(
            @as(u32, 1),
            @divCeil(rem_y + trim_h, cell_px.h),
        );
        const cols: u16 = @intCast(@min(span_cols, @as(u32, max_cols)));
        const rows: u16 = @intCast(@min(span_rows, @as(u32, max_rows)));

        const px_w = std.math.mul(u32, @as(u32, cols), cell_px.w) catch
            return null;
        const px_h = std.math.mul(u32, @as(u32, rows), cell_px.h) catch
            return null;

        return .{
            .x = x0,
            .y = y0,
            .dims = .{ .w = trim_w, .h = trim_h },
            .crop = .{
                .col_off = render_crop.col_off +| dx_u16,
                .row_off = render_crop.row_off +| dy_u16,
                .cols = cols,
                .rows = rows,
                .px = .{ .w = px_w, .h = px_h },
            },
            .x_off = rem_x,
            .y_off = rem_y,
        };
    }

    /// Returns `true` when two crops have identical cell and pixel bounds.
    pub fn eql(a: ImageCellCrop, b: ImageCellCrop) bool {
        return std.meta.eql(a, b);
    }

    /// Returns `true` when `rect` (in full-viewport pixel space) completely
    /// covers this cell crop's pixel rectangle with no letterbox margin.
    pub fn isCoveredBy(
        self: ImageCellCrop,
        rect: FRect,
        cell_px: CellPixelSize,
    ) bool {
        if (!std.math.isFinite(rect.x) or !std.math.isFinite(rect.y) or
            !std.math.isFinite(rect.w) or !std.math.isFinite(rect.h) or
            rect.w <= 0.0 or rect.h <= 0.0)
        {
            return false;
        }
        const x0 = self.pxOffsetX(cell_px);
        const y0 = self.pxOffsetY(cell_px);
        const x1 = x0 + @as(f32, @floatFromInt(self.px.w));
        const y1 = y0 + @as(f32, @floatFromInt(self.px.h));
        return rect.x <= x0 and
            rect.y <= y0 and
            rect.x + rect.w >= x1 and
            rect.y + rect.h >= y1;
    }
};

/// Computed terminal cell layout and pixel dimensions for one frame.
pub const ViewportLayout = struct {
    cols: u16,
    rows: u16,
    image_row: u16,
    image_cols: u16,
    image_rows: u16,
    infobar_row: ?u16,
    cell_px: CellPixelSize,
    image_px: PositiveDimsU32,

    /// Computes image and infobar cell geometry plus pixel render dimensions
    /// from terminal `winsize` and `infobar` placement. Falls back to
    /// `termgfx.default_cell_px` when the terminal does not report pixel size.
    pub fn compute(
        winsize: vaxis.Winsize,
        infobar: InfobarPosition,
    ) ViewportLayout {
        const cols: u16 = @max(winsize.cols, 1);
        const rows: u16 = @max(winsize.rows, 1);

        const cell_px: CellPixelSize = if (winsize.cols > 0 and
            winsize.rows > 0 and
            winsize.x_pixel >= winsize.cols and
            winsize.y_pixel >= winsize.rows)
            .{
                .w = winsize.x_pixel / winsize.cols,
                .h = winsize.y_pixel / winsize.rows,
            }
        else
            termgfx.default_cell_px;

        const Band = struct {
            image_row: u16,
            image_rows: u16,
            infobar_row: ?u16,
        };
        const band: Band = if (rows <= 1)
            .{
                .image_row = 0,
                .image_rows = rows,
                .infobar_row = null,
            }
        else switch (infobar) {
            .bottom => .{
                .image_row = 0,
                .image_rows = rows - 1,
                .infobar_row = rows - 1,
            },
            .top => .{
                .image_row = 1,
                .image_rows = rows - 1,
                .infobar_row = 0,
            },
            .none => .{
                .image_row = 0,
                .image_rows = rows,
                .infobar_row = null,
            },
        };

        const px_w: u32 = @max(
            @as(u32, 1),
            @as(u32, cols) * @as(u32, cell_px.w),
        );
        const px_h: u32 = @max(
            @as(u32, 1),
            @as(u32, band.image_rows) * @as(u32, cell_px.h),
        );

        return .{
            .cols = cols,
            .rows = rows,
            .image_row = band.image_row,
            .image_cols = cols,
            .image_rows = band.image_rows,
            .infobar_row = band.infobar_row,
            .cell_px = cell_px,
            .image_px = .{ .w = px_w, .h = px_h },
        };
    }

    /// Returns the uncropped cell rectangle covering the entire image viewport.
    pub fn fullCrop(self: ViewportLayout) ImageCellCrop {
        return .{
            .col_off = 0,
            .row_off = 0,
            .cols = self.image_cols,
            .rows = self.image_rows,
            .px = self.image_px,
        };
    }

    /// Snaps a pixel-space rectangle `rect` (in `[0, image_px]`) outward to
    /// the terminal cell grid, clamped to `[0, image_cols] x [0, image_rows]`.
    /// Falls back to `fullCrop()` when `rect` is non-finite or non-positive.
    pub fn cropForRect(self: ViewportLayout, rect: FRect) ImageCellCrop {
        if (!std.math.isFinite(rect.x) or !std.math.isFinite(rect.y) or
            !std.math.isFinite(rect.w) or !std.math.isFinite(rect.h) or
            rect.w <= 0.0 or rect.h <= 0.0)
        {
            return self.fullCrop();
        }
        const max_px_w: f32 = @floatFromInt(self.image_px.w);
        const max_px_h: f32 = @floatFromInt(self.image_px.h);
        const min_x = std.math.clamp(rect.x, 0.0, max_px_w);
        const max_x = std.math.clamp(rect.x + rect.w, 0.0, max_px_w);
        const min_y = std.math.clamp(rect.y, 0.0, max_px_h);
        const max_y = std.math.clamp(rect.y + rect.h, 0.0, max_px_h);
        if (max_x <= min_x or max_y <= min_y) {
            return self.fullCrop();
        }

        const cw: f32 = @floatFromInt(@max(self.cell_px.w, 1));
        const ch: f32 = @floatFromInt(@max(self.cell_px.h, 1));
        const max_cols_f: f32 = @floatFromInt(self.image_cols);
        const max_rows_f: f32 = @floatFromInt(self.image_rows);

        const col_start_f = std.math.clamp(
            @floor(min_x / cw),
            0.0,
            max_cols_f,
        );
        const col_end_f = std.math.clamp(
            @ceil(max_x / cw),
            0.0,
            max_cols_f,
        );
        const row_start_f = std.math.clamp(
            @floor(min_y / ch),
            0.0,
            max_rows_f,
        );
        const row_end_f = std.math.clamp(
            @ceil(max_y / ch),
            0.0,
            max_rows_f,
        );

        const col_off: u16 = @min(
            self.image_cols -| 1,
            @as(u16, @intFromFloat(col_start_f)),
        );
        const col_end: u16 = @min(
            self.image_cols,
            @max(col_off + 1, @as(u16, @intFromFloat(col_end_f))),
        );
        const row_off: u16 = @min(
            self.image_rows -| 1,
            @as(u16, @intFromFloat(row_start_f)),
        );
        const row_end: u16 = @min(
            self.image_rows,
            @max(row_off + 1, @as(u16, @intFromFloat(row_end_f))),
        );

        const cols = col_end - col_off;
        const rows = row_end - row_off;
        return .{
            .col_off = col_off,
            .row_off = row_off,
            .cols = cols,
            .rows = rows,
            .px = .{
                .w = @max(
                    @as(u32, 1),
                    @as(u32, cols) * @as(u32, self.cell_px.w),
                ),
                .h = @max(
                    @as(u32, 1),
                    @as(u32, rows) * @as(u32, self.cell_px.h),
                ),
            },
        };
    }

    /// Returns a child `vaxis.Window` covering only the image viewport area.
    pub fn imageWindow(self: ViewportLayout, root: vaxis.Window) vaxis.Window {
        return root.child(.{
            .x_off = 0,
            .y_off = self.image_row,
            .width = self.image_cols,
            .height = self.image_rows,
        });
    }

    /// Returns a 1-row child `vaxis.Window` for the infobar, or `null` when
    /// hidden or when the terminal is only 1 row tall.
    pub fn infobarWindow(
        self: ViewportLayout,
        root: vaxis.Window,
    ) ?vaxis.Window {
        const row = self.infobar_row orelse return null;
        return root.child(.{
            .x_off = 0,
            .y_off = row,
            .width = self.cols,
            .height = 1,
        });
    }
};

fn toVaxisColor(color: termgfx.HalfblockColor) vaxis.Color {
    return switch (color) {
        .default => .default,
        .rgb => |c| .{ .rgb = .{ c.r, c.g, c.b } },
    };
}

/// Blits an RGBA8888 image (`rgba_pixels`, `pitch`, `dims`) into `win` using
/// Unicode upper half-blocks (`▀`) backed by `termgfx`'s SIMD box sampler so
/// `vaxis` diffs dirty cells and composites modals cleanly on top of the image.
pub fn blitHalfblocksToWindow(
    win: vaxis.Window,
    rgba_pixels: []const u8,
    pitch: usize,
    dims: PositiveDimsU32,
) void {
    if (win.width == 0 or win.height == 0 or dims.w == 0 or dims.h == 0) {
        return;
    }
    const min_row_bytes = std.math.mul(usize, @as(usize, dims.w), 4) catch
        return;
    if (pitch < min_row_bytes) return;
    const last_row_off = std.math.mul(
        usize,
        @as(usize, dims.h - 1),
        pitch,
    ) catch return;
    const required_bytes = std.math.add(
        usize,
        last_row_off,
        min_row_bytes,
    ) catch return;
    if (rgba_pixels.len < required_bytes) return;

    const cols: u32 = win.width;
    const rows: u32 = win.height;
    const half_rows: u32 = rows * 2;

    var r: u16 = 0;
    while (r < win.height) : (r += 1) {
        const top_idx: u32 = @as(u32, r) * 2;
        const bot_idx: u32 = top_idx + 1;

        var c: u16 = 0;
        while (c < win.width) : (c += 1) {
            const top_raw = termgfx.sampleHalfblockBox(
                rgba_pixels,
                pitch,
                dims,
                c,
                cols,
                top_idx,
                half_rows,
            );
            const bot_raw = termgfx.sampleHalfblockBox(
                rgba_pixels,
                pitch,
                dims,
                c,
                cols,
                bot_idx,
                half_rows,
            );
            const top = toVaxisColor(top_raw);
            const bot = toVaxisColor(bot_raw);

            // Never put `.default` on `.fg` of a block glyph (which would draw
            // in the terminal's foreground text color instead of background).
            const cell: vaxis.Cell = if (top_raw.eql(bot_raw))
                .{
                    .char = .{ .grapheme = " ", .width = 1 },
                    .style = .{ .fg = .default, .bg = top },
                }
            else switch (top_raw) {
                .default => .{
                    .char = .{ .grapheme = lower_half_block, .width = 1 },
                    .style = .{ .fg = bot, .bg = .default },
                },
                .rgb => .{
                    .char = .{ .grapheme = upper_half_block, .width = 1 },
                    .style = .{ .fg = top, .bg = bot },
                },
            };
            win.writeCell(c, r, cell);
        }
    }
}

test "blitHalfblocksToWindow avoids default foreground on transparent edges" {
    const allocator = std.testing.allocator;
    var screen = try vaxis.Screen.init(allocator, .{
        .cols = 3,
        .rows = 1,
        .x_pixel = 30,
        .y_pixel = 20,
    });
    defer screen.deinit(allocator);

    const win: vaxis.Window = .{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = 3,
        .height = 1,
        .screen = &screen,
    };

    // 3x2 RGBA image:
    // col 0: both transparent -> space with default bg
    // col 1: top transparent, bottom red -> lower half block (fg=red, bg=def)
    // col 2: both blue -> space with blue bg
    const pixels = [_]u8{
        0, 0, 0, 0, 0,   0, 0, 0,   0, 0, 255, 255,
        0, 0, 0, 0, 255, 0, 0, 255, 0, 0, 255, 255,
    };
    blitHalfblocksToWindow(win, &pixels, 3 * 4, .{ .w = 3, .h = 2 });

    const c0 = win.readCell(0, 0).?;
    try std.testing.expectEqualStrings(" ", c0.char.grapheme);
    try std.testing.expectEqual(vaxis.Color.default, c0.style.bg);

    const c1 = win.readCell(1, 0).?;
    try std.testing.expectEqualStrings(lower_half_block, c1.char.grapheme);
    try std.testing.expectEqual(
        vaxis.Color{ .rgb = .{ 255, 0, 0 } },
        c1.style.fg,
    );
    try std.testing.expectEqual(vaxis.Color.default, c1.style.bg);

    const c2 = win.readCell(2, 0).?;
    try std.testing.expectEqualStrings(" ", c2.char.grapheme);
    try std.testing.expectEqual(
        vaxis.Color{ .rgb = .{ 0, 0, 255 } },
        c2.style.bg,
    );
}

test "ViewportLayout.cropForRect snaps outward, clamps, handles edge cases" {
    const layout = ViewportLayout.compute(
        .{ .cols = 100, .rows = 40, .x_pixel = 1000, .y_pixel = 800 },
        .bottom,
    );
    // Portrait image centered horizontally: x in [255, 745], full height.
    const crop = layout.cropForRect(.{
        .x = 255.0,
        .y = 0.0,
        .w = 490.0,
        .h = 780.0,
    });
    // floor(255 / 10) = 25, ceil(745 / 10) = 75 -> 50 cols (500px).
    try std.testing.expectEqual(@as(u16, 25), crop.col_off);
    try std.testing.expectEqual(@as(u16, 0), crop.row_off);
    try std.testing.expectEqual(@as(u16, 50), crop.cols);
    try std.testing.expectEqual(@as(u16, 39), crop.rows);
    try std.testing.expectEqual(@as(u32, 500), crop.px.w);
    try std.testing.expectEqual(@as(u32, 780), crop.px.h);
    try std.testing.expectEqual(
        @as(f32, 250.0),
        crop.pxOffsetX(layout.cell_px),
    );
    try std.testing.expectEqual(
        @as(f32, 0.0),
        crop.pxOffsetY(layout.cell_px),
    );

    // Rect larger than viewport clamps to fullCrop.
    const oversized = layout.cropForRect(.{
        .x = -50.0,
        .y = -20.0,
        .w = 1200.0,
        .h = 900.0,
    });
    try std.testing.expect(oversized.eql(layout.fullCrop()));

    // Non-finite or empty rects safely fall back to fullCrop.
    try std.testing.expect(layout.cropForRect(.{
        .x = std.math.nan(f32),
        .y = 0.0,
        .w = 100.0,
        .h = 100.0,
    }).eql(layout.fullCrop()));
    try std.testing.expect(layout.cropForRect(.{
        .x = 0.0,
        .y = 0.0,
        .w = 0.0,
        .h = 100.0,
    }).eql(layout.fullCrop()));

    // Rotated AABB swaps width/height at 90 degrees and applies pan.
    const rot_rect = ImageCellCrop.rotatedAabb(
        500.0,
        390.0,
        400.0,
        200.0,
        90.0,
        50.0,
        -10.0,
    );
    try std.testing.expectApproxEqAbs(@as(f32, 450.0), rot_rect.x, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 180.0), rot_rect.y, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 200.0), rot_rect.w, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 400.0), rot_rect.h, 1e-3);

    // Checked cell-aligned GPU readback sub-rect inside `fullCrop()`.
    const full = layout.fullCrop();
    const cell_sub = ImageCellCrop.cellAlignedSubRect(
        full,
        crop,
        layout.cell_px,
    ) orelse return error.TestUnexpectedNull;
    try std.testing.expectEqual(@as(u32, 250), cell_sub.x);
    try std.testing.expectEqual(@as(u32, 0), cell_sub.y);
    try std.testing.expectEqual(@as(u32, 500), cell_sub.dims.w);
    try std.testing.expectEqual(@as(u32, 780), cell_sub.dims.h);
    try std.testing.expect(cell_sub.crop.eql(crop));

    // Reject zero dims and shifted full-width crop exceeding bounds.
    var zero_h = crop;
    zero_h.px.h = 0;
    try std.testing.expectEqual(
        @as(?ImageCellCrop.ReadbackSubRect, null),
        ImageCellCrop.cellAlignedSubRect(full, zero_h, layout.cell_px),
    );
    var shifted_full = full;
    shifted_full.col_off = 1;
    try std.testing.expectEqual(
        @as(?ImageCellCrop.ReadbackSubRect, null),
        ImageCellCrop.cellAlignedSubRect(full, shifted_full, layout.cell_px),
    );

    // Exact visible pixel sub-rect trims 5px margins and computes cell anchor
    // + sub-cell pixel offset from both `crop` and `fullCrop()`.
    const portrait_rect: FRect = .{
        .x = 255.0,
        .y = 0.0,
        .w = 490.0,
        .h = 780.0,
    };
    const trimmed_crop = ImageCellCrop.visiblePixelSubRect(
        crop,
        portrait_rect,
        layout.cell_px,
    ) orelse return error.TestUnexpectedNull;
    try std.testing.expectEqual(@as(u32, 5), trimmed_crop.x);
    try std.testing.expectEqual(@as(u32, 0), trimmed_crop.y);
    try std.testing.expectEqual(@as(u32, 490), trimmed_crop.dims.w);
    try std.testing.expectEqual(@as(u32, 780), trimmed_crop.dims.h);
    try std.testing.expectEqual(@as(u32, 5), trimmed_crop.x_off);
    try std.testing.expectEqual(@as(u32, 0), trimmed_crop.y_off);
    try std.testing.expect(trimmed_crop.crop.eql(crop));

    const trimmed_full = ImageCellCrop.visiblePixelSubRect(
        full,
        portrait_rect,
        layout.cell_px,
    ) orelse return error.TestUnexpectedNull;
    try std.testing.expectEqual(@as(u32, 255), trimmed_full.x);
    try std.testing.expectEqual(@as(u32, 0), trimmed_full.y);
    try std.testing.expectEqual(@as(u32, 490), trimmed_full.dims.w);
    try std.testing.expectEqual(@as(u32, 780), trimmed_full.dims.h);
    try std.testing.expectEqual(@as(u32, 5), trimmed_full.x_off);
    try std.testing.expectEqual(@as(u32, 0), trimmed_full.y_off);
    try std.testing.expect(trimmed_full.crop.eql(crop));
}

test "InfobarPosition.next cycles bottom -> top -> none -> bottom" {
    try std.testing.expectEqual(
        InfobarPosition.top,
        InfobarPosition.bottom.next(),
    );
    try std.testing.expectEqual(
        InfobarPosition.none,
        InfobarPosition.top.next(),
    );
    try std.testing.expectEqual(
        InfobarPosition.bottom,
        InfobarPosition.none.next(),
    );
}

test "ViewportLayout computes bottom, top, none, child windows, and clamps" {
    const ws = vaxis.Winsize{
        .cols = 100,
        .rows = 40,
        .x_pixel = 1000,
        .y_pixel = 800,
    };

    const bottom = ViewportLayout.compute(ws, .bottom);
    try std.testing.expectEqual(@as(u16, 0), bottom.image_row);
    try std.testing.expectEqual(@as(u16, 39), bottom.image_rows);
    try std.testing.expectEqual(@as(?u16, 39), bottom.infobar_row);
    try std.testing.expectEqual(@as(u16, 10), bottom.cell_px.w);
    try std.testing.expectEqual(@as(u16, 20), bottom.cell_px.h);
    try std.testing.expectEqual(@as(u32, 1000), bottom.image_px.w);
    try std.testing.expectEqual(@as(u32, 780), bottom.image_px.h);

    const top = ViewportLayout.compute(ws, .top);
    try std.testing.expectEqual(@as(u16, 1), top.image_row);
    try std.testing.expectEqual(@as(u16, 39), top.image_rows);
    try std.testing.expectEqual(@as(?u16, 0), top.infobar_row);

    const none = ViewportLayout.compute(ws, .none);
    try std.testing.expectEqual(@as(u16, 0), none.image_row);
    try std.testing.expectEqual(@as(u16, 40), none.image_rows);
    try std.testing.expectEqual(@as(?u16, null), none.infobar_row);

    // Zero pixel metrics and 0x0 winsize clamp safely.
    const zero_ws = ViewportLayout.compute(
        .{ .cols = 0, .rows = 0, .x_pixel = 0, .y_pixel = 0 },
        .bottom,
    );
    try std.testing.expectEqual(@as(u16, 1), zero_ws.cols);
    try std.testing.expectEqual(@as(u16, 1), zero_ws.rows);
    try std.testing.expectEqual(@as(?u16, null), zero_ws.infobar_row);
    try std.testing.expectEqual(termgfx.default_cell_px, zero_ws.cell_px);

    // Single-row terminal suppresses infobar; x_pixel < cols uses default cell.
    const one_row = ViewportLayout.compute(.{
        .cols = 20,
        .rows = 1,
        .x_pixel = 10,
        .y_pixel = 20,
    }, .top);
    try std.testing.expectEqual(@as(?u16, null), one_row.infobar_row);
    try std.testing.expectEqual(@as(u16, 0), one_row.image_row);
    try std.testing.expectEqual(@as(u16, 1), one_row.image_rows);
    try std.testing.expectEqual(termgfx.default_cell_px, one_row.cell_px);

    // Verify imageWindow and infobarWindow child bounds.
    const allocator = std.testing.allocator;
    var screen = try vaxis.Screen.init(allocator, ws);
    defer screen.deinit(allocator);
    const root: vaxis.Window = .{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = ws.cols,
        .height = ws.rows,
        .screen = &screen,
    };

    const top_img = top.imageWindow(root);
    try std.testing.expectEqual(@as(i17, 1), top_img.y_off);
    try std.testing.expectEqual(@as(u16, 39), top_img.height);
    const top_bar = top.infobarWindow(root).?;
    try std.testing.expectEqual(@as(i17, 0), top_bar.y_off);
    try std.testing.expectEqual(@as(u16, 1), top_bar.height);
    try std.testing.expect(none.infobarWindow(root) == null);
}

test "blitHalfblocksToWindow handles exact, padded, scaled, and invalid" {
    const allocator = std.testing.allocator;
    var screen = try vaxis.Screen.init(allocator, .{
        .cols = 2,
        .rows = 1,
        .x_pixel = 16,
        .y_pixel = 16,
    });
    defer screen.deinit(allocator);

    const win: vaxis.Window = .{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = 2,
        .height = 1,
        .screen = &screen,
    };

    // Invalid inputs return safely without panicking or writing.
    blitHalfblocksToWindow(win, &.{}, 0, .{ .w = 0, .h = 0 });
    blitHalfblocksToWindow(win, &.{}, 4, .{ .w = 2, .h = 2 });
    blitHalfblocksToWindow(
        win,
        &.{ 0, 0, 0, 0 },
        std.math.maxInt(usize),
        .{ .w = 2, .h = 2 },
    );

    // 2x2 RGBA image with padded pitch (12 bytes/row instead of 8).
    const padded = [_]u8{
        255, 0, 0,   255, 0, 255, 0, 255, 99, 99, 99, 99,
        0,   0, 255, 255, 0, 0,   0, 0,   99, 99, 99, 99,
    };
    blitHalfblocksToWindow(win, &padded, 12, .{ .w = 2, .h = 2 });

    const left_cell = win.readCell(0, 0).?;
    try std.testing.expectEqualStrings(
        upper_half_block,
        left_cell.char.grapheme,
    );
    try std.testing.expectEqual(
        vaxis.Color{ .rgb = .{ 255, 0, 0 } },
        left_cell.style.fg,
    );
    try std.testing.expectEqual(
        vaxis.Color{ .rgb = .{ 0, 0, 255 } },
        left_cell.style.bg,
    );

    const right_cell = win.readCell(1, 0).?;
    try std.testing.expectEqual(
        vaxis.Color{ .rgb = .{ 0, 255, 0 } },
        right_cell.style.fg,
    );
    try std.testing.expectEqual(vaxis.Color.default, right_cell.style.bg);

    // Upscaling 1x1 solid gray onto 2x1 window fills both cells cleanly.
    const one_px = [_]u8{ 100, 150, 200, 255 };
    blitHalfblocksToWindow(win, &one_px, 4, .{ .w = 1, .h = 1 });
    try std.testing.expectEqualStrings(" ", win.readCell(1, 0).?.char.grapheme);
    try std.testing.expectEqual(
        vaxis.Color{ .rgb = .{ 100, 150, 200 } },
        win.readCell(1, 0).?.style.bg,
    );

    // Downscaling 4x2 (top-left pair avg(0, 200)=100) into 2x1 window.
    const down = [_]u8{
        0, 0,   0, 255, 200, 0,   0, 255, 0, 0, 0, 255, 0, 0, 0, 255,
        0, 100, 0, 255, 0,   200, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255,
    };
    blitHalfblocksToWindow(win, &down, 16, .{ .w = 4, .h = 2 });
    try std.testing.expectEqual(
        vaxis.Color{ .rgb = .{ 100, 0, 0 } },
        win.readCell(0, 0).?.style.fg,
    );
    try std.testing.expectEqual(
        vaxis.Color{ .rgb = .{ 0, 150, 0 } },
        win.readCell(0, 0).?.style.bg,
    );
}

test "ImageCellCrop.visiblePixelSubRect rejects invalid and boundary rects" {
    const cell_px: CellPixelSize = .{ .w = 10, .h = 20 };
    const crop: ImageCellCrop = .{
        .col_off = 0,
        .row_off = 0,
        .cols = 4,
        .rows = 2,
        .px = .{ .w = 40, .h = 40 },
    };

    // Non-finite rect returns null.
    try std.testing.expect(ImageCellCrop.visiblePixelSubRect(
        crop,
        .{ .x = std.math.nan(f32), .y = 0, .w = 20, .h = 20 },
        cell_px,
    ) == null);

    // Zero cell_px returns null.
    try std.testing.expect(ImageCellCrop.visiblePixelSubRect(
        crop,
        .{ .x = 4, .y = 4, .w = 20, .h = 20 },
        .{ .w = 0, .h = 20 },
    ) == null);

    // Fractional x just before cell boundary (9.2 -> ceil 10) advances col_off
    // to 1 with x_off == 0 instead of clamping to cell_px.w - 1.
    const boundary = ImageCellCrop.visiblePixelSubRect(
        crop,
        .{ .x = 9.2, .y = 0.0, .w = 21.0, .h = 40.0 },
        cell_px,
    ) orelse return error.TestUnexpectedNull;
    try std.testing.expectEqual(@as(u32, 10), boundary.x);
    try std.testing.expectEqual(@as(u32, 20), boundary.dims.w);
    try std.testing.expectEqual(@as(u16, 1), boundary.crop.col_off);
    try std.testing.expectEqual(@as(u16, 2), boundary.crop.cols);
    try std.testing.expectEqual(@as(u32, 0), boundary.x_off);
}

test "ReadbackSubRect.alignWidthDown4 trims symmetrically and updates cells" {
    const cell_px: CellPixelSize = .{ .w = 10, .h = 20 };
    const crop: ImageCellCrop = .{
        .col_off = 2,
        .row_off = 0,
        .cols = 6,
        .rows = 2,
        .px = .{ .w = 60, .h = 40 },
    };

    // Width already divisible by 4 is unchanged.
    const aligned_in = ImageCellCrop.visiblePixelSubRect(
        crop,
        .{ .x = 25.0, .y = 0.0, .w = 40.0, .h = 40.0 },
        cell_px,
    ) orelse return error.TestUnexpectedNull;
    const same = aligned_in.alignWidthDown4(crop, cell_px);
    try std.testing.expectEqual(aligned_in, same);

    // Width 42 (rem=2): trims 1px left and 1px right -> x=6, w=40.
    const rem2_in = ImageCellCrop.visiblePixelSubRect(
        crop,
        .{ .x = 25.0, .y = 0.0, .w = 42.0, .h = 40.0 },
        cell_px,
    ) orelse return error.TestUnexpectedNull;
    const rem2 = rem2_in.alignWidthDown4(crop, cell_px);
    try std.testing.expectEqual(@as(u32, 6), rem2.x);
    try std.testing.expectEqual(@as(u32, 40), rem2.dims.w);
    try std.testing.expectEqual(@as(u32, 6), rem2.x_off);
    try std.testing.expectEqual(@as(u16, 2), rem2.crop.col_off);
    try std.testing.expectEqual(@as(u16, 5), rem2.crop.cols);

    // Crossing a cell boundary on trim_left=1 (x=9 -> x=10) advances col_off
    // and resets x_off to 0.
    const cross_in = ImageCellCrop.visiblePixelSubRect(
        crop,
        .{ .x = 29.0, .y = 0.0, .w = 23.0, .h = 40.0 },
        cell_px,
    ) orelse return error.TestUnexpectedNull;
    const cross = cross_in.alignWidthDown4(crop, cell_px);
    try std.testing.expectEqual(@as(u32, 10), cross.x);
    try std.testing.expectEqual(@as(u32, 20), cross.dims.w);
    try std.testing.expectEqual(@as(u32, 0), cross.x_off);
    try std.testing.expectEqual(@as(u16, 3), cross.crop.col_off);
    try std.testing.expectEqual(@as(u16, 2), cross.crop.cols);

    // Width < 4 stays untouched so sub-4px images never collapse to 0.
    const tiny_in = ImageCellCrop.visiblePixelSubRect(
        crop,
        .{ .x = 25.0, .y = 0.0, .w = 3.0, .h = 40.0 },
        cell_px,
    ) orelse return error.TestUnexpectedNull;
    try std.testing.expectEqual(
        tiny_in,
        tiny_in.alignWidthDown4(crop, cell_px),
    );
}

test "ImageCellCrop.isCoveredBy distinguishes full coverage from letterbox" {
    const cell_px: CellPixelSize = .{ .w = 10, .h = 20 };
    const crop: ImageCellCrop = .{
        .col_off = 2,
        .row_off = 1,
        .cols = 6,
        .rows = 3,
        .px = .{ .w = 60, .h = 60 },
    };

    // Exact match and oversized rect both cover the crop.
    try std.testing.expect(crop.isCoveredBy(
        .{ .x = 20.0, .y = 20.0, .w = 60.0, .h = 60.0 },
        cell_px,
    ));
    try std.testing.expect(crop.isCoveredBy(
        .{ .x = 0.0, .y = 0.0, .w = 200.0, .h = 200.0 },
        cell_px,
    ));
    // Any inset margin (even 0.5px) means letterbox pixels are exposed.
    try std.testing.expect(!crop.isCoveredBy(
        .{ .x = 20.5, .y = 20.0, .w = 60.0, .h = 60.0 },
        cell_px,
    ));
    try std.testing.expect(!crop.isCoveredBy(
        .{ .x = 20.0, .y = 20.0, .w = 59.5, .h = 60.0 },
        cell_px,
    ));
    try std.testing.expect(!crop.isCoveredBy(
        .{ .x = std.math.nan(f32), .y = 0.0, .w = 100.0, .h = 100.0 },
        cell_px,
    ));
}
