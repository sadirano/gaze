//! What the OTHER tools have left, so handing work over is a glance.
//!
//! Every source writes `quota-<source>.log`, so the tools' levels are already
//! sitting on disk next to each other. Rendering the ones this session is not
//! is a tail read per peer and no spawn - and it answers the question the
//! numbers exist for: there is free quota over there, use it.
//!
//! Two honesty rules, because a status line that shows a stale number as a
//! current one is the failure this project refuses:
//!
//!   * A window past its reset reads as 0%. The old level certainly ended
//!     there; whatever was spent since is unknown, so this is a floor rather
//!     than a measurement, and the `~` below still applies to it.
//!   * Anything else older than `stale_after_s` renders with a `~`, because the
//!     tool has not reported since and nobody knows what it did meanwhile.

const std = @import("std");
const Io = std.Io;
const quota = @import("quota.zig");

/// Every source gaze knows how to file a sample under, with the single letter it
/// renders as. Small and fixed: probing three paths costs less than listing the
/// directory to discover them.
///
/// The letters exist because this segment is a glance, not a report - it shares
/// a line with everything else and has to stay out of the way. `X` is for
/// CodeX, since `C` belongs to Claude.
pub const Peer = struct {
    source: []const u8,
    tag: []const u8,
};

pub const known = [_]Peer{
    .{ .source = "claude", .tag = "C" },
    .{ .source = "agy", .tag = "A" },
    .{ .source = "codex", .tag = "X" },
    .{ .source = "zai", .tag = "Z" },
};

/// The peers to render, in order: `known` when `list` is null (auto), else
/// the listed sources in the order the person listed them.
pub fn ordered(arena: std.mem.Allocator, list: ?[]const []const u8) []const Peer {
    const names = list orelse return &known;
    var out: std.ArrayList(Peer) = .empty;
    for (names) |name| for (known) |p| {
        if (std.mem.eql(u8, p.source, name)) out.append(arena, p) catch return &known;
    };
    return out.items;
}

/// The letter for an allowance within a peer, so `A` becomes `Ag` or `Ac`.
///
/// Antigravity's bucket ids name a billing tier rather than a model, so `3p`
/// (third party) is the one you reach by setting a Claude model - which is why
/// it renders `c` and not `3`, and `gemini-argon-wtu` renders `a`
/// so it cannot read as the `g` tier. Anything unrecognised falls back to its first
/// letter, which keeps a new bucket readable without a code change.
pub fn groupTag(group: []const u8) []const u8 {
    if (group.len == 0) return "";
    // Z AI's windows are `zai-5h`/`zai-7d`: one allowance, so no letter.
    if (std.mem.eql(u8, group, "zai")) return "";
    if (std.mem.eql(u8, group, "gemini")) return "g";
    if (std.mem.eql(u8, group, "3p")) return "c";
    if (std.mem.eql(u8, group, "gemini-argon-wtu")) return "a";
    // Sliced out of a static string: returning the address of a local array
    // would hand back a pointer to a dead stack frame.
    const lower = "abcdefghijklmnopqrstuvwxyz";
    for (group) |c| {
        if (std.ascii.isAlphabetic(c)) {
            const i = std.ascii.toLower(c) - 'a';
            return lower[i .. i + 1];
        }
    }
    return group[0..1];
}

/// Past this, a sample is marked rather than trusted. Half an hour is long
/// enough that a quiet tool is not constantly flagged, short enough that a
/// number you act on was true recently.
pub const stale_after_s: i64 = 30 * 60;

/// Only the tail is read: the log is append-only and a line is well under this.
const tail_bytes = 512;

pub const Level = struct {
    /// How used the peer's most available allowance is.
    ///
    /// Within one allowance every window binds, so the fullest of them is the
    /// one that stops you: `5h=90 7d=10` means 90. Across INDEPENDENT
    /// allowances they are alternatives, so the emptiest is what is actually
    /// open: Antigravity at `3p-5h=100 gemini-5h=0` can still take work, and
    /// reporting 100 there would send it away from a tool with a free window.
    pct: i64,
    /// Whether the sample is old enough that it should be shown as uncertain.
    stale: bool,
    /// Which allowance `pct` belongs to, or "" when the peer meters only one.
    ///
    /// Naming it is the actionable half: "agy 33%" says work could go there,
    /// "agy/gemini 33%" says which model setting would actually receive it.
    group: []const u8,
};

/// The peer's current level from its log, or null when it has never reported.
pub fn read(
    arena: std.mem.Allocator,
    io: Io,
    quota_dir: []const u8,
    source: []const u8,
    now: i64,
) ?Level {
    const path = std.fmt.allocPrint(arena, "{s}{c}quota-{s}.log", .{
        quota_dir, std.fs.path.sep, source,
    }) catch return null;

    const file = Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    const size = (file.stat(io) catch return null).size;
    if (size == 0) return null;

    const want = @min(size, tail_bytes);
    const buf = arena.alloc(u8, @intCast(want)) catch return null;
    const n = file.readPositionalAll(io, buf, size - want) catch return null;
    return parse(buf[0..n], now);
}

/// The level named by the last complete line of a quota log.
///
/// Split from disk so the rules are testable. A partial first line is expected -
/// the read starts at a fixed offset from the end, not at a line boundary. A
/// partial LAST line is possible too, from a writer caught mid-append, so only
/// a line that ends in a newline counts.
pub fn parse(tail: []const u8, now: i64) ?Level {
    const end = std.mem.lastIndexOfScalar(u8, tail, '\n') orelse return null;
    const trimmed = std.mem.trimEnd(u8, tail[0..end], " \t\r");
    const begin = if (std.mem.lastIndexOfScalar(u8, trimmed, '\n')) |i| i + 1 else 0;
    var fields = std.mem.splitScalar(u8, trimmed[begin..], '\t');

    const ts = std.fmt.parseInt(i64, fields.next() orelse return null, 10) catch return null;
    var observed_at = ts;

    // Group across the whole record: reconciliation can append a carried
    // window after fields from a different allowance.
    const Allowance = struct { group: []const u8, pct: ?i64 = null, invalid: bool = false };
    var allowances: [quota.max_windows]Allowance = undefined;
    var groups: usize = 0;

    while (fields.next()) |f| {
        if (std.mem.startsWith(u8, f, "!obs=")) {
            observed_at = std.fmt.parseInt(i64, f[5..], 10) catch return null;
            if (observed_at > ts) return null;
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, f, '=') orelse return null;
        if (eq == 0) return null;
        const g = quota.groupOf(f[0..eq]);
        var index: usize = 0;
        while (index < groups and !std.mem.eql(u8, allowances[index].group, g)) : (index += 1) {}
        if (index == groups) {
            if (groups == allowances.len) return null;
            allowances[groups] = .{ .group = g };
            groups += 1;
        }
        const rest = f[eq + 1 ..];
        const at = std.mem.indexOfScalar(u8, rest, '@');
        var pct = std.fmt.parseInt(i64, rest[0 .. at orelse rest.len], 10) catch { allowances[index].invalid = true; continue; };
        if (pct < 0 or pct > 100) { allowances[index].invalid = true; continue; }

        // A window whose reset has passed is empty again, whatever it said when
        // it was written. No request needed to know that.
        if (at) |a| {
            const reset = std.fmt.parseInt(i64, rest[a + 1 ..], 10) catch { allowances[index].invalid = true; continue; };
            if (now > reset) pct = 0;
        }
        if (allowances[index].pct == null or pct > allowances[index].pct.?) allowances[index].pct = pct;
    }
    // Fullest window within an allowance, emptiest valid allowance across them.
    var open: ?i64 = null;
    var open_group: []const u8 = "";
    for (allowances[0..groups]) |allowance| {
        if (allowance.invalid) continue;
        const pct = allowance.pct orelse continue;
        if (open == null or pct < open.?) {
            open = pct;
            open_group = allowance.group;
        }
    }

    const pct = open orelse return null;
    const age = std.math.sub(i64, now, observed_at) catch return null;
    return .{
        .pct = pct,
        .stale = age < 0 or age > stale_after_s,
        .group = if (groups > 1) open_group else "",
    };
}

// ------------------------------------------------------------------- tests

test "parse takes the most used window as the binding one" {
    const l = parse("1000\t5h=4@9000\t7d=47@9000\n", 1100).?;
    try std.testing.expectEqual(@as(i64, 47), l.pct);
    try std.testing.expect(!l.stale);
    try std.testing.expectEqualStrings("", l.group);
}

test "parse reports the emptiest allowance when a tool meters several" {
    // Antigravity with its Claude bucket spent and its Gemini bucket untouched.
    // Reporting 100 would send work away from a tool with a completely free
    // window.
    const l = parse("1000\t3p-5h=100@9000\t3p-weekly=33@9000\tgemini-5h=0@9000\tgemini-weekly=33@9000\n", 1100).?;
    try std.testing.expectEqual(@as(i64, 33), l.pct);
    // Naming the open door is the point: it says which model setting takes work.
    try std.testing.expectEqualStrings("gemini", l.group);
}

test "parse still binds on the fullest window inside one allowance" {
    const l = parse("1000\t3p-5h=100@9000\t3p-weekly=20@9000\n", 1100).?;
    try std.testing.expectEqual(@as(i64, 100), l.pct);
    // One allowance metered two ways is not a choice between doors.
    try std.testing.expectEqualStrings("", l.group);
}

test "parse reads the last line when the read began mid-line" {
    const torn = "0\t7d=9@90\n2000\t5h=30@9000\n";
    try std.testing.expectEqual(@as(i64, 30), parse(torn, 2100).?.pct);
}

test "parse ignores a last line still being written" {
    try std.testing.expectEqual(@as(i64, 30), parse("2000\t5h=30@9000\n2100\t5h=9", 2100).?.pct);
    try std.testing.expect(parse("2000\t5h=30@9000", 2100) == null);
}

test "parse treats a window past its reset as empty" {
    // 95% five-hour, but the reset has been and gone: it is 0 now, and the
    // seven-day window at 15% becomes the binding one.
    const l = parse("1000\t5h=95@1500\t7d=15@99999\n", 2000).?;
    try std.testing.expectEqual(@as(i64, 15), l.pct);
}

test "parse keeps a window whose reset has not arrived" {
    const l = parse("1000\t5h=95@3000\t7d=15@99999\n", 2000).?;
    try std.testing.expectEqual(@as(i64, 95), l.pct);
}

test "parse marks an old sample stale" {
    try std.testing.expect(parse("1000\t5h=40\n", 1000 + stale_after_s + 1).?.stale);
    try std.testing.expect(!parse("1000\t5h=40\n", 1000 + stale_after_s).?.stale);
    // A clock that moved backwards is not a fresh sample either.
    try std.testing.expect(parse("2000\t5h=40\n", 1000).?.stale);
}

test "parse rejects an overflowing timestamp age" {
    try std.testing.expect(parse("-9223372036854775808\t5h=40\n", 1) == null);
}

test "parse omits an allowance with a malformed binding window" {
    try std.testing.expect(parse("1000\t5h=bad@9000\t7d=10@9000\n", 1100) == null);
    const other = parse("1000\t3p-5h=bad@9000\t3p-weekly=10@9000\tgemini-5h=20@9000\n", 1100).?;
    try std.testing.expectEqual(@as(i64, 20), other.pct);
    try std.testing.expectEqualStrings("gemini", other.group);
    try std.testing.expect(parse("1000\t5h=40@bad\t7d=10@9000\n", 1100) == null);
    try std.testing.expect(parse("1000\t5h-broken\t7d=10@9000\n", 1100) == null);
}

test "parse invalidates an allowance across interleaved fields" {
    const l = parse("1000\t3p-5h=10@9000\tgemini-5h=80@9000\t3p-weekly=bad@9000\n", 1100).?;
    try std.testing.expectEqual(@as(i64, 80), l.pct);
    try std.testing.expectEqualStrings("gemini", l.group);
}

test "parse uses the oldest carried observation for staleness" {
    const l = parse("4000\t5h=90@9000\t7d=11@99999\t!obs=1000\n", 4000).?;
    try std.testing.expectEqual(@as(i64, 90), l.pct);
    try std.testing.expect(l.stale);
}

test "read marks a carried binding window stale after another window advances" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path[0..try tmp.dir.realPath(io, &path)];
    const first = [_]quota.Window{
        .{ .name = "5h", .pct = 90, .reset = 9000 },
        .{ .name = "7d", .pct = 10, .reset = 99999 },
    };
    const later = [_]quota.Window{.{ .name = "7d", .pct = 11, .reset = 99999 }};
    quota.record(a, io, dir, .{ .now = 1000, .source = "claude", .windows = &first }, 300);
    quota.record(a, io, dir, .{ .now = 4000, .source = "claude", .windows = &later }, 300);
    const level = read(a, io, dir, "claude", 4000).?;
    try std.testing.expectEqual(@as(i64, 90), level.pct);
    try std.testing.expect(level.stale);
}

test "read keeps an unchanged usage fresh across reset jitter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path[0..try tmp.dir.realPath(io, &path)];
    const first = [_]quota.Window{.{ .name = "3p-5h", .pct = 40, .reset = 9000 }};
    const refreshed = [_]quota.Window{.{ .name = "3p-5h", .pct = 40, .reset = 9001 }};
    quota.record(a, io, dir, .{ .now = 1000, .source = "agy", .windows = &first }, 300);
    quota.record(a, io, dir, .{ .now = 4000, .source = "agy", .windows = &refreshed }, 300);
    const level = read(a, io, dir, "agy", 4000).?;
    try std.testing.expectEqual(@as(i64, 40), level.pct);
    try std.testing.expect(!level.stale);
}

test "parse ignores a window with no usable percentage" {
    try std.testing.expect(parse("1000\t5h=abc\n", 1000) == null);
    try std.testing.expect(parse("1000\t5h=140\n", 1000) == null);
    try std.testing.expect(parse("1000\n", 1000) == null);
    try std.testing.expect(parse("", 1000) == null);
}

test "groupTag names the door in one letter" {
    try std.testing.expectEqualStrings("g", groupTag("gemini"));
    // `3p` is the tier you reach with a Claude model, so it reads as c, not 3.
    try std.testing.expectEqualStrings("c", groupTag("3p"));
    try std.testing.expectEqualStrings("a", groupTag("gemini-argon-wtu"));
    try std.testing.expectEqualStrings("", groupTag(""));
    // An unknown bucket stays readable without anyone editing this table.
    try std.testing.expectEqualStrings("o", groupTag("opus-tier"));
    try std.testing.expectEqualStrings("p", groupTag("4pro"));
}

test "ordered keeps known order on auto and the listed order otherwise" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqual(known.len, ordered(arena.allocator(), null).len);
    const list = [_][]const u8{ "zai", "claude" };
    const got = ordered(arena.allocator(), &list);
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqualStrings("Z", got[0].tag);
    try std.testing.expectEqualStrings("C", got[1].tag);
    try std.testing.expectEqualStrings("", groupTag("zai"));
}
