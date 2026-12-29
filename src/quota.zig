//! Records the quota numbers the status line is already handed, so that pace can
//! be computed from them later - for whichever tool gaze is the status line of.
//!
//! Claude Code puts `rate_limits.{five_hour,seven_day}.{used_percentage,resets_at}`
//! in every status line payload; Antigravity puts a map of arbitrarily named
//! buckets. gaze renders those percentages and drops them. One sample answers
//! "how much is left"; it cannot answer "am I on pace to finish the window at
//! 100%", which needs a history - and for an allowance that does not roll over,
//! that second question is the one with money in it.
//!
//! So each render appends a sample to a durable log. Two shapes had to survive
//! that:
//!
//!   * The tools do not agree on how many windows there are or what they are
//!     called. A line is therefore a timestamp plus one `<name>=<pct>@<reset>`
//!     field per window, in the payload's own order - self-describing, variable
//!     length, and no schema change when a tool adds a bucket.
//!   * The tools must not interleave. Each source owns `quota-<source>.log`,
//!     so `tail -1` answers "where is that tool right now" with no filtering,
//!     and `ls quota-*.log` answers "which tools have ever reported".
//!
//! Writes are deduped through a per-source state file: a sample lands only when
//! some window's percentage or reset has moved, or `min_interval_s` has
//! elapsed. A busy session writes about one line per percentage point; a redraw
//! loop that keeps running while nothing is spent still writes one heartbeat
//! line per interval, so the log grows for as long as renders continue. Nothing
//! here rotates it.
//!
//! Per gaze's one invariant, every failure here is silent. A log that cannot be
//! written costs a gap in history; it must never cost a status line.

const std = @import("std");
const Io = std.Io;

/// Where the quota logs live: GAZE_QUOTA_DIR, else `%APPDATA%\sadirano\gaze` on
/// Windows, else `$XDG_STATE_HOME/gaze` or `$HOME/gaze`. Unlike the caches in
/// TEMP this is history that has to survive a temp sweep. The override is also
/// how the tests keep off the real one.
pub fn stateDir(a: std.mem.Allocator, env: *const std.process.Environ.Map) ![]const u8 {
    if (envSet(env, "GAZE_QUOTA_DIR")) |d| return d;
    if (@import("builtin").os.tag == .windows) {
        if (envSet(env, "APPDATA")) |base| return std.fs.path.join(a, &.{ base, "sadirano", "gaze" });
    }
    const base = envSet(env, "XDG_STATE_HOME") orelse envSet(env, "HOME") orelse return ".";
    return std.fs.path.join(a, &.{ base, "gaze" });
}

/// An empty variable counts as unset: joined onto a path it would silently
/// turn the state directory relative to wherever the process happens to run.
pub fn envSet(env: *const std.process.Environ.Map, key: []const u8) ?[]const u8 {
    const v = env.get(key) orelse return null;
    return if (v.len > 0) v else null;
}

/// A percentage or timestamp that the payload did not carry. Absent windows are
/// dropped from the line entirely rather than written as -1: with named fields,
/// the absence of the name is already the signal, and a reader never has to
/// decide whether -1 means "missing" or "impossible".
pub const absent: i64 = -1;

/// Enough for every window any one tool reports at once. Past this the extra
/// buckets are dropped rather than the line being refused - a short sample beats
/// no sample.
pub const max_windows = 8;

/// Window names come from the payload (Antigravity's are model or tier ids), so
/// they are cut to something that cannot break a tab-separated line.
pub const max_name_len = 32;

/// One allowance window: Claude's five-hour and seven-day, or one of
/// Antigravity's buckets.
pub const Window = struct {
    /// Short, stable, ASCII: `5h`, `7d`, or the bucket id.
    name: []const u8,
    /// Used percentage, 0-100. Antigravity reports what is left, so the caller
    /// inverts; the log only ever holds "how much is gone".
    pct: i64,
    /// Unix seconds at which this window resets, or `absent`.
    reset: i64 = absent,
    /// The timestamp of the reading retained by reconciliation.
    observed_at: i64 = absent,
    /// Original reset when alert replay aligns a collector answer to its window.
    answered_reset: ?i64 = null,
};

pub const Sample = struct {
    now: i64,
    /// Conservative oldest observation when a prior reading is carried.
    observed_at: i64 = absent,
    /// Which tool this came from: the log file is named after it.
    source: []const u8,
    windows: []const Window,
    /// Write only when `now` is later than the log's last line. Set by a
    /// sample read from a transcript, which may be older than what an explicit
    /// refresh already wrote; checked under the state lock so no writer can
    /// slip in between the check and the append.
    only_if_newer: bool = false,
    /// The source itself answered just now, so this cannot be an idle
    /// session's old reading: it may lower a running window by itself. After
    /// reconciling, true only when it did, which is what the log marks.
    direct: bool = false,
    /// Raw windows answered by the collector, before reconciliation.
    answers: []const Window = &.{},
};

/// Tab-separated so it stays greppable and parses with a split: ASCII only, one
/// line per sample, newest appended at the end.
///
///     <unix seconds>\t<name>=<pct>@<reset>\t<name>=<pct>
///
/// The `@<reset>` half is omitted when the payload did not say, so a field is
/// either `name=pct` or `name=pct@reset` and never carries a filler value.
/// `!obs=<unix seconds>` records the oldest carried observation when needed;
/// `!direct` marks a drop taken on the source's own answer, so a reader
/// replaying the rules takes it too. `!answer=name=pct@reset` carries one raw
/// collector answer, including an unchanged level. A carried window has no
/// such field. `!` cannot occur in a sanitized window name.
pub fn formatLine(buf: []u8, s: Sample) ![]const u8 {
    var n: usize = (try std.fmt.bufPrint(buf, "{d}", .{s.now})).len;
    try formatWindows(buf, &n, s.windows, "");
    if (s.observed_at != absent and s.observed_at < s.now) {
        try put(buf, &n, '\t');
        n += (try std.fmt.bufPrint(buf[n..], "!obs={d}", .{s.observed_at})).len;
    }
    if (s.direct) n += (try std.fmt.bufPrint(buf[n..], "\t{s}", .{direct_mark})).len;
    try formatWindows(buf, &n, s.answers, answer_prefix);
    try put(buf, &n, '\n');
    return buf[0..n];
}

fn formatWindows(buf: []u8, n: *usize, windows: []const Window, prefix: []const u8) !void {
    for (windows[0..@min(windows.len, max_windows)]) |w| {
        if (w.pct == absent) continue;
        n.* += (try std.fmt.bufPrint(buf[n.*..], "\t{s}", .{prefix})).len;
        n.* += (try writeName(buf[n.*..], w.name)).len;
        n.* += (try std.fmt.bufPrint(buf[n.*..], "={d}", .{w.pct})).len;
        if (w.reset != absent) n.* += (try std.fmt.bufPrint(buf[n.*..], "@{d}", .{w.reset})).len;
    }
}

pub const answer_prefix = "!answer=";
pub const max_line = 64 + 2 * max_windows * (max_name_len + 32 + answer_prefix.len);

/// The log field for `Sample.direct`.
pub const direct_mark = "!direct";

/// `bufPrint` and `writeName` still succeed when their text ends on the
/// buffer's last byte, so the byte after them needs a check of its own.
fn put(buf: []u8, n: *usize, byte: u8) !void {
    if (n.* >= buf.len) return error.NoSpaceLeft;
    buf[n.*] = byte;
    n.* += 1;
}

/// How far a reset may drift before it counts as moved. A countdown such as
/// Antigravity's `reset_in_seconds` is anchored to the render clock, so the same
/// reset re-stated a second later lands a second later; a reset that really
/// moved (a new window) moves by hours.
pub const reset_tolerance_s: i64 = 120;

pub const Reading = struct { pct: i64, reset: i64 = absent };

/// Keep the most recent credible reading for one named allowance window.
pub fn reconcileWindow(prev: ?Reading, incoming: ?Reading, now: i64) ?Reading {
    const inc: ?Reading = if (incoming) |r|
        (if (r.reset != absent and r.reset <= now) null else r)
    else
        null;
    const old = prev orelse return inc;
    if (old.reset == absent or (inc != null and inc.?.reset == absent)) return inc;
    if (now >= old.reset) return inc;
    const current = inc orelse return old;
    const delta = @as(i128, current.reset) - old.reset;
    if (@abs(delta) <= reset_tolerance_s) return if (current.pct > old.pct)
        .{ .pct = current.pct, .reset = old.reset }
    else
        old;
    if (delta < 0) return old;
    // An idle 0% reset floats with the clock, so it waits for usage; a used
    // window that drops to 0% with a later reset was reset early.
    return if (current.pct > 0 or old.pct > 0) current else old;
}

/// Both readings name the same running window: neither expired, resets within
/// tolerance.
fn sameRunning(prev: ?Reading, incoming: ?Reading, now: i64) ?[2]Reading {
    const old = prev orelse return null;
    const inc = incoming orelse return null;
    if (old.reset == absent or inc.reset == absent) return null;
    if (now >= old.reset or inc.reset <= now) return null;
    if (@abs(@as(i128, inc.reset) - old.reset) > reset_tolerance_s) return null;
    return .{ old, inc };
}

/// The incoming reading raises a running window. Only the freshest session can
/// do that, so the sample carrying it is current, never a stale replay.
pub fn advances(prev: ?Reading, incoming: ?Reading, now: i64) bool {
    const pair = sameRunning(prev, incoming, now) orelse return false;
    return pair[1].pct > pair[0].pct;
}

/// How far a live sample must lower a running window before it counts as a
/// real drop rather than the source's own one-point rounding flips.
pub const drop_noise_pct: i64 = 5;

/// `reconcileWindow`, except that a `live` sample (one that advanced some
/// window, or a direct answer) may also lower a running window by more than `drop_noise_pct`:
/// usage really can drop mid-window, with the reset unchanged.
pub fn reconcileLive(prev: ?Reading, incoming: ?Reading, now: i64, live: bool) ?Reading {
    if (live) if (sameRunning(prev, incoming, now)) |pair| {
        if (pair[0].pct - pair[1].pct > drop_noise_pct) return .{ .pct = pair[1].pct, .reset = pair[0].reset };
    };
    return reconcileWindow(prev, incoming, now);
}

/// Reconcile one log row's fields, in place, against the row before it.
/// `direct` is the row's `!direct` mark.
pub fn reconcileFields(prev: []const ?Reading, fields: []?Reading, now: i64, direct: bool) void {
    var live = direct;
    for (prev, fields) |p, f| live = live or advances(p, f, now);
    for (prev, fields) |p, *f| f.* = reconcileLive(p, f.*, now, live);
}

test "a sample that advances one window may lower another" {
    const prev = [_]?Reading{ .{ .pct = 85, .reset = 2000 }, .{ .pct = 99, .reset = 9000 } };
    var live = [_]?Reading{ .{ .pct = 86, .reset = 2000 }, .{ .pct = 51, .reset = 9000 } };
    reconcileFields(&prev, &live, 1000, false);
    try std.testing.expectEqualDeep([_]?Reading{ .{ .pct = 86, .reset = 2000 }, .{ .pct = 51, .reset = 9000 } }, live);
    var stale = [_]?Reading{ .{ .pct = 85, .reset = 2000 }, .{ .pct = 51, .reset = 9000 } };
    reconcileFields(&prev, &stale, 1000, false);
    try std.testing.expectEqualDeep(prev, stale);
    var new_window = [_]?Reading{ .{ .pct = 1, .reset = 20000 }, .{ .pct = 51, .reset = 9000 } };
    reconcileFields(&prev, &new_window, 1000, false);
    try std.testing.expectEqual(@as(i64, 99), new_window[1].?.pct);
}

test "a direct answer lowers a running window while the other sits idle" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    const full = [_]Window{ .{ .name = "gemini-5h", .pct = 0, .reset = 20000 }, .{ .name = "gemini-weekly", .pct = 100, .reset = 90000 } };
    const refilled = [_]Window{ .{ .name = "gemini-5h", .pct = 0, .reset = 20000 }, .{ .name = "gemini-weekly", .pct = 3, .reset = 90000 } };
    record(a, io, dir, .{ .now = 1000, .source = "agy", .windows = &full, .direct = true }, 0);
    // A session's payload may be old, so it still cannot lower the window.
    record(a, io, dir, .{ .now = 1060, .source = "agy", .windows = &refilled }, 0);
    record(a, io, dir, .{ .now = 1120, .source = "agy", .windows = &refilled, .direct = true }, 0);
    record(a, io, dir, .{ .now = 1180, .source = "agy", .windows = &refilled, .direct = true }, 0);
    try std.testing.expectEqualStrings(
        "1000\tgemini-5h=0@20000\tgemini-weekly=100@90000\t!answer=gemini-5h=0@20000\t!answer=gemini-weekly=100@90000\n" ++
            "1060\tgemini-5h=0@20000\tgemini-weekly=100@90000\t!obs=1000\n" ++
            "1120\tgemini-5h=0@20000\tgemini-weekly=3@90000\t!direct\t!answer=gemini-5h=0@20000\t!answer=gemini-weekly=3@90000\n" ++
            "1180\tgemini-5h=0@20000\tgemini-weekly=3@90000\t!answer=gemini-5h=0@20000\t!answer=gemini-weekly=3@90000\n",
        try tmp.dir.readFileAlloc(io, "quota-agy.log", a, .limited(4096)),
    );
}

test "reconcileWindow rejects expired incoming readings" {
    const running: Reading = .{ .pct = 35, .reset = 2000 };
    const expired: Reading = .{ .pct = 20, .reset = 1000 };
    try std.testing.expectEqualDeep(@as(?Reading, null), reconcileWindow(null, expired, 1000));
    try std.testing.expectEqualDeep(@as(?Reading, running), reconcileWindow(running, expired, 1000));
    try std.testing.expectEqualDeep(@as(?Reading, null), reconcileWindow(.{ .pct = 60, .reset = 1000 }, expired, 1001));
}

test "reconcileWindow accepts first, resetless, and ended windows" {
    const inc: Reading = .{ .pct = 0, .reset = 3000 };
    try std.testing.expectEqualDeep(@as(?Reading, inc), reconcileWindow(null, inc, 1000));
    try std.testing.expectEqualDeep(@as(?Reading, inc), reconcileWindow(.{ .pct = 50 }, inc, 1000));
    const resetless: Reading = .{ .pct = 5 };
    try std.testing.expectEqualDeep(@as(?Reading, resetless), reconcileWindow(.{ .pct = 50, .reset = 2000 }, resetless, 1000));
    try std.testing.expectEqualDeep(@as(?Reading, inc), reconcileWindow(.{ .pct = 50, .reset = 1000 }, inc, 1000));
    try std.testing.expectEqualDeep(@as(?Reading, null), reconcileWindow(.{ .pct = 50, .reset = 1000 }, null, 1000));
}

test "reconcileWindow keeps a running window against missing or older readings" {
    const prev: Reading = .{ .pct = 35, .reset = 2000 };
    try std.testing.expectEqualDeep(@as(?Reading, prev), reconcileWindow(prev, null, 1000));
    try std.testing.expectEqualDeep(@as(?Reading, prev), reconcileWindow(prev, .{ .pct = 34, .reset = 2000 }, 1000));
    try std.testing.expectEqualDeep(@as(?Reading, prev), reconcileWindow(prev, .{ .pct = 35, .reset = 2060 }, 1000));
    try std.testing.expectEqualDeep(@as(?Reading, prev), reconcileWindow(prev, .{ .pct = 99, .reset = 1879 }, 1000));
    const rising: Reading = .{ .pct = 36, .reset = 2000 };
    try std.testing.expectEqualDeep(@as(?Reading, rising), reconcileWindow(prev, rising, 1000));
    const lower: Reading = .{ .pct = 34, .reset = 2000 };
    try std.testing.expectEqualDeep(@as(?Reading, prev), reconcileWindow(lower, prev, 1000));
}

test "reconcileWindow anchors rising usage to the first reset" {
    const first: Reading = .{ .pct = 60, .reset = 2000 };
    const raised = reconcileWindow(first, .{ .pct = 61, .reset = 2100 }, 1000);
    try std.testing.expectEqualDeep(@as(?Reading, .{ .pct = 61, .reset = 2000 }), raised);
    try std.testing.expectEqualDeep(@as(?Reading, .{ .pct = 1, .reset = 2200 }), reconcileWindow(raised, .{ .pct = 1, .reset = 2200 }, 1000));
}

test "reconcileWindow waits for usage in a later window" {
    const idle: Reading = .{ .pct = 0, .reset = 2000 };
    try std.testing.expectEqualDeep(@as(?Reading, idle), reconcileWindow(idle, .{ .pct = 0, .reset = 2156 }, 1000));
    try std.testing.expectEqualDeep(@as(?Reading, idle), reconcileWindow(idle, .{ .pct = 0, .reset = 2300 }, 1000));
    const used: Reading = .{ .pct = 78, .reset = 2000 };
    const later: Reading = .{ .pct = 78, .reset = 2156 };
    try std.testing.expectEqualDeep(@as(?Reading, later), reconcileWindow(used, later, 1000));
    const early: Reading = .{ .pct = 3, .reset = 2300 };
    try std.testing.expectEqualDeep(@as(?Reading, early), reconcileWindow(idle, early, 1000));
    const refilled: Reading = .{ .pct = 0, .reset = 2300 };
    try std.testing.expectEqualDeep(@as(?Reading, refilled), reconcileWindow(used, refilled, 1000));
    try std.testing.expectEqualDeep(@as(?Reading, refilled), reconcileWindow(refilled, .{ .pct = 0, .reset = 2400 }, 1000));
}

test "reconcileWindow uses wide reset arithmetic for damaged state" {
    const min = std.math.minInt(i64);
    const max = std.math.maxInt(i64);
    const old: Reading = .{ .pct = 35, .reset = max };
    try std.testing.expectEqualDeep(@as(?Reading, old), reconcileWindow(old, .{ .pct = 34, .reset = min }, 0));
    try std.testing.expectEqualDeep(@as(?Reading, old), reconcileWindow(old, .{ .pct = 0, .reset = max - 1 }, 0));
}

fn reading(w: Window) ?Reading {
    if (w.pct == absent) return null;
    return .{ .pct = w.pct, .reset = w.reset };
}

fn matchingIncoming(prev_name: []const u8, incoming: []const Window) ?usize {
    for (incoming, 0..) |w, i| {
        var name_buf: [max_name_len]u8 = undefined;
        const name = writeName(&name_buf, w.name) catch continue;
        if (std.mem.eql(u8, name, prev_name)) return i;
    }
    return null;
}

/// Reconcile by name while reserving capacity for running previous windows.
pub fn reconcileSample(s: Sample, prev: []const Window, out: *[max_windows]Window) Sample {
    var live = s.direct;
    var dropped = false;
    for (prev) |w| if (matchingIncoming(w.name, s.windows)) |j| {
        live = live or advances(reading(w), reading(s.windows[j]), s.now);
    };
    var kept: [max_windows]bool = @splat(false);
    var reserved: usize = 0;
    for (prev, 0..) |w, i| {
        const incoming_index = matchingIncoming(w.name, s.windows);
        const next = reconcileLive(reading(w), if (incoming_index) |j| reading(s.windows[j]) else null, s.now, live);
        if (next) |r| if (sameRunning(reading(w), r, s.now)) |pair| {
            dropped = dropped or pair[1].pct < pair[0].pct;
        };
        kept[i] = next != null;
        if (kept[i]) reserved += 1;
    }
    var n: usize = 0;
    var new_count: usize = 0;
    for (s.windows) |w| {
        var name_buf: [max_name_len]u8 = undefined;
        const name = writeName(&name_buf, w.name) catch continue;
        var old: ?Window = null;
        for (prev) |p| if (std.mem.eql(u8, p.name, name)) {
            old = p;
            break;
        };
        const next = reconcileLive(if (old) |p| reading(p) else null, reading(w), s.now, live) orelse continue;
        if (old == null) {
            if (reserved + new_count >= max_windows) continue;
            new_count += 1;
        }
        if (n >= max_windows) break;
        // A restatement within the source's rounding noise confirms the
        // held level, even when reconciliation keeps the higher percentage.
        const confirms = w.pct != absent and @abs(w.pct - next.pct) <= drop_noise_pct and
            (w.reset == next.reset or (w.reset > s.now and @as(i128, w.reset) - next.reset >= -reset_tolerance_s));
        const carried = if (old) |p| next.pct == p.pct and next.reset == p.reset and
            !confirms else false;
        out[n] = .{ .name = w.name, .pct = next.pct, .reset = next.reset, .observed_at = if (carried) old.?.observed_at else s.now };
        n += 1;
    }
    for (prev, 0..) |w, i| {
        if (!kept[i] or matchingIncoming(w.name, s.windows) != null) continue;
        if (n >= max_windows) break;
        out[n] = w;
        n += 1;
    }
    var result = s;
    result.windows = out[0..n];
    result.direct = s.direct and dropped;
    for (result.windows) |w| {
        if (w.observed_at < result.now and (result.observed_at == absent or w.observed_at < result.observed_at))
            result.observed_at = w.observed_at;
    }
    return result;
}

/// State keys are small; any damaged token makes the previous sample unknown,
/// a percentage outside 0 to 100 included.
fn parseState(state: ?[]const u8, out: *[max_windows]Window) ?[]const Window {
    const content = state orelse return null;
    const tab = std.mem.indexOfScalar(u8, content, '\t') orelse return null;
    const ts = std.fmt.parseInt(i64, std.mem.trim(u8, content[0..tab], " \r\n"), 10) catch return null;
    const key = std.mem.trim(u8, content[tab + 1 ..], " \t\r\n");
    if (key.len == 0) return null;
    var fields = std.mem.tokenizeScalar(u8, key, ' ');
    var n: usize = 0;
    var observed_at = ts;
    var times: ?[]const u8 = null;
    while (fields.next()) |field| {
        if (std.mem.startsWith(u8, field, "!obs=")) {
            observed_at = std.fmt.parseInt(i64, field[5..], 10) catch return null;
            if (observed_at > ts) return null;
            continue;
        }
        if (std.mem.startsWith(u8, field, "!times=")) {
            times = field[7..];
            continue;
        }
        if (n >= max_windows) return null;
        const eq = std.mem.indexOfScalar(u8, field, '=') orelse return null;
        if (eq == 0 or eq > max_name_len) return null;
        for (field[0..eq]) |c| switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '.', '_', '-' => {},
            else => return null,
        };
        const at = std.mem.indexOfScalarPos(u8, field, eq + 1, '@');
        const pct = std.fmt.parseInt(i64, field[eq + 1 .. at orelse field.len], 10) catch return null;
        if (pct < 0 or pct > 100) return null;
        const reset = if (at) |i| std.fmt.parseInt(i64, field[i + 1 ..], 10) catch return null else absent;
        out[n] = .{ .name = field[0..eq], .pct = pct, .reset = reset };
        n += 1;
    }
    for (out[0..n]) |*w| w.observed_at = observed_at;
    if (times) |text| {
        var entries = std.mem.splitScalar(u8, text, ',');
        for (out[0..n]) |*w| {
            const entry = entries.next() orelse return null;
            const colon = std.mem.indexOfScalar(u8, entry, ':') orelse entry.len;
            w.observed_at = std.fmt.parseInt(i64, entry[0..colon], 10) catch return null;
        }
        if (entries.next() != null) return null;
    }
    return out[0..n];
}

fn reconcileState(s: Sample, state: ?[]const u8, prev_buf: *[max_windows]Window, out: *[max_windows]Window) Sample {
    return reconcileSample(s, parseState(state, prev_buf) orelse &.{}, out);
}

/// The part of a sample that decides whether it is worth writing: each window's
/// name, percentage and reset, as `name=pct@reset` separated by spaces.
/// `shouldWrite` compares resets with `reset_tolerance_s` of slack.
pub fn stateKey(buf: []u8, s: Sample) ![]const u8 {
    var n: usize = 0;
    for (s.windows, 0..) |w, i| {
        if (i >= max_windows) break;
        if (w.pct == absent) continue;
        if (n > 0) try put(buf, &n, ' ');
        n += (try writeName(buf[n..], w.name)).len;
        n += (try std.fmt.bufPrint(buf[n..], "={d}", .{w.pct})).len;
        if (w.reset != absent) n += (try std.fmt.bufPrint(buf[n..], "@{d}", .{w.reset})).len;
    }
    if (s.observed_at != absent and s.observed_at < s.now) {
        if (n > 0) try put(buf, &n, ' ');
        n += (try std.fmt.bufPrint(buf[n..], "!obs={d}", .{s.observed_at})).len;
    }
    return buf[0..n];
}

fn writerKey(buf: []u8, s: Sample) ![]const u8 {
    var n = (try stateKey(buf, s)).len;
    const shared_time = if (s.observed_at == absent) s.now else s.observed_at;
    for (s.windows) |w| {
        if (w.observed_at != shared_time) break;
    } else return buf[0..n];
    n += (try std.fmt.bufPrint(buf[n..], " !times=", .{})).len;
    for (s.windows, 0..) |w, i| {
        if (i != 0) try put(buf, &n, ',');
        n += (try std.fmt.bufPrint(buf[n..], "{d}", .{w.observed_at})).len;
    }
    return buf[0..n];
}

fn newlyConfirmed(old: []const Window, new: []const Window, now: i64, state: ?[]const u8) bool {
    const content = state orelse return false;
    const tab = std.mem.indexOfScalar(u8, content, '\t') orelse return false;
    const ts = std.fmt.parseInt(i64, content[0..tab], 10) catch return false;
    for (old) |w| {
        if (w.observed_at >= ts) continue;
        const i = matchingIncoming(w.name, new) orelse continue;
        if (new[i].observed_at == now) return true;
    }
    return false;
}

/// A name reduced to `[A-Za-z0-9._-]` and cut to `max_name_len`. Anything else
/// becomes `_`, so a bucket id with a tab, a space or a UTF-8 glyph in it can
/// never split a field or leave non-ASCII in a log line.
pub fn writeName(buf: []u8, name: []const u8) ![]const u8 {
    const src = name[0..@min(name.len, max_name_len)];
    if (src.len == 0) {
        if (buf.len < 1) return error.NoSpaceLeft;
        buf[0] = '_';
        return buf[0..1];
    }
    if (buf.len < src.len) return error.NoSpaceLeft;
    for (src, 0..) |c, i| {
        buf[i] = switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '.', '_', '-' => c,
            else => '_',
        };
    }
    return buf[0..src.len];
}

/// The allowance a window belongs to, or "" when it stands alone.
///
/// A tool can meter several INDEPENDENT allowances at once - Antigravity bills
/// a Claude model against `3p-*` and a Gemini model against `gemini-*`, and
/// emptying one leaves the other untouched. Those are not two views of one
/// budget the way Claude Code's `5h` and `7d` are, so anything that reduces a
/// tool to a single number has to know which windows bind together.
///
/// The convention is `<group>-<window>` or `<group>.<window>`: everything
/// before the last `-` or `.`, whichever comes later. Antigravity spells its
/// buckets `gemini-5h`; Codex spells an additional bucket `fast.5h`, because
/// its bucket ids may themselves contain dashes. A name with neither, like `5h`,
/// belongs to no group and is its own allowance.
pub fn groupOf(name: []const u8) []const u8 {
    const dash = std.mem.lastIndexOfScalar(u8, name, '-');
    const dot = std.mem.lastIndexOfScalar(u8, name, '.');
    const cut = if (dash != null and dot != null) @max(dash.?, dot.?) else dash orelse dot orelse return "";
    return name[0..cut];
}

/// The dedupe rule, split from disk so it is testable.
///
/// `state` is the previous state file's contents (`<unix seconds>\t<key>`), or
/// null when there is none. Unparseable state is treated as no state: the cost
/// of one redundant sample is nothing, and the cost of a missing one is a gap
/// nobody can reconstruct. That includes the pre-source state file, which
/// resyncs with one write.
pub fn shouldWrite(state: ?[]const u8, now: i64, key: []const u8, min_interval_s: i64) bool {
    const content = state orelse return true;
    const tab = std.mem.indexOfScalar(u8, content, '\t') orelse return true;
    const ts = std.fmt.parseInt(i64, std.mem.trim(u8, content[0..tab], " \r\n"), 10) catch return true;

    // A moved percentage or reset is the event worth recording, in any window,
    // so never suppress it. A window appearing or disappearing moves the key too.
    if (!sameKey(std.mem.trim(u8, content[tab + 1 ..], " \t\r\n"), key)) return true;
    // A confirmation ends an unconfirmed episode as soon as it arrives.
    if (std.mem.indexOf(u8, content, " !obs=") != null and std.mem.indexOf(u8, key, " !obs=") == null) return true;

    const age = std.math.sub(i64, now, ts) catch return true;
    // A negative age means the clock moved backwards. Write, so the log resyncs
    // rather than going quiet until the old timestamp is overtaken.
    if (age < 0) return true;
    return age >= min_interval_s;
}

/// Whether two state keys name the same windows at the same percentages, with
/// resets equal to within `reset_tolerance_s`. A reset present in one key and
/// absent from the other is a difference.
fn sameKey(old: []const u8, new: []const u8) bool {
    var a = std.mem.splitScalar(u8, if (std.mem.indexOf(u8, old, " !")) |i| old[0..i] else old, ' ');
    var b = std.mem.splitScalar(u8, if (std.mem.indexOf(u8, new, " !")) |i| new[0..i] else new, ' ');
    while (true) {
        const x = a.next();
        const y = b.next();
        if (x == null or y == null) return x == null and y == null;
        const xa = std.mem.indexOfScalar(u8, x.?, '@');
        const ya = std.mem.indexOfScalar(u8, y.?, '@');
        if (!std.mem.eql(u8, x.?[0 .. xa orelse x.?.len], y.?[0 .. ya orelse y.?.len])) return false;
        if ((xa == null) != (ya == null)) return false;
        if (xa == null) continue;
        const xr = std.fmt.parseInt(i64, x.?[xa.? + 1 ..], 10) catch return false;
        const yr = std.fmt.parseInt(i64, y.?[ya.? + 1 ..], 10) catch return false;
        // Widened: a damaged state file can hold any i64, and the difference
        // of two of them overflows.
        if (@abs(@as(i128, xr) - yr) > reset_tolerance_s) return false;
    }
}

/// Append `s` to `<dir>/quota-<source>.log` unless the dedupe rule says otherwise.
///
/// Renders never wait and discard write failures.
pub fn record(arena: std.mem.Allocator, io: Io, dir: []const u8, s: Sample, min_interval_s: i64) void {
    _ = recordSample(arena, io, dir, s, min_interval_s, false) catch false;
}

/// The collector succeeds only if this call appended its own answer.
pub fn recordAnswer(arena: std.mem.Allocator, io: Io, dir: []const u8, sample: Sample) !void {
    var s = sample;
    s.direct = true;
    if (!(recordSample(arena, io, dir, s, 0, true) catch false)) return error.SampleNotRecorded;
}

fn recordSample(arena: std.mem.Allocator, io: Io, dir: []const u8, s: Sample, min_interval_s: i64, wait: bool) !bool {
    var key_buf: [max_windows * (max_name_len + 80)]u8 = undefined;

    var src_buf: [max_name_len]u8 = undefined;
    const src = writeName(&src_buf, s.source) catch return false;

    const log_path = std.fmt.allocPrint(arena, "{s}{c}quota-{s}.log", .{ dir, std.fs.path.sep, src }) catch return false;
    const state_path = std.fmt.allocPrint(arena, "{s}{c}quota-{s}.state", .{ dir, std.fs.path.sep, src }) catch return false;

    const state = Io.Dir.cwd().readFileAlloc(io, state_path, arena, .limited(1024)) catch null;
    var pre_prev: [max_windows]Window = undefined;
    var pre_windows: [max_windows]Window = undefined;
    const pre = reconcileState(s, state, &pre_prev, &pre_windows);
    const key = stateKey(&key_buf, pre) catch return false;
    // Nothing to record when reconciliation leaves no usable window.
    if (key.len == 0 and !s.direct) return false;
    if (!s.direct and !shouldWrite(state, s.now, key, min_interval_s) and
        !newlyConfirmed(parseState(state, &pre_prev) orelse &.{}, pre.windows, s.now, state)) return false;

    // Only now is the directory worth creating - the common path touches nothing.
    Io.Dir.cwd().createDirPath(io, dir) catch {};

    // The state file doubles as the lock. Several renders (and a collector) can
    // decide to write at the same moment; holding it across the re-check, the
    // append and state update serializes positioned writes. Only the collector
    // retries: at most 25 ms of contention sleeps.
    const cwd = Io.Dir.cwd();
    const options: Io.Dir.CreateFileOptions = .{
        .truncate = false,
        .read = true,
        .lock = .exclusive,
        .lock_nonblocking = true,
    };
    var retries: usize = if (wait) 5 else 0;
    const lock = while (true) {
        break cwd.createFile(io, state_path, options) catch |err| {
            if (err != error.WouldBlock or retries == 0) return err;
            retries -= 1;
            try io.sleep(.fromMilliseconds(5), .awake);
            continue;
        };
    };
    defer lock.close(io);
    var held_buf: [key_buf.len + 32]u8 = undefined;
    const held_n = lock.readPositionalAll(io, &held_buf, 0) catch return false;
    // An empty state file is one this call just created: no state.
    const held: ?[]const u8 = if (held_n == 0) null else held_buf[0..held_n];
    var held_prev: [max_windows]Window = undefined;
    var held_windows: [max_windows]Window = undefined;
    var reconciled = reconcileState(s, held, &held_prev, &held_windows);
    if (s.direct) reconciled.answers = s.windows;
    if (reconciled.windows.len == 0 and reconciled.answers.len == 0) return false;
    const held_key = writerKey(&key_buf, reconciled) catch return false;
    if (!s.direct and !shouldWrite(held, s.now, held_key, min_interval_s) and
        !newlyConfirmed(parseState(held, &held_prev) orelse &.{}, reconciled.windows, s.now, held)) return false;
    if (s.only_if_newer) {
        if (lastLogTime(io, log_path)) |last| if (s.now <= last) return false;
    }

    // No state means this is the first line this source has ever written, which
    // is the one moment a pre-source log can still be sitting there unnamed.
    if (held == null) retireUnsourcedLog(arena, io, dir);

    var line_buf: [max_line]u8 = undefined;
    const line = formatLine(&line_buf, reconciled) catch return false;
    append(io, log_path, line) catch return false;

    // State last: if this fails the next render simply re-samples, which is a
    // duplicate line rather than a lost one.
    var state_buf: [key_buf.len + 32]u8 = undefined;
    const state_line = std.fmt.bufPrint(&state_buf, "{d}\t{s}", .{ s.now, held_key }) catch return false;
    lock.writePositionalAll(io, state_line, 0) catch return true;
    lock.setLength(io, state_line.len) catch {};
    return true;
}

/// What a status line should show for `s`: its windows reconciled against the
/// source's shared state, which every session's render and every collector
/// feeds. A session that has been idle still holds the level its last own
/// request saw; the state already carries the higher level another session
/// recorded since, in the same window. Without readable state, `s` as given.
pub fn shared(arena: std.mem.Allocator, io: Io, dir: []const u8, s: Sample, out: *[max_windows]Window) []const Window {
    var src_buf: [max_name_len]u8 = undefined;
    const src = writeName(&src_buf, s.source) catch return s.windows;
    const state_path = std.fmt.allocPrint(arena, "{s}{c}quota-{s}.state", .{ dir, std.fs.path.sep, src }) catch return s.windows;
    const state = Io.Dir.cwd().readFileAlloc(io, state_path, arena, .limited(1024)) catch return s.windows;
    const prev = arena.create([max_windows]Window) catch return s.windows;
    return reconcileState(s, state, prev, out).windows;
}

/// The timestamp of the last complete line of the log at `path`, if any.
pub fn lastLogTime(io: Io, path: []const u8) ?i64 {
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    const size = (file.stat(io) catch return null).size;
    var buf: [max_line]u8 = undefined;
    const want = @min(size, buf.len);
    const n = file.readPositionalAll(io, buf[0..@intCast(want)], size - want) catch return null;
    return lineTime(buf[0..n]);
}

/// The leading timestamp of the last newline-terminated line in `tail`.
pub fn lineTime(tail: []const u8) ?i64 {
    const end = std.mem.lastIndexOfScalar(u8, tail, '\n') orelse return null;
    const begin = if (std.mem.lastIndexOfScalar(u8, tail[0..end], '\n')) |i| i + 1 else 0;
    const line = tail[begin..end];
    const tab = std.mem.indexOfScalar(u8, line, '\t') orelse line.len;
    return std.fmt.parseInt(i64, line[0..tab], 10) catch null;
}

/// Move a log written before sources existed out of the way, once.
///
/// The old `quota.log` held Claude's five-hour and seven-day columns positionally
/// and cannot be appended to in the new shape. It is history worth keeping, so it
/// is renamed rather than deleted, and its stale state file is dropped so nothing
/// reads a key out of it. Every step is best-effort: after the rename succeeds
/// there is nothing left to find, and if it never succeeds the only cost is that
/// the old file stays where it is.
fn retireUnsourcedLog(arena: std.mem.Allocator, io: Io, dir: []const u8) void {
    const old_log = std.fmt.allocPrint(arena, "{s}{c}quota.log", .{ dir, std.fs.path.sep }) catch return;
    const new_log = std.fmt.allocPrint(arena, "{s}{c}quota-v1.log", .{ dir, std.fs.path.sep }) catch return;
    const old_state = std.fmt.allocPrint(arena, "{s}{c}quota.state", .{ dir, std.fs.path.sep }) catch return;
    // Preserving: an archive already at the destination is never replaced;
    // the old log then simply stays where it is.
    Io.Dir.cwd().renamePreserve(old_log, Io.Dir.cwd(), new_log, io) catch return;
    Io.Dir.cwd().deleteFile(io, old_state) catch {};
}

/// Append to a file, creating it when absent. `writeFile` truncates, so the
/// size has to be read and the write positioned at it - safe only because
/// `record` holds the state lock around it.
fn append(io: Io, path: []const u8, bytes: []const u8) !void {
    // `read` is not for reading: on Windows the size query needs the attribute
    // access it brings, and without it `stat` fails and nothing is ever written.
    const file = try Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .read = true });
    defer file.close(io);
    const st = try file.stat(io);
    var at = st.size;
    // A crash or a full disk can leave the last line cut off. Appending
    // straight after it would merge two records into one row under the old
    // line's time, so the torn line is closed first and stays a bad row alone.
    if (at > 0) {
        var last: [1]u8 = undefined;
        const n = try file.readPositionalAll(io, &last, at - 1);
        if (n == 1 and last[0] != '\n') {
            try file.writePositionalAll(io, "\n", at);
            at += 1;
        }
    }
    try file.writePositionalAll(io, bytes, at);
}

test "append closes a cut-off last line before writing" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ root, "quota-x.log" });
    try tmp.dir.writeFile(io, .{ .sub_path = "quota-x.log", .data = "1000\t5h=4@17899" });
    try append(io, path, "1100\t5h=5@1789942200\n");
    const got = try tmp.dir.readFileAlloc(io, "quota-x.log", a, .limited(4096));
    try std.testing.expectEqualStrings("1000\t5h=4@17899\n1100\t5h=5@1789942200\n", got);
    try std.testing.expectEqual(@as(?i64, 1100), lastLogTime(io, path));
    // A whole last line, or a new file, is appended to as before.
    try append(io, path, "1200\t5h=6@1789942200\n");
    const empty = try std.fs.path.join(a, &.{ root, "quota-y.log" });
    try append(io, empty, "1\n");
    try std.testing.expectEqualStrings("1\n", try tmp.dir.readFileAlloc(io, "quota-y.log", a, .limited(64)));
    try std.testing.expectEqual(@as(?i64, 1200), lastLogTime(io, path));
}

// ------------------------------------------------------------------- tests

const claude_windows = [_]Window{
    .{ .name = "5h", .pct = 4, .reset = 1789942200 },
    .{ .name = "7d", .pct = 47, .reset = 1790434800 },
};

test "formatLine names every window and its reset" {
    var buf: [512]u8 = undefined;
    const line = try formatLine(&buf, .{ .now = 1000, .source = "claude", .windows = &claude_windows });
    try std.testing.expectEqualStrings("1000\t5h=4@1789942200\t7d=47@1790434800\n", line);
}

test "formatLine omits the reset it was not given" {
    var buf: [512]u8 = undefined;
    const line = try formatLine(&buf, .{ .now = 1000, .source = "agy", .windows = &.{
        .{ .name = "gemini-3-pro", .pct = 27 },
    } });
    try std.testing.expectEqualStrings("1000\tgemini-3-pro=27\n", line);
}

test "formatLine drops a window with no percentage" {
    // A five-hour window that just reset reports nothing; the seven-day one
    // still does, and the line is the shorter for it rather than absent.
    var buf: [512]u8 = undefined;
    const line = try formatLine(&buf, .{ .now = 1000, .source = "claude", .windows = &.{
        .{ .name = "5h", .pct = absent, .reset = 1789942200 },
        .{ .name = "7d", .pct = 47 },
    } });
    try std.testing.expectEqualStrings("1000\t7d=47\n", line);
}

test "formatLine keeps a line to the first max_windows buckets" {
    var many: [max_windows + 3]Window = undefined;
    for (&many, 0..) |*w, i| w.* = .{ .name = "b", .pct = @intCast(i) };
    var buf: [512]u8 = undefined;
    const line = try formatLine(&buf, .{ .now = 1, .source = "agy", .windows = &many });
    try std.testing.expectEqual(@as(usize, max_windows), std.mem.count(u8, line, "\t"));
}

test "writeName keeps what is safe and replaces what is not" {
    var buf: [max_name_len]u8 = undefined;
    try std.testing.expectEqualStrings("gemini-3.0_pro", try writeName(&buf, "gemini-3.0_pro"));
    try std.testing.expectEqualStrings("a_b_c", try writeName(&buf, "a b\tc"));
    try std.testing.expectEqualStrings("_", try writeName(&buf, ""));
}

test "writeName cuts an over-long bucket id" {
    var buf: [max_name_len]u8 = undefined;
    const long = &@as([max_name_len + 10]u8, @splat('x'));
    try std.testing.expectEqual(@as(usize, max_name_len), (try writeName(&buf, long)).len);
}

test "stateKey carries percentages and resets" {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("5h=4@1789942200 7d=47@1790434800", try stateKey(&buf, .{
        .now = 1000,
        .source = "claude",
        .windows = &claude_windows,
    }));
}

test "shouldWrite records the first sample" {
    try std.testing.expect(shouldWrite(null, 1000, "7d=10", 300));
}

test "formatLine and stateKey never write past a buffer the field before filled" {
    const s: Sample = .{ .now = 1000, .source = "claude", .windows = &claude_windows, .observed_at = 900 };
    // Each buffer ends exactly where a separator would go.
    var after_stamp: ["1000".len]u8 = undefined;
    try std.testing.expectError(error.NoSpaceLeft, formatLine(&after_stamp, s));
    var after_field: ["5h=4@1789942200".len]u8 = undefined;
    try std.testing.expectError(error.NoSpaceLeft, stateKey(&after_field, s));
    var after_key: ["5h=4@1789942200 7d=47@1790434800".len]u8 = undefined;
    try std.testing.expectError(error.NoSpaceLeft, stateKey(&after_key, s));
    var after_line: ["1000\t5h=4@1789942200\t7d=47@1790434800".len]u8 = undefined;
    try std.testing.expectError(error.NoSpaceLeft, formatLine(&after_line, s));
    // A line also needs room for its newline.
    try std.testing.expectError(error.NoSpaceLeft, formatLine(after_line[0 .. after_line.len - 1], .{ .now = 1000, .source = "claude", .windows = &claude_windows }));
    // Given the room, both hold the whole sample.
    var roomy: [128]u8 = undefined;
    try std.testing.expectEqualStrings("1000\t5h=4@1789942200\t7d=47@1790434800\t!obs=900\n", try formatLine(&roomy, s));
    try std.testing.expectEqualStrings("5h=4@1789942200 7d=47@1790434800 !obs=900", try stateKey(&roomy, s));
}

test "a state percentage outside 0 to 100 is no state" {
    var prev_buf: [max_windows]Window = undefined;
    var out: [max_windows]Window = undefined;
    const incoming = [_]Window{.{ .name = "7d", .pct = 11, .reset = 99999 }};
    const s: Sample = .{ .now = 4000, .source = "claude", .windows = &incoming };
    // A sound state carries the window the sample lacks.
    try std.testing.expectEqual(@as(usize, 2), reconcileState(s, "1000\t5h=90@9000 7d=10@99999", &prev_buf, &out).windows.len);
    for ([_][]const u8{ "1000\t5h=101@9000 7d=10@99999", "1000\t5h=-2@9000 7d=10@99999", "1000\t5h=99999999999999999999@9000" }) |damaged| {
        try std.testing.expectEqual(@as(usize, 1), reconcileState(s, damaged, &prev_buf, &out).windows.len);
    }
    // A percentage in range is read whatever its length.
    try std.testing.expectEqual(@as(usize, 2), reconcileState(s, "1000\t5h=010@9000 7d=10@99999", &prev_buf, &out).windows.len);
}

test "record survives a state whose reconciled key fills its buffer exactly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path[0..try tmp.dir.realPath(io, &path)];
    // Seven windows the sample does not name are carried after its `5h` (the
    // eighth slot), each a 30-character name and two 19-digit numbers: that key
    // is `max_windows * (max_name_len + 32)` bytes, and the next thing written
    // is the space before `!obs`.
    var state: std.ArrayList(u8) = .empty;
    try state.appendSlice(a, "990\t");
    for ("abcdefg", 0..) |c, i| {
        if (i > 0) try state.append(a, ' ');
        try state.appendSlice(a, &@as([30]u8, @splat(c)));
        try state.appendSlice(a, "=9223372036854775807@9223372036854775807");
    }
    try std.testing.expectEqual(@as(usize, max_windows * (max_name_len + 32)), (try std.fmt.allocPrint(a, "5h=4@1789942200 {s}", .{state.items[4..]})).len);
    try tmp.dir.writeFile(io, .{ .sub_path = "quota-claude.state", .data = state.items });
    record(a, io, dir, .{ .now = 1000, .source = "claude", .windows = &claude_windows }, 300);
    // Out of range is no state, so the sample lands plainly.
    try std.testing.expectEqualStrings("1000\t5h=4@1789942200\t7d=47@1790434800\n", try tmp.dir.readFileAlloc(io, "quota-claude.log", a, .limited(4096)));
}

test "shouldWrite records a moved percentage immediately" {
    try std.testing.expect(shouldWrite("990\t5h=50 7d=9", 1000, "5h=50 7d=10", 300));
    // the case that went unlogged for minutes: 5h moves while 7d holds still
    try std.testing.expect(shouldWrite("990\t5h=50 7d=10", 1000, "5h=51 7d=10", 300));
}

test "shouldWrite records a window appearing or disappearing" {
    // a five-hour reset reports the percentage as absent, which drops the field
    try std.testing.expect(shouldWrite("990\t5h=50 7d=10", 1000, "7d=10", 300));
    // a tool that added a bucket is a change worth a line
    try std.testing.expect(shouldWrite("990\tfast=10", 1000, "fast=10 slow=0", 300));
}

test "shouldWrite suppresses unchanged percentages inside the interval" {
    try std.testing.expect(!shouldWrite("990\t5h=50 7d=10", 1000, "5h=50 7d=10", 300));
}

test "shouldWrite refreshes after an overflowing state age" {
    try std.testing.expect(shouldWrite("-9223372036854775808\t5h=50", 1, "5h=50", 300));
}

test "reconcileSample carries an old observation into log and state" {
    var prev_buf: [max_windows]Window = undefined;
    var out: [max_windows]Window = undefined;
    const incoming = [_]Window{.{ .name = "7d", .pct = 11, .reset = 99999 }};
    const s = reconcileState(.{ .now = 4000, .source = "claude", .windows = &incoming }, "1000\t5h=90@9000 7d=10@99999", &prev_buf, &out);
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings("4000\t7d=11@99999\t5h=90@9000\t!obs=1000\n", try formatLine(&buf, s));
    try std.testing.expectEqualStrings("7d=11@99999 5h=90@9000 !obs=1000", try stateKey(&buf, s));
}

test "shouldWrite records a moved reset even when no percentage moved" {
    // A window that rolled over at the same level says so with a new reset; the
    // log must not keep the old one for another interval.
    try std.testing.expect(shouldWrite("990\t5h=0@5000 7d=10@90000", 1000, "5h=0@23000 7d=10@90000", 300));
    // A reset that appears where there was none is new information too.
    try std.testing.expect(shouldWrite("990\t5h=0 7d=10", 1000, "5h=0@23000 7d=10", 300));
}

test "shouldWrite ignores a countdown reset's jitter" {
    try std.testing.expect(!shouldWrite("990\tfast=10@5000", 1000, "fast=10@5001", 300));
    try std.testing.expect(!shouldWrite("990\tfast=10@5000", 1000, "fast=10@4880", 300));
    try std.testing.expect(shouldWrite("990\tfast=10@5000", 1000, "fast=10@4879", 300));
}

test "shouldWrite survives extreme resets in a damaged state file" {
    try std.testing.expect(shouldWrite("990\t5h=1@-9223372036854775807", 1000, "5h=1@5000", 300));
}

test "lineTime reads only a complete last line" {
    try std.testing.expectEqual(@as(?i64, 20), lineTime("10\ta=1\n20\ta=2\n"));
    try std.testing.expectEqual(@as(?i64, 10), lineTime("10\ta=1\n20\ta="));
    try std.testing.expectEqual(@as(?i64, null), lineTime(""));
}

test "shouldWrite records unchanged percentages past the interval" {
    try std.testing.expect(shouldWrite("600\t5h=50 7d=10", 1000, "5h=50 7d=10", 300));
    // The boundary itself counts as elapsed.
    try std.testing.expect(shouldWrite("700\t5h=50 7d=10", 1000, "5h=50 7d=10", 300));
}

test "shouldWrite treats a backwards clock as due" {
    try std.testing.expect(shouldWrite("2000\t5h=50 7d=10", 1000, "5h=50 7d=10", 300));
}

test "shouldWrite resyncs once from the pre-source state file" {
    // `<ts> <7d> <5h>`, space-separated, no key - unparseable is the point.
    try std.testing.expect(shouldWrite("1789924544 47 4", 1000, "5h=4 7d=47", 300));
}

test "shouldWrite treats unparseable state as no state" {
    try std.testing.expect(shouldWrite("garbage", 1000, "7d=10", 300));
    try std.testing.expect(shouldWrite("", 1000, "7d=10", 300));
    try std.testing.expect(shouldWrite("abc\t7d=10", 1000, "7d=10", 300));
}

test "groupOf splits a window off its allowance" {
    try std.testing.expectEqualStrings("3p", groupOf("3p-5h"));
    try std.testing.expectEqualStrings("gemini", groupOf("gemini-weekly"));
    // Claude Code's two windows are one allowance, so they have no group.
    try std.testing.expectEqualStrings("", groupOf("5h"));
    try std.testing.expectEqualStrings("", groupOf("7d"));
    // The LAST dash wins, so a hyphenated id keeps its tail as the window.
    try std.testing.expectEqualStrings("gemini-3-pro", groupOf("gemini-3-pro-5h"));
}

test "groupOf keeps a Codex bucket's windows together" {
    // Codex names an additional bucket's windows `<bucket>.<window>`, and the
    // bucket id may carry dashes of its own.
    try std.testing.expectEqualStrings("fast", groupOf("fast.5h"));
    try std.testing.expectEqualStrings("fast", groupOf("fast.7d"));
    try std.testing.expectEqualStrings("gpt-5-mini", groupOf("gpt-5-mini.5h"));
    try std.testing.expectEqualStrings("odd_id-1a2b3c4d", groupOf("odd_id-1a2b3c4d.secondary"));
}

test "record writes a moved sample once and keeps the state in step" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const g = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const s: Sample = .{ .now = 1000, .source = "claude", .windows = &claude_windows };
    record(g, io, dir, s, 300);
    record(g, io, dir, s, 300);
    var moved = claude_windows;
    moved[0].pct = 5;
    record(g, io, dir, .{ .now = 1010, .source = "claude", .windows = &moved }, 300);
    const log = try tmp.dir.readFileAlloc(io, "quota-claude.log", g, .limited(4096));
    try std.testing.expectEqualStrings(
        "1000\t5h=4@1789942200\t7d=47@1790434800\n1010\t5h=5@1789942200\t7d=47@1790434800\n",
        log,
    );
    const state = try tmp.dir.readFileAlloc(io, "quota-claude.state", g, .limited(4096));
    try std.testing.expectEqualStrings("1010\t5h=5@1789942200 7d=47@1790434800", state);
}

test "record suppresses Claude session percentage flips" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path[0..try tmp.dir.realPath(io, &path)];
    const first = [_]Window{ .{ .name = "5h", .pct = 64, .reset = 1791740400 }, .{ .name = "7d", .pct = 35, .reset = 1792249200 } };
    const stale = [_]Window{ first[0], .{ .name = "7d", .pct = 34, .reset = 1792249200 } };
    record(a, io, dir, .{ .now = 1791736022, .source = "claude", .windows = &first }, 300);
    record(a, io, dir, .{ .now = 1791736027, .source = "claude", .windows = &stale }, 300);
    record(a, io, dir, .{ .now = 1791736037, .source = "claude", .windows = &first }, 300);
    const log = try tmp.dir.readFileAlloc(io, "quota-claude.log", a, .limited(4096));
    try std.testing.expectEqualStrings("1791736022\t5h=64@1791740400\t7d=35@1792249200\n", log);
}

test "record keeps each window's highest same-window usage" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path[0..try tmp.dir.realPath(io, &path)];
    const first = [_]Window{ .{ .name = "5h", .pct = 60, .reset = 2000 }, .{ .name = "7d", .pct = 35, .reset = 9000 } };
    const mixed = [_]Window{ .{ .name = "5h", .pct = 61, .reset = 2000 }, .{ .name = "7d", .pct = 34, .reset = 9000 } };
    record(a, io, dir, .{ .now = 1000, .source = "claude", .windows = &first }, 300);
    record(a, io, dir, .{ .now = 1010, .source = "claude", .windows = &mixed }, 300);
    const log = try tmp.dir.readFileAlloc(io, "quota-claude.log", a, .limited(4096));
    try std.testing.expectEqualStrings("1000\t5h=60@2000\t7d=35@9000\n1010\t5h=61@2000\t7d=35@9000\n", log);
}

test "record suppresses Agy idle reset jitter and stale session usage" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path[0..try tmp.dir.realPath(io, &path)];
    const t: i64 = 1791529436;
    const samples = [_][2]Window{
        .{ .{ .name = "3p-5h", .pct = 0, .reset = 1791540040 }, .{ .name = "gemini-5h", .pct = 78, .reset = 1791537062 } },
        .{ .{ .name = "3p-5h", .pct = 0, .reset = 1791540120 }, .{ .name = "gemini-5h", .pct = 81, .reset = 1791537062 } },
        .{ .{ .name = "3p-5h", .pct = 0, .reset = 1791540040 }, .{ .name = "gemini-5h", .pct = 78, .reset = 1791537062 } },
        .{ .{ .name = "3p-5h", .pct = 0, .reset = 1791540196 }, .{ .name = "gemini-5h", .pct = 82, .reset = 1791537062 } },
    };
    for (samples, 0..) |sample, i| record(a, io, dir, .{ .now = t + @as(i64, @intCast(i)), .source = "agy", .windows = &sample }, 300);
    const log = try tmp.dir.readFileAlloc(io, "quota-agy.log", a, .limited(4096));
    try std.testing.expectEqualStrings(
        "1791529436\t3p-5h=0@1791540040\tgemini-5h=78@1791537062\n" ++
            "1791529437\t3p-5h=0@1791540040\tgemini-5h=81@1791537062\n" ++
            "1791529439\t3p-5h=0@1791540040\tgemini-5h=82@1791537062\n",
        log,
    );
}

test "record writes heartbeat for an unchanged reconciled reading" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path[0..try tmp.dir.realPath(io, &path)];
    const first = [_]Window{.{ .name = "5h", .pct = 35, .reset = 2000 }};
    const stale = [_]Window{.{ .name = "5h", .pct = 34, .reset = 2000 }};
    record(a, io, dir, .{ .now = 1000, .source = "claude", .windows = &first }, 300);
    record(a, io, dir, .{ .now = 1300, .source = "claude", .windows = &stale }, 300);
    const log = try tmp.dir.readFileAlloc(io, "quota-claude.log", a, .limited(4096));
    try std.testing.expectEqualStrings("1000\t5h=35@2000\n1300\t5h=35@2000\n", log);
}

test "record never restores a reading past its reset" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path[0..try tmp.dir.realPath(io, &path)];
    const first = [_]Window{ .{ .name = "5h", .pct = 60, .reset = 1000 }, .{ .name = "7d", .pct = 1, .reset = 9000 } };
    const second = [_]Window{ .{ .name = "5h", .pct = 20, .reset = 1000 }, .{ .name = "7d", .pct = 2, .reset = 9000 } };
    const third = [_]Window{ .{ .name = "5h", .pct = 60, .reset = 1000 }, .{ .name = "7d", .pct = 3, .reset = 9000 } };
    record(a, io, dir, .{ .now = 990, .source = "claude", .windows = &first }, 300);
    record(a, io, dir, .{ .now = 1001, .source = "claude", .windows = &second }, 300);
    record(a, io, dir, .{ .now = 1002, .source = "claude", .windows = &third }, 300);
    const log = try tmp.dir.readFileAlloc(io, "quota-claude.log", a, .limited(4096));
    try std.testing.expectEqualStrings("990\t5h=60@1000\t7d=1@9000\n1001\t7d=2@9000\n1002\t7d=3@9000\n", log);
}

test "held state wins a writer race and preserves its newer percentage" {
    const incoming = [_]Window{.{ .name = "7d", .pct = 35, .reset = 2000 }};
    const s: Sample = .{ .now = 1010, .source = "claude", .windows = &incoming };
    var prev_buf: [max_windows]Window = undefined;
    var out: [max_windows]Window = undefined;
    var key_buf: [128]u8 = undefined;
    const pre = reconcileState(s, "700\t7d=34@2000", &prev_buf, &out);
    try std.testing.expect(shouldWrite("700\t7d=34@2000", s.now, try stateKey(&key_buf, pre), 300));
    const held = reconcileState(s, "705\t7d=41@2000", &prev_buf, &out);
    const key = try stateKey(&key_buf, held);
    try std.testing.expectEqualStrings("7d=41@2000 !obs=705", key);
    var line_buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("1010\t7d=41@2000\t!obs=705\n", try formatLine(&line_buf, held));
    try std.testing.expect(shouldWrite("705\t7d=41@2000", s.now, key, 300));
}

test "reconcileSample reserves capacity for running previous windows" {
    var prev: [max_windows]Window = undefined;
    for (&prev, 0..) |*w, i| w.* = .{ .name = (&[_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h" })[i], .pct = 1, .reset = 2000 };
    const incoming = [_]Window{.{ .name = "new", .pct = 2, .reset = 2000 }};
    var out: [max_windows]Window = undefined;
    const result = reconcileSample(.{ .now = 1000, .source = "agy", .windows = &incoming }, &prev, &out);
    try std.testing.expectEqual(@as(usize, max_windows), result.windows.len);
    try std.testing.expectEqualStrings("a", result.windows[0].name);
    try std.testing.expectEqualStrings("h", result.windows[max_windows - 1].name);
}

test "record with only_if_newer never puts an older sample last" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const g = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    record(g, io, dir, .{ .now = 2000, .source = "codex", .windows = &claude_windows }, 300);
    var older = claude_windows;
    older[0].pct = 9;
    record(g, io, dir, .{ .now = 1500, .source = "codex", .windows = &older, .only_if_newer = true }, 300);
    const log = try tmp.dir.readFileAlloc(io, "quota-codex.log", g, .limited(4096));
    try std.testing.expectEqualStrings("2000\t5h=4@1789942200\t7d=47@1790434800\n", log);
}

test "record stands down while another writer holds the state lock" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const g = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const held = try tmp.dir.createFile(io, "quota-claude.state", .{ .truncate = false, .read = true, .lock = .exclusive });
    record(g, io, dir, .{ .now = 1000, .source = "claude", .windows = &claude_windows }, 300);
    held.close(io);
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(io, "quota-claude.log", .{}));
}

test "shared shows the higher level another session recorded in the same window" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "quota-claude.state", .data = "1000\t5h=72@20000 7d=30@90000" });
    const stale = [_]Window{ .{ .name = "5h", .pct = 61, .reset = 20000 }, .{ .name = "7d", .pct = 29, .reset = 90000 } };
    var out: [max_windows]Window = undefined;
    const got = shared(a, io, dir, .{ .now = 1100, .source = "claude", .windows = &stale }, &out);
    try std.testing.expectEqual(@as(usize, 2), got.len);
    for (got) |w| {
        if (std.mem.eql(u8, w.name, "5h")) try std.testing.expectEqual(@as(i64, 72), w.pct);
        if (std.mem.eql(u8, w.name, "7d")) try std.testing.expectEqual(@as(i64, 30), w.pct);
    }
    // A new window (later reset) is not held down by the old one's level.
    const fresh = [_]Window{.{ .name = "5h", .pct = 3, .reset = 38000 }};
    const next = shared(a, io, dir, .{ .now = 21000, .source = "claude", .windows = &fresh }, &out);
    for (next) |w| if (std.mem.eql(u8, w.name, "5h")) try std.testing.expectEqual(@as(i64, 3), w.pct);
    // No state: the sample as given.
    const none = shared(a, io, "Z:/no/such/dir", .{ .now = 1100, .source = "claude", .windows = &stale }, &out);
    try std.testing.expectEqual(@as(i64, 61), none[0].pct);
}
