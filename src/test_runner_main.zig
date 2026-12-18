const builtin = @import("builtin");
const ipc = @import("ipc");
const sdl = @import("sdl");
const std = @import("std");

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
                    "({d:.3}% > max tolerance {d:.1}%)",
                .{ mismatched_pixels, pct, max_tolerance_pct },
            );
        } else {
            std.log.warn(
                "Visual discrepancy found: {d} pixels differ " ++
                    "({d:.3}% <= tolerance {d:.1}%)",
                .{ mismatched_pixels, pct, max_tolerance_pct },
            );
        }
        return CompareResult{
            .mismatched_pixels = mismatched_pixels,
            .pct = pct,
        };
    }

    return CompareResult{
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
};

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

    // 4b. Verify Kitty terminal preview (with --clear) while hidden
    {
        const out_prev = try runPengMsg(gpa, io, &env, &.{
            msg_bin,
            "preview",
            "--protocol",
            "kitty",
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

/// Visual regression and integration test harness runner that executes automated
/// IPC test sequences and compares screenshots against goldens.
pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    var args_it = try std.process.Args.Iterator.initAllocator(init.minimal.args, gpa);
    defer args_it.deinit();

    var update_baselines = false;
    var max_tolerance_pct: f64 = 2.0;

    while (args_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            const help_text =
                \\Peng Visual Integration Test Runner
                \\
                \\Usage:
                \\  zig build test -- [options]
                \\
                \\Options:
                \\  -h, --help           Show this help message and exit
                \\  --update-baselines   Update golden baseline screenshots
                \\  --tolerance <pct>    Max allowed pixel diff pct (default: 2.0%)
                \\  --max-diff-pct <pct> Alias for --tolerance
                \\
            ;
            std.debug.print("{s}", .{help_text});
            return;
        } else if (std.mem.eql(u8, arg, "--update-baselines")) {
            update_baselines = true;
        } else if (std.mem.eql(u8, arg, "--max-diff-pct") or std.mem.eql(u8, arg, "--tolerance")) {
            if (args_it.next()) |val_str| {
                if (std.fmt.parseFloat(f64, val_str)) |val| {
                    max_tolerance_pct = val;
                } else |err| {
                    std.log.warn(
                        "Invalid float value '{s}' for --tolerance: {}",
                        .{ val_str, err },
                    );
                }
            }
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
    defer sdl.quit();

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

    // Scaling Filters (Standard / Fit-to-Window)
    {
        try harness.send("reset_adjustments");
        try harness.send("filter mitchell");
        if (try harness.verify("filter_mitchell.png", "filter_mitchell.png")) {
            steps_with_discrepancies += 1;
        }
        try harness.send("filter lanczos3");
        if (try harness.verify("filter_lanczos3.png", "filter_lanczos3.png")) {
            steps_with_discrepancies += 1;
        }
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
        try harness.send("scale none");
        if (try harness.verify("scale_original.png", "scale_original.png")) {
            steps_with_discrepancies += 1;
        }
        try harness.send("scale full");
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
