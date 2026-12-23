//! The unseen-notification badge for hoot, an optional notifier. Off unless
//! asked for (`--hoot` or `GAZE_HOOT=1`), and polled on an interval.
//!
//! hoot keeps the count in a SQLite db, so the only honest ways to read it are
//! to run `hoot count` (~26ms, measured - it is a fast binary, but a process
//! spawn on Windows is not) or to link SQLite here. Linking would mean an 11MB
//! vendored dependency to save ~25ms on a segment whose value changes maybe
//! once an hour, so we spawn, and cache the answer instead.

const std = @import("std");
const Io = std.Io;
const cache = @import("cache.zig");

/// Longest a `hoot count` may take before the render gives up on it.
const spawn_timeout_ms = 500;

/// What a failed poll is cached as, so a missing hoot costs one spawn per
/// interval rather than one per render.
const failed = "-";

/// Unseen count, or null for "render no badge" - which covers an empty inbox,
/// hoot not being installed, and any failure to read it.
pub fn count(
    arena: std.mem.Allocator,
    io: Io,
    ttl_s: u32,
    tmp_dir: []const u8,
) ?i64 {
    return countWith(arena, io, ttl_s, tmp_dir, Spawner{ .arena = arena, .io = io });
}

const Spawner = struct {
    arena: std.mem.Allocator,
    io: Io,
    fn run(self: Spawner) ?i64 {
        return spawn(self.arena, self.io);
    }
};

/// `count` with the poll injected, so tests can count spawns.
fn countWith(
    arena: std.mem.Allocator,
    io: Io,
    ttl_s: u32,
    tmp_dir: []const u8,
    poller: anytype,
) ?i64 {
    if (ttl_s == 0) return poller.run();
    // A cache that cannot be stored would turn every redraw into a spawn; no
    // badge instead.
    const path = cache.pathFor(arena, tmp_dir, "hoot", "inbox") catch return null;
    const now = cache.nowSeconds(io);

    // A failed or hung poll leaves `failed` for the interval; a cache that
    // cannot be written and read back, or a poll another redraw holds, spawns
    // nothing.
    const lock = switch (cache.claim(arena, io, path, ttl_s, now, failed)) {
        .cached => |v| return std.fmt.parseInt(i64, v, 10) catch null,
        .skip => return null,
        .held => |f| f,
    };
    defer lock.close(io);
    const fresh = poller.run();
    var buf: [32]u8 = undefined;
    const text = if (fresh) |n| std.fmt.bufPrint(&buf, "{d}", .{n}) catch return fresh else failed;
    cache.write(io, path, text, now) catch {};
    return fresh;
}

fn spawn(arena: std.mem.Allocator, io: Io) ?i64 {
    const res = std.process.run(arena, io, .{
        .argv = &.{ "hoot", "count" },
        .stdout_limit = .limited(256),
        .stderr_limit = .limited(1024),
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(spawn_timeout_ms), .clock = .awake } },
    }) catch return null;

    switch (res.term) {
        .exited => |c| if (c != 0) return null,
        else => return null,
    }
    return std.fmt.parseInt(i64, std.mem.trim(u8, res.stdout, " \t\r\n"), 10) catch null;
}

/// Whether the prompt cache is close enough to expiring to warn about it.
/// Only a known TTL well above the lead counts: with a 5m cache a 10m lead
/// would fire right after every turn.
pub fn coldSoon(now: i64, expires_at: i64, ttl_s: ?i64, lead_s: i64) bool {
    if (lead_s <= 0) return false;
    const ttl = ttl_s orelse return false;
    if (ttl <= 2 * lead_s) return false;
    const remaining = std.math.sub(i64, expires_at, now) catch return false;
    return remaining > 0 and remaining <= lead_s;
}

/// Hoots once per cache window that this session's prompt cache goes cold
/// soon, so a session left alone is picked up while it is still warm. The
/// marker (session -> expiry already warned about) is written before the
/// spawn, so a failing hoot costs one spawn per window, never one per render.
pub fn warnCacheCold(
    arena: std.mem.Allocator,
    io: Io,
    tmp_dir: []const u8,
    session: []const u8,
    label: []const u8,
    expires_at: i64,
    now: i64,
) void {
    const path = cache.pathFor(arena, tmp_dir, "cachewarn", session) catch return;
    var key_buf: [32]u8 = undefined;
    const key = std.fmt.bufPrint(&key_buf, "{d}", .{expires_at}) catch return;
    // Any age: the expiry itself is the key, so the TTL only has to outlive it.
    if (cache.read(arena, io, path, std.math.maxInt(u32), now)) |seen| {
        if (std.mem.eql(u8, seen, key)) return;
    }
    cache.write(io, path, key, now) catch return;

    const minutes = @max(1, @divTrunc(expires_at - now + 59, 60));
    const msg = std.fmt.allocPrint(arena, "{s}: prompt cache goes cold in {d}m", .{ label, minutes }) catch return;
    _ = std.process.run(arena, io, .{
        .argv = &.{ "hoot", "send", msg, "--tag", "claude", "--level", "warn" },
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(1024),
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(send_timeout_ms), .clock = .awake } },
    }) catch {};
}

/// A send toasts, so it gets longer than a count; it runs once an hour at most.
const send_timeout_ms = 3000;

/// One `hoot send`, best effort: a missing or failing hoot is silent.
pub fn send(arena: std.mem.Allocator, io: Io, msg: []const u8, tag: []const u8, level: []const u8) void {
    _ = std.process.run(arena, io, .{
        .argv = &.{ "hoot", "send", msg, "--tag", tag, "--level", level },
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(1024),
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(send_timeout_ms), .clock = .awake } },
    }) catch {};
}

test "coldSoon warns inside the lead, only for a TTL well above it" {
    try std.testing.expect(coldSoon(1000, 1000 + 600, 3600, 600));
    try std.testing.expect(coldSoon(1000, 1000 + 1, 3600, 600));
    try std.testing.expect(!coldSoon(1000, 1000 + 601, 3600, 600));
    try std.testing.expect(!coldSoon(1000, 1000, 3600, 600));
    try std.testing.expect(!coldSoon(1000, 900, 3600, 600));
    try std.testing.expect(!coldSoon(1000, 1100, 300, 600));
    try std.testing.expect(!coldSoon(1000, 1100, 1200, 600));
    try std.testing.expect(!coldSoon(1000, 1100, null, 600));
    try std.testing.expect(!coldSoon(1000, 1100, 3600, 0));
    try std.testing.expect(!coldSoon(std.math.minInt(i64), std.math.maxInt(i64), 3600, 600));
}

const CountingPoller = struct {
    calls: *usize,
    result: ?i64,
    fn run(self: CountingPoller) ?i64 {
        self.calls.* += 1;
        return self.result;
    }
};

test "an unwritable cache dir never spawns hoot, and a failed poll is cached" {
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
        try std.testing.expectEqual(@as(?i64, null), countWith(a, io, 10, missing, CountingPoller{ .calls = &calls, .result = 3 }));
    }
    try std.testing.expectEqual(@as(usize, 0), calls);

    for (0..100) |_| {
        try std.testing.expectEqual(@as(?i64, null), countWith(a, io, 3600, root, CountingPoller{ .calls = &calls, .result = null }));
    }
    try std.testing.expectEqual(@as(usize, 1), calls);
}

test "a hoot poll another redraw holds is neither repeated nor overwritten" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try cache.pathFor(a, root, "hoot", "inbox");
    const lock_path = try std.fmt.allocPrint(a, "{s}.lock", .{path});
    const held = try Io.Dir.cwd().createFile(io, lock_path, .{ .truncate = false, .lock = .exclusive });
    var calls: usize = 0;
    // A late failed poll must not land over the holder's success.
    try std.testing.expectEqual(@as(?i64, null), countWith(a, io, 3600, root, CountingPoller{ .calls = &calls, .result = null }));
    try std.testing.expectEqual(@as(usize, 0), calls);
    try cache.write(io, path, "4", cache.nowSeconds(io));
    held.close(io);
    try std.testing.expectEqual(@as(?i64, 4), countWith(a, io, 3600, root, CountingPoller{ .calls = &calls, .result = null }));
    try std.testing.expectEqual(@as(usize, 0), calls);
}

test "a hoot success replaces the claim, and TTL 0 polls every time" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var calls: usize = 0;
    try std.testing.expectEqual(@as(?i64, 5), countWith(a, io, 3600, root, CountingPoller{ .calls = &calls, .result = 5 }));
    try std.testing.expectEqual(@as(?i64, 5), countWith(a, io, 3600, root, CountingPoller{ .calls = &calls, .result = 9 }));
    try std.testing.expectEqual(@as(usize, 1), calls);
    try std.testing.expectEqual(@as(?i64, 9), countWith(a, io, 0, root, CountingPoller{ .calls = &calls, .result = 9 }));
    try std.testing.expectEqual(@as(?i64, 9), countWith(a, io, 0, root, CountingPoller{ .calls = &calls, .result = 9 }));
    try std.testing.expectEqual(@as(usize, 3), calls);
    // TTL 0 leaves the shared cache alone.
    try std.testing.expectEqual(@as(?i64, 5), countWith(a, io, 3600, root, CountingPoller{ .calls = &calls, .result = 1 }));
}

const BreakingPoller = struct {
    calls: *usize,
    path: []const u8,
    io: Io,
    fn run(self: BreakingPoller) ?i64 {
        self.calls.* += 1;
        // The cache goes unwritable mid-poll: the final write fails.
        Io.Dir.cwd().deleteFile(self.io, self.path) catch {};
        Io.Dir.cwd().createDir(self.io, self.path, .default_dir) catch {};
        return 7;
    }
};

test "a failed final write still spawns hoot once" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try cache.pathFor(a, root, "hoot", "inbox");
    var calls: usize = 0;
    const poller = BreakingPoller{ .calls = &calls, .path = path, .io = io };
    try std.testing.expectEqual(@as(?i64, 7), countWith(a, io, 3600, root, poller));
    for (0..50) |_| try std.testing.expectEqual(@as(?i64, null), countWith(a, io, 3600, root, poller));
    try std.testing.expectEqual(@as(usize, 1), calls);
}
