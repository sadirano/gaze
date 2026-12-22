//! The real executables, writing to a reader that is already gone.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const stdio = @import("stdio.zig");

const Outcome = struct { code: u8, stderr: []const u8 };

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
    try stdio.write(io, try std.fmt.allocPrint(a, "standard output: {d} commands ended quietly with no reader\n", .{count}));
}
