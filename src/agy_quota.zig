//! Explicit Agy quota collection, never called by the status-line render path.
//! Agy owns authentication and quota fetching; this module asks it directly
//! (`agy usage --json`), which opens no session and no updater. An open Agy
//! session's status line writes the same log from its own payload.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const quota = @import("quota.zig");
const cache = @import("cache.zig");
const stdio = @import("stdio.zig");
const spawn = @import("child.zig").spawn;

const source = "agy";
const log_name = "quota-agy.log";
/// Log window names: the Gemini group's bucket ids, so a sample recorded here
/// and one from Agy's own status line land under the same names.
pub const win_5h = "gemini-5h";
pub const win_weekly = "gemini-weekly";
const gemini_group = "Gemini Models";

pub const usage =
    \\gaze agy-quota [options]
    \\  --timeout <seconds>  positive deadline (default 20)
    \\  --agy <path>         Agy executable (default agy)
    \\  --directory <path>   override GAZE_QUOTA_DIR
    \\  --input <file>       record a saved `agy usage --json` answer
    \\  -h, --help           this text
    \\
    \\Runs `agy usage --json` and writes the Gemini group's 5h and weekly
    \\windows to quota-agy.log through gaze's writer. No session is opened.
    \\The last good sample stays in place unless Agy returns SUCCESS with
    \\both Gemini buckets before the deadline.
    \\
;

pub const Options = struct {
    agy: []const u8 = "agy",
    directory: ?[]const u8 = null,
    input: ?[]const u8 = null,
    timeout_ms: i64 = 20_000,
    /// When set, an attempt younger than this many seconds (by the
    /// `quota-agy.attempt` stamp) stands down: a failed run records nothing, so
    /// without this a missing Agy would cost every report the full timeout.
    /// An explicit `--refresh` (and the CLI) pass null and always ask.
    min_attempt_age_s: ?i64 = null,
};

fn parseArgs(args: []const []const u8) !?Options {
    var opts: Options = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) return null;
        i += 1;
        if (i == args.len) return error.MissingArgument;
        const value = args[i];
        if (std.mem.eql(u8, arg, "--agy")) {
            if (value.len == 0) return error.InvalidArgument;
            opts.agy = value;
        } else if (std.mem.eql(u8, arg, "--directory")) {
            opts.directory = value;
        } else if (std.mem.eql(u8, arg, "--input")) {
            opts.input = value;
        } else if (std.mem.eql(u8, arg, "--timeout")) {
            const seconds = try std.fmt.parseFloat(f64, value);
            if (!std.math.isFinite(seconds) or seconds < 0.001 or seconds > 3600) return error.InvalidTimeout;
            opts.timeout_ms = @intFromFloat(seconds * 1000);
        } else return error.UnknownArgument;
    }
    return opts;
}

pub fn run(init: std.process.Init, args: []const []const u8) !void {
    const io = init.io;
    const opts = parseArgs(args) catch |err| {
        report(io, err);
        stdio.stderr().writeStreamingAll(io, usage) catch {};
        std.process.exit(2);
    } orelse {
        try stdio.write(io, usage);
        return;
    };
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    refresh(arena.allocator(), io, init.environ_map, opts) catch |err| {
        report(io, err);
        std.process.exit(1);
    };
}

fn report(io: Io, err: anyerror) void {
    var buf: [256]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "gaze agy quota: {s}; no new sample recorded\n", .{@errorName(err)}) catch return;
    stdio.stderr().writeStreamingAll(io, line) catch {};
}

pub fn refresh(a: Allocator, io: Io, env: *const std.process.Environ.Map, opts: Options) !void {
    return refreshUsing(a, io, env, opts, ask);
}

fn refreshUsing(a: Allocator, io: Io, env: *const std.process.Environ.Map, opts: Options, asker: anytype) !void {
    const directory = opts.directory orelse try quota.stateDir(a, env);
    if (opts.input) |path| {
        const raw = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20));
        return tryRecordUsage(a, io, directory, raw, cache.nowSeconds(io));
    }
    const claimed = claimAttempt(a, io, directory, opts.min_attempt_age_s) catch |err|
        if (opts.min_attempt_age_s == null) true else return err;
    if (!claimed) return;
    const raw = try asker(a, io, env, opts.agy, opts.timeout_ms);
    return tryRecordUsage(a, io, directory, raw, cache.nowSeconds(io));
}

const attempt_name = "quota-agy.attempt";

/// The empty file's mtime records the start of every attempt, including failures.
/// Serialize the age check and update so concurrent reports share the interval.
fn claimAttempt(a: Allocator, io: Io, directory: []const u8, min_age: ?i64) !bool {
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, directory);
    const path = try std.fs.path.join(a, &.{ directory, attempt_name });
    if (cwd.createFile(io, path, .{ .exclusive = true })) |new| {
        new.close(io);
        return true;
    } else |err| if (err != error.PathAlreadyExists) return err;

    const file = cwd.openFile(io, path, .{
        .mode = .read_write,
        .lock = .exclusive,
        .lock_nonblocking = true,
    }) catch |err| switch (err) {
        error.WouldBlock => return min_age == null,
        else => return err,
    };
    defer file.close(io);
    if (min_age) |seconds| {
        const st = try file.stat(io);
        const age = cache.nowSeconds(io) - @divFloor(st.mtime.nanoseconds, std.time.ns_per_s);
        if (age >= 0 and age < seconds) return false;
    }
    try file.setTimestamps(io, .{ .modify_timestamp = .now });
    return true;
}

/// The Gemini group's two buckets as log windows, 5h first as the status
/// line's sorted map orders them. Agy reports what is left, so the fraction is
/// inverted here, and `reset_time` is RFC 3339. Either bucket missing or
/// unusable refuses the whole answer: a half sample is no reading of the
/// allowance.
fn parse(root: Value, now: i64) ![2]quota.Window {
    if (!std.mem.eql(u8, string(field(root, "status")) orelse "", "SUCCESS")) return error.AgyFailed;
    const command = field(root, "command") orelse return error.NoGeminiGroup;
    const data = field(command, "data") orelse return error.NoGeminiGroup;
    const groups = field(data, "groups") orelse return error.NoGeminiGroup;
    if (groups != .array) return error.NoGeminiGroup;
    for (groups.array.items) |group| {
        if (std.mem.eql(u8, string(field(group, "name")) orelse "", gemini_group)) {
            return .{ try bucket(group, win_5h, now), try bucket(group, win_weekly, now) };
        }
    }
    return error.NoGeminiGroup;
}

/// A bucket must say something usable: a fraction within 0..1 and a reset
/// still ahead of `now`. A reset that has passed belongs to the previous
/// window, whose usage this cannot know.
fn bucket(group: Value, id: []const u8, now: i64) !quota.Window {
    const buckets = field(group, "buckets") orelse return error.NoQuotaWindows;
    if (buckets != .array) return error.NoQuotaWindows;
    for (buckets.array.items) |b| {
        if (!std.mem.eql(u8, string(field(b, "id")) orelse "", id)) continue;
        const remaining = number(field(b, "remaining_fraction")) orelse return error.NoQuotaWindows;
        if (remaining < 0 or remaining > 1) return error.NoQuotaWindows;
        const reset = parseIsoUtc(string(field(b, "reset_time")) orelse return error.NoQuotaWindows) orelse return error.NoQuotaWindows;
        if (reset <= now) return error.NoQuotaWindows;
        const used = (1.0 - remaining) * 100.0;
        return .{ .name = id, .pct = @intFromFloat(@round(used)), .reset = reset };
    }
    return error.NoQuotaWindows;
}

fn field(v: Value, name: []const u8) ?Value {
    return if (v == .object) v.object.get(name) else null;
}

fn number(v: ?Value) ?f64 {
    const n: f64 = switch (v orelse return null) {
        .integer => |x| @floatFromInt(x),
        .float => |x| x,
        else => return null,
    };
    return if (std.math.isFinite(n)) n else null;
}

fn string(v: ?Value) ?[]const u8 {
    return switch (v orelse return null) {
        .string => |s| if (s.len > 0) s else null,
        else => null,
    };
}

/// An RFC 3339 `YYYY-MM-DDTHH:MM:SS[.fff]` with its zone, as unix seconds.
/// Null when it is not that, or not a real calendar date: a reset this cannot
/// read is not a reset time.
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
    // The zone is `Z`, or hours and minutes off UTC.
    var offset: i64 = 0;
    if (!std.mem.eql(u8, rest, "Z") and !std.mem.eql(u8, rest, "z")) {
        if (rest.len != 6 or (rest[0] != '+' and rest[0] != '-') or rest[3] != ':') return null;
        const oh = digits(rest[1..3]) orelse return null;
        const om = digits(rest[4..6]) orelse return null;
        if (oh > 23 or om > 59) return null;
        offset = oh * 3600 + om * 60;
        if (rest[0] == '-') offset = -offset;
    }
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
    return (era * 146097 + doe - 719468) * 86400 + h * 3600 + mi * 60 + se - offset;
}

fn digits(s: []const u8) ?i64 {
    if (s.len == 0) return null;
    var n: i64 = 0;
    for (s) |c| {
        if (!std.ascii.isDigit(c)) return null;
        n = n * 10 + (c - '0');
    }
    return n;
}

/// Parse `raw` and record it. An answer that is not JSON, says a status other
/// than SUCCESS, or lacks the Gemini group or a usable bucket records nothing
/// at all - the last good sample in the log stays in place.
fn tryRecordUsage(a: Allocator, io: Io, directory: []const u8, raw: []const u8, now: i64) !void {
    const text = std.mem.trim(u8, raw, " \t\r\n");
    const json = if (std.mem.startsWith(u8, text, "\xef\xbb\xbf")) text[3..] else text;
    const parsed = std.json.parseFromSlice(Value, a, json, .{}) catch return error.BadPayload;
    defer parsed.deinit();
    const windows = try parse(parsed.value, now);
    // An explicit ask always lands a line, changed or not: the report reads the
    // log's age to know when to ask again.
    try quota.recordAnswer(a, io, directory, .{ .source = source, .now = now, .windows = &windows });
}

/// `agy usage --json`'s stdout, or an error once `timeout_ms` has passed and
/// the child has been killed. stderr is dropped: diagnostics never reach a log.
fn ask(a: Allocator, io: Io, env: *const std.process.Environ.Map, agy: []const u8, timeout_ms: i64) ![]const u8 {
    // agy otherwise starts its background updater, a detached process whose
    // `agy --version` child gets a fresh, visible console window.
    var child_env = try env.clone(a);
    defer child_env.deinit();
    try child_env.put("AGY_CLI_DISABLE_AUTO_UPDATE", "1");
    var child = try spawn(io, .{
        .argv = &.{ agy, "usage", "--json" },
        .environ_map = &child_env,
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
    try select.concurrent(.reply, readStdout, .{ a, io, child.stdout().? });
    try select.concurrent(.timeout, waitTimeout, .{ io, timeout_ms });
    return switch (try select.await()) {
        .reply => |result| try result,
        .timeout => |result| {
            try result;
            return error.AgyTimeout;
        },
    };
}

fn waitTimeout(io: Io, ms: i64) Io.Cancelable!void {
    try io.sleep(.fromMilliseconds(ms), .awake);
}

/// The child's whole stdout, up to 1 MiB.
fn readStdout(a: Allocator, io: Io, output: Io.File) ![]const u8 {
    var buf: [4096]u8 = undefined;
    var reader = output.readerStreaming(io, &buf);
    return reader.interface.allocRemaining(a, .limited(1 << 20));
}

// ------------------------------------------------------------------- tests

/// A real `agy usage --json` answer, as observed.
const sample_usage = @embedFile("testdata/agy-usage.json");
/// `sample_usage` well before either window resets.
const sample_now: i64 = 1797000000;

fn tmpDirPath(tmp: *std.testing.TmpDir, buf: []u8, io: Io) ![]const u8 {
    return buf[0..try tmp.dir.realPath(io, buf)];
}

test "parse reads both Gemini buckets, inverting what is left" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try std.json.parseFromSliceLeaky(Value, a, sample_usage, .{});
    const windows = try parse(parsed, sample_now);
    try std.testing.expectEqualStrings(win_5h, windows[0].name);
    try std.testing.expectEqualStrings(win_weekly, windows[1].name);
    // 0.41% left is 100% spent once rounded, 1.41% left is 99%: the 0% and 1%
    // Agy's own table in `response` shows.
    try std.testing.expectEqual(@as(i64, 100), windows[0].pct);
    try std.testing.expectEqual(@as(i64, 99), windows[1].pct);
    // 2026-12-22T01:09:35Z and 2026-12-22T04:10:19Z.
    try std.testing.expectEqual(@as(i64, 1797901775), windows[0].reset);
    try std.testing.expectEqual(@as(i64, 1797912619), windows[1].reset);
    // A reset that has passed is no reading of the window after it.
    try std.testing.expectError(error.NoQuotaWindows, parse(parsed, 1797901775));
}

test "the answer is the same reading the status line's payload gives" {
    // The same fractions and resets, once as `agy usage --json` answers and
    // once as the payload an Agy session's status line hands gaze: readers of
    // the log cannot tell the two routes apart.
    const main = @import("main.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try std.json.parseFromSliceLeaky(Value, a, sample_usage, .{});
    const from_answer = try parse(parsed, sample_now);
    const payload = try std.json.parseFromSliceLeaky(Value, a, "{\"quota\":{\"gemini-5h\":{\"remaining_fraction\":0.0040986668318510056,\"reset_time\":1797901775},\"gemini-weekly\":{\"remaining_fraction\":0.014137533493340015,\"reset_time\":1797912619}}}", .{});
    var buf: [quota.max_windows]quota.Window = undefined;
    const from_line = main.collectQuota(payload, &buf, sample_now);
    try std.testing.expectEqualStrings(source, from_line.source);
    try std.testing.expectEqual(from_line.windows.len, from_answer.len);
    for (from_answer, from_line.windows) |asked, hooked| {
        try std.testing.expectEqualStrings(hooked.name, asked.name);
        try std.testing.expectEqual(hooked.pct, asked.pct);
        try std.testing.expectEqual(hooked.reset, asked.reset);
    }
}

test "a SUCCESS answer records both windows; a failed one keeps them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &path_buf, io);

    try tryRecordUsage(a, io, dir, sample_usage, sample_now);
    const line = "1797000000\tgemini-5h=100@1797901775\tgemini-weekly=99@1797912619" ++
        "\t!answer=gemini-5h=100@1797901775\t!answer=gemini-weekly=99@1797912619\n";
    try std.testing.expectEqualStrings(line, try tmp.dir.readFileAlloc(io, log_name, a, .limited(4096)));
    const failed = try std.mem.replaceOwned(u8, a, sample_usage, "\"status\":\"SUCCESS\"", "\"status\":\"ERROR\"");
    try std.testing.expectError(error.AgyFailed, tryRecordUsage(a, io, dir, failed, sample_now + 100));
    try std.testing.expectEqualStrings(line, try tmp.dir.readFileAlloc(io, log_name, a, .limited(4096)));
}

test "a missing Gemini group or bucket is an error that records nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &path_buf, io);

    // The sample with one thing taken away or broken.
    const broken = [_]struct { needle: []const u8, instead: []const u8, err: anyerror }{
        .{ .needle = "\"name\":\"Gemini Models\"", .instead = "\"name\":\"Other Models\"", .err = error.NoGeminiGroup },
        .{ .needle = "\"id\":\"gemini-5h\"", .instead = "\"id\":\"gemini-other\"", .err = error.NoQuotaWindows },
        .{ .needle = "\"id\":\"gemini-weekly\"", .instead = "\"id\":\"gemini-other\"", .err = error.NoQuotaWindows },
        .{ .needle = "\"remaining_fraction\":0.0040986668318510056", .instead = "\"remaining_fraction\":1.5", .err = error.NoQuotaWindows },
        .{ .needle = "\"reset_time\":\"2026-12-22T01:09:35Z\"", .instead = "\"reset_time\":\"soon\"", .err = error.NoQuotaWindows },
    };
    for (broken) |b| {
        const raw = try std.mem.replaceOwned(u8, a, sample_usage, b.needle, b.instead);
        try std.testing.expectError(b.err, tryRecordUsage(a, io, dir, raw, sample_now));
    }
    try std.testing.expectError(error.NoGeminiGroup, tryRecordUsage(a, io, dir, "{\"status\":\"SUCCESS\"}", sample_now));
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(io, log_name, .{}));
}

test "a non-SUCCESS status records nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &path_buf, io);

    const refused = try std.mem.replaceOwned(u8, a, sample_usage, "\"status\":\"SUCCESS\"", "\"status\":\"ERROR\"");
    try std.testing.expectError(error.AgyFailed, tryRecordUsage(a, io, dir, refused, sample_now));
    // No status at all is not SUCCESS either, and text that is not JSON is no answer.
    try std.testing.expectError(error.AgyFailed, tryRecordUsage(a, io, dir, "{\"command\":{\"data\":{\"groups\":[]}}}", sample_now));
    try std.testing.expectError(error.BadPayload, tryRecordUsage(a, io, dir, "agy: not logged in\n", sample_now));
    try std.testing.expectError(error.BadPayload, tryRecordUsage(a, io, dir, "", sample_now));
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(io, log_name, .{}));
}

test "parseIsoUtc reads a zoned time, and only a real calendar date" {
    try std.testing.expectEqual(@as(?i64, 1797901775), parseIsoUtc("2026-12-22T01:09:35Z"));
    try std.testing.expectEqual(@as(?i64, 1797901775), parseIsoUtc("2026-12-22T01:09:35.123456Z"));
    // The same instant written from other zones.
    try std.testing.expectEqual(@as(?i64, 1797901775), parseIsoUtc("2026-12-22T01:09:35+00:00"));
    try std.testing.expectEqual(@as(?i64, 1797901775), parseIsoUtc("2026-12-21T22:09:35-03:00"));
    // A leap day counts in a leap year only.
    try std.testing.expect(parseIsoUtc("2028-02-29T00:00:00Z") != null);
    for ([_][]const u8{
        "2026-12-22T01:09:35", // no zone
        "2026-12-22 01:09:35Z", // not the T of RFC 3339
        "2026-02-29T00:00:00Z",
        "2026-13-01T00:00:00Z",
        "2026-12-22T24:00:00Z",
        "2026-12-22T01:09:35.Z",
        "2026-12-22T01:09:35+25:00",
        "20261222T010935Z",
        "",
    }) |bad| try std.testing.expectEqual(@as(?i64, null), parseIsoUtc(bad));
}

var ask_calls: usize = 0;

fn countingAsk(a: Allocator, io: Io, env: *const std.process.Environ.Map, agy: []const u8, timeout_ms: i64) anyerror![]const u8 {
    _ = a;
    _ = io;
    _ = env;
    _ = agy;
    _ = timeout_ms;
    ask_calls += 1;
    return "not json";
}

fn neverAsk(a: Allocator, io: Io, env: *const std.process.Environ.Map, agy: []const u8, timeout_ms: i64) anyerror![]const u8 {
    _ = a;
    _ = io;
    _ = env;
    _ = agy;
    _ = timeout_ms;
    return error.UnexpectedAsk;
}

test "a fresh attempt stamp stands the refresh down; --input records without asking" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &path_buf, io);
    var env: std.process.Environ.Map = .init(a);

    // A saved answer is read without starting or stamping a live attempt.
    try tmp.dir.writeFile(io, .{ .sub_path = "saved.json", .data = "{\"status\":\"ERROR\"}" });
    try std.testing.expectError(error.AgyFailed, refreshUsing(a, io, &env, .{
        .directory = dir,
        .input = try std.fs.path.join(a, &.{ dir, "saved.json" }),
    }, neverAsk));
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(io, attempt_name, .{}));

    // A first try stamps even a directory the log has not made yet, and that
    // stamp holds the automatic refresh off...
    const fresh = try std.fs.path.join(a, &.{ dir, "fresh" });
    ask_calls = 0;
    try std.testing.expectError(error.BadPayload, refreshUsing(a, io, &env, .{ .directory = fresh }, countingAsk));
    try std.testing.expectEqual(@as(usize, 1), ask_calls);
    try refreshUsing(a, io, &env, .{ .directory = fresh, .min_attempt_age_s = 900 }, countingAsk);
    try std.testing.expectEqual(@as(usize, 1), ask_calls);
    // ...while `--refresh` (and the CLI), which pass no minimum, always ask.
    try std.testing.expectError(error.BadPayload, refreshUsing(a, io, &env, .{ .directory = fresh }, countingAsk));
    try std.testing.expectEqual(@as(usize, 2), ask_calls);
}

test "parseArgs validates flags and timeout" {
    const def = (try parseArgs(&.{})).?;
    try std.testing.expectEqualStrings("agy", def.agy);
    try std.testing.expectEqual(@as(i64, 20_000), def.timeout_ms);

    const custom = (try parseArgs(&.{ "--agy", "custom-agy", "--timeout", "7.5", "--directory", "quota-test" })).?;
    try std.testing.expectEqualStrings("custom-agy", custom.agy);
    try std.testing.expectEqual(@as(i64, 7500), custom.timeout_ms);
    try std.testing.expectEqualStrings("quota-test", custom.directory.?);

    try std.testing.expect((try parseArgs(&.{"--help"})) == null);
    try std.testing.expectError(error.InvalidTimeout, parseArgs(&.{ "--timeout", "0" }));
    try std.testing.expectError(error.MissingArgument, parseArgs(&.{"--agy"}));
}

test "Agy fails when a matching session row is all that landed during writer contention" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &path_buf, io);
    const full = try std.mem.replaceOwned(u8, a, sample_usage, "0.014137533493340015", "0.10");
    const refill = try std.mem.replaceOwned(u8, a, sample_usage, "0.014137533493340015", "0.60");
    try tryRecordUsage(a, io, dir, full, sample_now);
    const session = "1797000060\tgemini-weekly=40@1797912619\n";
    {
        const lock = try tmp.dir.createFile(io, "quota-agy.state", .{ .truncate = false, .read = true, .lock = .exclusive });
        defer lock.close(io);
        const log = try tmp.dir.openFile(io, log_name, .{ .mode = .read_write });
        defer log.close(io);
        try log.writePositionalAll(io, session, (try log.stat(io)).size);
        try std.testing.expectError(error.SampleNotRecorded, tryRecordUsage(a, io, dir, refill, sample_now + 60));
        const data = try tmp.dir.readFileAlloc(io, log_name, a, .limited(4096));
        try std.testing.expect(std.mem.endsWith(u8, data, session));
    }
    try tryRecordUsage(a, io, dir, refill, sample_now + 60);
    const data = try tmp.dir.readFileAlloc(io, log_name, a, .limited(4096));
    try std.testing.expect(std.mem.endsWith(u8, data, "!answer=gemini-weekly=40@1797912619\n"));
}
