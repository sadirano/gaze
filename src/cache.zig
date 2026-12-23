//! A timestamped one-line cache, so an expensive answer can be reused for a
//! few seconds instead of re-derived on every redraw.
//!
//! Two segments need this and for the same reason: asking git whether the tree
//! is dirty costs ~37ms, and asking hoot for the unseen count costs ~26ms -
//! together far more than everything else gaze does. Neither answer changes
//! anywhere near as often as the status line redraws, so both are polled on an
//! interval and read from here in between.
//!
//! Entries are `<unix seconds> <value>\n` in one file. Every failure path returns
//! "no cache", which only ever costs a re-poll - never a wrong answer.

const std = @import("std");
const Io = std.Io;

/// A cache file per (kind, key). `key` is hashed so the filename stays short
/// and legal no matter how deep the path it identifies is.
pub fn pathFor(
    arena: std.mem.Allocator,
    tmp_dir: []const u8,
    kind: []const u8,
    key: []const u8,
) ![]const u8 {
    var hash = std.hash.Wyhash.init(0);
    hash.update(key);
    return std.fmt.allocPrint(arena, "{s}{c}gaze-{s}-{x}", .{
        tmp_dir,
        std.fs.path.sep,
        kind,
        hash.final(),
    });
}

/// The cached value, but only while it is younger than `ttl_s`.
pub fn read(
    arena: std.mem.Allocator,
    io: Io,
    path: []const u8,
    ttl_s: u32,
    now: i64,
) ?[]const u8 {
    const content = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(128)) catch return null;
    return parse(content, ttl_s, now);
}

/// Split from the file read so the staleness rules are testable without disk.
pub fn parse(content: []const u8, ttl_s: u32, now: i64) ?[]const u8 {
    if (content.len == 0 or content[content.len - 1] != '\n') return null;
    const line = content[0 .. content.len - 1];
    if (std.mem.indexOfAny(u8, line, "\r\n") != null) return null;
    const space = std.mem.indexOfScalar(u8, line, ' ') orelse return null;

    const ts = std.fmt.parseInt(i64, line[0..space], 10) catch return null;
    const age = std.math.sub(i64, now, ts) catch return null;
    // A negative age means the clock moved backwards; treat that as stale rather
    // than trusting a future timestamp and pinning a wrong answer indefinitely.
    if (age < 0 or age >= @as(i64, ttl_s)) return null;

    const value = std.mem.trim(u8, line[space + 1 ..], " \t");
    return if (value.len == 0) null else value;
}

pub fn write(io: Io, path: []const u8, value: []const u8, now: i64) !void {
    var buf: [128]u8 = undefined;
    const line = try std.fmt.bufPrint(&buf, "{d} {s}\n", .{ now, value });
    var entry = try Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer entry.deinit(io);
    try entry.file.writeStreamingAll(io, line);
    try entry.replace(io);
}

/// Keep the lock file in place so all contenders lock the same file even
/// when the entry is replaced. Closing the handle releases the lock.
pub fn tryLock(arena: std.mem.Allocator, io: Io, path: []const u8) !Io.File {
    const lock_path = try std.fmt.allocPrint(arena, "{s}.lock", .{path});
    return Io.Dir.cwd().createFile(io, lock_path, .{
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
    });
}

pub fn nowSeconds(io: Io) i64 {
    const ts = Io.Timestamp.now(io, .real);
    return @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_s));
}

test "parse returns a fresh value" {
    try std.testing.expectEqualStrings("1", parse("999995 1\n", 30, 1_000_000).?);
    try std.testing.expectEqualStrings("7", parse("999995 7\n", 30, 1_000_000).?);
}

test "parse treats the ttl boundary as stale" {
    try std.testing.expect(parse("999970 1\n", 30, 1_000_000) == null);
    try std.testing.expect(parse("999000 1\n", 30, 1_000_000) == null);
}

test "parse rejects a future timestamp" {
    try std.testing.expect(parse("1000500 0\n", 30, 1_000_000) == null);
}

test "parse rejects an overflowing timestamp age" {
    try std.testing.expect(parse("-9223372036854775808 1\n", 30, 1) == null);
}

test "parse rejects malformed content" {
    try std.testing.expect(parse("garbage", 30, 1_000_000) == null);
    try std.testing.expect(parse("", 30, 1_000_000) == null);
    try std.testing.expect(parse("999995", 30, 1_000_000) == null);
    try std.testing.expect(parse("999995 \n", 30, 1_000_000) == null);
}

test "cache rejects a clipped badge and replaces a longer entry in full" {
    try std.testing.expect(parse("999995 stock 0.5d", 30, 1_000_000) == null);
    try std.testing.expect(parse("999995 stock 0.5d\n short 2.3d", 30, 1_000_000) == null);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/badge", .{tmp.sub_path});
    defer std.testing.allocator.free(dir);
    try write(std.testing.io, dir, "stock 0.5d short 2.3d", 1_000_000);
    try write(std.testing.io, dir, "stock 2.0d", 1_000_001);
    var buf: [128]u8 = undefined;
    const contents = try Io.Dir.cwd().readFile(std.testing.io, dir, &buf);
    try std.testing.expectEqualStrings("1000001 stock 2.0d\n", contents);
}
