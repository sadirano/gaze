//! The work-stock badge from may, an optional work list. Off unless asked for
//! (`--may` or `GAZE_MAY=1`), and polled on an interval.
//!
//! `may badge --who <tool>` prints one line, `stock 1.5d` (with `+` when some
//! ready work has no estimate, and ` short 2.3d` when the ready work runs out
//! before the weekly reset), and `stock ?` when it cannot tell. It reads may's
//! SQLite db and runs `gaze quota --json`. GAZE_QUOTA_NO_REFRESH=1 makes
//! that report read logs only. Both processes share the badge deadline.
//! Stock moves when work is filed or the week is spent, so a minute of lag
//! costs nothing.

const std = @import("std");
const Io = std.Io;
const cache = @import("cache.zig");
const child_mod = @import("child.zig");
const Environ = std.process.Environ;
const posix = @import("builtin").os.tag != .windows;

/// Longest a `may badge` may take before the render gives up on it. Longer
/// than hoot's: it starts `gaze quota` in turn.
const spawn_timeout_ms = 1500;

/// What a failed poll is cached as, so a missing may costs one spawn per
/// interval rather than one per render.
const failed = "-";

/// The badge text, or null for "render no badge" - which covers may not being
/// installed, a may without `badge`, `stock ?`, and any failure to read it.
pub fn badge(
    arena: std.mem.Allocator,
    io: Io,
    ttl_s: u32,
    tmp_dir: []const u8,
    who: []const u8,
    now: i64,
    env: *const Environ.Map,
) ?[]const u8 {
    const path = cache.pathFor(arena, tmp_dir, "may", who) catch return null;
    if (cache.read(arena, io, path, ttl_s, now)) |v| return accept(v);

    const lock = cache.tryLock(arena, io, path) catch return null;
    defer lock.close(io);
    return pollLocked(arena, io, path, ttl_s, who, env, ask);
}

fn pollLocked(
    arena: std.mem.Allocator,
    io: Io,
    path: []const u8,
    ttl_s: u32,
    who: []const u8,
    env: *const Environ.Map,
    poll: fn (std.mem.Allocator, Io, []const u8, *const Environ.Map) anyerror![]const u8,
) ?[]const u8 {
    const now = cache.nowSeconds(io);
    if (cache.read(arena, io, path, ttl_s, now)) |v| return accept(v);
    // Verify that we can publish at this path and leave a fallback for any
    // failure during launch, polling, or publication of the result.
    cache.write(io, path, failed, now) catch return null;
    const fresh = accept(poll(arena, io, who, env) catch return null) orelse return null;
    cache.write(io, path, fresh, cache.nowSeconds(io)) catch return null;
    return fresh;
}

/// Parse the full line that may's badge command emits.
pub fn accept(raw: []const u8) ?[]const u8 {
    const text = if (std.mem.endsWith(u8, raw, "\r\n")) raw[0 .. raw.len - 2] else if (std.mem.endsWith(u8, raw, "\n")) raw[0 .. raw.len - 1] else raw;
    const prefix = "stock ";
    if (text.len > 64 or !std.mem.startsWith(u8, text, prefix)) return null;
    var rest = durationSuffix(text[prefix.len..]) orelse return null;
    if (std.mem.startsWith(u8, rest, "+")) rest = rest[1..];
    if (std.mem.startsWith(u8, rest, " short ")) rest = durationSuffix(rest[" short ".len..]) orelse return null;
    return if (rest.len == 0) text else null;
}

fn durationSuffix(text: []const u8) ?[]const u8 {
    var end: usize = 0;
    while (end < text.len and std.ascii.isDigit(text[end])) : (end += 1) {}
    if (end == 0 or text.len - end < 3) return null;
    if (text[end] != '.' or !std.ascii.isDigit(text[end + 1]) or text[end + 2] != 'd') return null;
    return text[end + 3 ..];
}

/// Whether the badge says the ready work runs out before the weekly reset.
pub fn short(text: []const u8) bool {
    return std.mem.indexOf(u8, text, " short ") != null;
}

/// Launch workers that have not yet finished, counted until each has handed
/// its child over or ended and reaped it.
var launches_running: std.atomic.Value(u32) = .init(0);

/// Blocks until every launch worker has finished. On POSIX a worker owns the
/// only handle to a late child's process group, so a one-shot gaze calls this
/// before it exits: leaving earlier would end the worker before it ends that
/// group. Windows needs no wait: gaze's lifetime job ends the child.
pub fn drain(io: Io) void {
    while (true) {
        const running = launches_running.load(.acquire);
        if (running == 0) return;
        io.futexWaitUncancelable(u32, &launches_running.raw, running);
    }
}

fn launchFinished(io: Io) void {
    _ = launches_running.fetchSub(1, .acq_rel);
    io.futexWake(u32, &launches_running.raw, std.math.maxInt(u32));
}

/// Launch can block in the OS. Its worker owns its inputs and cleans up a
/// late child even if the render has already stopped waiting.
const Launch = struct {
    const allocator = std.heap.page_allocator;

    refs: std.atomic.Value(u32) = .init(2),
    ready: Io.Event = .unset,
    env: Environ.Map,
    who: []const u8,
    deadline: Io.Clock.Timestamp,
    result: ?child_mod.Child = null,

    fn release(self: *Launch, io: Io) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        if (self.result) |*child| {
            child.terminate();
            child.reap(io);
        }
        self.env.deinit();
        allocator.free(self.who);
        allocator.destroy(self);
    }

    fn start(self: *Launch, launch: fn (Io, std.process.SpawnOptions) std.process.SpawnError!child_mod.Child) void {
        // The render's Io may be torn down before a late spawn returns.
        var threaded: Io.Threaded = .init_single_threaded;
        threaded.allocator = allocator;
        defer threaded.deinit();
        const io = threaded.io();
        defer launchFinished(io);
        defer self.release(io);
        defer self.ready.set(io);
        if (expired(io, self.deadline)) return;
        const posix_env: ?Environ.PosixBlock = if (@import("builtin").os.tag == .windows) null else self.env.createPosixBlock(allocator, .{}) catch return;
        defer if (posix_env) |block| block.deinit(allocator);
        if (posix_env) |block| {
            threaded.environ.process_environ = .{ .block = block };
            threaded.environ_initialized = false;
        }
        self.result = launch(io, .{
            .argv = &.{ "may", "badge", "--who", self.who },
            .environ_map = &self.env,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
        }) catch null;
    }

    fn await(
        io: Io,
        who: []const u8,
        env: *const Environ.Map,
        deadline: Io.Clock.Timestamp,
        launch: fn (Io, std.process.SpawnOptions) std.process.SpawnError!child_mod.Child,
    ) !child_mod.Child {
        const self = try allocator.create(Launch);
        {
            errdefer allocator.destroy(self);
            var child_env = try env.clone(allocator);
            errdefer child_env.deinit();
            try child_env.put(@import("quota_report.zig").no_refresh_env, "1");
            // may resolves gaze through PATH, which can still point at an older
            // build. Its explicit clock also disables automatic refreshes.
            if (child_env.get("GAZE_QUOTA_NOW") == null) {
                var now_buf: [24]u8 = undefined;
                try child_env.put("GAZE_QUOTA_NOW", try std.fmt.bufPrint(&now_buf, "{d}", .{cache.nowSeconds(io)}));
            }
            const owned_who = try allocator.dupe(u8, who);
            errdefer allocator.free(owned_who);
            self.* = .{ .env = child_env, .who = owned_who, .deadline = deadline };
            _ = launches_running.fetchAdd(1, .acq_rel);
            const worker = std.Thread.spawn(.{}, start, .{ self, launch }) catch |err| {
                _ = launches_running.fetchSub(1, .acq_rel);
                return err;
            };
            worker.detach();
        }
        defer self.release(io);
        try self.ready.waitTimeout(io, .{ .deadline = deadline });
        if (expired(io, deadline)) return error.Timeout;
        const child = self.result orelse return error.MayUnavailable;
        self.result = null;
        return child;
    }
};

fn expired(io: Io, deadline: Io.Clock.Timestamp) bool {
    return deadline.durationFromNow(io).raw.nanoseconds <= 0;
}

/// The deadline covers launch, stdout, and successful exit.
fn ask(arena: std.mem.Allocator, io: Io, who: []const u8, env: *const Environ.Map) ![]const u8 {
    const deadline: Io.Clock.Timestamp = .fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(spawn_timeout_ms) });
    var child = try Launch.await(io, who, env, deadline, child_mod.spawn);
    return exchange(arena, io, &child, deadline);
}

fn exchange(arena: std.mem.Allocator, io: Io, child: *child_mod.Child, deadline: Io.Clock.Timestamp) ![]const u8 {
    defer child.reap(io);
    const Result = union(enum) { reply: anyerror![]const u8, timeout: Io.Cancelable!void };
    var buffer: [2]Result = undefined;
    var select = Io.Select(Result).init(io, &buffer);
    // Retain the tree handle while the worker reads and waits. End the tree
    // before joining the worker so both operations can finish. On POSIX
    // nothing reaps the leader before this, so its group id is still its own.
    var tree = child.*;
    defer {
        tree.terminate();
        select.cancelDiscard();
    }
    try select.concurrent(.timeout, Io.Timeout.sleep, .{ Io.Timeout{ .deadline = deadline }, io });
    try select.concurrent(.reply, readReply, .{ arena, io, child });
    return switch (try select.await()) {
        .reply => |result| {
            if (posix) {
                const output = try result;
                // readReply ended the group while the exited leader held its
                // id. The reap below frees that id for reuse.
                tree.process.id = null;
                if (!try child.waitSuccessful(io)) return error.MayFailed;
                if (expired(io, deadline)) return error.Timeout;
                return output;
            }
            // Successful wait has already reaped the process on Windows.
            if (child.process.id == null) tree.process.id = null;
            if (expired(io, deadline)) return error.Timeout;
            return result;
        },
        .timeout => |result| {
            try result;
            return error.Timeout;
        },
    };
}

fn readReply(arena: std.mem.Allocator, io: Io, child: *child_mod.Child) ![]const u8 {
    const output = try readStdout(arena, io, child.stdout().?);
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    // POSIX: a grandchild such as `gaze quota` can outlive may, so the group
    // ends as soon as may exits; exchange reaps may afterwards.
    if (posix) try child.awaitExitAndEndGroup() else if (!try child.waitSuccessful(io)) return error.MayFailed;
    if (!std.mem.endsWith(u8, output, "\n")) return error.IncompleteBadge;
    return output;
}

/// The child's whole stdout, up to 4 KiB: the badge is one short line.
fn readStdout(arena: std.mem.Allocator, io: Io, output: Io.File) ![]const u8 {
    var buf: [1024]u8 = undefined;
    var reader = output.readerStreaming(io, &buf);
    return reader.interface.allocRemaining(arena, .limited(4096));
}

test "accept keeps a stock line and rejects everything else" {
    try std.testing.expectEqualStrings("stock 1.5d", accept("stock 1.5d\n").?);
    try std.testing.expectEqualStrings("stock 4.0d+ short 0.1d", accept("stock 4.0d+ short 0.1d\r\n").?);
    try std.testing.expect(accept("stock ?\n") == null);
    try std.testing.expect(accept(failed) == null);
    try std.testing.expect(accept("") == null);
    try std.testing.expect(accept("usage: may [--db <path>] ...\n  list") == null);
    try std.testing.expect(accept("stock 1.5d\x1b[2J") == null);
    try std.testing.expect(accept("stock 1.5d\nsecond line") == null);
    try std.testing.expect(accept("stock 1.5d\n\n") == null);
    try std.testing.expect(accept("stock 1  7d 99%") == null);
    try std.testing.expect(accept("stock 1.5d short 2.3") == null);
    try std.testing.expect(accept("stock 1.5d short 2.3d+") == null);
    try std.testing.expect(accept("stock 1.00000000000000000000000000000000000000000000000000000000000000d") == null);
}

fn unexpectedPoll(_: std.mem.Allocator, _: Io, _: []const u8, _: *const Environ.Map) anyerror![]const u8 {
    @panic("may must not be launched");
}

test "badge skips polling when the cache entry cannot be published" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "entry", .default_dir);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = Environ.Map.init(a);
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/entry", .{tmp.sub_path});
    const lock = try cache.tryLock(a, std.testing.io, path);
    defer lock.close(std.testing.io);
    try std.testing.expect(pollLocked(a, std.testing.io, path, 60, "claude", &env, unexpectedPoll) == null);
}

test "badge skips a busy key and rechecks freshness with the lock held" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = Environ.Map.init(a);
    const io = std.testing.io;
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const path = try cache.pathFor(a, dir, "may", "claude");
    const lock = try cache.tryLock(a, io, path);
    defer lock.close(io);
    const now = cache.nowSeconds(io);
    try std.testing.expect(badge(a, io, 60, dir, "claude", now, &env) == null);
    try std.testing.expectError(error.WouldBlock, cache.tryLock(a, io, path));
    try std.testing.expect(cache.read(a, io, path, 60, now) == null);
    try cache.write(io, path, "stock 1.5d", now);
    try std.testing.expectEqualStrings("stock 1.5d", pollLocked(a, io, path, 60, "claude", &env, unexpectedPoll).?);
}

const LaunchTest = struct {
    var unblock: Io.Event = .unset;
    var finished: Io.Event = .unset;
    var no_refresh: bool = false;

    fn spawn(io: Io, opts: std.process.SpawnOptions) std.process.SpawnError!child_mod.Child {
        defer finished.set(io);
        const env = opts.environ_map.?;
        no_refresh = std.mem.eql(u8, env.get("GAZE_QUOTA_NO_REFRESH") orelse "", "1") and env.get("GAZE_QUOTA_NOW") != null;
        unblock.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } }) catch {};
        return error.FileNotFound;
    }
};

test "the deadline expires during launch and the child environment disables refresh" {
    const io = std.testing.io;
    const deadline: Io.Clock.Timestamp = .fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(250) });
    const env = Environ.Map.init(std.testing.allocator);
    const result = Launch.await(io, "claude", &env, deadline, LaunchTest.spawn);
    const overrun = deadline.durationFromNow(io).raw.nanoseconds;
    LaunchTest.unblock.set(io);
    try std.testing.expectError(error.Timeout, result);
    try std.testing.expect(overrun > -std.time.ns_per_s);
    try LaunchTest.finished.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } });
    try std.testing.expect(LaunchTest.no_refresh);
}

const DrainTest = struct {
    var done: std.atomic.Value(bool) = .init(false);

    fn spawn(io: Io, _: std.process.SpawnOptions) std.process.SpawnError!child_mod.Child {
        io.sleep(.fromMilliseconds(300), .awake) catch {};
        done.store(true, .release);
        return error.FileNotFound;
    }
};

test "drain waits for a launch worker the render stopped waiting for" {
    const io = std.testing.io;
    const deadline: Io.Clock.Timestamp = .fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(50) });
    const env = Environ.Map.init(std.testing.allocator);
    try std.testing.expectError(error.Timeout, Launch.await(io, "claude", &env, deadline, DrainTest.spawn));
    try std.testing.expect(!DrainTest.done.load(.acquire));
    drain(io);
    try std.testing.expect(DrainTest.done.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), launches_running.load(.acquire));
}

test "a grandchild left behind by an exited child is killed with its group" {
    if (!posix) return error.SkipZigTest;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const deadline: Io.Clock.Timestamp = .fromNow(io, .{ .clock = .awake, .raw = .fromSeconds(2) });
    // The grandchild drops stdout, so may's reply ends while it still runs.
    var child = try child_mod.spawn(io, .{
        .argv = &.{ "sh", "-c", "sleep 30 </dev/null >/dev/null 2>&1 & echo $!" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    const reply = try exchange(arena.allocator(), io, &child, deadline);
    const grandchild = try std.fmt.parseInt(std.posix.pid_t, std.mem.trimEnd(u8, reply, "\n"), 10);
    // Killed, it lingers only until init reaps it.
    var tries: usize = 0;
    while (tries < 100) : (tries += 1) {
        std.posix.kill(grandchild, @enumFromInt(0)) catch return;
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    std.posix.kill(grandchild, std.posix.SIG.KILL) catch {};
    return error.GrandchildSurvived;
}

fn launchStock(io: Io, opts: std.process.SpawnOptions) std.process.SpawnError!child_mod.Child {
    var options = opts;
    options.argv = if (@import("builtin").os.tag == .windows)
        &.{ "cmd.exe", "/d", "/c", "echo stock 1.5d" }
    else
        &.{ "sh", "-c", "echo 'stock 1.5d'" };
    return child_mod.spawn(io, options);
}

test "a real child launched by the worker can return a badge" {
    const io = std.testing.io;
    const deadline: Io.Clock.Timestamp = .fromNow(io, .{ .clock = .awake, .raw = .fromSeconds(2) });
    const env = Environ.Map.init(std.testing.allocator);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var child = try Launch.await(io, "claude", &env, deadline, launchStock);
    const result = try exchange(arena.allocator(), io, &child, deadline);
    try std.testing.expectEqualStrings("stock 1.5d", accept(result).?);
}

test "stdout from a failed process never becomes a badge" {
    const io = std.testing.io;
    const windows = @import("builtin").os.tag == .windows;
    const argv: []const []const u8 = if (windows)
        &.{ "cmd.exe", "/d", "/c", "echo stock 1.5d& exit /b 256" }
    else
        &.{ "sh", "-c", "echo 'stock 1.5d'; exit 1" };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const deadline: Io.Clock.Timestamp = .fromNow(io, .{ .clock = .awake, .raw = .fromSeconds(2) });
    var child = try child_mod.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .pipe, .stderr = .ignore });
    try std.testing.expectError(error.MayFailed, exchange(arena.allocator(), io, &child, deadline));
}

test "short spots the shortfall" {
    try std.testing.expect(short("stock 0.5d short 2.3d"));
    try std.testing.expect(!short("stock 1.5d+"));
}

test "badge serves a fresh cache without spawning, and a cached failure as nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];
    const now: i64 = 1_800_000_000;
    const env = Environ.Map.init(a);

    try cache.write(io, try cache.pathFor(a, dir, "may", "claude"), "stock 0.5d short 2.3d", now);
    try std.testing.expectEqualStrings("stock 0.5d short 2.3d", badge(a, io, 60, dir, "claude", now + 10, &env).?);

    // Keyed by tool: another tool's entry is not this one's.
    try cache.write(io, try cache.pathFor(a, dir, "may", "agy"), failed, now);
    try std.testing.expect(badge(a, io, 60, dir, "agy", now + 10, &env) == null);
}
