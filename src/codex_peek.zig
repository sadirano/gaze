//! Codex's quota, read from what Codex already wrote down.
//!
//! Codex is not a status line, so nothing hands gaze its numbers - and asking
//! for them costs a process spawn and a daemon round trip, which the render path
//! cannot afford (that is `codex_quota.zig`, and it is never called from here).
//!
//! But Codex already records its own limits: every session rollout under
//! `~/.codex/sessions/<year>/<month>/<day>/rollout-*.jsonl` carries a
//! `rate_limits` object, and it sits at the tail of the file where a positioned
//! read finds it. So gaze reads the file instead of asking the daemon - the same
//! move as taking the branch from `.git/HEAD` rather than running `git`.
//!
//! This costs no spawn and no request: Codex is never asked anything. The
//! sample is filed under the time Codex recorded it, not the time gaze read
//! it, so an hours-old transcript stays hours old in the log and renders `~`.
//! It shows Codex's activity on this machine only; use elsewhere on the same
//! account is not visible here.
//!
//! The walk is still four directory listings and a 64KB read, which is real next
//! to a 7ms render, so it sits behind `cache.zig` on its own interval.

const std = @import("std");
const Io = std.Io;
const quota = @import("quota.zig");
const cache = @import("cache.zig");
const codex_quota = @import("codex_quota.zig");

/// The marker whose last occurrence in a rollout is the newest sample.
const marker = "\"rate_limits\"";

/// How much of a rollout's tail to read. The object is a few hundred bytes and
/// sits within the last fraction of a percent of the file; 64KB is slack, not a
/// budget.
const tail_bytes = 64 * 1024;

/// How many session files to fall back through. The newest session by name is
/// almost always the right one, but a session that has just opened has not
/// written a sample yet, and stopping there would report nothing at exactly the
/// moment Codex started being used.
const candidates = 3;

/// Refresh `quota-codex.log` from Codex's own transcripts, at most once per
/// `ttl_s`. Silent on every failure, like everything else on the render path:
/// no Codex, no sessions, or an unreadable rollout all mean "no segment".
pub fn refresh(
    arena: std.mem.Allocator,
    io: Io,
    home: []const u8,
    quota_dir: []const u8,
    tmp_dir: []const u8,
    ttl_s: u32,
    now: i64,
) void {
    // Keyed on both ends: two quota dirs fed from one home must not suppress
    // each other's refresh.
    const key = std.fmt.allocPrint(arena, "{s}\x00{s}", .{ home, quota_dir }) catch return;
    const stamp = cache.pathFor(arena, tmp_dir, "codex", key) catch return;
    if (ttl_s > 0 and cache.read(arena, io, stamp, ttl_s, now) != null) return;
    // Stamp first: a Codex that is installed but has never run would otherwise
    // pay for the whole walk on every single redraw.
    cache.write(io, stamp, "1", now) catch {};

    const s = sample(arena, io, home) orelse return;
    // A clock ahead of ours is clamped rather than trusted into the future.
    const observed = @min(s.observed, now);
    // Only ever move the log forward: a transcript sample no newer than the
    // log's last line (an explicit `gaze codex-quota` refresh, say) is old news.
    quota.record(arena, io, quota_dir, .{
        .now = observed,
        .source = "codex",
        .windows = s.windows,
        .only_if_newer = true,
    }, 300);
}

pub const Sample = struct {
    windows: []const quota.Window,
    /// Unix seconds at which Codex recorded it.
    observed: i64,
};

/// How many day folders to read, newest first. The day before the newest is
/// read too: a session that began yesterday and is still running writes into
/// yesterday's folder, and once anything creates today's it would otherwise
/// never be read again.
const day_folders = 2;

/// The newest quota sample Codex has written, or null when there is none.
///
/// Newest means the latest recorded sample, not the latest session start: a
/// long interactive session keeps writing while a short `codex exec` started
/// after it has long finished, so every candidate is read and the one with the
/// greatest `observed` wins.
pub fn sample(arena: std.mem.Allocator, io: Io, home: []const u8) ?Sample {
    const sessions = std.fmt.allocPrint(arena, "{s}{c}.codex{c}sessions", .{
        home, std.fs.path.sep, std.fs.path.sep,
    }) catch return null;

    // year, then month, then day: tiny listings, and no date arithmetic or
    // timezone to get wrong. It also lands on the right day when Codex last ran
    // last week, and the previous folder across a month or year boundary.
    var root = Io.Dir.cwd().openDir(io, sessions, .{ .iterate = true }) catch return null;
    defer root.close(io);
    var days: [day_folders]Io.Dir = undefined;
    var n_days: usize = 0;
    defer for (days[0..n_days]) |d| d.close(io);
    collectDays(arena, io, root, 0, &days, &n_days);

    var best: ?Sample = null;
    for (days[0..n_days]) |day| {
        var names: [candidates][]const u8 = undefined;
        const found = greatestFiles(arena, io, day, &names);
        for (names[0..found]) |name| {
            const s = readSample(arena, io, day, name) orelse continue;
            if (best == null or s.observed > best.?.observed) best = s;
        }
    }
    return best;
}

/// Open the newest day folders under `dir` (the sessions root at depth 0) into
/// `out`, newest first, until it is full or the tree runs out.
fn collectDays(arena: std.mem.Allocator, io: Io, dir: Io.Dir, depth: u2, out: []Io.Dir, n: *usize) void {
    for (datedDirs(arena, io, dir)) |name| {
        if (n.* == out.len) return;
        const sub = dir.openDir(io, name, .{ .iterate = true }) catch continue;
        if (depth == 2) {
            out[n.*] = sub;
            n.* += 1;
            continue;
        }
        collectDays(arena, io, sub, depth + 1, out, n);
        sub.close(io);
    }
}

/// The all-digit subfolder names of `dir`, greatest first. Rollout folders are
/// `<year>/<month>/<day>`, zero-padded, so lexical order is chronological; a
/// folder named anything else (`backup`, say) would sort above every year and
/// dead-end the walk, so it is skipped.
fn datedDirs(arena: std.mem.Allocator, io: Io, dir: Io.Dir) []const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        if (!allDigits(entry.name)) continue;
        const name = arena.dupe(u8, entry.name) catch break;
        list.append(arena, name) catch break;
    }
    std.mem.sort([]const u8, list.items, {}, struct {
        fn gt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, b, a);
        }
    }.gt);
    return list.items;
}

/// The `candidates` greatest rollout names, newest first. Returns how many were
/// filled.
fn greatestFiles(arena: std.mem.Allocator, io: Io, dir: Io.Dir, out: [][]const u8) usize {
    var n: usize = 0;
    var it = dir.iterate();
    while (it.next(io) catch return n) |entry| {
        if (entry.kind == .directory) continue;
        if (!std.mem.startsWith(u8, entry.name, "rollout-")) continue;
        if (!std.mem.endsWith(u8, entry.name, ".jsonl")) continue;

        // Insertion sort into a list of three: cheaper than sorting a day's
        // worth of names to look at the top of it.
        var slot: usize = 0;
        while (slot < n and !std.mem.lessThan(u8, out[slot], entry.name)) slot += 1;
        if (slot == out.len) continue;
        const name = arena.dupe(u8, entry.name) catch return n;
        var i = @min(n, out.len - 1);
        while (i > slot) : (i -= 1) out[i] = out[i - 1];
        out[slot] = name;
        if (n < out.len) n += 1;
    }
    return n;
}

fn readSample(arena: std.mem.Allocator, io: Io, dir: Io.Dir, name: []const u8) ?Sample {
    const file = dir.openFile(io, name, .{}) catch return null;
    defer file.close(io);
    const size = (file.stat(io) catch return null).size;

    const want = @min(size, tail_bytes);
    const buf = arena.alloc(u8, @intCast(want)) catch return null;
    const n = file.readPositionalAll(io, buf, size - want) catch return null;
    const found = parseTail(arena, buf[0..n]) orelse return null;
    // A record with no readable time is skipped: the file's mtime moves with
    // every later append, so it would make an old sample look fresh.
    return .{ .windows = found.windows, .observed = found.observed orelse return null };
}

pub const Found = struct {
    windows: []const quota.Window,
    /// The record's own `timestamp`, when it carried a readable one.
    observed: ?i64,
};

/// The windows named by the last complete `rate_limits` object in `tail`, and
/// the timestamp of the record that holds it.
///
/// Split from disk so the parsing is testable. Walks backwards through markers:
/// a rollout caught mid-write can end on a truncated object, and the sample
/// before it is still perfectly good.
pub fn parseTail(arena: std.mem.Allocator, tail: []const u8) ?Found {
    var end = tail.len;
    while (std.mem.lastIndexOf(u8, tail[0..end], marker)) |at| {
        end = at;
        const obj = balancedObject(tail[at..]) orelse continue;
        const parsed = std.json.parseFromSlice(std.json.Value, arena, obj, .{}) catch continue;
        const w = mapWindows(arena, parsed.value) orelse continue;
        const line_start = if (std.mem.lastIndexOfScalar(u8, tail[0..at], '\n')) |i| i + 1 else 0;
        return .{ .windows = w, .observed = recordTime(tail[line_start..at]) };
    }
    return null;
}

fn allDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// Plain decimal digits as a number; null on anything else, signs included.
fn digits(s: []const u8) ?i64 {
    var n: i64 = 0;
    for (s) |c| {
        if (!std.ascii.isDigit(c)) return null;
        n = n * 10 + (c - '0');
    }
    return n;
}

/// The `"timestamp":"<ISO 8601 UTC>"` a rollout record opens with, as unix
/// seconds. Null when the prefix holds none, or one this does not read: the
/// sample is then skipped rather than given a guessed time.
fn recordTime(prefix: []const u8) ?i64 {
    const key = "\"timestamp\":\"";
    const i = std.mem.indexOf(u8, prefix, key) orelse return null;
    return parseIsoUtc(prefix[i + key.len ..]);
}

/// `YYYY-MM-DDTHH:MM:SS[.fff]Z` as unix seconds. Only UTC (`Z`), only a real
/// calendar date, and the `Z` must end the value.
fn parseIsoUtc(s: []const u8) ?i64 {
    if (s.len < 20 or s[4] != '-' or s[7] != '-' or s[10] != 'T' or s[13] != ':' or s[16] != ':') return null;
    const y = digits(s[0..4]) orelse return null;
    const mo = digits(s[5..7]) orelse return null;
    const d = digits(s[8..10]) orelse return null;
    const h = digits(s[11..13]) orelse return null;
    const mi = digits(s[14..16]) orelse return null;
    const se = digits(s[17..19]) orelse return null;
    var rest = s[19..];
    if (rest.len > 0 and rest[0] == '.') {
        var k: usize = 1;
        while (k < rest.len and std.ascii.isDigit(rest[k])) k += 1;
        if (k == 1) return null;
        rest = rest[k..];
    }
    if (rest.len == 0 or rest[0] != 'Z') return null;
    if (rest.len > 1 and rest[1] != '"') return null;
    if (mo < 1 or mo > 12 or h > 23 or mi > 59 or se > 59) return null;
    const leap = @mod(y, 4) == 0 and (@mod(y, 100) != 0 or @mod(y, 400) == 0);
    const month_days = [_]i64{ 31, if (leap) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    if (d < 1 or d > month_days[@intCast(mo - 1)]) return null;
    // Days from civil (Howard Hinnant's algorithm), proleptic Gregorian.
    const yy = if (mo <= 2) y - 1 else y;
    const era = @divFloor(yy, 400);
    const yoe = yy - era * 400;
    const mp = @mod(mo + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    const days = era * 146097 + doe - 719468;
    return days * 86400 + h * 3600 + mi * 60 + se;
}

/// The `{...}` following `"rate_limits":`, as a slice.
///
/// Brace counting rather than parsing the whole line: a rollout record can be
/// megabytes, and the object wanted is a few hundred bytes of it.
fn balancedObject(from: []const u8) ?[]const u8 {
    const open = std.mem.indexOfScalar(u8, from, '{') orelse return null;
    var depth: usize = 0;
    var in_string = false;
    var escaped = false;
    for (from[open..], open..) |c, i| {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (in_string) {
            switch (c) {
                '\\' => escaped = true,
                '"' => in_string = false,
                else => {},
            }
            continue;
        }
        switch (c) {
            '"' => in_string = true,
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if (depth == 0) return from[open .. i + 1];
            },
            else => {},
        }
    }
    return null;
}

/// The transcript's snake_case spelling of what the app-server returns in
/// camelCase. Same numbers, same meaning, different surface - so the naming is
/// deliberately routed through `codex_quota.windowName`, and a window recorded
/// by a peek and by an explicit refresh cannot end up under two different names.
fn mapWindows(arena: std.mem.Allocator, root: std.json.Value) ?[]const quota.Window {
    if (root != .object) return null;
    const bucket = switch (root.object.get("limit_id") orelse std.json.Value{ .null = {} }) {
        .string => |s| if (s.len > 0) s else "codex",
        else => "codex",
    };

    var out: [quota.max_windows]quota.Window = undefined;
    var n: usize = 0;
    for ([_][]const u8{ "primary", "secondary" }) |slot| {
        if (n == out.len) break;
        const w = root.object.get(slot) orelse continue;
        if (w != .object) continue;
        const used = num(w.object.get("used_percent")) orelse continue;
        if (used < 0 or used > 100) continue;
        const name = codex_quota.windowName(arena, bucket, slot, num(w.object.get("window_minutes"))) catch continue;
        const reset = num(w.object.get("resets_at"));
        out[n] = .{
            .name = name,
            .pct = @intFromFloat(@round(used)),
            .reset = if (reset != null and reset.? > 0 and reset.? < 1e15)
                @intFromFloat(@round(reset.?))
            else
                quota.absent,
        };
        n += 1;
    }
    if (n == 0) return null;
    return arena.dupe(quota.Window, out[0..n]) catch null;
}

fn num(v: ?std.json.Value) ?f64 {
    const n: f64 = switch (v orelse return null) {
        .integer => |x| @floatFromInt(x),
        .float => |x| x,
        else => return null,
    };
    return if (std.math.isFinite(n)) n else null;
}

// ------------------------------------------------------------------- tests

/// A real record, trimmed: the shape Codex writes at the tail of a rollout.
const real_tail =
    \\{"timestamp":"2026-09-20T10:00:00.123Z","type":"event_msg","payload":{"rate_limits":{"limit_id":"codex","limit_name":null,
    \\"primary":{"used_percent":95.0,"window_minutes":300,"resets_at":1789943916},
    \\"secondary":{"used_percent":15.0,"window_minutes":10080,"resets_at":1790530716},
    \\"credits":{"has_credits":false,"unlimited":false,"balance":"0"},
    \\"plan_type":"plus"}}}
;

test "parseTail reads both windows out of a real record" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const w = parseTail(a.allocator(), real_tail).?.windows;
    try std.testing.expectEqual(@as(usize, 2), w.len);
    try std.testing.expectEqualStrings("5h", w[0].name);
    try std.testing.expectEqual(@as(i64, 95), w[0].pct);
    try std.testing.expectEqual(@as(i64, 1789943916), w[0].reset);
    try std.testing.expectEqualStrings("7d", w[1].name);
    try std.testing.expectEqual(@as(i64, 15), w[1].pct);
}

test "parseTail takes the last sample, not the first" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const two = real_tail ++ "\n" ++
        \\{"payload":{"rate_limits":{"limit_id":"codex",
        \\"primary":{"used_percent":97.0,"window_minutes":300,"resets_at":1789943916}}}}
    ;
    const w = parseTail(a.allocator(), two).?.windows;
    try std.testing.expectEqual(@as(i64, 97), w[0].pct);
}

test "parseTail falls back past an object truncated mid-write" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const cut = real_tail ++ "\n" ++
        \\{"payload":{"rate_limits":{"limit_id":"codex","primary":{"used_per
    ;
    // The good sample before the torn one still answers.
    const w = parseTail(a.allocator(), cut).?.windows;
    try std.testing.expectEqual(@as(i64, 95), w[0].pct);
}

test "parseTail is not fooled by a brace inside a string" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const tricky =
        \\{"rate_limits":{"limit_id":"codex","limit_name":"a } \" {",
        \\"primary":{"used_percent":12,"window_minutes":300,"resets_at":1}}}
    ;
    const w = parseTail(a.allocator(), tricky).?.windows;
    try std.testing.expectEqual(@as(i64, 12), w[0].pct);
}

test "parseTail rejects a percentage outside the scale" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const bad =
        \\{"rate_limits":{"primary":{"used_percent":140,"window_minutes":300}}}
    ;
    try std.testing.expect(parseTail(a.allocator(), bad) == null);
}

test "parseTail keeps a window that never says when it resets" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const no_reset =
        \\{"rate_limits":{"primary":{"used_percent":40,"window_minutes":300}}}
    ;
    const w = parseTail(a.allocator(), no_reset).?.windows;
    try std.testing.expectEqual(@as(i64, 40), w[0].pct);
    try std.testing.expectEqual(quota.absent, w[0].reset);
}

test "parseTail finds nothing in a tail that holds no sample" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    try std.testing.expect(parseTail(a.allocator(), "{\"type\":\"message\"}") == null);
    try std.testing.expect(parseTail(a.allocator(), "") == null);
}

test "parseTail carries the record's own time" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    try std.testing.expectEqual(@as(?i64, 1789898400), parseTail(a.allocator(), real_tail).?.observed);
    // No timestamp in the record: unknown, and the caller skips the sample.
    const bare =
        \\{"rate_limits":{"primary":{"used_percent":40,"window_minutes":300}}}
    ;
    try std.testing.expectEqual(@as(?i64, null), parseTail(a.allocator(), bare).?.observed);
}

test "parseIsoUtc reads UTC and refuses what it cannot be sure of" {
    try std.testing.expectEqual(@as(?i64, 1789898400), parseIsoUtc("2026-09-20T10:00:00Z"));
    try std.testing.expectEqual(@as(?i64, 951868799), parseIsoUtc("2000-02-29T23:59:59.999999Z\""));
    try std.testing.expectEqual(@as(?i64, null), parseIsoUtc("2026-09-20T10:00:00+02:00"));
    try std.testing.expectEqual(@as(?i64, null), parseIsoUtc("2026-13-20T10:00:00Z"));
    try std.testing.expectEqual(@as(?i64, null), parseIsoUtc("yesterday"));
    try std.testing.expectEqual(@as(?i64, null), parseIsoUtc("2026-02-31T10:00:00Z"));
    try std.testing.expectEqual(@as(?i64, null), parseIsoUtc("2026-02-29T10:00:00Z"));
    try std.testing.expectEqual(@as(?i64, null), parseIsoUtc("2026-09-20T-1:00:00Z"));
    try std.testing.expectEqual(@as(?i64, null), parseIsoUtc("2026-09-20T10:00:60Z"));
    try std.testing.expectEqual(@as(?i64, null), parseIsoUtc("2026-09-20T10:00:00.Z"));
    try std.testing.expectEqual(@as(?i64, null), parseIsoUtc("2026-09-20T10:00:00Zjunk"));
}

test "refresh files a sample under Codex's time and never moves the log back" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const g = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    try tmp.dir.createDirPath(io, ".codex/sessions/2026/09/20");
    try tmp.dir.writeFile(io, .{ .sub_path = ".codex/sessions/2026/09/20/rollout-2026-09-20T09-00-00-x.jsonl", .data = real_tail ++ "\n" });
    try tmp.dir.createDirPath(io, "q");
    const quota_dir = try std.fs.path.join(g, &.{ home, "q" });

    // Read hours later: the line still says when Codex wrote it.
    const later = 1789898400 + 5 * 3600;
    refresh(g, io, home, quota_dir, home, 0, later);
    const log = try tmp.dir.readFileAlloc(io, "q/quota-codex.log", g, .limited(4096));
    try std.testing.expectEqualStrings("1789898400\t5h=95@1789943916\t7d=15@1790530716\n", log);

    // A newer explicit refresh is already in the log: the transcript is older.
    try tmp.dir.writeFile(io, .{ .sub_path = "q/quota-codex.log", .data = "1789900000\t5h=96@1789943916\t7d=15@1790530716\n" });
    refresh(g, io, home, quota_dir, home, 0, later + 60);
    const kept = try tmp.dir.readFileAlloc(io, "q/quota-codex.log", g, .limited(4096));
    try std.testing.expectEqualStrings("1789900000\t5h=96@1789943916\t7d=15@1790530716\n", kept);
}

fn rolloutAt(comptime iso: []const u8, comptime pct: []const u8) []const u8 {
    return "{\"timestamp\":\"" ++ iso ++ "\",\"payload\":{\"rate_limits\":{\"primary\":{\"used_percent\":" ++ pct ++ ",\"window_minutes\":300,\"resets_at\":1789943916}}}}\n";
}

test "sample keeps the newest recorded sample across sessions and the previous day" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const g = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    // A long session began the evening before (across a month boundary) and
    // is still writing; a short exec started today and finished early.
    try tmp.dir.createDirPath(io, ".codex/sessions/2026/08/31");
    try tmp.dir.createDirPath(io, ".codex/sessions/2026/09/01");
    try tmp.dir.writeFile(io, .{ .sub_path = ".codex/sessions/2026/08/31/rollout-2026-08-31T23-00-00-long.jsonl", .data = rolloutAt("2026-09-01T11:00:00Z", "60") });
    try tmp.dir.writeFile(io, .{ .sub_path = ".codex/sessions/2026/09/01/rollout-2026-09-01T09-00-00-exec.jsonl", .data = rolloutAt("2026-09-01T09:05:00Z", "40") });
    try tmp.dir.writeFile(io, .{ .sub_path = ".codex/sessions/2026/09/01/rollout-2026-09-01T10-00-00-new.jsonl", .data = "{\"type\":\"session_meta\"}\n" });
    // A folder that is not a date sorts above every year and must not win.
    try tmp.dir.createDirPath(io, ".codex/sessions/backup/x/y");
    try tmp.dir.writeFile(io, .{ .sub_path = ".codex/sessions/backup/x/y/rollout-z.jsonl", .data = rolloutAt("2026-09-02T00:00:00Z", "1") });

    const s = sample(g, io, home).?;
    try std.testing.expectEqual(@as(i64, 60), s.windows[0].pct);
    try std.testing.expectEqual(parseIsoUtc("2026-09-01T11:00:00Z").?, s.observed);

    // Within one day, the session that started later but stopped earlier loses.
    try tmp.dir.writeFile(io, .{ .sub_path = ".codex/sessions/2026/09/01/rollout-2026-09-01T08-00-00-int.jsonl", .data = rolloutAt("2026-09-01T12:00:00Z", "70") });
    try std.testing.expectEqual(@as(i64, 70), sample(g, io, home).?.windows[0].pct);
}
