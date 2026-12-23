//! The work-stock badge from may, an optional work list. Off unless asked for
//! (`--may` or `GAZE_MAY=1`), and polled on an interval.
//!
//! `may badge --who <tool>` prints one line, `stock 1.5d` (with `+` when some
//! ready work has no estimate, and ` short 2.3d` when the ready work runs out
//! before the weekly reset), and `stock ?` when it cannot tell. It reads may's
//! SQLite db and runs `gaze quota --json`, so it is a process spawn plus one
//! more: it goes behind the cache, failures included, and under a deadline.
//! Stock moves when work is filed or the week is spent, so a minute of lag
//! costs nothing.

const std = @import("std");
const Io = std.Io;
const cache = @import("cache.zig");
const spawn = @import("child.zig").spawn;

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
) ?[]const u8 {
    const path = cache.pathFor(arena, tmp_dir, "may", who) catch
        return accept(ask(arena, io, who) catch return null);

    if (ttl_s > 0) {
        if (cache.read(arena, io, path, ttl_s, now)) |v| return accept(v);
    }

    const fresh = if (ask(arena, io, who)) |out| accept(out) else |_| null;
    cache.write(io, path, fresh orelse failed, now) catch {};
    return fresh;
}

/// `may badge` output reduced to what the line may show: one line of the
/// form `stock <digit>...`, at most 64 printable ASCII bytes. A usage text
/// (a may older than `badge`), `stock ?` and the cached failure marker all
/// fail this, so they render nothing rather than a guess.
pub fn accept(raw: []const u8) ?[]const u8 {
    const text = std.mem.trim(u8, raw, " \t\r\n");
    const prefix = "stock ";
    if (text.len <= prefix.len or text.len > 64) return null;
    if (!std.mem.startsWith(u8, text, prefix)) return null;
    if (!std.ascii.isDigit(text[prefix.len])) return null;
    for (text) |c| if (c < 0x20 or c > 0x7e) return null;
    return text;
}

/// Whether the badge says the ready work runs out before the weekly reset.
pub fn short(text: []const u8) bool {
    return std.mem.indexOf(u8, text, " short ") != null;
}

/// `may badge --who <who>`'s stdout, or an error once the deadline has passed
/// and the child has been killed. stderr is dropped.
fn ask(arena: std.mem.Allocator, io: Io, who: []const u8) ![]const u8 {
    var child = try spawn(io, .{
        .argv = &.{ "may", "badge", "--who", who },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer child.reap(io);
    const Result = union(enum) { reply: anyerror![]const u8, timeout: Io.Cancelable!void };
    var buffer: [2]Result = undefined;
    var select = Io.Select(Result).init(io, &buffer);
    // Close the child's end first. The local handles and arena must stay
    // valid until the exchange has stopped using them.
    defer {
        child.terminate();
        select.cancelDiscard();
    }
    try select.concurrent(.reply, readStdout, .{ arena, io, child.stdout().? });
    try select.concurrent(.timeout, waitTimeout, .{ io, @as(i64, spawn_timeout_ms) });
    return switch (try select.await()) {
        .reply => |result| try result,
        .timeout => |result| {
            try result;
            return error.MayTimeout;
        },
    };
}

fn waitTimeout(io: Io, ms: i64) Io.Cancelable!void {
    try io.sleep(.fromMilliseconds(ms), .awake);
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
    try std.testing.expect(accept("stock 1.00000000000000000000000000000000000000000000000000000000000000d") == null);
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

    try cache.write(io, try cache.pathFor(a, dir, "may", "claude"), "stock 0.5d short 2.3d", now);
    try std.testing.expectEqualStrings("stock 0.5d short 2.3d", badge(a, io, 60, dir, "claude", now + 10).?);

    // Keyed by tool: another tool's entry is not this one's.
    try cache.write(io, try cache.pathFor(a, dir, "may", "agy"), failed, now);
    try std.testing.expect(badge(a, io, 60, dir, "agy", now + 10) == null);
}
