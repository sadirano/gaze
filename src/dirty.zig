//! The dirty flag, refreshed on an interval rather than on every render.
//!
//! Reading the branch is one file read; deciding whether the tree is dirty
//! means diffing the index against the working tree, and there is no correct
//! shortcut for it - that work IS what `git status` costs (~37ms measured).
//! Paying it on every redraw dominates the whole budget.
//!
//! So we pay it on a timer, via cache.zig. The flag can therefore lag reality
//! by up to the interval - that is the deliberate trade, and why the interval
//! is a knob (`--dirty-ttl`) rather than a constant.

const std = @import("std");
const Io = std.Io;
const cache = @import("cache.zig");

pub const State = enum { clean, dirty, unknown };

/// `ttl_s` is the refresh interval; 0 means "never cache, ask git every time".
pub fn check(
    arena: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    work_dir: []const u8,
    ttl_s: u32,
    tmp_dir: []const u8,
) State {
    return checkWith(arena, io, git_dir, ttl_s, tmp_dir, GitRunner{ .arena = arena, .io = io, .work_dir = work_dir });
}

const GitRunner = struct {
    arena: std.mem.Allocator,
    io: Io,
    work_dir: []const u8,
    fn run(self: GitRunner) State {
        return runGit(self.arena, self.io, self.work_dir);
    }
};

/// `check` with the git run injected, so tests can count spawns.
fn checkWith(
    arena: std.mem.Allocator,
    io: Io,
    git_dir: []const u8,
    ttl_s: u32,
    tmp_dir: []const u8,
    runner: anytype,
) State {
    if (ttl_s == 0) return runner.run();
    // No cache, no spawn: a cache that cannot be stored would otherwise turn
    // every redraw into a git run. The flag goes missing instead.
    const path = cache.pathFor(arena, tmp_dir, "dirty", git_dir) catch return .unknown;
    const now = cache.nowSeconds(io);

    // `unknown` is what a failed or hung run leaves behind, and a cache that
    // cannot be written and read back, or a run another redraw already holds,
    // runs no git at all. The cost is a blank flag for up to one interval
    // after git recovers.
    const lock = switch (cache.claim(arena, io, path, ttl_s, now, "?")) {
        .cached => |v| return decode(v),
        .skip => return .unknown,
        .held => |f| f,
    };
    defer lock.close(io);
    const fresh = runner.run();
    const text: []const u8 = switch (fresh) {
        .dirty => "1",
        .clean => "0",
        .unknown => "?",
    };
    cache.write(io, path, text, now) catch {};
    return fresh;
}

fn decode(v: []const u8) State {
    if (std.mem.eql(u8, v, "1")) return .dirty;
    if (std.mem.eql(u8, v, "0")) return .clean;
    return .unknown;
}

/// Longest `git status` may take before the render gives up on it. A huge or
/// cold working tree then shows no flag rather than stalling the line.
const git_timeout_ms = 1000;

/// One `git status --porcelain` run. Any entry at all means dirty, so the
/// first stdout byte answers: past it the run stops, and a tree whose listing
/// would be megabytes (an untracked `node_modules`) reads dirty instead of
/// failing into a blank flag that looks clean. Failure to run git (absent, or
/// no longer a repo) is `unknown`, which the caller renders as no indicator
/// rather than a wrong one.
fn runGit(arena: std.mem.Allocator, io: Io, work_dir: []const u8) State {
    return classify(std.process.run(arena, io, .{
        .argv = &.{ "git", "--no-optional-locks", "status", "--porcelain=v1" },
        .cwd = .{ .path = work_dir },
        .stdout_limit = .limited(0),
        // Generous, so an overflow is stdout's: git's warnings never add up
        // to this, and stderr is otherwise unused.
        .stderr_limit = .limited(1 << 20),
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(git_timeout_ms), .clock = .awake } },
    }));
}

/// The flag a `git status` run's outcome means. `StreamTooLong` is stdout
/// passing its limit, which only an entry can do.
fn classify(outcome: std.process.RunError!std.process.RunResult) State {
    const res = outcome catch |err| return if (err == error.StreamTooLong) .dirty else .unknown;
    switch (res.term) {
        .exited => |code| if (code != 0) return .unknown,
        else => return .unknown,
    }
    return if (std.mem.trim(u8, res.stdout, " \t\r\n").len > 0) .dirty else .clean;
}

test "a listing too long to hold is dirty, not blank" {
    try std.testing.expectEqual(State.dirty, classify(error.StreamTooLong));
    try std.testing.expectEqual(State.unknown, classify(error.Timeout));
    try std.testing.expectEqual(State.unknown, classify(error.FileNotFound));
    var none: [0]u8 = .{};
    try std.testing.expectEqual(State.clean, classify(.{ .term = .{ .exited = 0 }, .stdout = &none, .stderr = &none }));
    try std.testing.expectEqual(State.unknown, classify(.{ .term = .{ .exited = 128 }, .stdout = &none, .stderr = &none }));
}

const CountingRunner = struct {
    calls: *usize,
    result: State,
    fn run(self: CountingRunner) State {
        self.calls.* += 1;
        return self.result;
    }
};

test "an unwritable cache dir never runs git" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const missing = try std.fs.path.join(a, &.{ root, "missing" });
    var calls: usize = 0;
    for (0..100) |_| {
        try std.testing.expectEqual(State.unknown, checkWith(a, io, "repo/.git", 10, missing, CountingRunner{ .calls = &calls, .result = .dirty }));
    }
    try std.testing.expectEqual(@as(usize, 0), calls);
}

test "a failed git run is cached for the interval" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var calls: usize = 0;
    for (0..100) |_| {
        try std.testing.expectEqual(State.unknown, checkWith(a, io, "repo/.git", 3600, root, CountingRunner{ .calls = &calls, .result = .unknown }));
    }
    try std.testing.expectEqual(@as(usize, 1), calls);
    // A good answer replaces the claim, and TTL 0 still asks every time.
    var other: usize = 0;
    try std.testing.expectEqual(State.dirty, checkWith(a, io, "other/.git", 3600, root, CountingRunner{ .calls = &other, .result = .dirty }));
    try std.testing.expectEqual(State.dirty, checkWith(a, io, "other/.git", 3600, root, CountingRunner{ .calls = &other, .result = .clean }));
    try std.testing.expectEqual(State.clean, checkWith(a, io, "other/.git", 0, root, CountingRunner{ .calls = &other, .result = .clean }));
    try std.testing.expectEqual(@as(usize, 2), other);
}

test "a git run another redraw holds is neither repeated nor overwritten" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try cache.pathFor(a, root, "dirty", "repo/.git");
    const lock_path = try std.fmt.allocPrint(a, "{s}.lock", .{path});
    // Both redraws missed the cache; the first holds the claim and its run is
    // still going. The second must not start git, nor touch what the first
    // will write.
    const held = try Io.Dir.cwd().createFile(io, lock_path, .{ .truncate = false, .lock = .exclusive });
    var calls: usize = 0;
    try std.testing.expectEqual(State.unknown, checkWith(a, io, "repo/.git", 3600, root, CountingRunner{ .calls = &calls, .result = .dirty }));
    try std.testing.expectEqual(@as(usize, 0), calls);
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().openFile(io, path, .{}));
    // The holder's answer lands, and the next redraw reuses it.
    try cache.write(io, path, "0", cache.nowSeconds(io));
    held.close(io);
    try std.testing.expectEqual(State.clean, checkWith(a, io, "repo/.git", 3600, root, CountingRunner{ .calls = &calls, .result = .dirty }));
    try std.testing.expectEqual(@as(usize, 0), calls);
}

const BreakingRunner = struct {
    calls: *usize,
    path: []const u8,
    io: Io,
    fn run(self: BreakingRunner) State {
        self.calls.* += 1;
        // The cache goes unwritable mid-run: the final write fails.
        Io.Dir.cwd().deleteFile(self.io, self.path) catch {};
        Io.Dir.cwd().createDir(self.io, self.path, .default_dir) catch {};
        return .dirty;
    }
};

test "a failed final write still runs git once" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try cache.pathFor(a, root, "dirty", "repo/.git");
    var calls: usize = 0;
    for (0..50) |_| _ = checkWith(a, io, "repo/.git", 3600, root, BreakingRunner{ .calls = &calls, .path = path, .io = io });
    try std.testing.expectEqual(@as(usize, 1), calls);
}
