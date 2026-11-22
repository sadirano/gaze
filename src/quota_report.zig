//! Read-only quota pace report. Kept separate from the status-line render path.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const cache = @import("cache.zig");
const agy_quota = @import("agy_quota.zig");
const pace_mod = @import("pace.zig");
const quota = @import("quota.zig");

pub const usage =
    \\gaze quota - every agent's 5h and weekly quota, and whether the weekly will get used.
    \\
    \\Reads samples from quota-<tool>.log in GAZE_QUOTA_DIR (or the local gaze state directory).
    \\Automatically refreshes Agy via a hidden session when quota-agy.log is older than 5 minutes.
    \\  gaze quota                 colored table
    \\  gaze quota --no-color      plain table (also with NO_COLOR or piped output)
    \\  gaze quota --brief         one line per bucket, for agents
    \\  gaze quota --json          full report as JSON
    \\  gaze quota --refresh       refresh Agy quota before reporting
    \\  gaze quota --no-refresh    skip automatic Agy refresh (read logs only)
    \\  gaze quota --hours 16      active hours per day (default 24 or QUOTA_ACTIVE_HOURS)
    \\QUOTA_PLAN_<TOOL>=<days>d:<pct>  reach pct% of the weekly by day N, then pace the rest to the reset (e.g. QUOTA_PLAN_CODEX=4.5d:90)
    \\  -h, --help, --agent        this text
    \\
    \\GAZE_QUOTA_NOW overrides the Unix clock with integer seconds for testing.
    \\
;

const five_h: i64 = 5 * 3600;
const week: i64 = 7 * 86400;
const auto_refresh_age_s: i64 = 300;
const max_log: u64 = 64 * 1024 * 1024;
pub const names = [_][]const u8{ "5h", "7d", "gemini-5h", "gemini-weekly", "3p-5h", "3p-weekly", "gemini-argon-wtu-weekly" };
pub const Spec = struct { tool: []const u8, short: usize, weekly: usize, id: []const u8, name: []const u8, fallback: f64 };
pub const specs = [_]Spec{
    .{ .tool = "claude", .short = 0, .weekly = 1, .id = "claude/claude", .name = "Claude", .fallback = 0.125 },
    .{ .tool = "codex", .short = 0, .weekly = 1, .id = "codex/codex", .name = "Codex", .fallback = 0.15 },
    .{ .tool = "agy", .short = 2, .weekly = 3, .id = "agy/gemini", .name = "Agy gemini", .fallback = 0.17 },
    .{ .tool = "agy", .short = 4, .weekly = 5, .id = "agy/3p", .name = "Agy 3p", .fallback = 0.34 },
};
/// Allowances metered by the week alone. Without a 5h window there is no block
/// to count or ratio to learn, so the report gives level, reset and the even burn.
pub const WeeklySpec = struct { tool: []const u8, weekly: usize, id: []const u8, name: []const u8 };
pub const weekly_specs = [_]WeeklySpec{
    .{ .tool = "agy", .weekly = 6, .id = "agy/argon", .name = "Agy argon" },
};
const bucket_count = specs.len + weekly_specs.len;
const Point = quota.Reading;
pub const Row = struct { ts: i64, fields: [names.len]?Point = @splat(null) };
pub const Rows = []const Row;
const WindowKey = struct { short: i64, weekly: i64 };
const Window = struct { first_short: i64, max_short: i64, first_week: i64, last_week: i64 };
const Ratio = struct { value: ?f64, windows: usize };

const WindowJson = struct { used: i64, resets_at: ?i64, stale: bool };
const WeeklyJson = struct { used: i64, resets_at: i64, stale: bool };
const BlocksJson = struct { usable: f64, current: f64, after_current: f64, full: i64 };
const RatioJson = struct { value: f64, source: []const u8, windows: usize };
const PlanJson = struct { days: f64, target: f64, deadline: i64, phase: []const u8 };
const Sampled = struct {
    id: []const u8,
    name: []const u8,
    sampled: bool = true,
    sample_age_s: i64,
    five_hour: WindowJson,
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
const WeeklyOnly = struct {
    id: []const u8,
    name: []const u8,
    sampled: bool = true,
    sample_age_s: i64,
    weekly: WeeklyJson,
    /// Where an even burn over the profile's active hours would be by now.
    /// Null once the logged week has reset.
    expected: ?f64,
    profile_days: u32,
};
const Unsampled = struct { id: []const u8, name: []const u8, sampled: bool = false, plan_config: ?pace_mod.Plan = null };
const Bucket = union(enum) { sampled: Sampled, weekly_only: WeeklyOnly, unsampled: Unsampled };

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
        const eq = std.mem.indexOfScalar(u8, field, '=') orelse continue;
        const at_rel = std.mem.indexOfScalar(u8, field[eq + 1 ..], '@') orelse continue;
        const at = eq + 1 + at_rel;
        const pct_raw = field[eq + 1 .. at];
        const reset_raw = field[at + 1 ..];
        if (!digits(pct_raw) or !digits(reset_raw)) continue;
        const pct = std.fmt.parseInt(i64, pct_raw, 10) catch continue;
        if (pct < 0 or pct > 100) continue;
        const reset = std.fmt.parseInt(i64, reset_raw, 10) catch continue;
        for (names, 0..) |name, i| {
            if (std.mem.eql(u8, field[0..eq], name)) row.fields[i] = .{ .pct = pct, .reset = reset };
        }
    }
    return row;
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
        quota.reconcileFields(&previous, &row.fields, row.ts);
        previous = row.fields;
    }
    return rows;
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
    const sl = row.fields[spec.short].?;
    const short: pace_mod.Level = .{ .used = sl.pct, .reset = sl.reset };
    const r = pace_mod.weekly(in, offset, .{ .used = wl.pct, .reset = wl.reset }, short, now) orelse return null;
    return .{
        .weekly_glyph = r.glyph.text(),
        .five_hour_glyph = if (pace_mod.fiveHour(short, now)) |g| g.text() else null,
        .expected = rounded(r.expected, 10),
        .delta = rounded(r.delta, 10),
        .blocks = rounded(r.blocks, 100),
        .profile_days = in.profile.days,
    };
}

fn measure(a: Allocator, rows: Rows, spec: Spec, now: i64, hours: f64, tight: f64, offset: i64) !Bucket {
    return measureWithPlan(a, rows, spec, now, hours, tight, offset, null);
}

fn measureWithPlan(a: Allocator, rows: Rows, spec: Spec, now: i64, hours: f64, tight: f64, offset: i64, configured: ?pace_mod.Plan) !Bucket {
    var latest: ?Row = null;
    var i = rows.len;
    while (i > 0) {
        i -= 1;
        if (rows[i].fields[spec.short] != null and rows[i].fields[spec.weekly] != null) {
            latest = rows[i];
            break;
        }
    }
    const row = latest orelse return .{ .unsampled = .{ .id = spec.id, .name = spec.name, .plan_config = configured } };
    const s = row.fields[spec.short].?;
    const w = row.fields[spec.weekly].?;
    const s_stale = s.reset <= now;
    const w_stale = w.reset <= now;
    const s_pct: i64 = if (s_stale) 0 else s.pct;
    const w_pct: i64 = if (w_stale) 0 else w.pct;
    // The tiny positive bias reproduces Python's ceil((now-reset)/week + 1e-9).
    const w_reset = if (w_stale) w.reset + week * @as(i64, @intFromFloat(@ceil(@as(f64, @floatFromInt(now - w.reset)) / @as(f64, @floatFromInt(week)) + 1e-9))) else w.reset;
    const learned_ratio = try learnRatio(a, rows, spec.short, spec.weekly);
    const learned = learned_ratio.value != null and learned_ratio.windows >= 3;
    const ratio = if (learned) learned_ratio.value.? else spec.fallback;
    const cur_end = if (s_stale) now else s.reset;
    const cur_cap: f64 = if (s_stale) 0 else @as(f64, @floatFromInt(100 - s_pct)) / 100;
    var active_plan: ?PlanJson = null;
    var endpoint = w_reset;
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
        .five_hour = .{ .used = s_pct, .resets_at = if (s_stale) null else s.reset, .stale = s_stale },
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
    } };
}

fn measureWeekly(rows: Rows, spec: WeeklySpec, now: i64, offset: i64) Bucket {
    var i = rows.len;
    const row, const w = while (i > 0) {
        i -= 1;
        if (rows[i].fields[spec.weekly]) |w| break .{ rows[i], w };
    } else return .{ .unsampled = .{ .id = spec.id, .name = spec.name } };
    const stale = w.reset <= now;
    const reset = if (stale) w.reset + week * @as(i64, @intFromFloat(@ceil(@as(f64, @floatFromInt(now - w.reset)) / @as(f64, @floatFromInt(week)) + 1e-9))) else w.reset;
    const profile = if (@import("builtin").os.tag == .windows) pace_mod.learnProfile(rows, now, offset) else pace_mod.Profile.wall;
    const total = profile.active(offset, reset - week, reset);
    const expected: ?f64 = if (stale or w.reset > now + week or !(total > 0)) null else rounded(100 * profile.active(offset, reset - week, now) / total, 10);
    return .{ .weekly_only = .{
        .id = spec.id,
        .name = spec.name,
        .sample_age_s = now - row.ts,
        .weekly = .{ .used = if (stale) 0 else w.pct, .resets_at = reset, .stale = stale },
        .expected = expected,
        .profile_days = profile.days,
    } };
}

fn outputJson(a: Allocator, io: Io, now: i64, hours: f64, buckets: [bucket_count]Bucket) !void {
    const out = Io.File.stdout();
    const head = try std.fmt.allocPrint(a, "{{\n  \"now\": {d},\n  \"active_hours\": {d},\n  \"buckets\": [\n", .{ now, hours });
    try out.writeStreamingAll(io, head);
    for (buckets, 0..) |bucket, i| {
        const data = switch (bucket) {
            .sampled => |s| blk: {
                const base = try std.json.Stringify.valueAlloc(a, .{ .id = s.id, .name = s.name, .sampled = s.sampled, .sample_age_s = s.sample_age_s, .five_hour = s.five_hour, .weekly = s.weekly, .blocks = s.blocks, .ratio = s.ratio, .pace = s.pace, .max_spendable = s.max_spendable, .will_expire = s.will_expire, .verdict = s.verdict, .schedule = s.schedule }, .{});
                if (s.plan_config == null) break :blk base;
                const plan = try std.json.Stringify.valueAlloc(a, s.plan, .{});
                break :blk try std.fmt.allocPrint(a, "{s},\"plan\":{s}}}", .{ base[0 .. base.len - 1], plan });
            },
            .weekly_only => |o| try std.json.Stringify.valueAlloc(a, o, .{}),
            .unsampled => |u| blk: {
                const base = try std.json.Stringify.valueAlloc(a, .{ .id = u.id, .name = u.name, .sampled = u.sampled }, .{});
                if (u.plan_config == null) break :blk base;
                break :blk try std.fmt.allocPrint(a, "{s},\"plan\":null}}", .{base[0 .. base.len - 1]});
            },
        };
        try out.writeStreamingAll(io, "    ");
        try out.writeStreamingAll(io, data);
        try out.writeStreamingAll(io, if (i + 1 == buckets.len) "\n" else ",\n");
    }
    try out.writeStreamingAll(io, "  ]\n}\n");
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

fn outputBrief(a: Allocator, io: Io, buckets: [bucket_count]Bucket) !void {
    for (buckets) |bucket| {
        const line = switch (bucket) {
            .unsampled => |u| try std.fmt.allocPrint(a, "{s} no-samples{s}\n", .{ u.id, if (u.plan_config != null) " plan=unavailable" else "" }),
            .weekly_only => |o| if (o.expected) |e|
                try std.fmt.allocPrint(a, "{s} wk={d}% even={d:.0}% delta={d:.0}\n", .{ o.id, o.weekly.used, e, @as(f64, @floatFromInt(o.weekly.used)) - e })
            else
                try std.fmt.allocPrint(a, "{s} wk={d}%\n", .{ o.id, o.weekly.used }),
            .sampled => |s| blk: {
                const suffix = if (s.plan_config) |plan| if (s.plan) |p|
                    try std.fmt.allocPrint(a, " plan={d}%@{d}d:{s}", .{ plan.target, plan.days, p.phase })
                else
                    " plan=unavailable" else "";
                if (s.schedule) |sc| break :blk try std.fmt.allocPrint(a, "{s} 5h={d}% wk={d}% pace={s} {s} sched={s} 5hsched={s} delta={d:.0}{s}\n", .{ s.id, s.five_hour.used, s.weekly.used, try paceText(a, s.pace), s.verdict, sc.weekly_glyph, sc.five_hour_glyph orelse ".", sc.delta, suffix });
                break :blk try std.fmt.allocPrint(a, "{s} 5h={d}% wk={d}% pace={s} {s}{s}\n", .{ s.id, s.five_hour.used, s.weekly.used, try paceText(a, s.pace), s.verdict, suffix });
            },
        };
        try Io.File.stdout().writeStreamingAll(io, line);
    }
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
fn fmtAt(a: Allocator, ts: i64, offset: i64) ![]const u8 {
    const t = ts + offset;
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
fn weeklyOnlyText(a: Allocator, color: bool, now: i64, offset: i64, o: WeeklyOnly) ![]const u8 {
    const age = try std.fmt.allocPrint(a, "sampled {d} min ago", .{@divFloor(o.sample_age_s, 60)});
    const sched = if (o.expected) |e| blk: {
        const delta = @as(f64, @floatFromInt(o.weekly.used)) - e;
        const basis = if (o.profile_days > 0) try std.fmt.allocPrint(a, "active hours learned from {d} days", .{o.profile_days}) else "wall clock, too little history";
        break :blk try std.fmt.allocPrint(a, "  schedule  {d}% used vs {d:.0}% on an even burn ({s}{d:.0})  ({s})\n", .{ o.weekly.used, e, if (delta >= 0) "+" else "", delta, basis });
    } else "  schedule  weekly reset since sample\n";
    return std.fmt.allocPrint(a, "\n{s}  {s}\n  5h      none, metered by the week only\n  weekly  {s} {d: >3}%  resets {s} (in {s})\n{s}", .{
        try colorize(a, color, "1", o.name),
        try colorize(a, color, "2", age),
        try colorize(a, color, "36", try bar(a, o.weekly.used)),
        @as(u64, @intCast(@max(0, o.weekly.used))),
        try fmtAt(a, o.weekly.resets_at, offset),
        try fmtLeft(a, o.weekly.resets_at - now),
        sched,
    });
}
fn outputTable(a: Allocator, io: Io, now: i64, hours: f64, buckets: [bucket_count]Bucket, color: bool) !void {
    const offset = localOffset();
    const header = try std.fmt.allocPrint(a, "quota  {s}  active {d}h/day", .{ try fmtAt(a, now, offset), hours });
    try Io.File.stdout().writeStreamingAll(io, try std.fmt.allocPrint(a, "{s}\n", .{try colorize(a, color, "1", header)}));
    for (buckets) |bucket| {
        switch (bucket) {
            .unsampled => |u| {
                try Io.File.stdout().writeStreamingAll(io, try std.fmt.allocPrint(a, "\n{s}  {s}\n", .{ try colorize(a, color, "1", u.name), try colorize(a, color, "2", "no samples") }));
                if (u.plan_config != null) try Io.File.stdout().writeStreamingAll(io, "  plan    unavailable (no sample in this week)\n");
            },
            .weekly_only => |o| try Io.File.stdout().writeStreamingAll(io, try weeklyOnlyText(a, color, now, offset, o)),
            .sampled => |s| {
                const age = @divFloor(s.sample_age_s, 60);
                const when = if (s.five_hour.stale) "window reset since sample" else try std.fmt.allocPrint(a, "resets {s} (in {s})", .{ try fmtAt(a, s.five_hour.resets_at.?, offset), try fmtLeft(a, s.five_hour.resets_at.? - now) });
                const s_color: []const u8 = if (s.five_hour.used >= 90) "31" else if (s.five_hour.used >= 60) "33" else "32";
                const src = if (std.mem.eql(u8, s.ratio.source, "learned")) try std.fmt.allocPrint(a, "learned from {d} windows", .{s.ratio.windows}) else "default, too little history";
                const remaining = if (s.plan) |p| if (std.mem.eql(u8, p.phase, "plan"))
                    try std.fmt.allocPrint(a, "{d}", .{@max(0, p.target - @as(f64, @floatFromInt(s.weekly.used)))})
                else
                    try std.fmt.allocPrint(a, "{d}", .{100 - s.weekly.used}) else try std.fmt.allocPrint(a, "{d}", .{100 - s.weekly.used});
                const in_plan = if (s.plan) |p| std.mem.eql(u8, p.phase, "plan") else false;
                const verdict = if (std.mem.eql(u8, s.verdict, "target_met")) "plan target met" else if (std.mem.eql(u8, s.verdict, "spent")) "weekly used up" else if (std.mem.eql(u8, s.verdict, "will_expire")) try std.fmt.allocPrint(a, "{d}% {s} even running every usable window flat out", .{ @as(i64, @intFromFloat(halfEven(s.will_expire))), if (in_plan) "short of the plan target at the deadline" else "of weekly WILL expire" }) else if (std.mem.eql(u8, s.verdict, "tight")) (if (in_plan) "tight: needs most windows run hard to reach the plan target" else "tight: needs most windows run hard to use it all") else if (in_plan) "on track to reach the plan target" else "on track to use it all";
                const v_color: []const u8 = if (std.mem.eql(u8, s.verdict, "will_expire")) "31" else if (std.mem.eql(u8, s.verdict, "tight")) "33" else "32";
                const head = try std.fmt.allocPrint(a, "\n{s}  {s}\n  5h      {s} {d: >3}%  {s}\n  weekly  {s} {d: >3}%  resets {s} (in {s})\n", .{ try colorize(a, color, "1", s.name), try colorize(a, color, "2", try std.fmt.allocPrint(a, "sampled {d} min ago", .{age})), try colorize(a, color, s_color, try bar(a, s.five_hour.used)), @as(u64, @intCast(@max(0, s.five_hour.used))), when, try colorize(a, color, "36", try bar(a, s.weekly.used)), @as(u64, @intCast(@max(0, s.weekly.used))), try fmtAt(a, s.weekly.resets_at, offset), try fmtLeft(a, s.weekly.resets_at - now) });
                const tail = try std.fmt.allocPrint(a, "  blocks  {d:.1} left (current {d:.1} + {d:.1} of {d} full)   ratio {d:.3} weekly per 5h point ({s}); a full window = {d:.1}% weekly\n  pace    {s} of every remaining window to spend the {s}% left (max spendable {d}%)  {s}\n", .{ s.blocks.usable, s.blocks.current, s.blocks.after_current, s.blocks.full, s.ratio.value, src, 100 * s.ratio.value, try colorize(a, color, v_color, try paceText(a, s.pace)), remaining, @as(i64, @intFromFloat(halfEven(@min(s.max_spendable, 999)))), try colorize(a, color, v_color, verdict) });
                try Io.File.stdout().writeStreamingAll(io, head);
                if (s.plan_config) |plan| {
                    const plan_line = if (s.plan) |p| if (std.mem.eql(u8, p.phase, "plan"))
                        try std.fmt.allocPrint(a, "  plan    {d}% by {s} ({d}d)\n", .{ plan.target, try fmtAt(a, p.deadline, offset), plan.days })
                    else
                        try std.fmt.allocPrint(a, "  plan    {d}% by {s} passed; pacing the rest to the reset\n", .{ plan.target, try fmtAt(a, p.deadline, offset) }) else "  plan    unavailable (no sample in this week)\n";
                    try Io.File.stdout().writeStreamingAll(io, plan_line);
                }
                try Io.File.stdout().writeStreamingAll(io, tail);
                try Io.File.stdout().writeStreamingAll(io, try scheduleText(a, color, s));
            },
        }
    }
}

pub fn run(init: std.process.Init, args: []const []const u8) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const env = init.environ_map;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "--agent")) {
            try Io.File.stdout().writeStreamingAll(io, usage);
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
        try Io.File.stderr().writeStreamingAll(io, msg);
        std.process.exit(2);
    }
    const now_override = env.get("GAZE_QUOTA_NOW");
    var now = if (now_override) |raw| std.fmt.parseInt(i64, raw, 10) catch cache.nowSeconds(io) else cache.nowSeconds(io);
    const offset = localOffset();
    const base = try quota.stateDir(a, env);
    const force_refresh = contains(args, "--refresh");
    const no_refresh = contains(args, "--no-refresh");
    if (!no_refresh and (force_refresh or now_override == null)) {
        const agy_path = try std.fs.path.join(a, &.{ base, "quota-agy.log" });
        const last_ts = quota.lastLogTime(io, agy_path);
        const stale = last_ts == null or (now - last_ts.?) >= auto_refresh_age_s;
        if (force_refresh or stale) {
            agy_quota.refresh(a, io, env, .{ .directory = base }) catch |err| {
                var err_buf: [256]u8 = undefined;
                const msg = std.fmt.bufPrint(&err_buf, "quota: agy refresh failed ({s}); using cached log\n", .{@errorName(err)}) catch "";
                Io.File.stderr().writeStreamingAll(io, msg) catch {};
            };
            if (now_override == null) now = cache.nowSeconds(io);
        }
    }
    const claude = try readLog(a, io, base, "claude");
    const codex = try readLog(a, io, base, "codex");
    const agy = try readLog(a, io, base, "agy");
    var buckets: [bucket_count]Bucket = undefined;
    for (specs, 0..) |spec, i| {
        const rows = if (i == 0) claude else if (i == 1) codex else agy;
        const key = try planKey(a, spec.tool);
        const raw = env.get(key);
        const plan = pace_mod.planFrom(raw);
        if (raw != null and plan == null) {
            try Io.File.stderr().writeStreamingAll(io, try std.fmt.allocPrint(a, "quota: {s} must look like 4.5d:90, got '{s}'\n", .{ key, raw.? }));
            std.process.exit(2);
        }
        buckets[i] = try measureWithPlan(a, rows, spec, now, hours, if (hours >= 24) 60 else 85, offset, plan);
    }
    for (weekly_specs, specs.len..) |spec, i| buckets[i] = measureWeekly(if (std.mem.eql(u8, spec.tool, "agy")) agy else &.{}, spec, now, offset);
    for (args) |arg| if (std.mem.eql(u8, arg, "--json")) {
        try outputJson(a, io, now, hours, buckets);
        return;
    };
    for (args) |arg| if (std.mem.eql(u8, arg, "--brief")) {
        try outputBrief(a, io, buckets);
        return;
    };
    const no_color = env.get("NO_COLOR") != null;
    const color = !no_color and !contains(args, "--no-color") and (Io.File.stdout().isTty(io) catch false);
    try outputTable(a, io, now, hours, buckets, color);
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
    try std.testing.expectEqual(@as(i64, 0), b.five_hour.used);
    try std.testing.expectEqual(@as(?i64, null), b.five_hour.resets_at);
    try std.testing.expectEqual(@as(i64, 0), b.weekly.used);
    try std.testing.expectEqual(@as(i64, 4 * 604800), b.weekly.resets_at);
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
test "a weekly-only allowance reports level, reset and the even burn" {
    const rows = try parseLog(std.testing.allocator, "1000 gemini-5h=8@9000 gemini-argon-wtu-weekly=40@604800\n2000 gemini-5h=9@9000\n");
    defer std.testing.allocator.free(rows);
    const o = measureWeekly(rows, weekly_specs[0], 302400, 0).weekly_only;
    try std.testing.expectEqual(@as(i64, 40), o.weekly.used);
    try std.testing.expectEqual(@as(i64, 604800), o.weekly.resets_at);
    try std.testing.expectEqual(@as(i64, 302400 - 1000), o.sample_age_s);
    try std.testing.expectApproxEqAbs(@as(f64, 50), o.expected.?, 0.05);
    const reset = measureWeekly(rows, weekly_specs[0], 604800 + 10, 0).weekly_only;
    try std.testing.expectEqual(@as(i64, 0), reset.weekly.used);
    try std.testing.expectEqual(@as(?f64, null), reset.expected);
    try std.testing.expect(measureWeekly(rows[1..], weekly_specs[0], 302400, 0) == .unsampled);
}
