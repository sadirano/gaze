//! Exercises the real gaze executable's collectors with a local Zig fixture.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const stdio = @import("stdio.zig");
const watchdog: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(8), .clock = .awake } };

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    const root = try std.fmt.allocPrint(a, ".zig-cache/codex-e2e-{d}", .{Io.Timestamp.now(io, .real).nanoseconds});
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, root);
    defer cwd.deleteTree(io, root) catch {};
    const log = try std.fs.path.join(a, &.{ root, "quota-codex.log" });
    const survived = try std.fs.path.join(a, &.{ root, "survived" });
    const ready = try std.fs.path.join(a, &.{ root, "ready" });
    try init.environ_map.put("GAZE_TEST_SURVIVED", survived);
    try init.environ_map.put("GAZE_TEST_READY", ready);
    try init.environ_map.put("GAZE_DUMP_PAYLOAD", try std.fs.path.join(a, &.{ root, "must-not-exist" }));
    var count: usize = 0;
    var answers: usize = 0;
    for ([_][]const u8{ "success", "proxy", "rpc-error", "empty", "exit", "stall", "tree" }) |mode| {
        try init.environ_map.put("GAZE_TEST_SERVER_MODE", mode);
        const tree = std.mem.eql(u8, mode, "tree");
        const stall = std.mem.eql(u8, mode, "stall");
        const command = [_][]const u8{ args[1], "codex-quota", "--codex", args[2], "--directory", root, "--timeout", if (tree) "1" else if (stall) "0.05" else "5", "--proxy" };
        const res = try std.process.run(a, io, .{
            .argv = command[0..if (std.mem.eql(u8, mode, "proxy")) @as(usize, 9) else 8],
            .environ_map = init.environ_map,
            .stdout_limit = .limited(4096),
            .stderr_limit = .limited(4096),
            .create_no_window = true,
            .timeout = watchdog,
        });
        const code = switch (res.term) {
            .exited => |c| c,
            else => return error.AbnormalExit,
        };
        const success = std.mem.eql(u8, mode, "success") or std.mem.eql(u8, mode, "proxy");
        if ((code == 0) != success) {
            std.debug.print("{s}: {s}\n", .{ mode, res.stderr });
            return error.UnexpectedExit;
        }
        if (std.mem.indexOf(u8, res.stderr, "PRIVATE-DIAGNOSTIC") != null) return error.DiagnosticLeak;
        const content = try cwd.readFileAlloc(io, log, a, .limited(2048));
        if (success) answers += 1;
        if (std.mem.count(u8, content, "\n") != answers) return error.WrongAnswerCount;
        const expected = "\t5h=19@4102444800\t7d=3\t!answer=5h=19@4102444800\t!answer=7d=3\n";
        if (std.mem.count(u8, content, expected) != answers) return error.WrongQuota;
        if ((stall or tree) and std.mem.indexOf(u8, res.stderr, "CodexTimeout") == null) return error.MissingTimeout;
        if (tree) try cwd.deleteFile(io, ready);
        count += 1;
    }
    // The Agy collector asks another command and ends the same way.
    for ([_][]const u8{ "stall", "tree" }) |mode| {
        try init.environ_map.put("GAZE_TEST_SERVER_MODE", mode);
        const tree = std.mem.eql(u8, mode, "tree");
        const res = try std.process.run(a, io, .{
            .argv = &.{ args[1], "agy-quota", "--agy", args[2], "--directory", root, "--timeout", if (tree) "1" else "0.05" },
            .environ_map = init.environ_map,
            .stdout_limit = .limited(4096),
            .stderr_limit = .limited(4096),
            .create_no_window = true,
            .timeout = watchdog,
        });
        const code = switch (res.term) {
            .exited => |c| c,
            else => return error.AbnormalExit,
        };
        if (code != 1) {
            std.debug.print("agy {s}: exit {d}: {s}\n", .{ mode, code, res.stderr });
            return error.UnexpectedExit;
        }
        if (std.mem.indexOf(u8, res.stderr, "AgyTimeout") == null) return error.MissingAgyTimeout;
        if (std.mem.indexOf(u8, res.stderr, "PRIVATE-DIAGNOSTIC") != null) return error.DiagnosticLeak;
        if (tree) try cwd.deleteFile(io, ready);
    }
    const agy_log = try std.fs.path.join(a, &.{ root, "quota-agy.log" });
    if (cwd.openFile(io, agy_log, .{})) |file| {
        file.close(io);
        return error.AgySampleRecorded;
    } else |err| if (err != error.FileNotFound) return err;
    // gaze itself killed mid-collection runs no cleanup of its own: the job's
    // last handle goes with it, and the child's whole tree with the job.
    if (builtin.os.tag == .windows) {
        try init.environ_map.put("GAZE_TEST_SERVER_MODE", "tree");
        var gaze = try std.process.spawn(io, .{
            .argv = &.{ args[1], "codex-quota", "--codex", args[2], "--directory", root, "--timeout", "30", "--proxy" },
            .environ_map = init.environ_map,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
            .create_no_window = true,
        });
        defer gaze.kill(io);
        for (0..100) |_| {
            cwd.access(io, ready, .{}) catch |err| switch (err) {
                error.FileNotFound => {
                    try io.sleep(.fromMilliseconds(20), .awake);
                    continue;
                },
                else => return err,
            };
            break;
        } else return error.DescendantDidNotStart;
        gaze.kill(io);
    }
    // Every descendant has had time to signal if it survived.
    try io.sleep(.fromMilliseconds(2200), .awake);
    if (cwd.openFile(io, survived, .{})) |file| {
        file.close(io);
        return error.LeakedChild;
    } else |err| if (err != error.FileNotFound) return err;
    const dump = try std.fs.path.join(a, &.{ root, "must-not-exist" });
    if (cwd.openFile(io, dump, .{})) |file| {
        file.close(io);
        return error.PayloadDumped;
    } else |err| if (err != error.FileNotFound) return err;
    try stdio.write(io, try std.fmt.allocPrint(a, "Collectors: {d} Codex cases and 2 Agy timeout cases passed. Process-tree cleanup verified.\n", .{count}));
}
