//! Local JSONL protocol fixture; never contacts Codex or reads credentials.
const std = @import("std");
const Io = std.Io;
const stdio = @import("stdio.zig");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    // `app-server` is what the Codex collector asks for, `usage` what the Agy
    // collector does.
    if (args.len < 2 or (!std.mem.eql(u8, args[1], "app-server") and !std.mem.eql(u8, args[1], "usage"))) return error.WrongArguments;
    if (std.mem.eql(u8, args[1], "usage") and
        !std.mem.eql(u8, init.environ_map.get("AGY_CLI_DISABLE_AUTO_UPDATE") orelse "", "1"))
        return error.AutoUpdateEnabled;
    const mode = init.environ_map.get("GAZE_TEST_SERVER_MODE") orelse "success";
    if (std.mem.eql(u8, mode, "proxy") and (args.len != 3 or !std.mem.eql(u8, args[2], "proxy"))) return error.ExpectedProxy;
    if (std.mem.eql(u8, mode, "exit")) return;
    if (std.mem.eql(u8, mode, "tree")) {
        // A process of this child's own. It outlives the child unless the
        // whole tree is ended.
        var env = try init.environ_map.clone(a);
        try env.put("GAZE_TEST_SERVER_MODE", "descendant");
        _ = try std.process.spawn(io, .{
            .argv = &.{ args[0], "app-server" },
            .environ_map = &env,
            .stdin = .ignore,
            .stdout = .inherit,
            .stderr = .ignore,
            .create_no_window = true,
        });
        try io.sleep(.fromMilliseconds(3000), .awake);
        return;
    }
    const descendant = std.mem.eql(u8, mode, "descendant");
    if (descendant or std.mem.eql(u8, mode, "stall")) {
        if (descendant) try Io.Dir.cwd().writeFile(io, .{
            .sub_path = init.environ_map.get("GAZE_TEST_READY") orelse return error.MissingPath,
            .data = "",
        });
        try io.sleep(.fromMilliseconds(if (descendant) 2000 else 800), .awake);
        const path = init.environ_map.get("GAZE_TEST_SURVIVED") orelse return error.MissingPath;
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "child was not stopped" });
        return;
    }
    var buf: [4096]u8 = undefined;
    var reader = Io.File.stdin().readerStreaming(io, &buf);
    try expectMethod(init.arena.allocator(), &reader.interface, "initialize");
    const out = stdio.stdout();
    if (std.mem.eql(u8, mode, "rpc-error")) {
        try out.writeStreamingAll(io, "{\"id\":1,\"error\":{\"code\":-1,\"message\":\"PRIVATE-DIAGNOSTIC\"}}\n");
        return;
    }
    try out.writeStreamingAll(io, "not-json\n{\"method\":\"notification\",\"params\":{}}\n{\"id\":99,\"result\":{}}\n{\"id\":1,\"result\":{}}\n");
    try expectMethod(init.arena.allocator(), &reader.interface, "initialized");
    try expectMethod(init.arena.allocator(), &reader.interface, "account/rateLimits/read");
    if (std.mem.eql(u8, mode, "empty")) {
        try out.writeStreamingAll(io, "{\"id\":2,\"result\":{\"rateLimitsByLimitId\":{}}}\n");
    } else {
        try out.writeStreamingAll(io, "{\"id\":2,\"result\":{\"rateLimitsByLimitId\":{\"codex\":{\"primary\":{\"usedPercent\":19,\"windowDurationMins\":300,\"resetsAt\":4102444800},\"secondary\":{\"usedPercent\":3,\"windowDurationMins\":10080}}}}}\n");
    }
    // Remain alive so the test exercises collector cleanup, not just natural exit.
    _ = try reader.interface.takeDelimiter('\n');
}

fn expectMethod(a: std.mem.Allocator, reader: *Io.Reader, expected: []const u8) !void {
    const line = (try reader.takeDelimiter('\n')) orelse return error.MissingRequest;
    const p = try std.json.parseFromSlice(std.json.Value, a, line, .{});
    defer p.deinit();
    const method = p.value.object.get("method") orelse return error.MissingMethod;
    if (method != .string or !std.mem.eql(u8, method.string, expected)) return error.WrongMethod;
}
