//! Read-only quota pace report. Kept separate from the status-line render path.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const cache = @import("cache.zig");
const agy_quota = @import("agy_quota.zig");
const zai_quota = @import("zai_quota.zig");
const pace_mod = @import("pace.zig");
const quota = @import("quota.zig");
const sources_mod = @import("sources.zig");
const stdio = @import("stdio.zig");

pub const usage =
    \\gaze quota - every agent's 5h and weekly quota, and whether the weekly will get used.
    \\
    \\Reads samples from quota-<tool>.log in GAZE_QUOTA_DIR (or the local gaze state directory).
    \\Automatically refreshes Agy (`agy usage --json`, which opens no session) when
    \\quota-agy.log is older than 15 minutes. Z AI is refreshed the same way from its
    \\usage endpoint when a key is configured (the file GAZE_ZAI_KEY_FILE names, else the
    \\ZAI_API_KEY credential nix stores); without one its bucket is absent, and with one it
    \\renders like every other source. A refresh that fails records nothing and is not
    \\retried until the next interval.
    \\  gaze quota                 colored table
    \\  gaze quota --no-color      plain table (also with NO_COLOR or piped output)
    \\  gaze quota --brief         one line per bucket, for agents
    \\  gaze quota --json          full report as JSON
    \\  gaze quota --refresh       refresh Agy and Z AI quota before reporting
    \\  gaze quota --no-refresh    skip the automatic refreshes (read logs only)
    \\  gaze quota --hours 16      active hours per day (default 24 or QUOTA_ACTIVE_HOURS)
    \\  gaze quota --sources claude,zai  only these tools (default GAZE_SOURCES, else auto)
    \\GAZE_SOURCES=<tool,...>      the tools you use, from claude, codex, agy, zai. Unset is
    \\                             auto: a tool with no samples is left out and Agy is not
    \\                             refreshed until quota-agy.log exists. A listed tool shows
    \\                             even with no samples, so a broken one is visible.
    \\QUOTA_PLAN_<TOOL>=<days>d:<pct>  reach pct% of the weekly by day N, then pace the rest to the reset (e.g. QUOTA_PLAN_CODEX=4.5d:90)
    \\  -h, --help, --agent        this text
    \\
    \\GAZE_QUOTA_NOW overrides the Unix clock with integer seconds for testing.
    \\
;

const five_h: i64 = 5 * 3600;
const week: i64 = 7 * 86400;
const auto_refresh_age_s: i64 = 300;
/// How stale quota-agy.log may get before Agy is asked again. A failed refresh
/// records nothing, so the attempt stamp holds a missing Agy to one ask per
/// interval; `--refresh` ignores both.
const agy_auto_refresh_age_s: i64 = 900;
const max_log: u64 = 64 * 1024 * 1024;
pub const names = [_][]const u8{ "5h", "7d", agy_quota.win_5h, agy_quota.win_weekly, zai_quota.win_5h, zai_quota.win_7d };
/// `names` is positional; these anchor the two Z AI windows at its end.
const zai_5h_idx = 4;
const zai_7d_idx = 5;
pub const Spec = struct { tool: []const u8, short: usize, weekly: usize, id: []const u8, name: []const u8, fallback: f64, zai: ?ZaiMeta = null, tolerates_absent_reset: bool = false };
pub const specs = [_]Spec{
    .{ .tool = "claude", .short = 0, .weekly = 1, .id = "claude/claude", .name = "Claude", .fallback = 0.125 },
    .{ .tool = "codex", .short = 0, .weekly = 1, .id = "codex/codex", .name = "Codex", .fallback = 0.15 },
    .{ .tool = "agy", .short = 2, .weekly = 3, .id = "agy/gemini", .name = "Agy gemini", .fallback = 0.17 },
};
const Point = quota.Reading;
/// `present` marks the fields the line itself carried. Reconciliation may
/// fill `fields` with a reading carried from an earlier row; the report's 5h
/// stands only on a reading its own row stated.
pub const Row = struct { ts: i64, fields: [names.len]?Point = @splat(null), present: [names.len]bool = @splat(false), direct: bool = false };
pub const Rows = []const Row;
const WindowKey = struct { short: i64, weekly: i64 };
const Window = struct { first_short: i64, max_short: i64, first_week: i64, last_week: i64 };
const Ratio = struct { value: ?f64, windows: usize };

const WindowJson = struct { used: i64, resets_at: ?i64, stale: bool };
const WeeklyJson = struct { used: i64, resets_at: ?i64, stale: bool };
const BlocksJson = struct { usable: f64, current: f64, after_current: f64, full: i64 };
const RatioJson = struct { value: f64, source: []const u8, windows: usize };
const PlanJson = struct { days: f64, target: f64, deadline: i64, phase: []const u8 };
const Sampled = struct {
    id: []const u8,
    name: []const u8,
    sampled: bool = true,
    sample_age_s: i64,
    /// Null when the newest weekly row carries no 5h reading: an older one is
    /// never revived in its place.
    five_hour: ?WindowJson,
    weekly: WeeklyJson,
    blocks: BlocksJson,
    ratio: RatioJson,
    pace: ?f64,
    max_spendable: f64,
    will_expire: f64,
    verdict: []const u8,
    schedule: ?ScheduleJson,
    plan_config: ?pace_mod.Plan = null,
    plan: ?PlanJson = null,
    /// Z AI only: the GLM plan level and whether the vendor's peak pricing
    /// window is in force. Null for every other source, which renders exactly
    /// the standard shape.
    level: ?[]const u8 = null,
    peak: ?bool = null,
};
/// The status line's glyphs and the numbers behind them, from the same
/// evaluator. Null when the sample's week has reset (nothing to compare).
const ScheduleJson = struct {
    weekly_glyph: []const u8,
    five_hour_glyph: ?[]const u8,
    expected: f64,
    delta: f64,
    blocks: f64,
    profile_days: u32,
};
const Unsampled = struct { id: []const u8, name: []const u8, sampled: bool = false, plan_config: ?pace_mod.Plan = null };
const Bucket = union(enum) { sampled: Sampled, unsampled: Unsampled };

/// Z AI's additions to the standard bucket: the GLM plan level (`lite`, ...)
/// and whether the vendor's peak pricing window (Mon-Fri 06:00-10:00 UTC) is
/// in force. The level rides in the id, the display name and the JSON's own
/// field; the peak mark sits on the table's header line.
pub const ZaiMeta = struct { level: []const u8 = "", peak: bool = false };

/// The Z AI bucket, built once the plan level is known: the same shape as
/// Claude's and Codex's, with the ratio default derived from the plan's credit
/// limits until the log has taught a real one.
fn zaiSpec(a: Allocator, level: []const u8, peak: bool) !Spec {
    const id = if (level.len > 0) try std.fmt.allocPrint(a, "zai/{s}", .{level}) else "zai";
    const name = if (level.len > 0) try std.fmt.allocPrint(a, "Z AI {s}", .{level}) else "Z AI";
    return .{ .tool = "zai", .short = zai_5h_idx, .weekly = zai_7d_idx, .id = id, .name = name, .fallback = zai_quota.defaultRatio(level), .zai = .{ .level = level, .peak = peak }, .tolerates_absent_reset = true };
}

fn digits(raw: []const u8) bool {
    if (raw.len == 0) return false;
    for (raw) |c| if (c < '0' or c > '9') {
        return false;
    };
    return true;
}

pub fn parseLine(line: []const u8) ?Row {
    var parts = std.mem.tokenizeAny(u8, line, " \t\r\x0b\x0c");
    const stamp = parts.next() orelse return null;
    const first = parts.next() orelse return null;
    if (!digits(stamp)) return null;
    const ts = std.fmt.parseInt(i64, stamp, 10) catch return null;
    var row: Row = .{ .ts = ts };
    var item: ?[]const u8 = first;
    while (item) |field| : (item = parts.next()) {
        if (std.mem.eql(u8, field, quota.direct_mark)) row.direct = true;
        const window = parseWindow(field, false) orelse continue;
        for (names, 0..) |name, i| {
            if (std.mem.eql(u8, window.name, name)) {
                row.fields[i] = .{ .pct = window.pct, .reset = window.reset };
                row.present[i] = true;
            }
        }
    }
    return row;
}

fn parseWindow(field: []const u8, allow_resetless: bool) ?quota.Window {
    const eq = std.mem.indexOfScalar(u8, field, '=') orelse return null;
    const name = field[0..eq];
    const value = field[eq + 1 ..];
    const at = std.mem.indexOfScalar(u8, value, '@');
    const pct_raw = value[0 .. at orelse value.len];
    if (!digits(pct_raw)) return null;
    const pct = std.fmt.parseInt(i64, pct_raw, 10) catch return null;
    if (pct > 100) return null;
    // Reconciled readers accept resetless levels only for Z AI. Raw answers
    // also preserve a missing reset when another collector reports one.
    const reset: i64 = if (at) |i| r: {
        const raw = value[i + 1 ..];
        if (!digits(raw)) return null;
        break :r std.fmt.parseInt(i64, raw, 10) catch return null;
    } else if (allow_resetless or std.mem.startsWith(u8, name, "zai-")) quota.absent else return null;
    return .{ .name = name, .pct = pct, .reset = reset };
}

fn parseLog(a: Allocator, raw: []const u8) ![]Row {
    var rows: std.ArrayList(Row) = .empty;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        if (parseLine(line)) |row| try rows.append(a, row);
    }
    return rows.toOwnedSlice(a);
}

fn readLog(a: Allocator, io: Io, base: []const u8, tool: []const u8) !Rows {
    return readLogTail(a, io, base, tool, max_log);
}

/// The last `max` bytes of a source's log, from the first whole line.
pub fn readLogTail(a: Allocator, io: Io, base: []const u8, tool: []const u8, max: u64) !Rows {
    const path = try std.fmt.allocPrint(a, "{s}{c}quota-{s}.log", .{ base, std.fs.path.sep, tool });
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch return &.{};
    defer file.close(io);
    const size = (file.stat(io) catch return &.{}).size;
    const want = @min(size, max);
    const buf = try a.alloc(u8, @intCast(want));
    const n = file.readPositionalAll(io, buf, size - want) catch return &.{};
    var data = buf[0..n];
    if (size > max) {
        const end = std.mem.indexOfScalar(u8, data, '\n') orelse return &.{};
        data = data[end + 1 ..];
    }
    const last = std.mem.lastIndexOfScalar(u8, data, '\n') orelse return &.{};
    const rows = try parseLog(a, data[0 .. last + 1]);
    // Start without earlier context, while still expiring fields in the first row.
    var previous: [names.len]?Point = @splat(null);
    for (rows) |*row| {
        quota.reconcileFields(&previous, &row.fields, row.ts, row.direct);
        previous = row.fields;
    }
    return rows;
}

/// Parse a replayable row without the report's fixed list of bucket names.
pub fn parseNamedLine(line: []const u8, tool: []const u8, answers_only: bool, windows: *[quota.max_windows]quota.Window) ?quota.Sample {
    var parts = std.mem.tokenizeAny(u8, line, " \t\r\x0b\x0c");
    const stamp = parts.next() orelse return null;
    if (!digits(stamp)) return null;
    const ts = std.fmt.parseInt(i64, stamp, 10) catch return null;
    var row: quota.Sample = .{ .now = ts, .source = tool, .windows = &.{} };
    var count: usize = 0;
    while (parts.next()) |field| {
        if (!answers_only and std.mem.eql(u8, field, quota.direct_mark)) row.direct = true;
        if (!answers_only and std.mem.startsWith(u8, field, "!obs=")) {
            const raw = field[5..];
            if (!digits(raw)) return null;
            row.observed_at = std.fmt.parseInt(i64, raw, 10) catch return null;
            if (row.observed_at > ts) return null;
        }
        if (count >= windows.len) continue;
        const value = if (answers_only) (std.mem.cutPrefix(u8, field, quota.answer_prefix) orelse continue) else field;
        const w = parseWindow(value, answers_only) orelse continue;
        var safe: [quota.max_name_len]u8 = undefined;
        if (!std.mem.eql(u8, w.name, quota.writeName(&safe, w.name) catch continue)) continue;
        windows[count] = w;
        count += 1;
    }
    if (count == 0 and !answers_only) return null;
    row.windows = windows[0..count];
    return row;
}

// Python round() uses ties to even. Reset stamps are grouped in 120-second bins.
fn halfEven(x: f64) f64 {
    const lower = @floor(x);
    const part = x - lower;
    if (part < 0.5) return lower;
    if (part > 0.5) return lower + 1;
    const n: i64 = @intFromFloat(lower);
    return if (@mod(n, 2) == 0) lower else lower + 1;
}
fn rounded(x: f64, places: f64) f64 {
    return halfEven(x * places) / places;
}
fn resetKey(reset: i64) i64 {
    return @intFromFloat(halfEven(@as(f64, @floatFromInt(reset)) / 120));
}

pub fn learnRatio(a: Allocator, rows: Rows, short: usize, weekly: usize) !Ratio {
    var windows = std.AutoHashMap(WindowKey, Window).init(a);
    defer windows.deinit();
    for (rows) |row| {
        const s = row.fields[short] orelse continue;
        const w = row.fields[weekly] orelse continue;
        // A reading without a reset cannot place its window: bucketing it on
        // resetKey(absent) would pool unrelated rows into one fake window.
        if (s.reset == quota.absent or w.reset == quota.absent) continue;
        const entry = try windows.getOrPut(.{ .short = resetKey(s.reset), .weekly = resetKey(w.reset) });
        if (!entry.found_existing) {
            entry.value_ptr.* = .{ .first_short = s.pct, .max_short = s.pct, .first_week = w.pct, .last_week = w.pct };
        } else {
            entry.value_ptr.max_short = @max(entry.value_ptr.max_short, s.pct);
            entry.value_ptr.last_week = w.pct;
        }
    }
    var ds: i64 = 0;
    var dw: i64 = 0;
    var count: usize = 0;
    var it = windows.valueIterator();
    while (it.next()) |w| {
        const short_delta = w.max_short - w.first_short;
        const week_delta = w.last_week - w.first_week;
        if (short_delta >= 15 and week_delta >= 0) {
            ds += short_delta;
            dw += week_delta;
            count += 1;
        }
    }
    return .{ .value = if (ds == 0) null else @as(f64, @floatFromInt(dw)) / @as(f64, @floatFromInt(ds)), .windows = count };
}

fn verdictFor(remaining: f64, pace: ?f64, tight: f64) []const u8 {
    if (remaining <= 0) return "spent";
    const p = pace orelse return "will_expire";
    if (p > 100) return "will_expire";
    if (p > tight) return "tight";
    return "ok";
}

fn schedule(a: Allocator, rows: Rows, spec: Spec, row: Row, now: i64, hours: f64, offset: i64, plan: ?pace_mod.Plan) !?ScheduleJson {
    var in = try pace_mod.learn(a, rows, spec, now, offset);
    in.hours = hours;
    in.plan = plan;
    const wl = row.fields[spec.weekly].?;
    const short: ?pace_mod.Level = if (shortReading(spec, row)) |sl| .{ .used = sl.pct, .reset = sl.reset } else null;
    const r = pace_mod.weekly(in, offset, .{ .used = wl.pct, .reset = wl.reset }, short, now) orelse return null;
    return .{
        .weekly_glyph = r.glyph.text(),
        .five_hour_glyph = if (short) |sh| if (pace_mod.fiveHour(sh, now)) |g| g.text() else null else null,
        .expected = rounded(r.expected, 10),
        .delta = rounded(r.delta, 10),
        .blocks = rounded(r.blocks, 100),
        .profile_days = in.profile.days,
    };
}

/// A field the report may stand on. Only the zai spec tolerates a reading
/// without a reset; everywhere else such a field counts as missing, so a
/// resetless reading never measures against a fabricated boundary.
fn usableReading(spec: Spec, field: ?Point) ?Point {
    const p = field orelse return null;
    if (!spec.tolerates_absent_reset and p.reset == quota.absent) return null;
    return p;
}

/// The row's own 5h reading: one reconciliation carried in from an earlier
/// row is never shown as this sample's.
fn shortReading(spec: Spec, row: Row) ?Point {
    if (!row.present[spec.short]) return null;
    return usableReading(spec, row.fields[spec.short]);
}

fn measure(a: Allocator, rows: Rows, spec: Spec, now: i64, hours: f64, tight: f64, offset: i64) !Bucket {
    return measureWithPlan(a, rows, spec, now, hours, tight, offset, null);
}

fn measureWithPlan(a: Allocator, rows: Rows, spec: Spec, now: i64, hours: f64, tight: f64, offset: i64, configured: ?pace_mod.Plan) !Bucket {
    // The newest row that itself stated a usable weekly reading anchors the
    // bucket, and the sample age is that row's. A weekly reconciliation
    // carried onto a later row never makes that row the newest: its age
    // would be the later row's, and its 5h would read as missing. The 5h is
    // taken from the anchoring row or not at all, so an older 5h is never
    // revived beside a newer weekly.
    var latest: ?Row = null;
    var i = rows.len;
    while (i > 0) {
        i -= 1;
        if (!rows[i].present[spec.weekly]) continue;
        if (usableReading(spec, rows[i].fields[spec.weekly]) == null) continue;
        latest = rows[i];
        break;
    }
    const row = latest orelse return .{ .unsampled = .{ .id = spec.id, .name = spec.name, .plan_config = configured } };
    const short = shortReading(spec, row);
    const w = row.fields[spec.weekly].?;
    // A missing 5h reading counts like a window reset since the sample: no
    // current-window capacity is claimed for it.
    const s_stale = if (short) |s| s.reset <= now else true;
    const w_stale = w.reset <= now;
    const s_pct: i64 = if (short) |s| if (s_stale) 0 else s.pct else 0;
    const w_pct: i64 = if (w_stale) 0 else w.pct;
    // The tiny positive bias reproduces Python's ceil((now-reset)/week + 1e-9).
    // An absent reset is never rolled forward: there is no boundary to align
    // to, so the week simply has no known end (and no fabricated reset time).
    const w_reset: ?i64 = if (w.reset == quota.absent) null else if (w_stale) w.reset + week * @as(i64, @intFromFloat(@ceil(@as(f64, @floatFromInt(now - w.reset)) / @as(f64, @floatFromInt(week)) + 1e-9))) else w.reset;
    const learned_ratio = try learnRatio(a, rows, spec.short, spec.weekly);
    const learned = learned_ratio.value != null and learned_ratio.windows >= 3;
    const ratio = if (learned) learned_ratio.value.? else spec.fallback;
    const cur_end = if (s_stale) now else short.?.reset;
    const cur_cap: f64 = if (s_stale) 0 else @as(f64, @floatFromInt(100 - s_pct)) / 100;
    var active_plan: ?PlanJson = null;
    // No known weekly end leaves only the current window to count: an absent
    // reset never stretches the endpoint to a guessed week boundary.
    var endpoint = w_reset orelse now;
    var remaining: f64 = @floatFromInt(100 - w_pct);
    if (configured) |plan| if (!w_stale) {
        if (pace_mod.deadline(w.reset, plan)) |end| {
            const profile = (try pace_mod.learn(a, rows, spec, now, offset)).profile;
            const phase_start = if (now < end) w.reset - week else end;
            const phase_end = if (now < end) end else w.reset;
            const duration = profile.active(offset, phase_start, phase_end);
            if (std.math.isFinite(duration) and duration > 0) {
                active_plan = .{ .days = plan.days, .target = plan.target, .deadline = end, .phase = if (now < end) "plan" else "remainder" };
                if (now < end) {
                    endpoint = end;
                    remaining = @max(0, plan.target - @as(f64, @floatFromInt(w_pct)));
                }
            }
        }
    };
    const after_start = @min(@max(cur_end, now), endpoint);
    const full = @max(0, @divFloor(endpoint - after_start, five_h));
    const usable = if (after_start == endpoint) 0 else @min(@as(f64, @floatFromInt(full)), @max(0, @as(f64, @floatFromInt(endpoint - after_start)) / 86400) * hours / 5);
    const blocks = cur_cap + usable;
    const spendable = blocks * 100 * ratio;
    const pace: ?f64 = if (active_plan != null and now < active_plan.?.deadline and remaining == 0) 0 else if (blocks > 0 and ratio != 0) remaining / (ratio * blocks) else null;
    if (active_plan != null and (!std.math.isFinite(remaining) or !std.math.isFinite(blocks) or !std.math.isFinite(spendable) or (pace != null and !std.math.isFinite(pace.?)))) {
        var fallback = try measureWithPlan(a, rows, spec, now, hours, tight, offset, null);
        fallback.sampled.plan_config = configured;
        return fallback;
    }
    return .{ .sampled = .{
        .id = spec.id,
        .name = spec.name,
        .sample_age_s = now - row.ts,
        .five_hour = if (short) |s| .{ .used = s_pct, .resets_at = if (s_stale) null else s.reset, .stale = s_stale } else null,
        .weekly = .{ .used = w_pct, .resets_at = w_reset, .stale = w_stale },
        .blocks = .{ .usable = rounded(blocks, 100), .current = rounded(cur_cap, 100), .after_current = rounded(usable, 100), .full = full },
        .ratio = .{ .value = rounded(ratio, 10000), .source = if (learned) "learned" else "default", .windows = learned_ratio.windows },
        .pace = if (pace) |p| rounded(p, 10) else null,
        .max_spendable = rounded(spendable, 10),
        .will_expire = rounded(@max(0, remaining - spendable), 10),
        .verdict = if (active_plan != null and now < active_plan.?.deadline and @as(f64, @floatFromInt(w_pct)) >= configured.?.target and w_pct < 100) "target_met" else verdictFor(remaining, pace, tight),
        .schedule = try schedule(a, rows, spec, row, now, hours, offset, configured),
        .plan_config = configured,
        .plan = active_plan,
        .level = if (spec.zai) |z| z.level else null,
        .peak = if (spec.zai) |z| z.peak else null,
    } };
}

fn outputJson(a: Allocator, io: Io, now: i64, hours: f64, buckets: []const Bucket) !void {
    const head = try std.fmt.allocPrint(a, "{{\n  \"now\": {d},\n  \"active_hours\": {d},\n  \"buckets\": [\n", .{ now, hours });
    try stdio.write(io, head);
    for (buckets, 0..) |bucket, i| {
        const data = switch (bucket) {
            .sampled => |s| try sampledJson(a, s),
            .unsampled => |u| blk: {
                const base = try std.json.Stringify.valueAlloc(a, .{ .id = u.id, .name = u.name, .sampled = u.sampled }, .{});
                if (u.plan_config == null) break :blk base;
                break :blk try std.fmt.allocPrint(a, "{s},\"plan\":null}}", .{base[0 .. base.len - 1]});
            },
        };
        try stdio.write(io, "    ");
        try stdio.write(io, data);
        try stdio.write(io, if (i + 1 == buckets.len) "\n" else ",\n");
    }
    try stdio.write(io, "  ]\n}\n");
}

/// One sampled bucket as JSON: the standard fields every source shares, plus
/// `level` and `peak` on Z AI's bucket and `plan` when one is configured.
fn sampledJson(a: Allocator, s: Sampled) ![]const u8 {
    var out = try std.json.Stringify.valueAlloc(a, .{ .id = s.id, .name = s.name, .sampled = s.sampled, .sample_age_s = s.sample_age_s, .five_hour = s.five_hour, .weekly = s.weekly, .blocks = s.blocks, .ratio = s.ratio, .pace = s.pace, .max_spendable = s.max_spendable, .will_expire = s.will_expire, .verdict = s.verdict, .schedule = s.schedule }, .{});
    if (s.level) |level| {
        const level_json = try std.json.Stringify.valueAlloc(a, level, .{});
        out = try std.fmt.allocPrint(a, "{s},\"level\":{s},\"peak\":{s}}}", .{ out[0 .. out.len - 1], level_json, if (s.peak orelse false) "true" else "false" });
    }
    if (s.plan_config == null) return out;
    const plan = try std.json.Stringify.valueAlloc(a, s.plan, .{});
    return std.fmt.allocPrint(a, "{s},\"plan\":{s}}}", .{ out[0 .. out.len - 1], plan });
}

fn paceText(a: Allocator, pace: ?f64) ![]const u8 {
    const p = pace orelse return "inf";
    return std.fmt.allocPrint(a, "{d}%", .{@as(i64, @intFromFloat(halfEven(p)))});
}

/// The status line's glyphs, spelled out: where an even burn would be, and why
/// a warning fired.
fn scheduleText(a: Allocator, color: bool, s: Sampled) ![]const u8 {
    const sc = s.schedule orelse return if (s.weekly.stale)
        "  schedule  weekly reset since sample\n"
    else
        "  schedule  none: the sample's weekly level or reset is implausible\n";
    const why = if (std.mem.eql(u8, sc.weekly_glyph, "--"))
        "--: skip one more window and the rest cannot be spent"
    else if (std.mem.eql(u8, sc.weekly_glyph, "++"))
        "++: ahead by more than a full window"
    else if (std.mem.eql(u8, sc.weekly_glyph, "="))
        "on schedule"
    else if (std.mem.eql(u8, sc.weekly_glyph, "-")) "behind" else "ahead";
    const code: []const u8 = if (std.mem.eql(u8, sc.weekly_glyph, "--")) "1;36" else if (std.mem.eql(u8, sc.weekly_glyph, "++")) "1;31" else "2";
    const basis = if (sc.profile_days > 0) try std.fmt.allocPrint(a, "active hours learned from {d} days", .{sc.profile_days}) else "wall clock, too little history";
    return std.fmt.allocPrint(a, "  schedule  wk {s} 5h {s}   {d}% used vs {d:.0}% on an even burn ({s}{d:.0}); {s}  ({s})\n", .{
        try colorize(a, color, code, sc.weekly_glyph),
        sc.five_hour_glyph orelse ".",
        s.weekly.used,
        sc.expected,
        if (sc.delta >= 0) "+" else "",
        sc.delta,
        try colorize(a, color, code, why),
        basis,
    });
}

fn outputBrief(a: Allocator, io: Io, buckets: []const Bucket) !void {
    for (buckets) |bucket| {
        const line = switch (bucket) {
            .unsampled => |u| try std.fmt.allocPrint(a, "{s} no-samples{s}\n", .{ u.id, if (u.plan_config != null) " plan=unavailable" else "" }),
            .sampled => |s| try briefSampled(a, s),
        };
        try stdio.write(io, line);
    }
}

/// The one-line shape every sampled bucket gets in `--brief`.
fn briefSampled(a: Allocator, s: Sampled) ![]const u8 {
    const suffix = if (s.plan_config) |plan| if (s.plan) |p|
        try std.fmt.allocPrint(a, " plan={d}%@{d}d:{s}", .{ plan.target, plan.days, p.phase })
    else
        " plan=unavailable" else "";
    const h5 = if (s.five_hour) |f| try std.fmt.allocPrint(a, "{d}%", .{f.used}) else "-";
    if (s.schedule) |sc| return std.fmt.allocPrint(a, "{s} 5h={s} wk={d}% pace={s} {s} sched={s} 5hsched={s} delta={d:.0}{s}\n", .{ s.id, h5, s.weekly.used, try paceText(a, s.pace), s.verdict, sc.weekly_glyph, sc.five_hour_glyph orelse ".", sc.delta, suffix });
    return std.fmt.allocPrint(a, "{s} 5h={s} wk={d}% pace={s} {s}{s}\n", .{ s.id, h5, s.weekly.used, try paceText(a, s.pace), s.verdict, suffix });
}

const SYSTEMTIME = extern struct {
    wYear: u16,
    wMonth: u16,
    wDayOfWeek: u16,
    wDay: u16,
    wHour: u16,
    wMinute: u16,
    wSecond: u16,
    wMilliseconds: u16,
};
extern "kernel32" fn GetLocalTime(*SYSTEMTIME) callconv(.winapi) void;
extern "kernel32" fn GetSystemTime(*SYSTEMTIME) callconv(.winapi) void;

fn civilDays(year: i64, month: i64, day: i64) i64 {
    const y = year - @as(i64, if (month <= 2) 1 else 0);
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const m = month + @as(i64, if (month > 2) -3 else 9);
    const doy = @divFloor(153 * m + 2, 5) + day - 1;
    return era * 146097 + yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy - 719468;
}
fn wallSeconds(st: SYSTEMTIME) i64 {
    return civilDays(st.wYear, st.wMonth, st.wDay) * 86400 + @as(i64, st.wHour) * 3600 + @as(i64, st.wMinute) * 60 + st.wSecond;
}
pub fn localOffset() i64 {
    if (@import("builtin").os.tag != .windows) return 0;
    var local: SYSTEMTIME = undefined;
    var utc: SYSTEMTIME = undefined;
    GetLocalTime(&local);
    GetSystemTime(&utc);
    return wallSeconds(local) - wallSeconds(utc);
}
pub fn fmtAt(a: Allocator, ts: i64, offset: i64) ![]const u8 {
    const t = @as(i128, ts) + offset;
    const days = @divFloor(t, 86400);
    const sec = @mod(t, 86400);
    const weekday = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
    return std.fmt.allocPrint(a, "{s} {d:0>2}:{d:0>2}", .{ weekday[@intCast(@mod(days + 4, 7))], @as(u8, @intCast(@divTrunc(sec, 3600))), @as(u8, @intCast(@divTrunc(@rem(sec, 3600), 60))) });
}
fn fmtLeft(a: Allocator, seconds: i64) ![]const u8 {
    const n = @max(0, seconds);
    const d = @divTrunc(n, 86400);
    const rem = @rem(n, 86400);
    if (d > 0) return std.fmt.allocPrint(a, "{d}d{d:0>2}h", .{ d, @as(u8, @intCast(@divTrunc(rem, 3600))) });
    return std.fmt.allocPrint(a, "{d}h{d:0>2}m", .{ @divTrunc(rem, 3600), @as(u8, @intCast(@divTrunc(@rem(rem, 3600), 60))) });
}
fn bar(a: Allocator, pct: i64) ![]const u8 {
    const fill: usize = @intCast(@min(20, @max(0, @as(i64, @intFromFloat(halfEven(@as(f64, @floatFromInt(pct)) * 0.2))))));
    const out = try a.alloc(u8, 20);
    @memset(out[0..fill], '#');
    @memset(out[fill..], '.');
    return out;
}
fn colorize(a: Allocator, color: bool, code: []const u8, value: []const u8) ![]const u8 {
    return if (color) std.fmt.allocPrint(a, "\x1b[{s}m{s}\x1b[0m", .{ code, value }) else value;
}
fn outputTable(a: Allocator, io: Io, now: i64, hours: f64, buckets: []const Bucket, color: bool) !void {
    const offset = localOffset();
    const header = try std.fmt.allocPrint(a, "quota  {s}  active {d}h/day", .{ try fmtAt(a, now, offset), hours });
    try stdio.write(io, try std.fmt.allocPrint(a, "{s}\n", .{try colorize(a, color, "1", header)}));
    if (buckets.len == 0) try stdio.write(io, "\nno tool has sampled quota yet; list the ones you use in GAZE_SOURCES to see them anyway\n");
    for (buckets) |bucket| {
        switch (bucket) {
            .unsampled => |u| {
                try stdio.write(io, try std.fmt.allocPrint(a, "\n{s}  {s}\n", .{ try colorize(a, color, "1", u.name), try colorize(a, color, "2", "no samples") }));
                if (u.plan_config != null) try stdio.write(io, "  plan    unavailable (no sample in this week)\n");
            },
            .sampled => |s| try stdio.write(io, try sampledText(a, color, now, offset, s)),
        }
    }
}

/// The standard sampled block - header (with Z AI's peak mark), levels, plan,
/// blocks, pace and schedule - rendered by the same code for every source.
fn sampledText(a: Allocator, color: bool, now: i64, offset: i64, s: Sampled) ![]const u8 {
    const age = @divFloor(s.sample_age_s, 60);
    const h5_used: i64 = if (s.five_hour) |f| f.used else 0;
    // No reading draws no level: a dim empty bar and `-`, like `5h=-`.
    const h5_bar = if (s.five_hour != null) try colorize(a, color, if (h5_used >= 90) "31" else if (h5_used >= 60) "33" else "32", try bar(a, h5_used)) else try colorize(a, color, "2", try bar(a, 0));
    const h5_pct = if (s.five_hour != null) try std.fmt.allocPrint(a, "{d: >3}%", .{@as(u64, @intCast(@max(0, h5_used)))}) else "   -";
    const when = if (s.five_hour) |f| if (f.stale) "window reset since sample" else try std.fmt.allocPrint(a, "resets {s} (in {s})", .{ try fmtAt(a, f.resets_at.?, offset), try fmtLeft(a, f.resets_at.? - now) }) else "no reading in the latest sample";
    const w_when: []const u8 = if (s.weekly.resets_at) |r| try std.fmt.allocPrint(a, "resets {s} (in {s})", .{ try fmtAt(a, r, offset), try fmtLeft(a, r - now) }) else "idle, no reset known";
    const src = if (std.mem.eql(u8, s.ratio.source, "learned")) try std.fmt.allocPrint(a, "learned from {d} windows", .{s.ratio.windows}) else "default, too little history";
    const remaining = if (s.plan) |p| if (std.mem.eql(u8, p.phase, "plan"))
        try std.fmt.allocPrint(a, "{d}", .{@max(0, p.target - @as(f64, @floatFromInt(s.weekly.used)))})
    else
        try std.fmt.allocPrint(a, "{d}", .{100 - s.weekly.used}) else try std.fmt.allocPrint(a, "{d}", .{100 - s.weekly.used});
    const in_plan = if (s.plan) |p| std.mem.eql(u8, p.phase, "plan") else false;
    const verdict = if (std.mem.eql(u8, s.verdict, "target_met")) "plan target met" else if (std.mem.eql(u8, s.verdict, "spent")) "weekly used up" else if (std.mem.eql(u8, s.verdict, "will_expire")) try std.fmt.allocPrint(a, "{d}% {s} even running every usable window flat out", .{ @as(i64, @intFromFloat(halfEven(s.will_expire))), if (in_plan) "short of the plan target at the deadline" else "of weekly WILL expire" }) else if (std.mem.eql(u8, s.verdict, "tight")) (if (in_plan) "tight: needs most windows run hard to reach the plan target" else "tight: needs most windows run hard to use it all") else if (in_plan) "on track to reach the plan target" else "on track to use it all";
    const v_color: []const u8 = if (std.mem.eql(u8, s.verdict, "will_expire")) "31" else if (std.mem.eql(u8, s.verdict, "tight")) "33" else "32";
    // Z AI's header carries the vendor's pricing window; everyone else's is
    // untouched.
    const peak_suffix: []const u8 = if (s.peak) |p| try std.fmt.allocPrint(a, " {s}", .{try colorize(a, color, if (p) "33" else "2", if (p) "(peak)" else "(off-peak)")}) else "";
    const head = try std.fmt.allocPrint(a, "\n{s}  {s}{s}\n  5h      {s} {s}  {s}\n  weekly  {s} {d: >3}%  {s}\n", .{ try colorize(a, color, "1", s.name), try colorize(a, color, "2", try std.fmt.allocPrint(a, "sampled {d} min ago", .{age})), peak_suffix, h5_bar, h5_pct, when, try colorize(a, color, "36", try bar(a, s.weekly.used)), @as(u64, @intCast(@max(0, s.weekly.used))), w_when });
    const plan_line: []const u8 = if (s.plan_config) |plan| if (s.plan) |p| if (std.mem.eql(u8, p.phase, "plan"))
        try std.fmt.allocPrint(a, "  plan    {d}% by {s} ({d}d)\n", .{ plan.target, try fmtAt(a, p.deadline, offset), plan.days })
    else
        try std.fmt.allocPrint(a, "  plan    {d}% by {s} passed; pacing the rest to the reset\n", .{ plan.target, try fmtAt(a, p.deadline, offset) }) else "  plan    unavailable (no sample in this week)\n" else "";
    const tail = try std.fmt.allocPrint(a, "  blocks  {d:.1} left (current {d:.1} + {d:.1} of {d} full)   ratio {d:.3} weekly per 5h point ({s}); a full window = {d:.1}% weekly\n  pace    {s} of every remaining window to spend the {s}% left (max spendable {d}%)  {s}\n", .{ s.blocks.usable, s.blocks.current, s.blocks.after_current, s.blocks.full, s.ratio.value, src, 100 * s.ratio.value, try colorize(a, color, v_color, try paceText(a, s.pace)), remaining, @as(i64, @intFromFloat(halfEven(@min(s.max_spendable, 999)))), try colorize(a, color, v_color, verdict) });
    return std.fmt.allocPrint(a, "{s}{s}{s}{s}", .{ head, plan_line, tail, try scheduleText(a, color, s) });
}

pub fn run(init: std.process.Init, args: []const []const u8) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const env = init.environ_map;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "--agent")) {
            try stdio.write(io, usage);
            return;
        }
    }
    var raw_hours: []const u8 = env.get("QUOTA_ACTIVE_HOURS") orelse "24";
    for (args, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "--hours") and i + 1 < args.len) raw_hours = args[i + 1];
        if (std.mem.startsWith(u8, arg, "--hours=")) raw_hours = arg[8..];
    }
    const hours = std.fmt.parseFloat(f64, raw_hours) catch std.math.nan(f64);
    if (!(hours >= 1 and hours <= 24)) {
        const msg = try std.fmt.allocPrint(a, "quota: --hours must be a number from 1 to 24, got '{s}'\n", .{raw_hours});
        stdio.stderr().writeStreamingAll(io, msg) catch {};
        std.process.exit(2);
    }
    var raw_sources: ?[]const u8 = env.get(sources_mod.env_name);
    for (args, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "--sources") and i + 1 < args.len) raw_sources = args[i + 1];
        if (std.mem.startsWith(u8, arg, "--sources=")) raw_sources = arg[10..];
    }
    const sources = sources_mod.parse(a, raw_sources) catch {
        const msg = try std.fmt.allocPrint(a, "quota: sources must be a comma list of claude, codex, agy, zai, got '{s}'\n", .{raw_sources.?});
        stdio.stderr().writeStreamingAll(io, msg) catch {};
        std.process.exit(2);
    };
    const now_override = env.get("GAZE_QUOTA_NOW");
    var now = if (now_override) |raw| std.fmt.parseInt(i64, raw, 10) catch cache.nowSeconds(io) else cache.nowSeconds(io);
    const offset = localOffset();
    const base = try quota.stateDir(a, env);
    const force_refresh = contains(args, "--refresh");
    const no_refresh = refreshDisabled(args, env);
    if (!no_refresh and sources.allows("agy") and (force_refresh or now_override == null)) {
        const agy_path = try std.fs.path.join(a, &.{ base, "quota-agy.log" });
        const last_ts = quota.lastLogTime(io, agy_path);
        const stale = last_ts == null or (now - last_ts.?) >= agy_auto_refresh_age_s;
        // Auto spawns Agy only for someone who has used it: no log, no Agy.
        const wanted = !sources.isAuto() or last_ts != null or force_refresh;
        if (wanted and (force_refresh or stale)) {
            agy_quota.refresh(a, io, env, .{
                .directory = base,
                .min_attempt_age_s = if (force_refresh) null else agy_auto_refresh_age_s,
            }) catch |err| {
                var err_buf: [256]u8 = undefined;
                const msg = std.fmt.bufPrint(&err_buf, "quota: agy refresh failed ({s}); using cached log\n", .{@errorName(err)}) catch "";
                stdio.stderr().writeStreamingAll(io, msg) catch {};
            };
            if (now_override == null) now = cache.nowSeconds(io);
        }
    }
    // Z AI is opt-in by key: without one nothing is fetched and its bucket is
    // absent, leaving the other sources' output unchanged.
    const zai_keyed = sources.allows("zai") and zai_quota.hasKey(a, io, env);
    if (!no_refresh and zai_keyed and (force_refresh or now_override == null)) {
        const zai_path = try std.fs.path.join(a, &.{ base, zai_quota.log_name });
        const zai_last = quota.lastLogTime(io, zai_path);
        if (force_refresh or zai_last == null or (now - zai_last.?) >= auto_refresh_age_s) {
            // A failed fetch records nothing, so an unreachable endpoint would
            // otherwise cost every render the full timeout again: the attempt
            // stamp holds it to one try per interval (`--refresh` ignores the
            // stamp) and the render path's deadline is shorter than the CLI's.
            zai_quota.refresh(a, io, env, .{
                .directory = base,
                .timeout_ms = 4000,
                .min_attempt_age_s = if (force_refresh) null else auto_refresh_age_s,
            }) catch |err| {
                var err_buf: [256]u8 = undefined;
                const msg = std.fmt.bufPrint(&err_buf, "quota: zai refresh failed ({s}); using cached log\n", .{@errorName(err)}) catch "";
                stdio.stderr().writeStreamingAll(io, msg) catch {};
            };
            if (now_override == null) now = cache.nowSeconds(io);
        }
    }
    const claude = try readLog(a, io, base, "claude");
    const codex = try readLog(a, io, base, "codex");
    const agy = try readLog(a, io, base, "agy");
    const zai = if (zai_keyed) try readLog(a, io, base, zai_quota.source) else &.{};
    var spec_list: std.ArrayList(Spec) = .empty;
    for (specs) |spec| if (sources.allows(spec.tool)) try spec_list.append(a, spec);
    // Z AI is a standard bucket like the rest; only its id, name and ratio
    // default wait on the plan level the last successful fetch left behind.
    if (zai_keyed) try spec_list.append(a, try zaiSpec(a, zai_quota.readLevel(a, io, base), zai_quota.isPeak(now)));
    var buckets: std.ArrayList(Bucket) = .empty;
    for (spec_list.items) |spec| {
        const rows = if (std.mem.eql(u8, spec.tool, "claude")) claude else if (std.mem.eql(u8, spec.tool, "codex")) codex else if (std.mem.eql(u8, spec.tool, "zai")) zai else agy;
        const key = try planKey(a, spec.tool);
        const raw = env.get(key);
        const plan = pace_mod.planFrom(raw);
        if (raw != null and plan == null) {
            stdio.stderr().writeStreamingAll(io, try std.fmt.allocPrint(a, "quota: {s} must look like 4.5d:90, got '{s}'\n", .{ key, raw.? })) catch {};
            std.process.exit(2);
        }
        try appendShown(a, &buckets, sources, try measureWithPlan(a, rows, spec, now, hours, if (hours >= 24) 60 else 85, offset, plan));
    }
    const list = try buckets.toOwnedSlice(a);
    for (args) |arg| if (std.mem.eql(u8, arg, "--json")) {
        try outputJson(a, io, now, hours, list);
        return;
    };
    for (args) |arg| if (std.mem.eql(u8, arg, "--brief")) {
        try outputBrief(a, io, list);
        return;
    };
    const no_color = env.get("NO_COLOR") != null;
    const color = !no_color and !contains(args, "--no-color") and (stdio.stdout().isTty(io) catch false);
    try outputTable(a, io, now, hours, list, color);
}

pub const no_refresh_env = "GAZE_QUOTA_NO_REFRESH";

fn refreshDisabled(args: []const []const u8, env: *const std.process.Environ.Map) bool {
    return contains(args, "--no-refresh") or std.mem.eql(u8, env.get(no_refresh_env) orelse "", "1");
}

test "the quota no-refresh environment setting overrides explicit refresh" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expect(!refreshDisabled(&.{"--refresh"}, &env));
    try env.put(no_refresh_env, "1");
    try std.testing.expect(refreshDisabled(&.{"--refresh"}, &env));
}
/// Auto leaves out a bucket that never sampled: a tool this person does not
/// use. An explicit list keeps it, so a configured source that broke shows.
fn appendShown(a: Allocator, buckets: *std.ArrayList(Bucket), sources: sources_mod.Sources, b: Bucket) !void {
    if (sources.isAuto() and b == .unsampled) return;
    try buckets.append(a, b);
}

pub fn planKey(a: Allocator, tool: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "QUOTA_PLAN_{s}", .{try std.ascii.allocUpperString(a, tool)});
}
fn contains(args: []const []const u8, needle: []const u8) bool {
    for (args) |arg| if (std.mem.eql(u8, arg, needle)) {
        return true;
    };
    return false;
}

test "log parsing skips junk and preserves rows with missing fields" {
    const rows = try parseLog(std.testing.allocator, "junk 5h=1@2\n100 5h=3@200 7d=9@300 broken=4@x\n101 nope\n102 5h=x@200\n");
    defer std.testing.allocator.free(rows);
    try std.testing.expectEqual(@as(usize, 3), rows.len);
    try std.testing.expectEqual(@as(i64, 3), rows[0].fields[0].?.pct);
    try std.testing.expect(rows[1].fields[0] == null);
    try std.testing.expect(rows[2].fields[0] == null);
}
test "parseLine rejects percentages outside 0 to 100" {
    const row = parseLine("1000\t5h=101@9000\t7d=10@99999").?;
    try std.testing.expect(row.fields[0] == null);
    try std.testing.expectEqual(@as(i64, 10), row.fields[1].?.pct);
}

test "readLogTail drops an unfinished final record" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "quota-claude.log", .data = "1000\t5h=20@9000\n1100\t5h=30@9000" });
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path[0..try tmp.dir.realPath(io, &path)];
    const rows = try readLogTail(a, io, dir, "claude", 4096);
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqual(@as(i64, 20), rows[0].fields[0].?.pct);
    try tmp.dir.writeFile(io, .{ .sub_path = "quota-claude.log", .data = "1100\t5h=30@9000" });
    try std.testing.expectEqual(@as(usize, 0), (try readLogTail(a, io, dir, "claude", 4096)).len);
}
test "readLogTail takes a drop only on a direct row" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "quota-agy.log", .data = "1000\tgemini-5h=0@20000\tgemini-weekly=100@90000\n" ++
        "1060\tgemini-5h=0@20000\tgemini-weekly=3@90000\n" ++
        "1120\tgemini-5h=0@20000\tgemini-weekly=3@90000\t!direct\n" });
    const rows = try readLogTail(a, io, dir, "agy", max_log);
    try std.testing.expectEqual(@as(i64, 100), rows[1].fields[3].?.pct);
    try std.testing.expectEqual(@as(i64, 3), rows[2].fields[3].?.pct);
}

test "readLogTail reconciles old Claude percentage flips" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const file = try tmp.dir.createFile(io, "quota-claude.log", .{});
    defer file.close(io);
    try file.writeStreamingAll(io, "1791736022\t5h=64@1791740400\t7d=35@1792249200\n" ++
        "1791736027\t5h=64@1791740400\t7d=34@1792249200\n" ++
        "1791736037\t5h=64@1791740400\t7d=35@1792249200\n");
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path[0..try tmp.dir.realPath(io, &path)];
    const rows = try readLogTail(a, io, dir, "claude", 4096);
    try std.testing.expectEqual(@as(usize, 3), rows.len);
    for (rows) |row| try std.testing.expectEqual(@as(i64, 35), row.fields[1].?.pct);
}
test "readLogTail expires a field in its first row" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const file = try tmp.dir.createFile(io, "quota-claude.log", .{});
    defer file.close(io);
    try file.writeStreamingAll(io, "1000\t5h=60@1000\t7d=1@9000\n");
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path[0..try tmp.dir.realPath(io, &path)];
    const rows = try readLogTail(a, io, dir, "claude", 4096);
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expect(rows[0].fields[0] == null);
    try std.testing.expectEqual(@as(i64, 1), rows[0].fields[1].?.pct);
}
test "readLogTail accepts valid rows after an expired first row" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const file = try tmp.dir.createFile(io, "quota-claude.log", .{});
    defer file.close(io);
    try file.writeStreamingAll(io, "1000\t5h=60@1000\t7d=1@9000\n" ++
        "1001\t5h=2@2000\t7d=2@9000\n" ++
        "1002\t5h=1@2000\t7d=3@9000\n");
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path[0..try tmp.dir.realPath(io, &path)];
    const rows = try readLogTail(a, io, dir, "claude", 4096);
    try std.testing.expectEqual(@as(usize, 3), rows.len);
    try std.testing.expect(rows[0].fields[0] == null);
    try std.testing.expectEqual(@as(i64, 2), rows[1].fields[0].?.pct);
    try std.testing.expectEqual(@as(i64, 2), rows[2].fields[0].?.pct);
    try std.testing.expectEqual(@as(i64, 3), rows[2].fields[1].?.pct);
}
test "learned ratio pools three valid windows and ignores tiny deltas" {
    const rows = try parseLog(std.testing.allocator, "1 5h=0@1200 7d=0@900000\n2 5h=20@1201 7d=4@900001\n" ++
        "3 5h=0@2400 7d=4@900000\n4 5h=20@2401 7d=8@900001\n" ++
        "5 5h=0@3600 7d=8@900000\n6 5h=20@3601 7d=12@900001\n" ++
        "7 5h=0@4800 7d=12@900000\n8 5h=14@4801 7d=19@900001\n");
    defer std.testing.allocator.free(rows);
    const ratio = try learnRatio(std.testing.allocator, rows, 0, 1);
    try std.testing.expectEqual(@as(usize, 3), ratio.windows);
    try std.testing.expectApproxEqAbs(@as(f64, 0.2), ratio.value.?, 0.00001);
}
test "stale windows clear 5h and roll weekly forward" {
    const rows = try parseLog(std.testing.allocator, "1 5h=80@18000 7d=70@604800\n");
    defer std.testing.allocator.free(rows);
    const b = (try measure(std.testing.allocator, rows, specs[0], 3 * 604800 + 20, 24, 60, 0)).sampled;
    try std.testing.expectEqual(@as(i64, 0), b.five_hour.?.used);
    try std.testing.expectEqual(@as(?i64, null), b.five_hour.?.resets_at);
    try std.testing.expectEqual(@as(i64, 0), b.weekly.used);
    try std.testing.expectEqual(@as(?i64, 4 * 604800), b.weekly.resets_at);
}

test "report plan target and stale sample" {
    const plan: pace_mod.Plan = .{ .days = 4.5, .target = 90 };
    const start: i64 = 1790640000;
    const rows = try parseLog(std.testing.allocator, "1790812800 5h=20@1790830800 7d=90@1791244800\n");
    defer std.testing.allocator.free(rows);
    const reached = (try measureWithPlan(std.testing.allocator, rows, specs[0], start + 2 * 86400, 24, 60, 0, plan)).sampled;
    try std.testing.expectEqualStrings("target_met", reached.verdict);
    try std.testing.expectEqual(@as(?f64, 0), reached.pace);
    try std.testing.expectEqual(@as(f64, 0), reached.will_expire);
    try std.testing.expectEqualStrings("plan", reached.plan.?.phase);
    const fractional = (try measureWithPlan(std.testing.allocator, rows, specs[0], start + 2 * 86400, 24, 60, 0, .{ .days = 4.5, .target = 90.5 })).sampled;
    try std.testing.expect(!std.mem.eql(u8, "spent", fractional.verdict));
    try std.testing.expect(fractional.pace.? > 0);
    const stale = (try measureWithPlan(std.testing.allocator, rows, specs[0], start + 8 * 86400, 24, 60, 0, plan)).sampled;
    try std.testing.expect(stale.plan == null);
    try std.testing.expect(stale.plan_config != null);
    try std.testing.expectEqualStrings("ok", stale.verdict);
}
test "verdict boundaries" {
    try std.testing.expectEqualStrings("spent", verdictFor(0, null, 60));
    try std.testing.expectEqualStrings("will_expire", verdictFor(1, null, 60));
    try std.testing.expectEqualStrings("will_expire", verdictFor(1, 100.1, 60));
    try std.testing.expectEqualStrings("tight", verdictFor(1, 100, 60));
    try std.testing.expectEqualStrings("ok", verdictFor(1, 60, 60));
}
test "brief pace rounds half to even after one decimal" {
    const even = try paceText(std.testing.allocator, 20.5);
    defer std.testing.allocator.free(even);
    const odd = try paceText(std.testing.allocator, 21.5);
    defer std.testing.allocator.free(odd);
    try std.testing.expectEqualStrings("20%", even);
    try std.testing.expectEqualStrings("22%", odd);
    try std.testing.expectEqualStrings("inf", try paceText(std.testing.allocator, null));
}
test "parseLine keeps the zai windows in their own fields" {
    const rows = try parseLog(std.testing.allocator, "1000\tzai-5h=25@9000\tzai-7d=40@60000\n");
    defer std.testing.allocator.free(rows);
    try std.testing.expectEqual(@as(i64, 25), rows[0].fields[zai_5h_idx].?.pct);
    try std.testing.expectEqual(@as(i64, 9000), rows[0].fields[zai_5h_idx].?.reset);
    try std.testing.expectEqual(@as(i64, 40), rows[0].fields[zai_7d_idx].?.pct);
}

test "parseLine keeps a window the log gave no reset for" {
    // The collector writes `name=pct` while Z AI's window sits idle (no
    // `nextResetTime`); the reading must survive as 0%-past-any-reset rather
    // than vanishing, which is what printed `5h ?`.
    const rows = try parseLog(std.testing.allocator, "1000\tzai-5h=0\tzai-7d=40@60000\n");
    defer std.testing.allocator.free(rows);
    try std.testing.expectEqual(@as(i64, 0), rows[0].fields[zai_5h_idx].?.pct);
    try std.testing.expectEqual(@as(i64, quota.absent), rows[0].fields[zai_5h_idx].?.reset);
    try std.testing.expectEqual(@as(i64, 40), rows[0].fields[zai_7d_idx].?.pct);
    // A truncated `@` half is still junk, not a resetless reading.
    const junk = parseLine("1000\tzai-5h=0@\tzai-7d=40@60000").?;
    try std.testing.expect(junk.fields[zai_5h_idx] == null);
}

test "parseLine rejects a resetless field for claude, codex and agy names" {
    // The optional reset exists for Z AI's idle windows only; every other
    // source's `name=pct` is malformed again, as before the zai windows (and
    // 3394044) had a reason to loosen it.
    const row = parseLine("1000\t5h=10@9000\t7d=40\tgemini-5h=30\tgemini-weekly=30").?;
    try std.testing.expectEqual(@as(i64, 10), row.fields[0].?.pct);
    for ([_]?Point{ row.fields[1], row.fields[2], row.fields[3] }) |f| {
        try std.testing.expect(f == null);
    }
    // The zai names keep a resetless reading while the valid zai field of the
    // review's line survives the restriction.
    const zai = parseLine("1000\tzai-5h=0\tzai-7d=40@60000").?;
    try std.testing.expectEqual(@as(i64, quota.absent), zai.fields[zai_5h_idx].?.reset);
    const mixed = parseLine("1000\tzai-5h=0@\tzai-7d=40@60000").?;
    try std.testing.expect(mixed.fields[zai_5h_idx] == null);
    try std.testing.expectEqual(@as(i64, 40), mixed.fields[zai_7d_idx].?.pct);
}

test "a resetless claude row never overrides the last full one" {
    // A reading the parse rejected must not become `latest` either: the newest
    // row's `7d=40` with no reset would read 0% against a fabricated week
    // boundary, so the last full row stands.
    const rows = try parseLog(std.testing.allocator, "1000\t5h=10@9000\t7d=20@60000\n1010\t5h=12@9000\t7d=40\n");
    defer std.testing.allocator.free(rows);
    const b = (try measure(std.testing.allocator, rows, specs[0], 1500, 24, 60, 0)).sampled;
    try std.testing.expectEqual(@as(i64, 20), b.weekly.used);
    try std.testing.expectEqual(@as(?i64, 60000), b.weekly.resets_at);
    try std.testing.expectEqual(@as(i64, 10), b.five_hour.?.used);
    try std.testing.expectEqual(@as(i64, 500), b.sample_age_s);
}

test "a newest row without a 5h reading still reports its weekly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The older 10% weekly must not come back just because the newest row
    // has no 5h field, and the older 5h is not revived beside it.
    const rows = try parseLog(a, "1000\t5h=60@1100\t7d=10@9000\n1200\t7d=20@9000\n");
    const b = (try measure(a, rows, specs[0], 1200, 24, 60, 0)).sampled;
    try std.testing.expectEqual(@as(i64, 20), b.weekly.used);
    try std.testing.expectEqual(@as(i64, 0), b.sample_age_s);
    try std.testing.expect(b.five_hour == null);
    try std.testing.expectEqual(@as(f64, 0), b.blocks.current);
    const text = try sampledText(a, false, 1200, 0, b);
    try std.testing.expect(std.mem.indexOf(u8, text, "  5h      ....................    -  no reading in the latest sample\n") != null);
    try std.testing.expect(std.mem.startsWith(u8, try briefSampled(a, b), "claude/claude 5h=- wk=20% "));
    try std.testing.expect(std.mem.indexOf(u8, try sampledJson(a, b), "\"five_hour\":null") != null);

    // A log of weekly-only rows is sampled, not reported as never sampled.
    const only = try parseLog(a, "1200\t7d=20@9000\n");
    const ob = (try measure(a, only, specs[0], 1200, 24, 60, 0)).sampled;
    try std.testing.expectEqual(@as(i64, 20), ob.weekly.used);
    try std.testing.expect(ob.five_hour == null);
}

test "readLogTail never shows a 5h reading reconciliation carried forward" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    // The 5h window is still running at 1200, so reconciliation carries 60%
    // into the newest row; that row never stated it.
    try tmp.dir.writeFile(io, .{ .sub_path = "quota-claude.log", .data = "1000\t5h=60@2000\t7d=10@9000\n1200\t7d=20@9000\n" });
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path[0..try tmp.dir.realPath(io, &path)];
    const rows = try readLogTail(a, io, dir, "claude", 4096);
    const b = (try measure(a, rows, specs[0], 1200, 24, 60, 0)).sampled;
    try std.testing.expectEqual(@as(i64, 20), b.weekly.used);
    try std.testing.expect(b.five_hour == null);
    try std.testing.expectEqual(@as(f64, 0), b.blocks.current);
    try std.testing.expect(std.mem.startsWith(u8, try briefSampled(a, b), "claude/claude 5h=- wk=20% "));
    try std.testing.expect(std.mem.indexOf(u8, try sampledText(a, false, 1200, 0, b), "   -  no reading in the latest sample\n") != null);

    // A newest row that states only its 5h does not anchor the bucket on a
    // carried weekly: the last row that stated its weekly stands, with its
    // own 5h and its own age.
    try tmp.dir.writeFile(io, .{ .sub_path = "quota-claude.log", .data = "1000\t5h=60@2000\t7d=10@9000\n1200\t5h=70@2000\n" });
    const stated = (try measure(a, try readLogTail(a, io, dir, "claude", 4096), specs[0], 1200, 24, 60, 0)).sampled;
    try std.testing.expectEqual(@as(i64, 60), stated.five_hour.?.used);
    try std.testing.expectEqual(@as(i64, 10), stated.weekly.used);
    try std.testing.expectEqual(@as(i64, 200), stated.sample_age_s);
}

test "a row that stated no weekly never anchors the bucket on a carried one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path[0..try tmp.dir.realPath(io, &path)];
    // Another bucket's row, or a row whose fields were all rejected, parses
    // with nothing present; reconciliation still carries both windows onto it.
    const tails = [_][]const u8{ "2500\tfast.5h=5@5000\n", "2500\t5h=bad\t7d=bad\n" };
    for ([_][]const u8{ "codex", "agy" }, [_]usize{ 1, 2 }) |tool, si| {
        for (tails) |tail| {
            const head = if (std.mem.eql(u8, tool, "agy")) "1000\tgemini-5h=60@5000\tgemini-weekly=10@600000\n" else "1000\t5h=60@5000\t7d=10@600000\n";
            const name = try std.fmt.allocPrint(a, "quota-{s}.log", .{tool});
            try tmp.dir.writeFile(io, .{ .sub_path = name, .data = try std.mem.concat(a, u8, &.{ head, tail }) });
            const rows = try readLogTail(a, io, dir, tool, 4096);
            try std.testing.expectEqual(@as(usize, 2), rows.len);
            const b = (try measure(a, rows, specs[si], 2500, 24, 60, 0)).sampled;
            try std.testing.expectEqual(@as(i64, 1500), b.sample_age_s);
            try std.testing.expectEqual(@as(i64, 60), b.five_hour.?.used);
            try std.testing.expectEqual(@as(i64, 10), b.weekly.used);
            try std.testing.expectEqual(@as(f64, 0.4), b.blocks.current);
            const brief = try briefSampled(a, b);
            try std.testing.expect(std.mem.indexOf(u8, brief, " 5h=60% wk=10% ") != null);
            const text = try sampledText(a, false, 2500, 0, b);
            try std.testing.expect(std.mem.indexOf(u8, text, "sampled 25 min ago") != null);
            try std.testing.expect(std.mem.indexOf(u8, text, "no reading in the latest sample") == null);
        }
    }
}

test "a resetless weekly never carries an older weekly onto its row" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    // The newest row's 7d=40 has no reset and is rejected; reconciliation
    // carries the ~13.6h-old 7d=20 onto it. That weekly keeps its own age.
    try tmp.dir.writeFile(io, .{ .sub_path = "quota-claude.log", .data = "1000\t5h=10@9000\t7d=20@600000\n50000\t5h=12@55000\t7d=40\n" });
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path[0..try tmp.dir.realPath(io, &path)];
    const rows = try readLogTail(a, io, dir, "claude", 4096);
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    const b = (try measure(a, rows, specs[0], 50000, 24, 60, 0)).sampled;
    try std.testing.expectEqual(@as(i64, 20), b.weekly.used);
    try std.testing.expectEqual(@as(i64, 49000), b.sample_age_s);
    // The anchoring row's 5h window ended at 9000: it reads as reset, not as
    // the newer row's 12%.
    try std.testing.expect(b.five_hour.?.stale);
    try std.testing.expectEqual(@as(i64, 0), b.five_hour.?.used);
    try std.testing.expect(std.mem.startsWith(u8, try briefSampled(a, b), "claude/claude 5h=0% wk=20% "));
    try std.testing.expect(std.mem.indexOf(u8, try sampledText(a, false, 50000, 0, b), "sampled 816 min ago") != null);
}

test "zaiSpec weaves the plan level into id, name and the ratio default" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lite = try zaiSpec(a, "lite", true);
    try std.testing.expectEqualStrings("zai/lite", lite.id);
    try std.testing.expectEqualStrings("Z AI lite", lite.name);
    try std.testing.expectEqualStrings("zai", lite.tool);
    try std.testing.expectApproxEqAbs(@as(f64, 0.2), lite.fallback, 1e-9); // 2000/10000
    try std.testing.expectEqualStrings("lite", lite.zai.?.level);
    try std.testing.expect(lite.zai.?.peak);
    const bare = try zaiSpec(a, "", false);
    try std.testing.expectEqualStrings("zai", bare.id);
    try std.testing.expectEqualStrings("Z AI", bare.name);
}

test "a zai bucket renders through the same code as claude's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const now: i64 = 1790000000;
    const rows_c = try parseLog(a, "1790000000\t5h=20@1790007200\t7d=40@1790259200\n");
    const rows_z = try parseLog(a, "1790000000\tzai-5h=20@1790007200\tzai-7d=40@1790259200\n");
    // Same inputs, so the only difference may come from the spec's zai extras.
    var cs = (try measureWithPlan(a, rows_c, specs[0], now, 24, 60, 0, null)).sampled;
    const zspec = Spec{ .tool = "zai", .short = zai_5h_idx, .weekly = zai_7d_idx, .id = "zai/lite", .name = "Z AI lite", .fallback = specs[0].fallback, .zai = .{ .level = "lite", .peak = false } };
    const zs = (try measureWithPlan(a, rows_z, zspec, now, 24, 60, 0, null)).sampled;
    cs.id = zs.id;
    cs.name = zs.name;
    cs.level = "lite";
    cs.peak = false;
    try std.testing.expectEqualStrings(try sampledText(a, false, now, 0, cs), try sampledText(a, false, now, 0, zs));
    try std.testing.expectEqualStrings(try briefSampled(a, cs), try briefSampled(a, zs));
    try std.testing.expectEqualStrings(try sampledJson(a, cs), try sampledJson(a, zs));
    // Non-zai buckets never grow the extra fields.
    const plain = (try measureWithPlan(a, rows_c, specs[0], now, 24, 60, 0, null)).sampled;
    try std.testing.expect(plain.level == null and plain.peak == null);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, try sampledJson(a, plain), "\"level\""));
}

test "the zai table block carries the standard lines and the peak mark" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const now: i64 = 1790000000;
    const rows = try parseLog(a, "1790000000\tzai-5h=20@1790007200\tzai-7d=40@1790259200\n");
    const zs = (try measureWithPlan(a, rows, try zaiSpec(a, "lite", false), now, 24, 60, 0, null)).sampled;
    try std.testing.expectEqualStrings("zai/lite", zs.id);
    try std.testing.expectEqualStrings("Z AI lite", zs.name);
    try std.testing.expectEqualStrings("lite", zs.level.?);
    try std.testing.expect(!zs.peak.?);
    try std.testing.expectEqualStrings("default", zs.ratio.source);
    try std.testing.expectEqualStrings(
        \\Z AI lite  sampled 0 min ago (off-peak)
        \\  5h      ####................  20%  resets Mon 16:13 (in 2h00m)
        \\  weekly  ########............  40%  resets Thu 14:13 (in 3d00h)
        \\  blocks  14.8 left (current 0.8 + 14.0 of 14 full)   ratio 0.200 weekly per 5h point (default, too little history); a full window = 20.0% weekly
        \\  pace    20% of every remaining window to spend the 60% left (max spendable 296%)  on track to use it all
        \\  schedule  wk - 5h -   40% used vs 57% on an even burn (-17); behind  (wall clock, too little history)
    , std.mem.trim(u8, try sampledText(a, false, now, 0, zs), "\n"));
    const peak = (try measureWithPlan(a, rows, try zaiSpec(a, "lite", true), now, 24, 60, 0, null)).sampled;
    try std.testing.expect(std.mem.indexOf(u8, try sampledText(a, false, now, 0, peak), "sampled 0 min ago (peak)\n") != null);
}

test "the zai brief line matches the codex/claude shape" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const now: i64 = 1790000000;
    const rows = try parseLog(a, "1790000000\tzai-5h=20@1790007200\tzai-7d=40@1790259200\n");
    const zs = (try measureWithPlan(a, rows, try zaiSpec(a, "lite", false), now, 24, 60, 0, null)).sampled;
    try std.testing.expectEqualStrings("zai/lite 5h=20% wk=40% pace=20% ok sched=- 5hsched=- delta=-17\n", try briefSampled(a, zs));
}

test "the zai json bucket is one standard bucket with level and peak" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const now: i64 = 1790000000;
    const rows = try parseLog(a, "1790000000\tzai-5h=20@1790007200\tzai-7d=40@1790259200\n");
    const zs = (try measureWithPlan(a, rows, try zaiSpec(a, "lite", false), now, 24, 60, 0, null)).sampled;
    const json = try sampledJson(a, zs);
    // One bucket, standard fields first, the zai extras after.
    try std.testing.expect(std.mem.startsWith(u8, json, "{\"id\":\"zai/lite\",\"name\":\"Z AI lite\",\"sampled\":true,\"sample_age_s\":0,\"five_hour\":"));
    for ([_][]const u8{ "\"five_hour\":", "\"weekly\":", "\"blocks\":", "\"ratio\":", "\"pace\":", "\"max_spendable\":", "\"will_expire\":", "\"verdict\":", "\"schedule\":", "\"level\":\"lite\"", "\"peak\":false" }) |field| {
        try std.testing.expect(std.mem.indexOf(u8, json, field) != null);
    }
    // The round-1 shapes are gone.
    for ([_][]const u8{ "\"window\"", "zai-5h", "zai-7d", "zai/5h", "zai/7d" }) |gone| {
        try std.testing.expect(std.mem.indexOf(u8, json, gone) == null);
    }
}

test "an idle 5h window reads 0% with no reset, like a window reset since sample" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const now: i64 = 1790001800; // 30 min after the sample
    const rows = try parseLog(a, "1790000000\tzai-5h=0\tzai-7d=40@1790259200\n");
    const zs = (try measureWithPlan(a, rows, try zaiSpec(a, "lite", false), now, 24, 60, 0, null)).sampled;
    try std.testing.expectEqual(@as(i64, 0), zs.five_hour.?.used);
    try std.testing.expectEqual(@as(?i64, null), zs.five_hour.?.resets_at);
    try std.testing.expect(zs.five_hour.?.stale);
    try std.testing.expectEqual(@as(i64, 40), zs.weekly.used);
    const text = try sampledText(a, false, now, 0, zs);
    try std.testing.expect(std.mem.indexOf(u8, text, "  5h      ....................   0%  window reset since sample\n") != null);
    try std.testing.expectEqualStrings("zai/lite 5h=0% wk=40% pace=21% ok sched=- 5hsched=. delta=-17\n", try briefSampled(a, zs));
    const json = try sampledJson(a, zs);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"five_hour\":{\"used\":0,\"resets_at\":null,\"stale\":true}") != null);
}

test "an idle zai week renders no reset and stays out of the math" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const now: i64 = 1790001800; // 30 min after the sample
    const rows = try parseLog(a, "1790000000\tzai-5h=0\tzai-7d=0\n");
    const zs = (try measureWithPlan(a, rows, try zaiSpec(a, "lite", false), now, 24, 60, 0, null)).sampled;
    try std.testing.expectEqual(@as(i64, 0), zs.weekly.used);
    try std.testing.expectEqual(@as(?i64, null), zs.weekly.resets_at);
    try std.testing.expect(zs.weekly.stale);
    // No known week end, so no capacity past the current window and no pace,
    // deadline or schedule built on a fabricated boundary.
    try std.testing.expectEqual(@as(f64, 0), zs.blocks.usable);
    try std.testing.expectEqual(@as(i64, 0), zs.blocks.full);
    try std.testing.expect(zs.pace == null);
    try std.testing.expect(zs.schedule == null);
    const text = try sampledText(a, false, now, 0, zs);
    try std.testing.expect(std.mem.indexOf(u8, text, "resets") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "idle, no reset known") != null);
    const json = try sampledJson(a, zs);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"weekly\":{\"used\":0,\"resets_at\":null,\"stale\":true}") != null);
    // A plan cannot pace against a week with no end: it reports unavailable.
    const planned = (try measureWithPlan(a, rows, try zaiSpec(a, "lite", false), now, 24, 60, 0, .{ .days = 4.5, .target = 90 })).sampled;
    try std.testing.expect(planned.plan == null);
    try std.testing.expect(planned.plan_config != null);
}

test "learnRatio ignores rows with an absent reset" {
    // Rows 1-6 alone teach 0.2 over three windows. Rows 7-10 (one side
    // resetless each) would pool into fake resetKey(absent) windows with
    // 20-point short rises and shift both the ratio and the count if they
    // were bucketed.
    const rows = try parseLog(std.testing.allocator,
        "1 zai-5h=0@1200 zai-7d=0@900000\n" ++
            "2 zai-5h=20@1201 zai-7d=4@900001\n" ++
            "3 zai-5h=0@2400 zai-7d=4@900000\n" ++
            "4 zai-5h=20@2401 zai-7d=8@900001\n" ++
            "5 zai-5h=0@3600 zai-7d=8@900000\n" ++
            "6 zai-5h=20@3601 zai-7d=12@900001\n" ++
            "7 zai-5h=0 zai-7d=50@700000\n" ++
            "8 zai-5h=20 zai-7d=52@700001\n" ++
            "9 zai-5h=30@5500 zai-7d=10\n" ++
            "10 zai-5h=50@5501 zai-7d=14\n");
    defer std.testing.allocator.free(rows);
    const ratio = try learnRatio(std.testing.allocator, rows, zai_5h_idx, zai_7d_idx);
    try std.testing.expectEqual(@as(usize, 3), ratio.windows);
    try std.testing.expectApproxEqAbs(@as(f64, 0.2), ratio.value.?, 0.00001);
}

test "auto drops a never-sampled bucket; an explicit list keeps it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const none: Bucket = .{ .unsampled = .{ .id = "codex/codex", .name = "Codex" } };
    var auto_list: std.ArrayList(Bucket) = .empty;
    try appendShown(a, &auto_list, .{}, none);
    try std.testing.expectEqual(@as(usize, 0), auto_list.items.len);
    var listed: std.ArrayList(Bucket) = .empty;
    try appendShown(a, &listed, try sources_mod.parse(a, "codex"), none);
    try std.testing.expectEqual(@as(usize, 1), listed.items.len);
}
