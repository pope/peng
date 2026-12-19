const builtin = @import("builtin");
const flagparse = @import("flagparse");
const ipc = @import("ipc");
const sdl = @import("sdl");
const std = @import("std");

const FlagToken = flagparse.FlagToken;

const CompareResult = struct {
    mismatched_pixels: u32,
    pct: f64,
};

fn compareScreenshots(
    base_path: [:0]const u8,
    run_path: [:0]const u8,
    diff_path: [:0]const u8,
    max_tolerance_pct: f64,
) !CompareResult {
    const raw_base_surf = sdl.Surface.loadFile(base_path) catch {
        std.log.err(
            "Failed to load baseline screenshot: {s}. " ++
                "Run with --update-baselines to create it.",
            .{base_path},
        );
        return error.BaselineMissing;
    };
    defer raw_base_surf.destroy();

    const raw_run_surf = sdl.Surface.loadFile(run_path) catch {
        std.log.err("Failed to load run screenshot: {s}", .{run_path});
        return error.RunScreenshotMissing;
    };
    defer raw_run_surf.destroy();

    if (raw_base_surf.w() != raw_run_surf.w() or raw_base_surf.h() != raw_run_surf.h()) {
        std.log.err(
            "Dimension mismatch: baseline is {d}x{d}, run is {d}x{d}",
            .{ raw_base_surf.w(), raw_base_surf.h(), raw_run_surf.w(), raw_run_surf.h() },
        );
        return error.DimensionMismatch;
    }

    const width = @as(u32, @intCast(raw_base_surf.w()));
    const height = @as(u32, @intCast(raw_base_surf.h()));

    const base_surf = raw_base_surf.convert(sdl.PixelFormat.rgba32) orelse {
        std.log.err("Failed to convert baseline to RGBA32", .{});
        return error.SurfaceConversionFailed;
    };
    defer base_surf.destroy();

    const run_surf = raw_run_surf.convert(sdl.PixelFormat.rgba32) orelse {
        std.log.err("Failed to convert run to RGBA32", .{});
        return error.SurfaceConversionFailed;
    };
    defer run_surf.destroy();

    const diff_surf = sdl.Surface.create(
        @intCast(width),
        @intCast(height),
        sdl.PixelFormat.rgba32,
    ) orelse {
        std.log.err("Failed to create diff surface", .{});
        return error.DiffSurfaceCreationFailed;
    };
    defer diff_surf.destroy();

    const pixels_base = @as([*]align(1) const u32, @ptrCast(base_surf.pixels()));
    const pixels_run = @as([*]align(1) const u32, @ptrCast(run_surf.pixels()));
    const pixels_diff = @as([*]align(1) u32, @ptrCast(diff_surf.pixels()));

    const pitch_words_base = @as(usize, @intCast(base_surf.pitch())) / 4;
    const pitch_words_run = @as(usize, @intCast(run_surf.pitch())) / 4;
    const pitch_words_diff = @as(usize, @intCast(diff_surf.pitch())) / 4;

    const Vec8u32 = @Vector(8, u32);
    var mismatched_pixels: u32 = 0;
    var y: u32 = 0;
    while (y < height) : (y += 1) {
        var x: u32 = 0;
        while (x + 8 <= width) : (x += 8) {
            const offset_base = y * pitch_words_base + x;
            const offset_run = y * pitch_words_run + x;
            const offset_diff = y * pitch_words_diff + x;

            const v_base = @as(*align(1) const Vec8u32, @ptrCast(&pixels_base[offset_base])).*;
            const v_run = @as(*align(1) const Vec8u32, @ptrCast(&pixels_run[offset_run])).*;

            const cmp = v_base != v_run;
            if (@reduce(.Or, cmp)) {
                inline for (0..8) |i| {
                    const pb = v_base[i];
                    const pr = v_run[i];
                    if (pb != pr) {
                        mismatched_pixels += 1;
                        pixels_diff[offset_diff + i] = 0xFF0000FF;
                    } else {
                        pixels_diff[offset_diff + i] = ((pb >> 2) & 0x003F3F3F) | (pb & 0xFF000000);
                    }
                }
            } else {
                const rgb_dimmed = (v_base >> @as(Vec8u32, @splat(2))) &
                    @as(Vec8u32, @splat(0x003F3F3F));
                const alpha = v_base & @as(Vec8u32, @splat(0xFF000000));
                const dimmed_vec = rgb_dimmed | alpha;
                @as(*align(1) Vec8u32, @ptrCast(&pixels_diff[offset_diff])).* = dimmed_vec;
            }
        }

        while (x < width) : (x += 1) {
            const idx_base = y * pitch_words_base + x;
            const idx_run = y * pitch_words_run + x;
            const idx_diff = y * pitch_words_diff + x;

            const p_base = pixels_base[idx_base];
            const p_run = pixels_run[idx_run];
            if (p_base != p_run) {
                mismatched_pixels += 1;
                pixels_diff[idx_diff] = 0xFF0000FF;
            } else {
                pixels_diff[idx_diff] = ((p_base >> 2) & 0x003F3F3F) | (p_base & 0xFF000000);
            }
        }
    }

    if (mismatched_pixels > 0) {
        const total_pixels = width * height;
        const pct = (@as(f64, @floatFromInt(mismatched_pixels)) /
            @as(f64, @floatFromInt(total_pixels))) * 100.0;

        if (!diff_surf.savePng(diff_path)) {
            std.log.err("Failed to save diff image", .{});
        } else {
            std.log.info("Diff image saved to: {s}", .{diff_path});
        }

        if (pct > max_tolerance_pct) {
            std.log.err(
                "Major visual regression found: {d} pixels differ " ++
                    "({d:.3}% > max tolerance {d:.2}%)",
                .{ mismatched_pixels, pct, max_tolerance_pct },
            );
        } else {
            std.log.warn(
                "Visual discrepancy found: {d} pixels differ " ++
                    "({d:.3}% <= tolerance {d:.2}%)",
                .{ mismatched_pixels, pct, max_tolerance_pct },
            );
        }
        return .{
            .mismatched_pixels = mismatched_pixels,
            .pct = pct,
        };
    }

    return .{
        .mismatched_pixels = 0,
        .pct = 0.0,
    };
}

const ipc_timeout_dur: std.Io.Clock.Duration = .{
    .raw = std.Io.Duration.fromSeconds(15),
    .clock = .awake,
};

const Harness = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    sock: []const u8,
    base: []const u8,
    run: []const u8,
    update: bool,
    tolerance: f64,

    fn send(self: Harness, command: []const u8) !void {
        return sendCommand(self.io, self.sock, command);
    }

    fn expectFailure(self: Harness, command: []const u8) !void {
        return expectCommandFailure(self.io, self.sock, command);
    }

    fn expectSelections(
        self: Harness,
        expected_picks: []const []const u8,
        expected_rejects: []const []const u8,
    ) !void {
        return expectSelectionsResponse(
            self.allocator,
            self.io,
            self.sock,
            expected_picks,
            expected_rejects,
        );
    }

    fn verify(
        self: Harness,
        run_name: []const u8,
        baseline_name: []const u8,
    ) !bool {
        return captureAndVerify(
            self.allocator,
            self.io,
            self.sock,
            self.base,
            self.run,
            run_name,
            baseline_name,
            self.update,
            self.tolerance,
        );
    }

    fn captureOnly(self: Harness, run_name: []const u8) !void {
        const run_path = try self.allocator.print(
            "{s}/{s}",
            .{ self.run, run_name },
        );
        defer self.allocator.free(run_path);
        const cmd = try self.allocator.print("screenshot {s}", .{run_path});
        defer self.allocator.free(cmd);
        try self.send(cmd);
    }

    fn expectDifferent(
        self: Harness,
        dir_a: []const u8,
        name_a: []const u8,
        dir_b: []const u8,
        name_b: []const u8,
        min_diff_pct: f64,
    ) !void {
        if (self.update) return;
        const path_a = try self.allocator.print("{s}/{s}", .{ dir_a, name_a });
        defer self.allocator.free(path_a);
        const path_a_z = try self.allocator.dupeSentinel(u8, path_a, 0);
        defer self.allocator.free(path_a_z);

        const path_b = try self.allocator.print("{s}/{s}", .{ dir_b, name_b });
        defer self.allocator.free(path_b);
        const path_b_z = try self.allocator.dupeSentinel(u8, path_b, 0);
        defer self.allocator.free(path_b_z);

        const pct = try computeDiffPct(path_a_z, path_b_z);
        if (pct < min_diff_pct) {
            std.log.err(
                "Expected '{s}' and '{s}' to differ by >= {d:.2}%, got " ++
                    "{d:.3}%",
                .{ path_a, path_b, min_diff_pct, pct },
            );
            return error.ScreenshotsUnexpectedlyIdentical;
        }
    }
};

fn computeDiffPct(path_a: [:0]const u8, path_b: [:0]const u8) !f64 {
    const raw_a = sdl.Surface.loadFile(path_a) catch {
        std.log.err(
            "Failed to load screenshot '{s}': {s}",
            .{ path_a, sdl.getError() },
        );
        return error.ScreenshotLoadFailed;
    };
    defer raw_a.destroy();
    const raw_b = sdl.Surface.loadFile(path_b) catch {
        std.log.err(
            "Failed to load screenshot '{s}': {s}",
            .{ path_b, sdl.getError() },
        );
        return error.ScreenshotLoadFailed;
    };
    defer raw_b.destroy();

    if (raw_a.w() != raw_b.w() or raw_a.h() != raw_b.h()) {
        return 100.0;
    }
    const surf_a = raw_a.convert(sdl.PixelFormat.rgba32) orelse {
        std.log.err(
            "Failed to convert '{s}' to RGBA32: {s}",
            .{ path_a, sdl.getError() },
        );
        return error.SurfaceConversionFailed;
    };
    defer surf_a.destroy();
    const surf_b = raw_b.convert(sdl.PixelFormat.rgba32) orelse {
        std.log.err(
            "Failed to convert '{s}' to RGBA32: {s}",
            .{ path_b, sdl.getError() },
        );
        return error.SurfaceConversionFailed;
    };
    defer surf_b.destroy();

    const width: usize = @intCast(surf_a.w());
    const height: usize = @intCast(surf_a.h());
    const pa = @as([*]align(1) const u32, @ptrCast(surf_a.pixels()));
    const pb = @as([*]align(1) const u32, @ptrCast(surf_b.pixels()));
    const stride_a = @as(usize, @intCast(surf_a.pitch())) / 4;
    const stride_b = @as(usize, @intCast(surf_b.pitch())) / 4;

    var diff_px: usize = 0;
    for (0..height) |y| {
        for (0..width) |x| {
            if (pa[y * stride_a + x] != pb[y * stride_b + x]) {
                diff_px += 1;
            }
        }
    }
    const total = width * height;
    if (total == 0) return 0.0;
    return (@as(f64, @floatFromInt(diff_px)) /
        @as(f64, @floatFromInt(total))) * 100.0;
}

fn sendCommand(
    io: std.Io,
    socket_path: []const u8,
    command: []const u8,
) !void {
    std.log.info("Sending IPC command: {s}", .{command});
    const address = try std.Io.net.UnixAddress.init(socket_path);
    const stream = try address.connect(io);
    defer stream.close(io);

    var write_buf: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    try writer.interface.writeAll(command);
    try writer.interface.writeAll("\n");
    try writer.interface.flush();

    var read_buf: [1024]u8 = undefined;
    const response_opt = try ipc.readLineTimeout(
        &stream.socket,
        io,
        &read_buf,
        ipc_timeout_dur,
    );
    const response = response_opt orelse return error.NoResponse;

    const trimmed = std.mem.trim(u8, response, " \t\r");
    if (ipc.isErrorResponse(trimmed)) {
        std.log.err("IPC Command '{s}' failed: {s}", .{ command, trimmed });
        return error.IpcCommandFailed;
    }
}

fn expectSelectionsResponse(
    allocator: std.mem.Allocator,
    io: std.Io,
    socket_path: []const u8,
    expected_picks: []const []const u8,
    expected_rejects: []const []const u8,
) !void {
    std.log.info("Sending IPC query command: selections", .{});
    const address = try std.Io.net.UnixAddress.init(socket_path);
    const stream = try address.connect(io);
    defer stream.close(io);

    var write_buf: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    try writer.interface.writeAll("selections\n");
    try writer.interface.flush();

    const response_opt = try ipc.readLineTimeoutAlloc(
        allocator,
        &stream.socket,
        io,
        ipc_timeout_dur,
    );
    const response = response_opt orelse return error.NoResponse;
    defer allocator.free(response);

    var parsed = try ipc.parseResponse(allocator, response);
    defer parsed.deinit();

    if (!parsed.value.ok) {
        std.log.err("IPC selections returned ok=false: {s}", .{response});
        return error.IpcQueryFailed;
    }
    const picks = parsed.value.picks orelse return error.IpcQueryMissingPicks;
    const rejects = parsed.value.rejects orelse
        return error.IpcQueryMissingRejects;

    if (picks.len != expected_picks.len or
        rejects.len != expected_rejects.len)
    {
        std.log.err("IPC selections count mismatch: {s}", .{response});
        return error.IpcQueryMismatch;
    }
    for (picks, expected_picks) |actual, exp| {
        if (!std.mem.eql(u8, actual, exp)) {
            std.log.err(
                "IPC selections pick mismatch: expected '{s}', got '{s}'",
                .{ exp, actual },
            );
            return error.IpcQueryMismatch;
        }
    }
    for (rejects, expected_rejects) |actual, exp| {
        if (!std.mem.eql(u8, actual, exp)) {
            std.log.err(
                "IPC selections reject mismatch: expected '{s}', got '{s}'",
                .{ exp, actual },
            );
            return error.IpcQueryMismatch;
        }
    }
}

fn expectCommandFailure(
    io: std.Io,
    socket_path: []const u8,
    command: []const u8,
) !void {
    const address = try std.Io.net.UnixAddress.init(socket_path);
    const stream = try address.connect(io);
    defer stream.close(io);

    var write_buf: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    try writer.interface.writeAll(command);
    try writer.interface.writeAll("\n");
    try writer.interface.flush();

    var read_buf: [1024]u8 = undefined;
    const response_opt = try ipc.readLineTimeout(
        &stream.socket,
        io,
        &read_buf,
        ipc_timeout_dur,
    );
    const response = response_opt orelse return error.NoResponse;

    const trimmed = std.mem.trim(u8, response, " \t\r");
    if (!ipc.isErrorResponse(trimmed)) {
        std.log.err(
            "IPC Command '{s}' was expected to fail, but succeeded with: {s}",
            .{ command, trimmed },
        );
        return error.IpcCommandSucceededUnexpectedly;
    }
}

fn captureAndVerify(
    gpa: std.mem.Allocator,
    io: std.Io,
    socket_path: []const u8,
    base_dir: []const u8,
    run_dir: []const u8,
    run_name: []const u8,
    baseline_name: []const u8,
    update_baselines: bool,
    max_tolerance_pct: f64,
) !bool {
    if (update_baselines) {
        const base_path = try gpa.print(
            "{s}/{s}",
            .{ base_dir, baseline_name },
        );
        defer gpa.free(base_path);
        const cmd = try gpa.print("screenshot {s}", .{base_path});
        defer gpa.free(cmd);
        try sendCommand(io, socket_path, cmd);
        return false;
    }

    const run_path = try gpa.print("{s}/{s}", .{ run_dir, run_name });
    defer gpa.free(run_path);
    const cmd = try gpa.print("screenshot {s}", .{run_path});
    defer gpa.free(cmd);
    try sendCommand(io, socket_path, cmd);

    const base_path = try gpa.print("{s}/{s}", .{ base_dir, baseline_name });
    defer gpa.free(base_path);
    const base_path_z = try gpa.dupeSentinel(u8, base_path, 0);
    defer gpa.free(base_path_z);

    const run_path_z = try gpa.dupeSentinel(u8, run_path, 0);
    defer gpa.free(run_path_z);

    const diff_path = try gpa.print("{s}/diff_{s}", .{ run_dir, run_name });
    defer gpa.free(diff_path);
    const diff_path_z = try gpa.dupeSentinel(u8, diff_path, 0);
    defer gpa.free(diff_path_z);

    const res = try compareScreenshots(base_path_z, run_path_z, diff_path_z, max_tolerance_pct);
    return res.pct > max_tolerance_pct;
}

fn runPengMsg(
    gpa: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    argv: []const []const u8,
) ![]u8 {
    const res = try std.process.run(gpa, io, .{
        .argv = argv,
        .environ_map = environ_map,
    });
    defer gpa.free(res.stderr);
    errdefer gpa.free(res.stdout);

    switch (res.term) {
        .exited => |code| {
            if (code != 0) {
                std.log.err(
                    "peng-msg exited with code {d}: {s}",
                    .{ code, res.stderr },
                );
                return error.PengMsgFailed;
            }
        },
        else => return error.PengMsgTerminatedAbnormally,
    }
    return res.stdout;
}

fn verifyServerModeAndAutoSpawn(
    gpa: std.mem.Allocator,
    io: std.Io,
    base_env: *const std.process.Environ.Map,
    runner_pid: u32,
) !void {
    if (builtin.os.tag == .windows) {
        std.log.info(
            "Skipping resident --server / peng-msg --spawn tests on Windows",
            .{},
        );
        return;
    }

    var xdg_buf: [128]u8 = undefined;
    const xdg_dir = try std.mem.print(
        &xdg_buf,
        "/tmp/peng-xdg-{d}",
        .{runner_pid},
    );
    var sock_buf: [160]u8 = undefined;
    const default_sock = try std.mem.print(
        &sock_buf,
        "{s}/peng.sock",
        .{xdg_dir},
    );

    try std.Io.Dir.createDirPath(std.Io.Dir.cwd(), io, xdg_dir);
    defer {
        std.Io.Dir.deleteTree(std.Io.Dir.cwd(), io, xdg_dir) catch {};
    }

    var env = try base_env.clone(gpa);
    defer env.deinit();

    // Preserve absolute WAYLAND_DISPLAY path before overriding XDG_RUNTIME_DIR
    if (base_env.get("XDG_RUNTIME_DIR")) |orig_xdg| {
        if (base_env.get("WAYLAND_DISPLAY")) |wl_disp| {
            if (wl_disp.len > 0 and wl_disp[0] != '/') {
                const abs_wl = try std.Io.Dir.path.join(
                    gpa,
                    &.{ orig_xdg, wl_disp },
                );
                defer gpa.free(abs_wl);
                try env.put("WAYLAND_DISPLAY", abs_wl);
            }
        }
    }
    try env.put("XDG_RUNTIME_DIR", xdg_dir);
    // Isolate terminal/remote env so Kitty preview assertions are
    // deterministic regardless of the host terminal (e.g. Foot, tmux, SSH).
    _ = env.swapRemove("TMUX");
    _ = env.swapRemove("SSH_CLIENT");
    _ = env.swapRemove("SSH_CONNECTION");
    _ = env.swapRemove("SSH_TTY");

    const msg_bin = "./zig-out/bin/peng-msg";
    errdefer {
        if (std.process.run(gpa, io, .{
            .argv = &.{ msg_bin, "quit" },
            .environ_map = &env,
        })) |res| {
            gpa.free(res.stdout);
            gpa.free(res.stderr);
        } else |_| {}
    }

    std.log.info(
        "Verifying peng-msg --spawn & resident --server mode ({s})",
        .{default_sock},
    );

    // 1. Auto-spawn resident server via default socket
    // ($XDG_RUNTIME_DIR/peng.sock)
    {
        const out = try runPengMsg(gpa, io, &env, &.{
            msg_bin,
            "--spawn",
            "--test-mode",
            "open",
            "testfiles/images/001_1_1024x682.jpg",
        });
        defer gpa.free(out);
        var parsed = try ipc.parseResponse(gpa, out);
        defer parsed.deinit();
        if (!parsed.value.ok) return error.AutoSpawnOpenFailed;
    }

    // 2. Wait for load and mark image as a pick
    {
        const out_wait = try runPengMsg(gpa, io, &env, &.{
            msg_bin,
            "wait_load",
        });
        defer gpa.free(out_wait);
        const out_pick = try runPengMsg(gpa, io, &env, &.{
            msg_bin,
            "pick",
        });
        defer gpa.free(out_pick);
    }

    // 3. Send 'close' — in --server mode this hides the window and unloads
    // the cache/playlist while keeping the resident server and selections alive
    {
        const out_close = try runPengMsg(gpa, io, &env, &.{
            msg_bin,
            "close",
        });
        defer gpa.free(out_close);
        var parsed = try ipc.parseResponse(gpa, out_close);
        defer parsed.deinit();
        if (!parsed.value.ok) return error.ServerCloseFailed;
    }

    // 4. Verify navigation/view commands are rejected with WindowHidden while
    // hidden, whereas 'selections' and 'preview' succeed while staying hidden
    try expectCommandFailure(io, default_sock, "next");
    var exp_pick_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const exp_pick_len = try std.Io.Dir.realPathFile(
        std.Io.Dir.cwd(),
        io,
        "testfiles/images/001_1_1024x682.jpg",
        &exp_pick_buf,
    );
    const exp_pick = exp_pick_buf[0..exp_pick_len];
    try expectSelectionsResponse(
        gpa,
        io,
        default_sock,
        &[_][]const u8{exp_pick},
        &[_][]const u8{},
    );

    // 4b. Verify Kitty terminal preview (with --clear) while hidden, plus
    // `--flag=value` support and unknown preview flag rejection
    {
        const out_prev = try runPengMsg(gpa, io, &env, &.{
            msg_bin,
            "preview",
            "--protocol=kitty",
            "--clear",
            "160",
            "120",
            "testfiles/images/000_0_1024x682.jpg",
        });
        defer gpa.free(out_prev);
        const prefix =
            "\x1b_Ga=d,d=A,q=2\x1b\\\x1b_Ga=T,f=32,s=160,v=107,t=t,q=2;";
        const suffix = "\x1b\\";
        if (!std.mem.startsWith(u8, out_prev, prefix) or
            !std.mem.endsWith(u8, out_prev, suffix))
        {
            std.log.err("Unexpected Kitty preview sequence: {s}", .{out_prev});
            return error.InvalidPreviewEscapeSequence;
        }
        const b64_slice = out_prev[prefix.len .. out_prev.len - suffix.len];
        const decoded_len = try std.base64.standard.Decoder.calcSizeForSlice(
            b64_slice,
        );
        var path_buf: [256]u8 = undefined;
        try std.base64.standard.Decoder.decode(
            path_buf[0..decoded_len],
            b64_slice,
        );
        const temp_path = path_buf[0..decoded_len];
        defer std.Io.Dir.deleteFile(std.Io.Dir.cwd(), io, temp_path) catch {};

        const st = try std.Io.Dir.statFile(
            std.Io.Dir.cwd(),
            io,
            temp_path,
            .{},
        );
        if (st.size != 160 * 107 * 4) return error.InvalidPreviewFileSize;
    }
    try runCliExpectFail(gpa, io, &env, &.{
        msg_bin,
        "preview",
        "--bogus-preview-flag",
        "testfiles/images/000_0_1024x682.jpg",
    });
    // Spaced + quoted filename with embedded ` -<char>` must survive lossless
    // argv parsing, and newline-containing args must never inject `--output`.
    {
        var spaced_buf: [192]u8 = undefined;
        const spaced_path = try std.mem.print(
            &spaced_buf,
            "{s}/photo \"1\" -2.jpg",
            .{xdg_dir},
        );
        try std.Io.Dir.copyFile(
            std.Io.Dir.cwd(),
            "testfiles/images/000_0_1024x682.jpg",
            std.Io.Dir.cwd(),
            spaced_path,
            io,
            .{},
        );
        const out_spaced = try runPengMsg(gpa, io, &env, &.{
            msg_bin,
            "preview",
            "--protocol=halfblocks",
            "--cells=8x4",
            spaced_path,
        });
        defer gpa.free(out_spaced);
        if (std.mem.find(u8, out_spaced, "\xe2\x96\x80") == null) {
            return error.InvalidPreviewEscapeSequence;
        }

        // Newline inside a positional arg must fail without creating --output.
        var inject_out_buf: [192]u8 = undefined;
        const inject_out = try std.mem.print(
            &inject_out_buf,
            "{s}/injected.jpg",
            .{xdg_dir},
        );
        var inject_arg_buf: [256]u8 = undefined;
        const inject_arg = try std.mem.print(
            &inject_arg_buf,
            "testfiles/images/000_0_1024x682.jpg\n--output={s}",
            .{inject_out},
        );
        try runCliExpectFail(gpa, io, &env, &.{
            msg_bin,
            "preview",
            inject_arg,
        });
        if (std.Io.Dir.statFile(std.Io.Dir.cwd(), io, inject_out, .{})) |_| {
            return error.PreviewNewlineInjectionCreatedFile;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }

        // Preview alias with inline spaced `--output=` writes cleanly.
        var spaced_out_dir_buf: [192]u8 = undefined;
        const spaced_out_dir = try std.mem.print(
            &spaced_out_dir_buf,
            "{s}/out dir",
            .{xdg_dir},
        );
        std.Io.Dir.createDir(
            std.Io.Dir.cwd(),
            io,
            spaced_out_dir,
            .default_dir,
        ) catch |err| {
            if (err != error.PathAlreadyExists) return err;
        };
        var out_flag_buf: [256]u8 = undefined;
        const out_flag = try std.mem.print(
            &out_flag_buf,
            "--output={s}/preview out.jpg",
            .{spaced_out_dir},
        );
        const out_alias = try runPengMsg(gpa, io, &env, &.{
            msg_bin,
            "preview-clear",
            out_flag,
            "--size=160x120",
            spaced_path,
        });
        defer gpa.free(out_alias);
        var out_file_buf: [256]u8 = undefined;
        const out_file = try std.mem.print(
            &out_file_buf,
            "{s}/preview out.jpg",
            .{spaced_out_dir},
        );
        const out_st = try std.Io.Dir.statFile(
            std.Io.Dir.cwd(),
            io,
            out_file,
            .{},
        );
        if (out_st.size == 0) return error.InvalidPreviewFileSize;
    }
    try expectCommandFailure(io, default_sock, "next");

    // 4c. Verify bare 'open' re-shows the window
    {
        const out_open = try runPengMsg(gpa, io, &env, &.{
            msg_bin,
            "open",
        });
        defer gpa.free(out_open);
        var parsed = try ipc.parseResponse(gpa, out_open);
        defer parsed.deinit();
        if (!parsed.value.ok) return error.BareOpenWindowFailed;
    }

    // 5. Send 'quit' to terminate the resident server
    {
        const out_quit = try runPengMsg(gpa, io, &env, &.{
            msg_bin,
            "quit",
        });
        defer gpa.free(out_quit);
        var parsed = try ipc.parseResponse(gpa, out_quit);
        defer parsed.deinit();
        if (!parsed.value.ok) return error.ServerQuitFailed;
    }

    // Wait briefly for the detached server to unlink its socket before tearing
    // down `xdg_dir`.
    const quit_deadline = std.Io.Clock.awake.now(io).addDuration(
        .fromMilliseconds(500),
    );
    while (std.Io.Clock.awake.now(io).nanoseconds < quit_deadline.nanoseconds) {
        _ = std.Io.Dir.statFile(
            std.Io.Dir.cwd(),
            io,
            default_sock,
            .{},
        ) catch break;
        std.Io.sleep(io, .fromMilliseconds(10), .awake) catch break;
    }
}

fn runCliExpectOk(
    gpa: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    argv: []const []const u8,
) ![]u8 {
    const res = try std.process.run(gpa, io, .{
        .argv = argv,
        .environ_map = environ_map,
    });
    defer gpa.free(res.stderr);
    errdefer gpa.free(res.stdout);

    switch (res.term) {
        .exited => |code| {
            if (code != 0) {
                std.log.err(
                    "CLI '{s}' exited with code {d}: {s}",
                    .{ argv[0], code, res.stderr },
                );
                return error.CliCommandFailed;
            }
        },
        .signal, .stopped, .unknown => return error.CliTerminatedAbnormally,
    }
    return res.stdout;
}

fn runCliExpectFail(
    gpa: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    argv: []const []const u8,
) !void {
    const res = try std.process.run(gpa, io, .{
        .argv = argv,
        .environ_map = environ_map,
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    switch (res.term) {
        .exited => |code| {
            if (code == 0) {
                std.log.err(
                    "CLI '{s}' unexpectedly succeeded with code 0",
                    .{argv[0]},
                );
                return error.CliUnexpectedSuccess;
            }
        },
        .signal, .stopped, .unknown => return error.CliTerminatedAbnormally,
    }
}

fn verifyPengPreviewCli(
    gpa: std.mem.Allocator,
    io: std.Io,
    base_env: *const std.process.Environ.Map,
    runner_pid: u32,
) !void {
    std.log.info("Verifying peng-preview headless CLI smoke tests", .{});

    var tmp_buf: [128]u8 = undefined;
    const tmp_dir = try std.mem.print(
        &tmp_buf,
        "/tmp/peng-preview-test-{d}",
        .{runner_pid},
    );
    try std.Io.Dir.createDirPath(std.Io.Dir.cwd(), io, tmp_dir);
    defer std.Io.Dir.deleteTree(std.Io.Dir.cwd(), io, tmp_dir) catch {};

    var env = try base_env.clone(gpa);
    defer env.deinit();
    try env.put("XDG_CACHE_HOME", tmp_dir);
    _ = env.swapRemove("TMUX");
    _ = env.swapRemove("SSH_CLIENT");
    _ = env.swapRemove("SSH_CONNECTION");
    _ = env.swapRemove("SSH_TTY");

    const bin = "./zig-out/bin/peng-preview";
    const img = "testfiles/images/000_0_1024x682.jpg";

    // 1. --help
    {
        const out = try runCliExpectOk(gpa, io, &env, &.{ bin, "--help" });
        defer gpa.free(out);
        if (std.mem.find(u8, out, "Usage: peng-preview") == null) {
            return error.PreviewHelpMissingUsage;
        }
    }

    // 2. -o file output -> readable image at exact aspect-fit dims (160x107)
    {
        var out_buf: [160]u8 = undefined;
        const out_file = try std.mem.print(
            &out_buf,
            "{s}/preview_out.img",
            .{tmp_dir},
        );
        const stdout = try runCliExpectOk(gpa, io, &env, &.{
            bin,
            "--no-thumb-cache",
            "--size",
            "160x120",
            "-o",
            out_file,
            img,
        });
        defer gpa.free(stdout);

        const out_file_z = try gpa.dupeSentinel(u8, out_file, 0);
        defer gpa.free(out_file_z);
        const surf = try sdl.Surface.loadFile(out_file_z);
        defer surf.destroy();
        if (surf.w() != 160 or surf.h() != 107) {
            std.log.err(
                "Expected peng-preview -o 160x107, got {d}x{d}",
                .{ surf.w(), surf.h() },
            );
            return error.PreviewOutputDimsMismatch;
        }
    }

    // 3. Kitty direct PNG (--protocol kitty-direct)
    {
        const out = try runCliExpectOk(gpa, io, &env, &.{
            bin,
            "--no-thumb-cache",
            "--protocol",
            "kitty-direct",
            "--size",
            "64x48",
            img,
        });
        defer gpa.free(out);
        if (!std.mem.startsWith(u8, out, "\x1b_G") or
            std.mem.find(u8, out, "f=100") == null or
            !std.mem.endsWith(u8, out, "\x1b\\"))
        {
            return error.PreviewInvalidKittyOutput;
        }
    }

    // 4. Sixel (--protocol sixel)
    {
        const out = try runCliExpectOk(gpa, io, &env, &.{
            bin,
            "--no-thumb-cache",
            "--protocol",
            "sixel",
            "--size",
            "64x48",
            img,
        });
        defer gpa.free(out);
        if (!std.mem.startsWith(u8, out, "\x1bP") or
            !std.mem.endsWith(u8, out, "\x1b\\"))
        {
            return error.PreviewInvalidSixelOutput;
        }
    }

    // 5. iTerm2 (--protocol iterm2)
    {
        const out = try runCliExpectOk(gpa, io, &env, &.{
            bin,
            "--no-thumb-cache",
            "--protocol",
            "iterm2",
            "--size",
            "64x48",
            img,
        });
        defer gpa.free(out);
        if (!std.mem.startsWith(u8, out, "\x1b]1337;File=") or
            !std.mem.endsWith(u8, out, "\x07"))
        {
            return error.PreviewInvalidIterm2Output;
        }
    }

    // 6. Halfblocks (--protocol=halfblocks --cells=16x8)
    {
        const out = try runCliExpectOk(gpa, io, &env, &.{
            bin,
            "--no-thumb-cache",
            "--protocol=halfblocks",
            "--cells=16x8",
            img,
        });
        defer gpa.free(out);
        if (std.mem.find(u8, out, "\xe2\x96\x80") == null or
            std.mem.find(u8, out, "\x1b[38;2;") == null)
        {
            return error.PreviewInvalidHalfblocksOutput;
        }
    }

    // 7. Missing image returns non-zero exit code
    try runCliExpectFail(gpa, io, &env, &.{
        bin,
        "--no-thumb-cache",
        "--protocol",
        "halfblocks",
        "testfiles/images/does_not_exist.jpg",
    });
}

fn verifyPengPrecacheCli(
    gpa: std.mem.Allocator,
    io: std.Io,
    base_env: *const std.process.Environ.Map,
    runner_pid: u32,
) !void {
    std.log.info("Verifying peng-precache headless CLI smoke tests", .{});

    const bin = "./zig-out/bin/peng-precache";

    // 1. Platform-independent CLI checks (--help and invalid --thumb-cache)
    {
        const out = try runCliExpectOk(gpa, io, base_env, &.{ bin, "--help" });
        defer gpa.free(out);
        if (std.mem.find(u8, out, "Usage: peng-precache") == null) {
            return error.PrecacheHelpMissingUsage;
        }
    }
    try runCliExpectFail(gpa, io, base_env, &.{
        bin,
        "--thumb-cache",
        "off",
        "testfiles/images",
    });

    if (builtin.os.tag != .linux and builtin.os.tag != .freebsd) {
        std.log.info(
            "Skipping Freedesktop thumbnail precache write test on {s}",
            .{@tagName(builtin.os.tag)},
        );
        return;
    }

    var cache_buf: [128]u8 = undefined;
    const cache_dir = try std.mem.print(
        &cache_buf,
        "/tmp/peng-precache-cache-{d}",
        .{runner_pid},
    );
    // Freedesktop spec excludes `/tmp` from thumbnailing, so stage fixture
    // copies inside `testfiles/current-run/` and clean up on exit.
    var imgs_buf: [160]u8 = undefined;
    const imgs_dir = try std.mem.print(
        &imgs_buf,
        "testfiles/current-run/precache-imgs-{d}",
        .{runner_pid},
    );

    try std.Io.Dir.createDirPath(std.Io.Dir.cwd(), io, cache_dir);
    defer std.Io.Dir.deleteTree(std.Io.Dir.cwd(), io, cache_dir) catch {};
    try std.Io.Dir.createDirPath(std.Io.Dir.cwd(), io, imgs_dir);
    defer std.Io.Dir.deleteTree(std.Io.Dir.cwd(), io, imgs_dir) catch {};

    const fixtures = [_][]const u8{
        "000_0_1024x682.jpg",
        "001_1_1024x682.jpg",
    };
    for (fixtures) |name| {
        const src = try gpa.print("testfiles/images/{s}", .{name});
        defer gpa.free(src);
        const dst = try gpa.print("{s}/{s}", .{ imgs_dir, name });
        defer gpa.free(dst);
        try std.Io.Dir.copyFile(
            std.Io.Dir.cwd(),
            src,
            std.Io.Dir.cwd(),
            dst,
            io,
            .{},
        );
    }

    var env = try base_env.clone(gpa);
    defer env.deinit();
    try env.put("XDG_CACHE_HOME", cache_dir);

    // 2. First pass writes 2 Freedesktop PNG thumbnails to normal/
    {
        const out = try runCliExpectOk(gpa, io, &env, &.{
            bin,
            "--thumb-cache",
            "all",
            "--thumb-size",
            "normal",
            imgs_dir,
        });
        defer gpa.free(out);
        const expected =
            "2 written, 0 already cached, 0 skipped, 0 failed (2 total)";
        if (std.mem.find(u8, out, expected) == null) {
            std.log.err("Unexpected peng-precache pass 1 output: {s}", .{out});
            return error.PrecacheFirstPassMismatch;
        }
    }

    var normal_buf: [192]u8 = undefined;
    const normal_dir_path = try std.mem.print(
        &normal_buf,
        "{s}/thumbnails/normal",
        .{cache_dir},
    );
    var png_count: usize = 0;
    {
        var dir = try std.Io.Dir.openDir(
            std.Io.Dir.cwd(),
            io,
            normal_dir_path,
            .{ .iterate = true },
        );
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (std.mem.endsWith(u8, entry.name, ".png")) {
                png_count += 1;
            }
        }
    }
    if (png_count != 2) {
        std.log.err(
            "Expected 2 cached thumbnail PNGs, found {d}",
            .{png_count},
        );
        return error.PrecacheFileCountMismatch;
    }

    // 3. Second pass is idempotent (0 written, 2 already cached), exercising
    // `--flag=value` syntax.
    {
        const out = try runCliExpectOk(gpa, io, &env, &.{
            bin,
            "--thumb-cache=all",
            "--thumb-size=normal",
            imgs_dir,
        });
        defer gpa.free(out);
        const expected =
            "0 written, 2 already cached, 0 skipped, 0 failed (2 total)";
        if (std.mem.find(u8, out, expected) == null) {
            std.log.err("Unexpected peng-precache pass 2 output: {s}", .{out});
            return error.PrecacheSecondPassMismatch;
        }
    }
}

const has_posix_pty = builtin.os.tag == .linux or builtin.os.tag.isDarwin();

const pty_c = if (has_posix_pty) struct {
    extern "c" fn posix_openpt(flags: c_int) c_int;
    extern "c" fn grantpt(fd: c_int) c_int;
    extern "c" fn unlockpt(fd: c_int) c_int;
    extern "c" fn ptsname(fd: c_int) ?[*:0]const u8;
    const darwin_tiocswinsz: c_ulong = 0x80087467;
    const darwin_tiocsctty: c_ulong = 0x20007461;
    extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;
} else struct {};

fn setPtyWinsize(fd: std.posix.fd_t, ws: *const std.c.winsize) void {
    if (comptime builtin.os.tag == .linux) {
        _ = std.os.linux.ioctl(
            fd,
            std.os.linux.T.IOCSWINSZ,
            @intFromPtr(ws),
        );
    } else if (comptime builtin.os.tag.isDarwin()) {
        _ = pty_c.ioctl(fd, pty_c.darwin_tiocswinsz, ws);
    }
}

fn setControllingTty(fd: std.posix.fd_t) void {
    if (comptime builtin.os.tag == .linux) {
        _ = std.os.linux.ioctl(fd, std.os.linux.T.IOCSCTTY, 0);
    } else if (comptime builtin.os.tag.isDarwin()) {
        _ = pty_c.ioctl(fd, pty_c.darwin_tiocsctty, @as(c_int, 0));
    }
}

fn writeAllFd(fd: std.posix.fd_t, data: []const u8) !void {
    var written: usize = 0;
    while (written < data.len) {
        const rc = std.c.write(
            fd,
            data[written..].ptr,
            data.len - written,
        );
        if (rc < 0) {
            if (std.posix.errno(rc) == .INTR) continue;
            return error.PtyWriteFailed;
        }
        if (rc == 0) return error.PtyWriteFailed;
        written += @intCast(rc);
    }
}

fn waitpidBlockingRetry(pid: std.c.pid_t, status: *c_int) void {
    while (true) {
        const rc = std.c.waitpid(pid, status, 0);
        if (rc < 0 and std.posix.errno(rc) == .INTR) continue;
        break;
    }
}

fn buildPosixEnvp(
    gpa: std.mem.Allocator,
    env: *const std.process.Environ.Map,
) !struct {
    ptrs: [:null]?[*:0]u8,
    entries: [][:0]u8,

    const Self = @This();

    fn deinit(self: *Self, alloc: std.mem.Allocator) void {
        for (self.entries) |e| alloc.free(e);
        alloc.free(self.entries);
        alloc.free(self.ptrs);
    }
} {
    const count = env.count();
    const entries = try gpa.alloc([:0]u8, count);
    var built: usize = 0;
    errdefer {
        for (entries[0..built]) |e| gpa.free(e);
        gpa.free(entries);
    }
    const ptrs = try gpa.allocSentinel(?[*:0]u8, count, null);
    errdefer gpa.free(ptrs);

    var it = env.iterator();
    while (it.next()) |kv| {
        const line = try gpa.allocSentinel(
            u8,
            kv.key_ptr.*.len + 1 + kv.value_ptr.*.len,
            0,
        );
        @memcpy(line[0..kv.key_ptr.*.len], kv.key_ptr.*);
        line[kv.key_ptr.*.len] = '=';
        @memcpy(line[kv.key_ptr.*.len + 1 ..], kv.value_ptr.*);
        entries[built] = line;
        ptrs[built] = line.ptr;
        built += 1;
    }
    return .{ .ptrs = ptrs, .entries = entries };
}

fn verifyPengTuiPtySession(
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
) !void {
    if (comptime !has_posix_pty) {
        std.log.info("Skipping peng-tui PTY smoke test on non-POSIX", .{});
        return;
    }

    const open_flags: c_int = @intCast(@backingInt(std.c.O{
        .ACCMODE = .RDWR,
        .NOCTTY = true,
    }));
    const master_raw = pty_c.posix_openpt(open_flags);
    if (master_raw < 0) {
        std.log.warn(
            "Skipping peng-tui PTY smoke test: posix_openpt unavailable",
            .{},
        );
        return;
    }
    const master: std.posix.fd_t = @intCast(master_raw);
    defer _ = std.c.close(master);

    if (pty_c.grantpt(master) != 0 or pty_c.unlockpt(master) != 0) {
        return error.PtySetupFailed;
    }
    const slave_name = pty_c.ptsname(master) orelse return error.PtyNameFailed;

    const ws: std.c.winsize = .{
        .row = 24,
        .col = 80,
        .xpixel = 640,
        .ypixel = 384,
    };
    setPtyWinsize(master, &ws);

    var out_pipe: [2]std.posix.fd_t = undefined;
    if (std.c.pipe(&out_pipe) != 0) return error.PipeFailed;
    defer _ = std.c.close(out_pipe[0]);
    var write_fd_open = true;
    defer if (write_fd_open) {
        _ = std.c.close(out_pipe[1]);
    };

    var envp = try buildPosixEnvp(gpa, env);
    defer envp.deinit(gpa);

    const bin_z: [*:0]const u8 = "./zig-out/bin/peng-tui";
    const argv = [_:null]?[*:0]const u8{
        bin_z,
        "--protocol=halfblocks",
        "--no-thumb-cache",
        "testfiles/images/000_0_1024x682.jpg",
    };

    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        _ = std.c.close(master);
        _ = std.c.close(out_pipe[0]);
        _ = std.c.setsid();

        const slave = std.c.open(slave_name, .{ .ACCMODE = .RDWR });
        if (slave < 0) std.c._exit(125);
        setControllingTty(slave);
        _ = std.c.dup2(slave, 0);
        _ = std.c.dup2(out_pipe[1], 1);
        const devnull = std.c.open("/dev/null", .{ .ACCMODE = .WRONLY });
        if (devnull >= 0) {
            _ = std.c.dup2(devnull, 2);
            if (devnull > 2) _ = std.c.close(devnull);
        }
        if (slave > 2) _ = std.c.close(slave);
        if (out_pipe[1] > 2) _ = std.c.close(out_pipe[1]);

        _ = std.c.execve(bin_z, &argv, envp.ptrs.ptr);
        std.c._exit(127);
    }

    _ = std.c.close(out_pipe[1]);
    write_fd_open = false;

    var child_reaped = false;
    defer if (!child_reaped) {
        _ = std.c.kill(pid, .KILL);
        var st: c_int = 0;
        waitpidBlockingRetry(pid, &st);
    };

    var pty_out: std.ArrayList(u8) = .empty;
    defer pty_out.deinit(gpa);
    var stdout_out: std.ArrayList(u8) = .empty;
    defer stdout_out.deinit(gpa);

    var da1_replied = false;
    var sent_pick = false;
    var sent_quit = false;
    var pipe_eof = false;

    const deadline = std.Io.Clock.awake.now(io).addDuration(.fromSeconds(10));
    var buf: [4096]u8 = undefined;
    var child_status: c_int = 0;

    while (std.Io.Clock.awake.now(io).nanoseconds < deadline.nanoseconds) {
        var pfds = [_]std.c.pollfd{
            .{ .fd = master, .events = std.c.POLL.IN, .revents = 0 },
            .{
                .fd = if (pipe_eof) -1 else out_pipe[0],
                .events = std.c.POLL.IN,
                .revents = 0,
            },
        };
        const rc = std.c.poll(&pfds, pfds.len, 25);
        var made_progress = false;
        if (rc > 0) {
            if ((pfds[0].revents & std.c.POLL.IN) != 0) {
                const n = std.c.read(master, &buf, buf.len);
                if (n > 0) {
                    try pty_out.appendSlice(gpa, buf[0..@intCast(n)]);
                    made_progress = true;
                }
            }
            if ((pfds[1].revents & std.c.POLL.IN) != 0) {
                const n = std.c.read(out_pipe[0], &buf, buf.len);
                if (n > 0) {
                    try stdout_out.appendSlice(gpa, buf[0..@intCast(n)]);
                    made_progress = true;
                } else if (n == 0) {
                    pipe_eof = true;
                }
            } else if ((pfds[1].revents &
                (std.c.POLL.HUP | std.c.POLL.ERR | std.c.POLL.NVAL)) != 0)
            {
                pipe_eof = true;
            }
        }

        if (!da1_replied and
            (std.mem.find(u8, pty_out.items, "\x1b[c") != null or
                std.mem.find(u8, pty_out.items, "\x1b[0c") != null))
        {
            try writeAllFd(master, "\x1b[?62c");
            da1_replied = true;
            made_progress = true;
        }

        if (!sent_pick and
            std.mem.find(u8, pty_out.items, "\x1b[?1049h") != null and
            std.mem.find(u8, pty_out.items, "000_0_1024x682.jpg") != null and
            std.mem.find(u8, pty_out.items, "\xe2\x96\x80") != null)
        {
            try writeAllFd(master, "z");
            sent_pick = true;
            made_progress = true;
        }

        if (sent_pick and !sent_quit and
            std.mem.find(u8, pty_out.items, "Flagged as Pick") != null)
        {
            try writeAllFd(master, "q");
            sent_quit = true;
            made_progress = true;
        }

        const wpid = std.c.waitpid(pid, &child_status, std.c.W.NOHANG);
        if (wpid == pid) {
            child_reaped = true;
            break;
        }
        if (rc > 0 and !made_progress) {
            std.Io.sleep(io, .fromMilliseconds(10), .awake) catch |err| {
                std.log.debug(
                    "Test runner poll sleep interrupted: {}",
                    .{err},
                );
            };
        }
    }

    if (!child_reaped) {
        std.log.err(
            "peng-tui PTY smoke timed out (da1={}, pick={}, quit={})",
            .{ da1_replied, sent_pick, sent_quit },
        );
        return error.TuiPtyTimeout;
    }

    // Drain any buffered bytes remaining on the PTY master (e.g. final
    // `\x1b[?1049l` alt-screen teardown) and stdout pipe after child exit.
    while (true) {
        var master_pfd = [_]std.c.pollfd{.{
            .fd = master,
            .events = std.c.POLL.IN,
            .revents = 0,
        }};
        const prc = std.c.poll(&master_pfd, 1, 0);
        if (prc < 0 and std.posix.errno(prc) == .INTR) continue;
        if (prc <= 0 or (master_pfd[0].revents & std.c.POLL.IN) == 0) break;
        const n = std.c.read(master, &buf, buf.len);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) break;
        try pty_out.appendSlice(gpa, buf[0..@intCast(n)]);
    }
    while (!pipe_eof) {
        const n = std.c.read(out_pipe[0], &buf, buf.len);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) break;
        try stdout_out.appendSlice(gpa, buf[0..@intCast(n)]);
    }

    if (!std.c.W.IFEXITED(@bitCast(child_status)) or
        std.c.W.EXITSTATUS(@bitCast(child_status)) != 0)
    {
        std.log.err("peng-tui exited with status {d}", .{child_status});
        return error.TuiPtyExitFailure;
    }
    if (!sent_pick or !sent_quit) {
        return error.TuiPtyMissingInteractiveSteps;
    }
    if (std.mem.find(u8, pty_out.items, "\x1b[?1049l") == null) {
        return error.TuiPtyMissingAltScreenTeardown;
    }
    if (std.mem.find(u8, stdout_out.items, "PICK\t") == null or
        std.mem.find(u8, stdout_out.items, "000_0_1024x682.jpg") == null)
    {
        std.log.err(
            "Expected PICK TSV on peng-tui stdout, got: '{s}'",
            .{stdout_out.items},
        );
        return error.TuiPtyMissingPickTsv;
    }
}

fn verifyPengTuiCli(
    gpa: std.mem.Allocator,
    io: std.Io,
    base_env: *const std.process.Environ.Map,
) !void {
    std.log.info("Verifying peng-tui headless CLI and PTY smoke tests", .{});

    var env = try base_env.clone(gpa);
    defer env.deinit();
    try env.put("TERM", "xterm-256color");
    try env.put("COLORTERM", "truecolor");
    _ = env.swapRemove("TMUX");
    _ = env.swapRemove("SSH_CLIENT");
    _ = env.swapRemove("SSH_CONNECTION");
    _ = env.swapRemove("SSH_TTY");

    const bin = "./zig-out/bin/peng-tui";

    // 1. --help
    {
        const out = try runCliExpectOk(gpa, io, &env, &.{ bin, "--help" });
        defer gpa.free(out);
        if (std.mem.find(u8, out, "Usage: peng-tui") == null) {
            return error.TuiHelpMissingUsage;
        }
    }

    // 2. Invalid CLI flag and unexpected inline boolean value exit non-zero
    try runCliExpectFail(gpa, io, &env, &.{ bin, "--bogus-flag-xyz" });
    try runCliExpectFail(gpa, io, &env, &.{ bin, "--help=1" });

    // 3. Full headless GPU + vaxis PTY session (render, pick, quit, TSV stdout)
    try verifyPengTuiPtySession(gpa, io, &env);
}

/// Visual regression and integration test harness runner that executes automated
/// IPC test sequences and compares screenshots against goldens.
pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    var args_it = try std.process.Args.Iterator.initAllocator(
        init.minimal.args,
        gpa,
    );
    defer args_it.deinit();
    _ = args_it.next(); // skip argv[0]

    var update_baselines = false;
    var max_tolerance_pct: f64 = 0.25;

    while (args_it.next()) |arg| {
        const tok = FlagToken.split(arg);
        if (tok.is("--help") or tok.is("-h")) {
            if (tok.inline_value != null) {
                std.log.err("Flag {s} does not take a value.", .{tok.name});
                std.process.exit(1);
            }
            const help_text =
                \\Peng Visual Integration Test Runner
                \\
                \\Usage:
                \\  zig build test -- [options]
                \\
                \\Options:
                \\  -h, --help           Show this help message and exit
                \\  --update-baselines   Update golden baseline screenshots
                \\  --tolerance <pct>    Max pixel diff % (default: 0.25)
                \\  --max-diff-pct <pct> Alias for --tolerance
                \\
            ;
            std.debug.print("{s}", .{help_text});
            return;
        } else if (tok.is("--update-baselines")) {
            if (tok.inline_value != null) {
                std.log.err("Flag {s} does not take a value.", .{tok.name});
                std.process.exit(1);
            }
            update_baselines = true;
        } else if (tok.is("--max-diff-pct") or tok.is("--tolerance")) {
            const val_str = tok.nextValue(&args_it) orelse {
                std.log.err("Missing value for {s} flag.", .{tok.name});
                std.process.exit(1);
            };
            const val = std.fmt.parseFloat(f64, val_str) catch |err| {
                std.log.err(
                    "Invalid float value '{s}' for {s}: {}",
                    .{ val_str, tok.name, err },
                );
                std.process.exit(1);
            };
            if (!std.math.isFinite(val) or val < 0.0 or val > 100.0) {
                std.log.err(
                    "Invalid {s} value '{s}': expected 0..100.",
                    .{ tok.name, val_str },
                );
                std.process.exit(1);
            }
            max_tolerance_pct = val;
        } else if (std.mem.eql(u8, arg, "--")) {
            if (args_it.next()) |extra| {
                std.log.err(
                    "Unexpected argument: {s}. Use --help for usage.",
                    .{extra},
                );
                std.process.exit(1);
            }
            break;
        } else if (FlagToken.isFlag(arg)) {
            std.log.err("Unknown flag: {s}. Use --help for usage.", .{arg});
            std.process.exit(1);
        } else {
            std.log.err(
                "Unexpected argument: {s}. Use --help for usage.",
                .{arg},
            );
            std.process.exit(1);
        }
    }

    const runner_pid: u32 = if (builtin.os.tag == .windows)
        0
    else
        @intCast(std.posix.system.getpid());
    var custom_sock_buf: [128]u8 = undefined;
    const requested_sock_path = try std.mem.print(
        &custom_sock_buf,
        "/tmp/peng-test-{d}.sock",
        .{runner_pid},
    );
    var custom_lock_buf: [140]u8 = undefined;
    const requested_lock_path = try std.mem.print(
        &custom_lock_buf,
        "{s}.lock",
        .{requested_sock_path},
    );
    defer {
        std.Io.Dir.deleteFile(
            std.Io.Dir.cwd(),
            init.io,
            requested_sock_path,
        ) catch {};
        std.Io.Dir.deleteFile(
            std.Io.Dir.cwd(),
            init.io,
            requested_lock_path,
        ) catch {};
    }

    // Spawn peng in headless mode with an explicit --socket path
    var child = try std.process.spawn(init.io, .{
        .argv = &[_][]const u8{
            "./zig-out/bin/peng",
            "--headless",
            "--test-mode",
            "--socket",
            requested_sock_path,
            "testfiles/images/000_0_1024x682.jpg",
        },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .inherit,
    });
    defer {
        if (child.id != null) {
            child.kill(init.io);
        }
    }

    // Read socket path from stdout
    var read_buf: [4096]u8 = undefined;
    var stdout_file_reader = std.Io.File.Reader.init(child.stdout.?, init.io, &read_buf);
    const stdout_stream = &stdout_file_reader.interface;

    var socket_path_buf: [256]u8 = undefined;
    var socket_path: []const u8 = "";

    while (try stdout_stream.takeDelimiter('\n')) |line| {
        if (std.mem.find(u8, line, "IPC socket: ")) |idx| {
            const raw_path = std.mem.trim(u8, line[idx + "IPC socket: ".len ..], " \t\r\n");
            if (raw_path.len <= socket_path_buf.len) {
                @memcpy(socket_path_buf[0..raw_path.len], raw_path);
                socket_path = socket_path_buf[0..raw_path.len];
            }
            break;
        }
    }

    if (socket_path.len == 0) {
        std.log.err("Failed to obtain IPC socket path from peng", .{});
        return error.SocketPathNotFound;
    }
    if (!std.mem.eql(u8, socket_path, requested_sock_path)) {
        std.log.err(
            "Expected custom IPC socket '{s}', got '{s}'",
            .{ requested_sock_path, socket_path },
        );
        return error.SocketPathMismatch;
    }

    std.log.info("Test runner connected to IPC socket: {s}", .{socket_path});

    // Initialize SDL3 for image loading
    if (!sdl.init(0)) {
        std.log.err("SDL_Init failed", .{});
        return error.SDLInitFailed;
    }
    var sdl_initialized = true;
    defer if (sdl_initialized) sdl.quit();

    const base_dir = "testfiles/golden-screenshots";
    const run_dir = "testfiles/current-run";

    // Recreate current-run dir
    if (std.Io.Dir.openDir(std.Io.Dir.cwd(), init.io, run_dir, .{ .iterate = true })) |dir| {
        var it = std.Io.Dir.iterate(dir);
        while (it.next(init.io) catch |err| blk: {
            std.log.warn("Iterating run dir failed: {}", .{err});
            break :blk null;
        }) |entry| {
            std.Io.Dir.deleteFile(dir, init.io, entry.name) catch |err| {
                std.log.warn("Deleting old file '{s}' failed: {}", .{ entry.name, err });
            };
        }
        std.Io.Dir.close(dir, init.io);
    } else |err| {
        std.log.warn("Could not open existing run dir '{s}': {}", .{ run_dir, err });
    }
    std.Io.Dir.createDirPath(std.Io.Dir.cwd(), init.io, base_dir) catch |err| {
        std.log.err("Failed to create base dir '{s}': {}", .{ base_dir, err });
    };
    std.Io.Dir.createDirPath(std.Io.Dir.cwd(), init.io, run_dir) catch |err| {
        std.log.err("Failed to create run dir '{s}': {}", .{ run_dir, err });
    };

    const harness: Harness = .{
        .allocator = gpa,
        .io = init.io,
        .sock = socket_path,
        .base = base_dir,
        .run = run_dir,
        .update = update_baselines,
        .tolerance = max_tolerance_pct,
    };

    var steps_with_discrepancies: usize = 0;

    // Initial Render
    {
        try harness.send("wait_load");
        if (try harness.verify("init.png", "init.png")) {
            steps_with_discrepancies += 1;
        }
    }

    // Zoom & Pan
    {
        try harness.send("zoom 2.0");
        try harness.send("pan 50 -30");
        if (try harness.verify("zoom_pan.png", "zoom_pan.png")) {
            steps_with_discrepancies += 1;
        }
    }

    // Adjustments
    {
        try harness.send("reset_view");
        try harness.send("adjust 0.3 1.4");
        if (try harness.verify("adjust.png", "adjust.png")) {
            steps_with_discrepancies += 1;
        }
        // Verify Before/After comparison: compare on matches unadjusted
        // init.png baseline.
        try harness.send("compare on");
        if (try harness.verify("adjust_compare_before.png", "init.png")) {
            steps_with_discrepancies += 1;
        }
        // Verify compare off restores adjusted rendering.
        try harness.send("compare off");
        if (try harness.verify("adjust_compare_after.png", "adjust.png")) {
            steps_with_discrepancies += 1;
        }
    }

    // Scaling Filters (Downscaled 0.75x so Lanczos3 and Mitchell kernels both
    // resample non-trivially and differ from linear 1:1 init.png)
    {
        try harness.send("reset_adjustments");
        try harness.send("zoom 0.75");
        try harness.send("filter mitchell");
        if (try harness.verify("filter_mitchell.png", "filter_mitchell.png")) {
            steps_with_discrepancies += 1;
        }
        try harness.send("filter lanczos3");
        if (try harness.verify("filter_lanczos3.png", "filter_lanczos3.png")) {
            steps_with_discrepancies += 1;
        }
        try harness.expectDifferent(
            base_dir,
            "init.png",
            run_dir,
            "filter_lanczos3.png",
            5.0,
        );
        try harness.expectDifferent(
            run_dir,
            "filter_mitchell.png",
            run_dir,
            "filter_lanczos3.png",
            0.5,
        );
        try harness.send("reset_view");
        try harness.send("filter linear");
    }

    // Magnified Resampling & Neural Upscaling Filters (> 100% Zoom)
    // Exercises shaders gated behind is_magnified (FSR 1.0, Tiny CNN,
    // Pixel Art, Lanczos3).
    {
        try harness.send("zoom 2.5");
        try harness.send("pan 100 -50");

        try harness.send("filter lanczos3");
        if (try harness.verify(
            "filter_lanczos3_zoom.png",
            "filter_lanczos3_zoom.png",
        )) {
            steps_with_discrepancies += 1;
        }

        try harness.send("filter fsr");
        if (try harness.verify("filter_fsr_zoom.png", "filter_fsr_zoom.png")) {
            steps_with_discrepancies += 1;
        }

        try harness.send("filter tiny_cnn");
        if (try harness.verify(
            "filter_tiny_cnn_zoom.png",
            "filter_tiny_cnn_zoom.png",
        )) {
            steps_with_discrepancies += 1;
        }

        try harness.send("filter pixel_art");
        if (try harness.verify(
            "filter_pixel_art_zoom.png",
            "filter_pixel_art_zoom.png",
        )) {
            steps_with_discrepancies += 1;
        }

        try harness.send("reset_view");
        try harness.send("filter linear");
    }

    // Scale / Fit Modes
    {
        try harness.send("scale crop");
        if (try harness.verify("scale_crop.png", "scale_crop.png")) {
            steps_with_discrepancies += 1;
        }
        // Use an 812x1024 portrait image taller than the 1024x768 viewport so
        // `scale none` (1:1) differs visibly from `scale full` (0.75x fit).
        try harness.send("scale full");
        try harness.send("open testfiles/images/023_23_812x1024.jpg");
        try harness.send("wait_load");
        try harness.captureOnly("scale_fit_tall.png");
        try harness.send("scale none");
        if (try harness.verify("scale_original.png", "scale_original.png")) {
            steps_with_discrepancies += 1;
        }
        try harness.expectDifferent(
            run_dir,
            "scale_fit_tall.png",
            run_dir,
            "scale_original.png",
            5.0,
        );
        try harness.expectDifferent(
            base_dir,
            "init.png",
            run_dir,
            "scale_original.png",
            5.0,
        );
        try harness.send("scale full");
        try harness.send("open testfiles/images/000_0_1024x682.jpg");
        try harness.send("wait_load");
    }

    // Action Palette
    {
        try harness.send("palette action");
        if (try harness.verify("palette_action.png", "palette_action.png")) {
            steps_with_discrepancies += 1;
        }
    }

    // Action Palette Search ("filterh")
    {
        try harness.send("palette action filterh");
        if (try harness.verify(
            "palette_action_search.png",
            "palette_action_search.png",
        )) {
            steps_with_discrepancies += 1;
        }
    }

    // Files Palette
    {
        try harness.send("palette files");
        if (try harness.verify("palette_files.png", "palette_files.png")) {
            steps_with_discrepancies += 1;
        }
    }

    // Slideshow Palette
    {
        try harness.send("palette slideshow");
        if (try harness.verify(
            "palette_slideshow.png",
            "palette_slideshow.png",
        )) {
            steps_with_discrepancies += 1;
        }
    }

    // Navigation (Next, Prev & Open)
    {
        try harness.send("palette none");
        try harness.send("next");
        try harness.send("wait_load");
        if (try harness.verify("next_image.png", "next_image.png")) {
            steps_with_discrepancies += 1;
        }
        try harness.send("prev");
        try harness.send("wait_load");
        if (try harness.verify("prev_image.png", "init.png")) {
            steps_with_discrepancies += 1;
        }
        try harness.send("zoom 2.0");
        try harness.send("open testfiles/images/001_1_1024x682.jpg");
        try harness.send("wait_load");
        if (try harness.verify("open_image.png", "next_image.png")) {
            steps_with_discrepancies += 1;
        }
    }

    // Title Overlay
    {
        try harness.send("title");
        if (try harness.verify(
            "title_toggle_on.png",
            "title_overlay_on.png",
        )) {
            steps_with_discrepancies += 1;
        }
        try harness.send("title toggle");
        if (try harness.verify(
            "title_toggle_off.png",
            "title_overlay_off.png",
        )) {
            steps_with_discrepancies += 1;
        }
        try harness.send("title true");
        if (try harness.verify(
            "title_explicit_on.png",
            "title_overlay_on.png",
        )) {
            steps_with_discrepancies += 1;
        }
        try harness.send("title false");
        if (try harness.verify(
            "title_explicit_off.png",
            "title_overlay_off.png",
        )) {
            steps_with_discrepancies += 1;
        }
    }

    // Snackbar Overlay Tests
    {
        // 1. Explicitly enable snackbar notifications in test mode
        // (triggers .testing rule -> "Test Notification").
        try harness.send("snackbar true");
        if (try harness.verify(
            "snackbar_centered.png",
            "snackbar_centered.png",
        )) {
            steps_with_discrepancies += 1;
        }

        // 2. Turn title ON -> Side-by-side Test (Title on left, Snackbar on
        // right, group centered).
        try harness.send("title true");
        if (try harness.verify(
            "snackbar_with_title.png",
            "snackbar_with_title.png",
        )) {
            steps_with_discrepancies += 1;
        }

        // 3. Dismissal & Settlement Test
        try harness.send("snackbar false");
        try harness.send("title false");
        if (try harness.verify(
            "snackbar_dismissed.png",
            "title_overlay_off.png",
        )) {
            steps_with_discrepancies += 1;
        }
    }

    // Windowless / Borderless IPC Tests
    {
        try harness.send("windowless true");
        try harness.send("windowless false");
        try harness.send("windowless");
        try harness.send("borderless toggle");
        try harness.send("borderless on");
        try harness.send("borderless off");
    }

    // Edit Side Panel Tests
    {
        // 1. Open edit side panel and verify docked layout and typography
        try harness.send("edit on");
        if (try harness.verify("edit_panel_open.png", "edit_panel_open.png")) {
            steps_with_discrepancies += 1;
        }

        // 2. Test toggling, resetting, and closing
        try harness.send("edit toggle");
        try harness.send("edit toggle");
        try harness.send("edit reset");
        try harness.send("edit off");
    }

    // Classification & Filter View Tests
    {
        // Reset state
        try harness.send("reset_view");
        try harness.send("view default");
        try harness.send("title false");
        try harness.send("palette none");

        // 1. Pick current image and verify title overlay with [ PICK ] badge
        try harness.send("pick");
        try harness.send("title true");
        if (try harness.verify(
            "title_overlay_pick.png",
            "title_overlay_pick.png",
        )) {
            steps_with_discrepancies += 1;
        }

        // 2. Switch to 'view picks' and verify title overlay with [ PICK ]
        // and [ PICKS ONLY ] badges.
        try harness.send("view picks");
        if (try harness.verify(
            "title_overlay_view_picks.png",
            "title_overlay_view_picks.png",
        )) {
            steps_with_discrepancies += 1;
        }
        try harness.send("title false");

        // 3. Switch to 'view rejects' (0 images match) -> verify informative
        // empty filter canvas.
        try harness.send("view rejects");
        if (try harness.verify(
            "empty_filter_rejects.png",
            "empty_filter_rejects.png",
        )) {
            steps_with_discrepancies += 1;
        }

        // 4. In All view, advance to next image and reject it, then open
        // palette files to verify badges.
        try harness.send("view all");
        try harness.send("next");
        try harness.send("wait_load");
        try harness.send("reject");
        try harness.send("palette files");
        if (try harness.verify(
            "palette_files_classified.png",
            "palette_files_classified.png",
        )) {
            steps_with_discrepancies += 1;
        }
        try harness.send("palette none");

        // 5. Query JSON selections, clear all classifications via
        // clear_selections, and restore default view.
        try harness.expectSelections(
            &[_][]const u8{"testfiles/images/001_1_1024x682.jpg"},
            &[_][]const u8{"testfiles/images/002_2_1024x682.jpg"},
        );
        try harness.send("clear_selections");
        try harness.expectSelections(&[_][]const u8{}, &[_][]const u8{});
        try harness.send("prev");
        try harness.send("wait_load");
        try harness.send("view default");
    }

    // CBZ Archive End-to-End Loading & Page Navigation (testfiles/sample.cbz)
    {
        try harness.send("open testfiles/sample.cbz");
        try harness.send("wait_load");
        if (try harness.verify("cbz_page_0.png", "init.png")) {
            steps_with_discrepancies += 1;
        }
        try harness.send("next");
        try harness.send("wait_load");
        if (try harness.verify("cbz_page_1.png", "next_image.png")) {
            steps_with_discrepancies += 1;
        }
        try harness.send("prev");
        try harness.send("wait_load");
        if (try harness.verify("cbz_page_0_back.png", "init.png")) {
            steps_with_discrepancies += 1;
        }
    }

    // Safety Validation Tests
    {
        try harness.expectFailure("zoom nan");
        try harness.expectFailure("zoom inf");
        try harness.expectFailure("zoom -inf");
        try harness.expectFailure("pan nan 1.0");
        try harness.expectFailure("pan 1.0 inf");
        try harness.expectFailure("adjust nan 1.0");
        try harness.expectFailure("title invalid");
        try harness.expectFailure("snackbar invalid");
        try harness.expectFailure("windowless invalid");
        try harness.expectFailure("borderless invalid");
        try harness.expectFailure("edit invalid");
        try harness.expectFailure("filter invalid");
        try harness.expectFailure("view invalid");
        try harness.expectFailure("scale invalid");
        try harness.expectFailure("manga invalid");
        try harness.expectFailure("palette invalid");
        try harness.expectFailure("thumb invalid");
        try harness.expectFailure("compare invalid");
        try harness.expectFailure("preview");
        try harness.expectFailure(
            "preview testfiles/images/does_not_exist.jpg",
        );
        try harness.expectFailure(
            "open testfiles/images/does_not_exist.jpg",
        );

        // Generate a 513-character screenshot path
        var long_path_buf: [520]u8 = undefined;
        @memset(&long_path_buf, 'a');
        const long_cmd = try gpa.print(
            "screenshot {s}",
            .{long_path_buf[0..513]},
        );
        defer gpa.free(long_cmd);
        try harness.expectFailure(long_cmd);
    }

    // Quit
    try harness.send("quit");

    const term = try child.wait(init.io);
    child.id = null;
    switch (term) {
        .exited => |code| {
            if (code != 0) {
                std.log.err("peng child exited with code {d}", .{code});
                return error.ChildExitedWithError;
            }
        },
        else => {
            std.log.err("peng child terminated abnormally: {}", .{term});
            return error.ChildTerminatedAbnormally;
        },
    }

    try verifyServerModeAndAutoSpawn(
        gpa,
        init.io,
        init.environ_map,
        runner_pid,
    );
    try verifyPengPreviewCli(gpa, init.io, init.environ_map, runner_pid);
    try verifyPengPrecacheCli(gpa, init.io, init.environ_map, runner_pid);

    // Tear down SDL before spawning the POSIX PTY child for `peng-tui` so
    // `fork()` runs cleanly in a single-threaded process.
    sdl.quit();
    sdl_initialized = false;
    try verifyPengTuiCli(gpa, init.io, init.environ_map);

    if (steps_with_discrepancies > 0) {
        std.log.err(
            "Visual integration tests completed all steps with {d} step(s) " ++
                "containing visual discrepancies (diff PNGs saved to {s}).",
            .{ steps_with_discrepancies, run_dir },
        );
        return error.VisualRegressionMismatch;
    }

    std.log.info("All visual integration tests completed successfully!", .{});
}
