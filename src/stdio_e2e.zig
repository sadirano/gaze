//! The real executables, writing to a reader that is already gone.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const stdio = @import("stdio.zig");

const Outcome = struct { code: u8, stderr: []const u8 };

fn renderPayload(a: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, argv: []const []const u8, payload: []const u8) !std.process.RunResult {
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .environ_map = env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .create_no_window = true,
    });
    defer child.kill(io);
    try child.stdin.?.writeStreamingAll(io, payload);
    child.stdin.?.close(io);
    child.stdin = null;
    var stdout_buf: [4096]u8 = undefined;
    var stderr_buf: [4096]u8 = undefined;
    var stdout_reader = child.stdout.?.readerStreaming(io, &stdout_buf);
    var stderr_reader = child.stderr.?.readerStreaming(io, &stderr_buf);
    const stdout = try stdout_reader.interface.allocRemaining(a, .limited(8192));
    const stderr = try stderr_reader.interface.allocRemaining(a, .limited(8192));
    return .{ .term = try child.wait(io), .stdout = stdout, .stderr = stderr };
}

fn checkBadFlags(a: std.mem.Allocator, io: Io, gaze: []const u8, root: []const u8) !void {
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    const alias_root = try std.fs.path.join(a, &.{ root, "owl" });
    try env.put("NIX_ALIAS", "owl");
    try env.put("NIX_ALIAS_PATH", alias_root);
    try env.put("GAZE_QUOTA_DIR", root);
    const flags = [_][]const u8{ gaze, "--no-dirty", "--no-quota-log", "--no-peers", "--no-pace" };
    for ([_][]const u8{ "owl", "owl-extra", "outside" }, 0..) |name, i| {
        const repo = try std.fs.path.join(a, &.{ root, name });
        const git_dir = try std.fs.path.join(a, &.{ repo, ".git" });
        try Io.Dir.cwd().createDirPath(io, git_dir);
        try Io.Dir.cwd().writeFile(io, .{
            .sub_path = try std.fs.path.join(a, &.{ git_dir, "HEAD" }),
            .data = if (i == 2) "0123456789abcdef0123456789abcdef01234567\n" else "ref: refs/heads/fake-branch\n",
        });
        const payload = try std.json.Stringify.valueAlloc(a, .{
            .cwd = repo,
            .model = .{ .display_name = "Fixture" },
            .cost = .{ .total_cost_usd = @as(f64, if (i == 0) 0 else 0.001) },
        }, .{});
        const expected = try renderPayload(a, io, &env, &flags, payload);
        if (expected.term != .exited or expected.term.exited != 0 or expected.stderr.len != 0 or
            std.mem.indexOf(u8, expected.stdout, "Fixture") == null)
            return error.MissingReferenceStatusLine;

        for ([_][]const []const u8{ &.{"--dirty-ttl=5s"}, &.{"--sources=gemini"}, &.{"--unknown"}, &.{"--pace-ttl"} }) |bad| {
            const argv = try std.mem.concat(a, []const u8, &.{ flags[0..1], bad, flags[1..] });
            const actual = try renderPayload(a, io, &env, argv, payload);
            if (actual.term != .exited or actual.term.exited != 0 or
                !std.mem.eql(u8, expected.stdout, actual.stdout) or
                !std.mem.startsWith(u8, actual.stderr, "gaze: invalid flag"))
                return error.BadFlagChangedStatusLine;
        }
    }
}

/// `argv` with a stdout nobody reads and `payload` on stdin (NUL when empty):
/// the pipe's read end is closed as soon as the child exists, so everything it
/// writes meets a closed pipe.
fn runUnread(a: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, argv: []const []const u8, payload: []const u8) !Outcome {
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .environ_map = env,
        .stdin = if (payload.len == 0) .ignore else .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .create_no_window = true,
    });
    child.stdout.?.close(io);
    child.stdout = null;
    if (child.stdin) |input| {
        try input.writeStreamingAll(io, payload);
        input.close(io);
        child.stdin = null;
    }
    var buf: [4096]u8 = undefined;
    var reader = child.stderr.?.readerStreaming(io, &buf);
    const diag = try reader.interface.allocRemaining(a, .limited(256 * 1024));
    const code = switch (try child.wait(io)) {
        .exited => |c| c,
        else => return error.AbnormalExit,
    };
    return .{ .code = code, .stderr = diag };
}

fn expectQuiet(a: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, exe: []const u8, flags: []const []const u8, payload: []const u8) !void {
    const got = try runUnread(a, io, env, try std.mem.concat(a, []const u8, &.{ &.{exe}, flags }), payload);
    if (got.code != 0 or got.stderr.len != 0) {
        std.debug.print("{s} {s}: exit {d}, stderr: {s}\n", .{ std.fs.path.basename(exe), try std.mem.join(a, " ", flags), got.code, got.stderr });
        return error.UnquietExit;
    }
}

const windows = std.os.windows;
extern "kernel32" fn PeekNamedPipe(
    pipe: windows.HANDLE,
    buffer: ?*anyopaque,
    buffer_size: windows.DWORD,
    bytes_read: ?*windows.DWORD,
    bytes_available: ?*windows.DWORD,
    bytes_left: ?*windows.DWORD,
) callconv(.winapi) windows.BOOL;

fn checkSlowReader(a: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, exe: []const u8, log: []const u8) !void {
    const pipe_capacity = 4096;
    var log_bytes: Io.Writer.Allocating = .init(a);
    for (0..4096) |i| try log_bytes.writer.print("{d}\t5h={d}@9000\t7d=30@99999\n", .{ 1000 + i, i % 101 });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = log, .data = log_bytes.written() });
    const argv = &.{ exe, "rows", "claude" };
    const direct = try std.process.run(a, io, .{ .argv = argv, .environ_map = env, .stdout_limit = .limited(1024 * 1024) });
    if (direct.term != .exited or direct.term.exited != 0 or direct.stdout.len <= pipe_capacity)
        return error.MissingReferenceOutput;

    const handles = try Io.Threaded.global_single_threaded.windowsCreatePipe(.{
        .server = .{ .mode = .{ .IO = .ASYNCHRONOUS } },
        .client = .{ .mode = .{ .IO = .ASYNCHRONOUS }, .attributes = .{ .INHERIT = true } },
        .inbound = true,
        .quota = pipe_capacity,
    });
    const reader: Io.File = .{ .handle = handles[0], .flags = .{ .nonblocking = true } };
    defer reader.close(io);
    const child = spawnWithOverlappedStdout(io, env, argv, handles[1]);
    windows.CloseHandle(handles[1]);
    var process = try child;
    defer process.kill(io);

    // Wait until the pipe has filled before draining it. A writer that treats
    // its overlapped handle as synchronous would fail when a write is pending.
    for (0..200) |_| {
        var available: windows.DWORD = 0;
        if (!PeekNamedPipe(reader.handle, null, 0, null, &available, null).toBool())
            return error.PeekFailed;
        if (available >= pipe_capacity) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.PipeDidNotFill;
    var buffer: [8192]u8 = undefined;
    var stream = reader.readerStreaming(io, &buffer);
    const got = try stream.interface.allocRemaining(a, .limited(1024 * 1024));
    const term = try process.wait(io);
    if (term != .exited or term.exited != 0) return error.PipeWriterFailed;
    if (!std.mem.eql(u8, direct.stdout, got)) return error.OverlappedOutputMismatch;
}

fn spawnWithOverlappedStdout(io: Io, env: *const std.process.Environ.Map, argv: []const []const u8, pipe: windows.HANDLE) !std.process.Child {
    // Zig reopens a .file stdio argument synchronously on Windows. Inherit the
    // actual handle, as Git Bash does, restoring this harness's stdout after spawn.
    const params = windows.peb().ProcessParameters;
    const original = params.hStdOutput;
    params.hStdOutput = pipe;
    defer params.hStdOutput = original;
    return std.process.spawn(io, .{
        .argv = argv,
        .environ_map = env,
        .stdin = .ignore,
        .stdout = .inherit,
        .stderr = .ignore,
        .create_no_window = true,
    });
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 3) return error.MissingExecutables;
    const gaze = args[1];
    const gaze_db = args[2];
    const root = try std.fmt.allocPrint(a, ".zig-cache/stdio-e2e-{d}", .{Io.Timestamp.now(io, .real).nanoseconds});
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, root);
    defer cwd.deleteTree(io, root) catch {};
    try cwd.writeFile(io, .{
        .sub_path = try std.fs.path.join(a, &.{ root, "quota-claude.log" }),
        .data = "1000\t5h=40@9000\t7d=30@99999\n1100\t5h=41@9000\t7d=30@99999\n",
    });
    // Nothing outside this directory is read, and no key is resolved.
    try init.environ_map.put("GAZE_QUOTA_DIR", root);
    try init.environ_map.put("GAZE_QUOTA_NOW", "1200");
    try init.environ_map.put("GAZE_SOURCES", "claude");
    const env = init.environ_map;
    try checkBadFlags(a, io, gaze, root);

    if (builtin.os.tag == .windows) {
        // std opens the parent ends of stdout and stderr for overlapped I/O,
        // and stdin synchronously.
        var probe = try std.process.spawn(io, .{
            .argv = &.{ gaze, "--version" },
            .environ_map = env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .create_no_window = true,
        });
        defer probe.kill(io);
        const opened_overlapped = stdio.withMode(probe.stdout.?).flags.nonblocking and stdio.withMode(probe.stderr.?).flags.nonblocking;
        const opened_synchronous = !stdio.withMode(probe.stdin.?).flags.nonblocking;
        probe.stdin.?.close(io);
        probe.stdin = null;
        _ = try probe.wait(io);
        if (!opened_overlapped or !opened_synchronous) return error.ModeUnnoticed;
    }

    var count: usize = 0;
    for ([_][]const []const u8{
        &.{ "quota", "--no-refresh" },
        &.{ "quota", "--no-refresh", "--json" },
        &.{ "quota", "--no-refresh", "--brief" },
        &.{"--help"},
        &.{"--version"},
        // The status line itself, from a payload.
        &.{ "--no-dirty", "--no-quota-log", "--no-peers", "--no-pace" },
    }) |flags| {
        try expectQuiet(a, io, env, gaze, flags, if (std.mem.eql(u8, flags[0], "--no-dirty")) "{\"cwd\":\"C:/nowhere\"}\n" else "");
        count += 1;
    }
    for ([_][]const []const u8{
        &.{ "rows", "claude" },
        &.{ "query", "select count(*) from records" },
        &.{"sync"},
        &.{"--version"},
    }) |flags| {
        try expectQuiet(a, io, env, gaze_db, flags, "");
        count += 1;
    }
    if (builtin.os.tag == .windows) {
        try checkSlowReader(a, io, env, gaze_db, try std.fs.path.join(a, &.{ root, "quota-claude.log" }));
    }
    try stdio.write(io, try std.fmt.allocPrint(a, "standard output: {d} commands ended quietly with no reader\n", .{count}));
}
