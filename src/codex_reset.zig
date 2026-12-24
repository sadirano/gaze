//! `gaze codex-reset`: early warning that Codex's quota was, or is about to be,
//! reset outside its schedule. Run by a scheduled job (every 30 minutes), never
//! by the status-line render path. Two checks, each one hoot per new event:
//!
//!   * Log: a Codex window in quota-codex.log that drops to ~0% while its
//!     previous reading's reset was still ahead is an unscheduled reset.
//!   * News: community.openai.com's search JSON for "codex reset"; a topic
//!     whose title says "reset" and whose URL has not been seen is a new hit.
//!
//! Seen state lives beside the quota logs (`codex-reset.state`,
//! `codex-reset-seen.txt`). A first news run seeds the seen list silently, so
//! the existing backlog of forum topics is never a burst of hoots.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const quota = @import("quota.zig");
const quota_report = @import("quota_report.zig");
const cache = @import("cache.zig");
const hoot = @import("hoot.zig");
const stdio = @import("stdio.zig");

pub const usage =
    \\gaze codex-reset [options]
    \\  --no-news            skip the forum search
    \\  --no-log             skip the quota-codex.log check
    \\  --input <file>       read a saved forum search response instead of fetching
    \\  --directory <path>   override GAZE_QUOTA_DIR
    \\  --timeout <seconds>  positive fetch deadline (default 20)
    \\  -h, --help           this text
    \\
    \\Hoots (warn, tag gaze) once per unscheduled Codex reset seen in
    \\quota-codex.log and once per run with new forum topics about a Codex
    \\reset. Each message is also printed. GAZE_QUOTA_NOW overrides the clock.
    \\
;

pub const search_url = "https://community.openai.com/search.json?q=codex%20reset%20order%3Alatest";
const topic_base = "https://community.openai.com/t/";

/// A reading at or below this is "~0%".
pub const zero_pct: i64 = 1;
/// The previous reading must have been at least this used, so an idle window
/// re-stating 0% is never news.
pub const min_used_pct: i64 = 5;
/// With no state yet, only drops this recent are reported.
pub const lookback_s: i64 = 86400;
/// The seen list keeps this many URLs, newest last.
const max_seen = 500;
const max_log_tail: u64 = 1 << 20;
/// A search reply larger than this fails the read as soon as it passes it.
const max_reply: usize = 4 << 20;

const Options = struct {
    news: bool = true,
    log: bool = true,
    input: ?[]const u8 = null,
    directory: ?[]const u8 = null,
    timeout_ms: i64 = 20_000,
};

fn parseArgs(args: []const []const u8) !?Options {
    var opts: Options = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) return null;
        if (std.mem.eql(u8, arg, "--no-news")) {
            opts.news = false;
            continue;
        }
        if (std.mem.eql(u8, arg, "--no-log")) {
            opts.log = false;
            continue;
        }
        i += 1;
        if (i == args.len) return error.MissingArgument;
        const value = args[i];
        if (std.mem.eql(u8, arg, "--input")) {
            opts.input = value;
        } else if (std.mem.eql(u8, arg, "--directory")) {
            opts.directory = value;
        } else if (std.mem.eql(u8, arg, "--timeout")) {
            const seconds = try std.fmt.parseFloat(f64, value);
            if (!std.math.isFinite(seconds) or seconds < 0.001 or seconds > 3600) return error.InvalidTimeout;
            opts.timeout_ms = @intFromFloat(seconds * 1000);
        } else return error.UnknownArgument;
    }
    return opts;
}

/// Where an alert goes; injectable so tests never spawn hoot.
pub const NotifyFn = *const fn (a: Allocator, io: Io, msg: []const u8) void;
pub const FetchFn = *const fn (a: Allocator, io: Io, timeout_ms: i64) anyerror![]const u8;

fn notifyHoot(a: Allocator, io: Io, msg: []const u8) void {
    stdio.write(io, msg) catch {};
    stdio.write(io, "\n") catch {};
    hoot.send(a, io, msg, "gaze", "warn");
}

pub fn run(init: std.process.Init, args: []const []const u8) !void {
    const io = init.io;
    const a = init.arena.allocator();
    const opts = parseArgs(args) catch |err| {
        report(io, "arguments", err);
        stdio.stderr().writeStreamingAll(io, usage) catch {};
        std.process.exit(2);
    } orelse {
        try stdio.write(io, usage);
        return;
    };
    const env = init.environ_map;
    const dir = opts.directory orelse try quota.stateDir(a, env);
    const now = if (env.get("GAZE_QUOTA_NOW")) |raw| std.fmt.parseInt(i64, raw, 10) catch cache.nowSeconds(io) else cache.nowSeconds(io);
    var failed = false;
    if (opts.log) checkLog(a, io, dir, now, notifyHoot) catch |err| {
        report(io, "log", err);
        failed = true;
    };
    if (opts.news) {
        const fetcher: FetchFn = if (opts.input != null) readInput else fetchSearch;
        input_path = opts.input;
        checkNews(a, io, dir, opts.timeout_ms, fetcher, notifyHoot) catch |err| {
            report(io, "news", err);
            failed = true;
        };
    }
    if (failed) std.process.exit(1);
}

fn report(io: Io, what: []const u8, err: anyerror) void {
    var buf: [256]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "gaze codex-reset: {s}: {s}\n", .{ what, @errorName(err) }) catch return;
    stdio.stderr().writeStreamingAll(io, line) catch {};
}

// ------------------------------------------------------------ the log check

pub const Drop = struct { ts: i64, window: []const u8, from_pct: i64, scheduled: i64 };

/// The newest unscheduled reset in `rows` after `since`: a window whose
/// previous reading was at least `min_used_pct` used, now reads ~0%, and the
/// drop landed before the previous reading's reset (less the jitter
/// tolerance). A drop at or after the scheduled reset is the schedule working.
pub fn findDrop(rows: quota_report.Rows, since: i64) ?Drop {
    var found: ?Drop = null;
    if (rows.len < 2) return null;
    for (rows[1..], rows[0 .. rows.len - 1]) |row, prev| {
        if (row.ts <= since) continue;
        for (codex_windows) |idx| {
            const p = prev.fields[idx] orelse continue;
            const c = row.fields[idx] orelse continue;
            if (p.reset == quota.absent) continue;
            if (p.pct < min_used_pct or c.pct > zero_pct) continue;
            if (row.ts >= p.reset - quota.reset_tolerance_s) continue;
            found = .{ .ts = row.ts, .window = quota_report.names[idx], .from_pct = p.pct, .scheduled = p.reset };
        }
    }
    return found;
}

/// Codex's windows in `quota_report.names`; weekly last, so a global reset
/// reports the weekly drop (the one with remaining quota at stake).
const codex_windows = [_]usize{ 0, 1 };

pub fn checkLog(a: Allocator, io: Io, dir: []const u8, now: i64, notify: NotifyFn) !void {
    const rows = try quota_report.readLogTail(a, io, dir, "codex", max_log_tail);
    const state_path = try std.fs.path.join(a, &.{ dir, "codex-reset.state" });
    const state = Io.Dir.cwd().readFileAlloc(io, state_path, a, .limited(64)) catch null;
    const reported: ?i64 = if (state) |s| std.fmt.parseInt(i64, std.mem.trim(u8, s, " \t\r\n"), 10) catch null else null;
    const since = @max(reported orelse std.math.minInt(i64), now - lookback_s);
    const drop = findDrop(rows, since) orelse return;
    // State first: a failing hoot costs one missed alert, never a repeat
    // alert every 30 minutes.
    var buf: [32]u8 = undefined;
    try writeAtomic(a, io, dir, state_path, try std.fmt.bufPrint(&buf, "{d}\n", .{drop.ts}));
    const early_h = @divTrunc(drop.scheduled - drop.ts, 3600);
    const msg = try std.fmt.allocPrint(a, "codex: unscheduled reset, {s} {d}% -> ~0% about {d}h before its scheduled reset", .{ drop.window, drop.from_pct, early_h });
    notify(a, io, msg);
}

/// Replaces `path` through a `.tmp` file and a rename (the pattern of
/// zai_quota's writeLevel), so a crash leaves the old file or the new one,
/// never an empty or cut-off one that would read as seeded or as no state.
fn writeAtomic(a: Allocator, io: Io, dir: []const u8, path: []const u8, data: []const u8) !void {
    try Io.Dir.cwd().createDirPath(io, dir);
    const tmp_path = try uniqueTmpPath(a, io, path);
    {
        const file = try Io.Dir.cwd().createFile(io, tmp_path, .{});
        defer file.close(io);
        file.writeStreamingAll(io, data) catch |err| {
            Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
            return err;
        };
    }
    Io.Dir.cwd().rename(tmp_path, Io.Dir.cwd(), path, io) catch |err| {
        Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
        return err;
    };
}

/// `<path>.<random>.tmp`: concurrent writers of one file never share a scratch
/// file, which would mix their bytes and rename the mix into place.
fn uniqueTmpPath(a: Allocator, io: Io, path: []const u8) ![]const u8 {
    var bytes: [8]u8 = undefined;
    io.random(&bytes);
    return std.fmt.allocPrint(a, "{s}.{x}.tmp", .{ path, std.mem.readInt(u64, &bytes, .little) });
}

// ----------------------------------------------------------- the news check

pub const Hit = struct { url: []const u8, title: []const u8 };

/// The topics in a Discourse search response whose title mentions a reset.
/// Every string is untrusted: titles are reduced to printable ASCII, and a
/// slug that is not `[a-z0-9-]` drops the topic.
pub fn parseHits(a: Allocator, raw: []const u8) ![]Hit {
    const json = if (std.mem.startsWith(u8, raw, "\xef\xbb\xbf")) raw[3..] else raw;
    const parsed = try std.json.parseFromSlice(Value, a, json, .{});
    const root = parsed.value;
    if (root != .object) return error.BadPayload;
    const topics = root.object.get("topics") orelse return &.{};
    if (topics != .array) return error.BadPayload;
    var out: std.ArrayList(Hit) = .empty;
    for (topics.array.items) |t| {
        if (t != .object) continue;
        const id = switch (t.object.get("id") orelse continue) {
            .integer => |n| n,
            else => continue,
        };
        if (id <= 0) continue;
        const slug = str(t.object.get("slug")) orelse continue;
        const title = str(t.object.get("title")) orelse continue;
        if (!validSlug(slug) or !mentionsReset(title)) continue;
        try out.append(a, .{
            .url = try std.fmt.allocPrint(a, "{s}{s}/{d}", .{ topic_base, slug, id }),
            .title = try printable(a, title, 100),
        });
    }
    return out.toOwnedSlice(a);
}

fn str(v: ?Value) ?[]const u8 {
    return switch (v orelse return null) {
        .string => |s| if (s.len > 0) s else null,
        else => null,
    };
}

fn validSlug(s: []const u8) bool {
    if (s.len > 200) return false;
    for (s) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-')) return false;
    return true;
}

/// "reset" starting a word: "Usage reset early", "Resets moved", "resetting",
/// but not "Model presets broken".
fn mentionsReset(title: []const u8) bool {
    var i: usize = 0;
    while (i + 5 <= title.len) : (i += 1) {
        if (i > 0 and std.ascii.isAlphanumeric(title[i - 1])) continue;
        if (std.ascii.startsWithIgnoreCase(title[i..], "reset")) return true;
    }
    return false;
}

test "mentionsReset matches the word, not a word that contains it" {
    try std.testing.expect(mentionsReset("Reset"));
    try std.testing.expect(mentionsReset("Usage limits reset early?"));
    try std.testing.expect(mentionsReset("Weekly RESETS moved"));
    try std.testing.expect(mentionsReset("rate-limit resetting twice"));
    try std.testing.expect(mentionsReset("(reset) 5h window"));
    try std.testing.expect(!mentionsReset("Model presets broken"));
    try std.testing.expect(!mentionsReset("Preset"));
    try std.testing.expect(!mentionsReset("rese"));
}

fn printable(a: Allocator, s: []const u8, max: usize) ![]const u8 {
    const out = try a.alloc(u8, @min(s.len, max));
    for (out, s[0..out.len]) |*o, c| o.* = if (c >= 0x20 and c < 0x7f) c else '?';
    return out;
}

pub fn checkNews(a: Allocator, io: Io, dir: []const u8, timeout_ms: i64, fetcher: FetchFn, notify: NotifyFn) !void {
    const raw = try fetcher(a, io, timeout_ms);
    const hits = try parseHits(a, raw);
    const seen_path = try std.fs.path.join(a, &.{ dir, "codex-reset-seen.txt" });
    const seen_raw: ?[]const u8 = Io.Dir.cwd().readFileAlloc(io, seen_path, a, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    var seen: std.ArrayList([]const u8) = .empty;
    if (seen_raw) |s| {
        var lines = std.mem.tokenizeAny(u8, s, "\r\n");
        while (lines.next()) |l| try seen.append(a, l);
    }
    var fresh: std.ArrayList(Hit) = .empty;
    for (hits) |h| {
        const known = for (seen.items) |s| {
            if (std.mem.eql(u8, s, h.url)) break true;
        } else false;
        if (!known) try fresh.append(a, h);
    }
    if (fresh.items.len == 0 and seen_raw != null) return;

    // The search lists newest first; append oldest first so the list stays
    // chronological and trimming drops the oldest.
    var i = fresh.items.len;
    while (i > 0) {
        i -= 1;
        try seen.append(a, fresh.items[i].url);
    }
    const keep = seen.items[seen.items.len -| max_seen ..];
    var text: std.ArrayList(u8) = .empty;
    for (keep) |u| {
        try text.appendSlice(a, u);
        try text.append(a, '\n');
    }
    // Seen list first, for the same reason as the log state.
    try writeAtomic(a, io, dir, seen_path, text.items);
    if (seen_raw == null or fresh.items.len == 0) return;

    const first = fresh.items[0];
    const msg = if (fresh.items.len == 1)
        try std.fmt.allocPrint(a, "codex reset news: {s} {s}", .{ first.title, first.url })
    else
        try std.fmt.allocPrint(a, "codex reset news: {s} (+{d} more) {s}", .{ first.title, fresh.items.len - 1, first.url });
    notify(a, io, msg);
}

var input_path: ?[]const u8 = null;

fn readInput(a: Allocator, io: Io, timeout_ms: i64) anyerror![]const u8 {
    _ = timeout_ms;
    return Io.Dir.cwd().readFileAlloc(io, input_path.?, a, .limited(max_reply));
}

const Reply = struct { status: u16, body: []const u8 };

fn fetchSearch(a: Allocator, io: Io, timeout_ms: i64) anyerror![]const u8 {
    const Result = union(enum) { get: anyerror!Reply, timeout: Io.Cancelable!void };
    var buffer: [2]Result = undefined;
    var select = Io.Select(Result).init(io, &buffer);
    defer select.cancelDiscard();
    try select.concurrent(.get, doGet, .{ a, io });
    try select.concurrent(.timeout, waitTimeout, .{ io, timeout_ms });
    const reply: Reply = switch (try select.await()) {
        .get => |res| try res,
        .timeout => |res| {
            try res;
            return error.Timeout;
        },
    };
    if (reply.status != 200) return error.HttpStatus;
    if (reply.body.len == 0) return error.BadPayload;
    return reply.body;
}

fn waitTimeout(io: Io, ms: i64) Io.Cancelable!void {
    try io.sleep(.fromMilliseconds(ms), .awake);
}

fn doGet(a: Allocator, io: Io) !Reply {
    var client: std.http.Client = .{ .allocator = a, .io = io };
    defer client.deinit();
    // A fixed writer, not an Allocating one: the read fails at the cap
    // instead of growing until the timeout.
    var out: Io.Writer = .fixed(try a.alloc(u8, max_reply));
    const res = client.fetch(.{
        .response_writer = &out,
        .location = .{ .uri = try std.Uri.parse(search_url) },
        .method = .GET,
        .redirect_behavior = .unhandled,
        .headers = .{ .user_agent = .{ .override = "gaze" } },
    }) catch |err| return if (err == error.WriteFailed) error.ReplyTooLarge else err;
    return .{ .status = @intFromEnum(res.status), .body = out.buffered() };
}

// ------------------------------------------------------------------- tests

fn mkRow(ts: i64, h5: ?quota.Reading, d7: ?quota.Reading) quota_report.Row {
    var r: quota_report.Row = .{ .ts = ts };
    r.fields[0] = h5;
    r.fields[1] = d7;
    return r;
}

test "findDrop flags a used window reading ~0% before its scheduled reset" {
    const rows = [_]quota_report.Row{
        mkRow(1000, .{ .pct = 40, .reset = 9000 }, .{ .pct = 60, .reset = 500000 }),
        mkRow(2000, .{ .pct = 0, .reset = 20000 }, .{ .pct = 0, .reset = 600000 }),
    };
    const d = findDrop(&rows, 0).?;
    try std.testing.expectEqual(@as(i64, 2000), d.ts);
    try std.testing.expectEqualStrings("7d", d.window);
    try std.testing.expectEqual(@as(i64, 60), d.from_pct);
    try std.testing.expectEqual(@as(i64, 500000), d.scheduled);
    // Already reported up to that row: nothing new.
    try std.testing.expect(findDrop(&rows, 2000) == null);
}

test "findDrop ignores scheduled resets, idle windows and real usage" {
    // Drop at the scheduled reset (within jitter): the schedule working.
    const scheduled = [_]quota_report.Row{
        mkRow(1000, null, .{ .pct = 60, .reset = 5000 }),
        mkRow(5000 - quota.reset_tolerance_s, null, .{ .pct = 0, .reset = 600000 }),
    };
    try std.testing.expect(findDrop(&scheduled, 0) == null);
    // An idle window re-stating 0% (or a near-idle one) is no news.
    const idle = [_]quota_report.Row{
        mkRow(1000, null, .{ .pct = min_used_pct - 1, .reset = 500000 }),
        mkRow(2000, null, .{ .pct = 0, .reset = 500300 }),
    };
    try std.testing.expect(findDrop(&idle, 0) == null);
    // A drop that does not reach ~0% is not a reset.
    const partial = [_]quota_report.Row{
        mkRow(1000, null, .{ .pct = 60, .reset = 500000 }),
        mkRow(2000, null, .{ .pct = zero_pct + 1, .reset = 600000 }),
    };
    try std.testing.expect(findDrop(&partial, 0) == null);
    try std.testing.expect(findDrop(&.{}, 0) == null);
}

var notes: [4][]const u8 = undefined;
var note_count: usize = 0;

fn recordNote(a: Allocator, io: Io, msg: []const u8) void {
    _ = io;
    notes[note_count] = a.dupe(u8, msg) catch return;
    note_count += 1;
}

fn tmpPath(a: Allocator, tmp: *std.testing.TmpDir, io: Io) ![]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    return a.dupe(u8, buf[0..try tmp.dir.realPath(io, &buf)]);
}

test "checkLog hoots an unscheduled reset once, and only a recent one without state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpPath(a, &tmp, io);
    try tmp.dir.writeFile(io, .{ .sub_path = "quota-codex.log", .data = "1000\t5h=40@9000\t7d=60@500000\n" ++
        "2000\t5h=0@20000\t7d=0@600000\n" });

    note_count = 0;
    // No state and the drop is older than the lookback: silent.
    try checkLog(a, io, dir, 2000 + lookback_s + 1, recordNote);
    try std.testing.expectEqual(@as(usize, 0), note_count);

    try checkLog(a, io, dir, 3000, recordNote);
    try std.testing.expectEqual(@as(usize, 1), note_count);
    try std.testing.expect(std.mem.indexOf(u8, notes[0], "7d 60% -> ~0%") != null);
    // The next run sees the state and stays quiet.
    try checkLog(a, io, dir, 4000, recordNote);
    try std.testing.expectEqual(@as(usize, 1), note_count);
}

const search_fixture =
    \\{"posts":[],"topics":[
    \\{"id":30,"slug":"codex-limits-reset-early","title":"Codex limits RESET early?"},
    \\{"id":20,"slug":"codex-is-slow","title":"Codex is slow"},
    \\{"id":10,"slug":"weekly-reset-moved","title":"Weekly reset moved\u001b[31m"},
    \\{"id":5,"slug":"Bad/Slug","title":"reset"}
    \\]}
;

test "parseHits keeps reset topics with clean slugs and sanitizes titles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const hits = try parseHits(arena.allocator(), search_fixture);
    try std.testing.expectEqual(@as(usize, 2), hits.len);
    try std.testing.expectEqualStrings("https://community.openai.com/t/codex-limits-reset-early/30", hits[0].url);
    try std.testing.expectEqualStrings("Weekly reset moved?[31m", hits[1].title);
    try std.testing.expectError(error.BadPayload, parseHits(arena.allocator(), "[]"));
}

var fixture_body: []const u8 = search_fixture;

fn fakeFetch(a: Allocator, io: Io, timeout_ms: i64) anyerror![]const u8 {
    _ = .{ a, io, timeout_ms };
    return fixture_body;
}

test "checkNews seeds silently, then hoots once per run with new topics" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpPath(a, &tmp, io);

    note_count = 0;
    fixture_body =
        \\{"topics":[{"id":10,"slug":"weekly-reset-moved","title":"Weekly reset moved"}]}
    ;
    try checkNews(a, io, dir, 1000, fakeFetch, recordNote);
    try std.testing.expectEqual(@as(usize, 0), note_count);

    fixture_body = search_fixture;
    try checkNews(a, io, dir, 1000, fakeFetch, recordNote);
    try std.testing.expectEqual(@as(usize, 1), note_count);
    try std.testing.expectEqualStrings("codex reset news: Codex limits RESET early? https://community.openai.com/t/codex-limits-reset-early/30", notes[0]);

    try checkNews(a, io, dir, 1000, fakeFetch, recordNote);
    try std.testing.expectEqual(@as(usize, 1), note_count);
    const seen = try tmp.dir.readFileAlloc(io, "codex-reset-seen.txt", a, .limited(4096));
    try std.testing.expectEqualStrings("https://community.openai.com/t/weekly-reset-moved/10\nhttps://community.openai.com/t/codex-limits-reset-early/30\n", seen);
}

test "checkNews trims the seen list to the newest 500 URLs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir = try tmpPath(a, &tmp, io);

    var old: std.ArrayList(u8) = .empty;
    for (0..max_seen) |n| try old.print(a, "https://community.openai.com/t/old/{d}\n", .{n});
    try tmp.dir.writeFile(io, .{ .sub_path = "codex-reset-seen.txt", .data = old.items });

    note_count = 0;
    fixture_body =
        \\{"topics":[{"id":10,"slug":"weekly-reset-moved","title":"Weekly reset moved"}]}
    ;
    try checkNews(a, io, dir, 1000, fakeFetch, recordNote);
    try std.testing.expectEqual(@as(usize, 1), note_count);
    const seen = try tmp.dir.readFileAlloc(io, "codex-reset-seen.txt", a, .limited(1 << 20));
    try std.testing.expectEqual(@as(usize, max_seen), std.mem.count(u8, seen, "\n"));
    try std.testing.expect(std.mem.startsWith(u8, seen, "https://community.openai.com/t/old/1\n"));
    try std.testing.expect(std.mem.endsWith(u8, seen, "https://community.openai.com/t/weekly-reset-moved/10\n"));
    // The write went through a .tmp file that the rename consumed.
    try expectNoTmp(io, tmp.dir);
}

test "checkNews treats an empty seen file as seeded and keeps corrupt lines as unknown URLs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    fixture_body =
        \\{"topics":[{"id":10,"slug":"weekly-reset-moved","title":"Weekly reset moved"}]}
    ;
    const url = "https://community.openai.com/t/weekly-reset-moved/10";

    // Empty: a run that found nothing writes an empty list, so it is seeded
    // and the first topic hoots.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try tmpPath(a, &tmp, io);
        try tmp.dir.writeFile(io, .{ .sub_path = "codex-reset-seen.txt", .data = "" });
        note_count = 0;
        try checkNews(a, io, dir, 1000, fakeFetch, recordNote);
        try std.testing.expectEqual(@as(usize, 1), note_count);
        const seen = try tmp.dir.readFileAlloc(io, "codex-reset-seen.txt", a, .limited(4096));
        try std.testing.expectEqualStrings(url ++ "\n", seen);
    }
    // Corrupt: garbage and binary lines match nothing; the topic hoots once
    // and the next run is quiet.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try tmpPath(a, &tmp, io);
        try tmp.dir.writeFile(io, .{ .sub_path = "codex-reset-seen.txt", .data = "\x00\xff garbage\r\nhttps://community.openai.com/t/weekly-reset-mo" });
        note_count = 0;
        try checkNews(a, io, dir, 1000, fakeFetch, recordNote);
        try std.testing.expectEqual(@as(usize, 1), note_count);
        try checkNews(a, io, dir, 1000, fakeFetch, recordNote);
        try std.testing.expectEqual(@as(usize, 1), note_count);
        const seen = try tmp.dir.readFileAlloc(io, "codex-reset-seen.txt", a, .limited(4096));
        try std.testing.expect(std.mem.endsWith(u8, seen, "\n" ++ url ++ "\n"));
    }
}

test "checkLog reads an empty or corrupt state as none and falls back to the lookback" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    for ([_][]const u8{ "", "not a number\n", "\x00\xff\xfe" }) |state| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const dir = try tmpPath(a, &tmp, io);
        try tmp.dir.writeFile(io, .{ .sub_path = "quota-codex.log", .data = "1000\t5h=40@9000\t7d=60@500000\n" ++
            "2000\t5h=0@20000\t7d=0@600000\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "codex-reset.state", .data = state });
        note_count = 0;
        // Older than the lookback: still silent.
        try checkLog(a, io, dir, 2000 + lookback_s + 1, recordNote);
        try std.testing.expectEqual(@as(usize, 0), note_count);
        // Within it: one hoot, and the state is rewritten whole.
        try checkLog(a, io, dir, 3000, recordNote);
        try std.testing.expectEqual(@as(usize, 1), note_count);
        const written = try tmp.dir.readFileAlloc(io, "codex-reset.state", a, .limited(64));
        try std.testing.expectEqualStrings("2000\n", written);
        try expectNoTmp(io, tmp.dir);
        try checkLog(a, io, dir, 4000, recordNote);
        try std.testing.expectEqual(@as(usize, 1), note_count);
    }
}

test "parseHits reduces a multi-byte UTF-8 title to ASCII within 100 bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Each byte of a multi-byte sequence becomes one '?'. The long title is
    // 24 bytes, 74 x, then 3-byte CJK characters, so the 100-byte cut lands
    // inside one and must not leave a partial sequence behind.
    const long = "R\u{e9}initialisation reset " ++ "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" ++ "\u{30ea}\u{30bb}\u{30c3}\u{30c8}";
    const raw = try std.fmt.allocPrint(a, "{{\"topics\":[{{\"id\":7,\"slug\":\"cafe-reset\",\"title\":\"Caf\u{e9} reset \u{1f600}\"}},{{\"id\":8,\"slug\":\"long\",\"title\":\"{s}\"}}]}}", .{long});
    const hits = try parseHits(a, raw);
    try std.testing.expectEqual(@as(usize, 2), hits.len);
    try std.testing.expectEqualStrings("Caf?? reset ????", hits[0].title);
    try std.testing.expectEqual(@as(usize, 100), hits[1].title.len);
    for (hits) |h| for (h.title) |c| try std.testing.expect(c >= 0x20 and c < 0x7f);
    try std.testing.expect(std.mem.startsWith(u8, hits[1].title, "R??initialisation reset "));
}

fn expectNoTmp(io: Io, dir: Io.Dir) !void {
    var it = dir.iterate();
    while (try it.next(io)) |e| try std.testing.expect(!std.mem.endsWith(u8, e.name, ".tmp"));
}
