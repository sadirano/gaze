//! Explicit Z AI quota collection, never called by the status-line render path.
//! The GLM coding plan writes nothing to disk, so unlike Codex (whose transcripts
//! gaze peeks) this module asks the vendor's own usage endpoint - from the
//! collector only; a render still just reads `quota-zai.log`.
//!
//! The endpoint is undocumented but is what the z.ai console itself calls. It
//! answers with a `limits` array whose entries name a window by `unit`+`number`:
//! (3, 5) is the 5-hour credit window and (6, 1) the weekly one. `usage` is the
//! limit and `currentValue` the amount used, so the percentage is computed from
//! those two and never taken from the response's own `percentage` (rounded).
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const quota = @import("quota.zig");
const cache = @import("cache.zig");
const stdio = @import("stdio.zig");

pub const source = "zai";
pub const log_name = "quota-zai.log";
pub const level_name = "quota-zai.level";
/// Log window names: ASCII, and `zai-<window>` so quota.groupOf keeps both in
/// one allowance. The report's bucket ids are `zai/5h` and `zai/7d`.
pub const win_5h = "zai-5h";
pub const win_7d = "zai-7d";

pub const endpoint = "https://api.z.ai/api/monitor/usage/quota/limit";

/// The peak pricing window of the GLM coding plan, in UTC.
pub const peak_start_s: i64 = 6 * 3600;
pub const peak_end_s: i64 = 10 * 3600;

pub const usage =
    \\gaze zai-quota [options]
    \\  --timeout <seconds>  positive deadline (default 15)
    \\  --directory <path>   override GAZE_QUOTA_DIR
    \\  --input <file>       record a saved usage response
    \\  -h, --help           this text
    \\
    \\Fetches the Z AI (GLM coding plan) credit usage endpoint and writes
    \\quota-zai.log through gaze's writer. The key comes from the file named by
    \\GAZE_ZAI_KEY_FILE, else the ZAI_API_KEY credential nix stores;
    \\without a key this fails and records nothing. A failed fetch (network,
    \\code != 200, success=false) records nothing either, so the last good
    \\sample stays in place. quota's automatic refresh uses a shorter deadline
    \\and stands down while its quota-zai.attempt stamp is fresh; this command
    \\always fetches.
    \\
;

pub const Options = struct {
    directory: ?[]const u8 = null,
    input: ?[]const u8 = null,
    timeout_ms: i64 = 15_000,
    /// When set, a fetch attempt younger than this many seconds (by the
    /// `quota-zai.attempt` stamp) stands down: a failed fetch records nothing,
    /// so without this an unreachable endpoint would cost every render the full
    /// timeout again. An explicit `--refresh` (and the CLI) pass null and
    /// always fetch.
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
        if (std.mem.eql(u8, arg, "--directory")) {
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

/// The key never appears here: errors carry their name only.
fn report(io: Io, err: anyerror) void {
    var buf: [256]u8 = undefined;
    const line = (if (last_status != 0 and err == error.ApiFailed)
        std.fmt.bufPrint(&buf, "gaze zai quota: {s} (HTTP {d}); no new sample recorded\n", .{ @errorName(err), last_status })
    else if (err == error.ApiFailed)
        std.fmt.bufPrint(&buf, "gaze zai quota: {s} (code {d}: {s}); no new sample recorded\n", .{ @errorName(err), last_code, last_msg })
    else
        std.fmt.bufPrint(&buf, "gaze zai quota: {s}; no new sample recorded\n", .{@errorName(err)})) catch return;
    stdio.stderr().writeStreamingAll(io, line) catch {};
}

pub fn refresh(a: Allocator, io: Io, env: *const std.process.Environ.Map, opts: Options) !void {
    return refreshUsing(a, io, env, opts, fetch);
}

/// The fetcher, injectable so a test can prove the attempt stamp gates it.
pub const FetchFn = *const fn (Allocator, Io, []const u8, i64) anyerror![]const u8;

pub fn refreshUsing(a: Allocator, io: Io, env: *const std.process.Environ.Map, opts: Options, fetcher: FetchFn) !void {
    const directory = opts.directory orelse try quota.stateDir(a, env);
    if (opts.input) |path| {
        const raw = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20));
        return tryRecordResponse(a, io, directory, raw, cache.nowSeconds(io), 0);
    }
    if (opts.min_attempt_age_s) |min_age| {
        if (attemptAge(a, io, directory, cache.nowSeconds(io))) |age| {
            if (age >= 0 and age < min_age) return;
        }
    }
    const key = resolveKey(a, io, env) orelse return error.NoKey;
    stampAttempt(a, io, directory);
    const raw = try fetcher(a, io, key, opts.timeout_ms);
    return tryRecordResponse(a, io, directory, raw, cache.nowSeconds(io), 300);
}

/// The empty file's mtime is the last fetch try, successful or not: a failed
/// fetch records nothing into the log, so this is the only place its timing
/// survives. Written before the fetch, so a timeout counts as an attempt.
pub const attempt_name = "quota-zai.attempt";

fn stampAttempt(a: Allocator, io: Io, directory: []const u8) void {
    const path = std.fmt.allocPrint(a, "{s}{c}{s}", .{ directory, std.fs.path.sep, attempt_name }) catch return;
    Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "" }) catch {};
}

/// Seconds since the last attempt, or null when there has never been one.
/// A negative age (a stamp in the future, a clock that moved back) never
/// stands the fetch down.
fn attemptAge(a: Allocator, io: Io, directory: []const u8, now: i64) ?i64 {
    const path = std.fmt.allocPrint(a, "{s}{c}{s}", .{ directory, std.fs.path.sep, attempt_name }) catch return null;
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    const st = file.stat(io) catch return null;
    const mtime_s: i64 = @intCast(@divFloor(st.mtime.nanoseconds, std.time.ns_per_s));
    return now - mtime_s;
}

/// A successful response's two credit windows plus the plan level. An entry
/// with an unknown type or unit is skipped, not an error; a window that cannot
/// be turned into a reading (missing or zero limit) is skipped the same way.
pub const Reading = struct {
    windows: [2]?quota.Window = .{ null, null },
    level: []const u8 = "",
};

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

/// The plan level (`lite`, `pro`, ...) is display metadata, not a window, so it
/// cannot ride in the log line; reduce it to something a one-line report can
/// print without a second thought about where it came from.
pub fn sanitizeLevel(a: Allocator, raw: []const u8) ![]const u8 {
    var buf: [16]u8 = undefined;
    var n: usize = 0;
    for (raw) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '_', '-' => {
            if (n == buf.len) break;
            buf[n] = c;
            n += 1;
        },
        else => {},
    };
    return a.dupe(u8, buf[0..n]);
}

pub fn parse(a: Allocator, root: Value) !Reading {
    var out: Reading = .{};
    const data = field(root, "data") orelse return out;
    if (string(field(data, "level"))) |lvl| out.level = try sanitizeLevel(a, lvl);
    const limits = field(data, "limits") orelse return out;
    if (limits != .array) return out;
    for (limits.array.items) |item| {
        if (!std.mem.eql(u8, string(field(item, "type")) orelse "", "CREDIT_LIMIT")) continue;
        const unit = number(field(item, "unit")) orelse continue;
        const slot = number(field(item, "number")) orelse continue;
        const idx: usize = if (unit == 3 and slot == 5)
            0
        else if (unit == 6 and slot == 1)
            1
        else
            continue;
        // `usage` is the limit, `currentValue` what is spent. The response's
        // own `percentage` is rounded and cannot be trusted.
        const limit = number(field(item, "usage")) orelse continue;
        const spent = number(field(item, "currentValue")) orelse continue;
        if (limit <= 0 or spent < 0) continue;
        const pct_f = spent / limit * 100.0;
        if (!std.math.isFinite(pct_f)) continue;
        var reset: i64 = quota.absent;
        if (number(field(item, "nextResetTime"))) |ms| {
            if (ms > 0 and ms < 1e18) {
                const s = @round(ms / 1000.0);
                if (s > 0 and s < 1e15) reset = @intFromFloat(s);
            }
        }
        out.windows[idx] = .{
            .name = if (idx == 0) win_5h else win_7d,
            .pct = @intFromFloat(@max(0, @min(100, @round(pct_f)))),
            .reset = reset,
        };
    }
    return out;
}

/// Parse `raw` and record it. A response that is unparseable, carries a code
/// other than 200, says success=false, or holds no known window records
/// nothing at all - the last good sample in the log stays in place.
fn tryRecordResponse(a: Allocator, io: Io, directory: []const u8, raw: []const u8, now: i64, min_interval_s: i64) !void {
    if (raw.len == 0) return error.BadPayload;
    const json = if (std.mem.startsWith(u8, raw, "\xef\xbb\xbf")) raw[3..] else raw;
    const parsed = std.json.parseFromSlice(Value, a, json, .{}) catch return error.BadPayload;
    defer parsed.deinit();
    const code = number(field(parsed.value, "code"));
    const ok = code != null and code.? == 200 and if (field(parsed.value, "success")) |s| (s == .bool and s.bool) else true;
    if (!ok) {
        noteApiError(code, string(field(parsed.value, "msg")));
        return error.ApiFailed;
    }
    const reading = parse(a, parsed.value) catch return error.BadPayload;
    var wins: [2]quota.Window = undefined;
    var n: usize = 0;
    for (reading.windows) |w| if (w) |win| {
        wins[n] = win;
        n += 1;
    };
    if (n == 0) return error.NoQuotaWindows;
    quota.record(a, io, directory, .{ .source = source, .now = now, .windows = wins[0..n] }, min_interval_s);
    const log_path = try std.fs.path.join(a, &.{ directory, log_name });
    const ts = quota.lastLogTime(io, log_path) orelse return error.SampleNotRecorded;
    if (@abs(@as(i128, now) - ts) > 310) return error.SampleNotRecorded;
    // Only now, with the sample verified on disk, does the level move: a
    // rejected response must not repaint the plan over a good older sample.
    writeLevel(a, io, directory, reading.level);
}

/// The plan level outlives any one sample but is not a window, so it lives in
/// its own small file beside the log, replaced atomically (a reader never sees
/// half a level) and only by a fetch whose sample landed.
fn writeLevel(a: Allocator, io: Io, directory: []const u8, level: []const u8) void {
    if (level.len == 0) return;
    const path = std.fmt.allocPrint(a, "{s}{c}{s}", .{ directory, std.fs.path.sep, level_name }) catch return;
    const tmp_path = uniqueTmpPath(a, io, path) catch return;
    {
        const file = Io.Dir.cwd().createFile(io, tmp_path, .{}) catch return;
        defer file.close(io);
        file.writeStreamingAll(io, level) catch return;
    }
    Io.Dir.cwd().rename(tmp_path, Io.Dir.cwd(), path, io) catch {
        Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
    };
}

/// `<path>.<random>.tmp`: concurrent writers of one file never share a scratch
/// file, which would mix their bytes and rename the mix into place.
fn uniqueTmpPath(a: Allocator, io: Io, path: []const u8) ![]const u8 {
    var bytes: [8]u8 = undefined;
    io.random(&bytes);
    return std.fmt.allocPrint(a, "{s}.{x}.tmp", .{ path, std.mem.readInt(u64, &bytes, .little) });
}

/// The fallback ratio (weekly points per 5h point) until the log has taught
/// one, taken from each plan's credit limits (5h limit / weekly limit) rather
/// than invented. Lite is the only plan whose limits gaze has observed; an
/// unknown level borrows lite's shape until its own fetch says otherwise.
const PlanLimits = struct { level: []const u8, five_hour: f64, weekly: f64 };
const plan_limits = [_]PlanLimits{
    .{ .level = "lite", .five_hour = 2000, .weekly = 10000 },
};

pub fn defaultRatio(level: []const u8) f64 {
    for (plan_limits) |p| {
        if (std.mem.eql(u8, p.level, level)) return p.five_hour / p.weekly;
    }
    return plan_limits[0].five_hour / plan_limits[0].weekly;
}

pub fn readLevel(a: Allocator, io: Io, directory: []const u8) []const u8 {
    const path = std.fmt.allocPrint(a, "{s}{c}{s}", .{ directory, std.fs.path.sep, level_name }) catch return "";
    const raw = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(256)) catch return "";
    return sanitizeLevel(a, std.mem.trim(u8, raw, " \t\r\n\x00")) catch "";
}

// ------------------------------------------------------------------- the key

/// The plan key: the file wins, else the credential nix stores. Null when
/// neither is configured - the caller then treats the whole source as absent.
/// The value never reaches a log, an error or stdout.
pub fn resolveKey(a: Allocator, io: Io, env: *const std.process.Environ.Map) ?[]const u8 {
    if (keyFromFile(a, io, env)) |key| return key;
    if (readCredential(a, "ZAI_API_KEY")) |cred| {
        const key = std.mem.trim(u8, cred, " \t\r\n");
        if (key.len > 0) return key;
    }
    return null;
}

pub const key_file_env = "GAZE_ZAI_KEY_FILE";

fn keyFromFile(a: Allocator, io: Io, env: *const std.process.Environ.Map) ?[]const u8 {
    const path = quota.envSet(env, key_file_env) orelse return null;
    const raw = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(4096)) catch return null;
    const key = std.mem.trim(u8, raw, " \t\r\n");
    return if (key.len > 0) key else null;
}

pub fn hasKey(a: Allocator, io: Io, env: *const std.process.Environ.Map) bool {
    return resolveKey(a, io, env) != null;
}

const is_windows = builtin.os.tag == .windows;
const HANDLE = *anyopaque;
const BOOL = i32;

// advapi32 is not in a console app's default import table, and a static import
// would tax every gaze render for a call only the collector makes. Lazy-load
// via LoadLibraryA/GetProcAddress (both kernel32, always resident) - the same
// trade-off nix's secret.zig makes.
extern "kernel32" fn LoadLibraryA(lpLibFileName: [*:0]const u8) callconv(.winapi) ?HANDLE;
extern "kernel32" fn GetProcAddress(hModule: HANDLE, lpProcName: [*:0]const u8) callconv(.winapi) ?*anyopaque;

fn proc(comptime T: type, mod: HANDLE, name: [*:0]const u8) ?T {
    const p = GetProcAddress(mod, name) orelse return null;
    return @ptrCast(@alignCast(p));
}

const FILETIME = extern struct { dwLowDateTime: u32 = 0, dwHighDateTime: u32 = 0 };

const CREDENTIALW = extern struct {
    Flags: u32 = 0,
    Type: u32,
    TargetName: ?[*:0]u16,
    Comment: ?[*:0]u16 = null,
    LastWritten: FILETIME = .{},
    CredentialBlobSize: u32,
    CredentialBlob: ?[*]u8,
    Persist: u32,
    AttributeCount: u32 = 0,
    Attributes: ?*anyopaque = null,
    TargetAlias: ?[*:0]u16 = null,
    UserName: ?[*:0]u16 = null,
};

const CRED_TYPE_GENERIC: u32 = 1;
const CredReadWFn = *const fn ([*:0]const u16, u32, u32, *?*CREDENTIALW) callconv(.winapi) BOOL;
const CredFreeFn = *const fn (*anyopaque) callconv(.winapi) void;

/// The Credential Manager secret nix stores for an environment key: a generic
/// credential named `nix/<NAME>` whose blob is the UTF-8 value (nix's
/// secret.zig). Read through the Win32 API directly, never by shelling out.
fn readCredential(a: Allocator, name: []const u8) ?[]const u8 {
    if (!is_windows) return null;
    const advapi = LoadLibraryA("advapi32.dll") orelse return null;
    const read_fn = proc(CredReadWFn, advapi, "CredReadW") orelse return null;
    const free_fn = proc(CredFreeFn, advapi, "CredFree") orelse return null;
    const full = std.fmt.allocPrint(a, "nix/{s}", .{name}) catch return null;
    const target = std.unicode.utf8ToUtf16LeAllocZ(a, full) catch return null;
    var cred: ?*CREDENTIALW = null;
    if (read_fn(target.ptr, CRED_TYPE_GENERIC, 0, &cred) == 0) return null;
    defer free_fn(cred.?);
    const len = cred.?.CredentialBlobSize;
    if (len == 0 or cred.?.CredentialBlob == null) return null;
    return a.dupe(u8, cred.?.CredentialBlob.?[0..len]) catch return null;
}

// ---------------------------------------------------------------- the fetch

/// Z AI bills the GLM coding plan differently inside Mon-Fri 06:00-10:00 UTC;
/// the report marks which side of that line `now` (unix seconds) is on.
pub fn isPeak(now: i64) bool {
    const days = @divFloor(now, 86400);
    const sec_of_day = @mod(now, 86400);
    const weekday = @mod(days + 4, 7); // 1970-01-01 was a Thursday; 0 = Sunday
    if (weekday == 0 or weekday == 6) return false;
    return sec_of_day >= peak_start_s and sec_of_day < peak_end_s;
}

const Reply = struct { status: u16, body: []const u8 };

/// The last non-200 HTTP status, so the CLI can say which one.
var last_status: u16 = 0;
/// The API's own error code and message (printable ASCII only, truncated) from
/// the last refused response, so the CLI can say why. Never holds the key: the
/// response is the server's text, not ours.
var last_code: i64 = 0;
var last_msg_buf: [96]u8 = undefined;
var last_msg: []const u8 = "";

fn noteApiError(code: ?f64, msg: ?[]const u8) void {
    last_code = if (code) |c| (if (c > -1e9 and c < 1e9) @intFromFloat(c) else 0) else 0;
    var n: usize = 0;
    for (msg orelse "") |c| {
        if (n == last_msg_buf.len) break;
        last_msg_buf[n] = if (c >= 0x20 and c < 0x7f) c else '?';
        n += 1;
    }
    last_msg = last_msg_buf[0..n];
}

fn fetch(a: Allocator, io: Io, key: []const u8, timeout_ms: i64) anyerror![]const u8 {
    const Result = union(enum) { get: anyerror!Reply, timeout: Io.Cancelable!void };
    var buffer: [2]Result = undefined;
    var select = Io.Select(Result).init(io, &buffer);
    defer select.cancelDiscard();
    try select.concurrent(.get, doGet, .{ a, io, key });
    try select.concurrent(.timeout, waitTimeout, .{ io, timeout_ms });
    const reply: Reply = switch (try select.await()) {
        .get => |res| try res,
        .timeout => |res| {
            try res;
            return error.Timeout;
        },
    };
    if (reply.status != 200) {
        last_status = reply.status;
        return error.ApiFailed;
    }
    if (reply.body.len == 0 or reply.body.len > 1 << 20) return error.BadPayload;
    return reply.body;
}

fn waitTimeout(io: Io, ms: i64) Io.Cancelable!void {
    try io.sleep(.fromMilliseconds(ms), .awake);
}

fn doGet(a: Allocator, io: Io, key: []const u8) !Reply {
    var client: std.http.Client = .{ .allocator = a, .io = io };
    defer client.deinit();
    const uri = try std.Uri.parse(endpoint);
    var out: Io.Writer.Allocating = .init(a);
    // The header outlives the call: the options only borrow it.
    const auth = [_]std.http.Header{.{ .name = "Authorization", .value = key }};
    const res = try client.fetch(fetchOptions(&out.writer, uri, &auth));
    return .{ .status = @intFromEnum(res.status), .body = out.written() };
}

/// The fetch's options, split out as a pure builder so a test can pin the
/// security posture: redirects are not followed at all, so a 3xx is a plain
/// non-200 (`ApiFailed`) and the key can never be replayed to another host.
/// The key rides in `extra_headers` because std.http (0.17) never writes
/// `privileged_headers` to the wire; with no redirect handling the two sets
/// behave the same, so nothing is lost by it.
fn fetchOptions(writer: *Io.Writer, uri: std.Uri, auth: []const std.http.Header) std.http.Client.FetchOptions {
    return .{
        .response_writer = writer,
        .location = .{ .uri = uri },
        .method = .GET,
        .redirect_behavior = .unhandled,
        .extra_headers = auth,
        .privileged_headers = &.{},
    };
}

// ------------------------------------------------------------------- tests

const sample_response =
    \\{"code":200,"msg":"Operation successful","data":{"limits":[
    \\{"type":"CREDIT_LIMIT","unit":3,"number":5,"usage":2000,"currentValue":5,"remaining":1994,"percentage":1,"nextResetTime":1795342550377},
    \\{"type":"CREDIT_LIMIT","unit":6,"number":1,"usage":10000,"currentValue":5,"remaining":9994,"percentage":1,"nextResetTime":1795688626984}],
    \\"level":"lite"},"success":true}
;

fn tmpDirPath(tmp: *std.testing.TmpDir, buf: []u8, io: Io) ![]const u8 {
    return buf[0..try tmp.dir.realPath(io, buf)];
}

test "parse reads both credit windows, computing percentages from currentValue/usage" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try std.json.parseFromSliceLeaky(Value, a, sample_response, .{});
    const reading = try parse(a, parsed);
    try std.testing.expectEqualStrings("lite", reading.level);
    const five = reading.windows[0].?;
    try std.testing.expectEqualStrings(win_5h, five.name);
    try std.testing.expectEqual(@as(i64, 0), five.pct); // 5/2000 = 0.25%
    try std.testing.expectEqual(@as(i64, 1795342550), five.reset);
    const week = reading.windows[1].?;
    try std.testing.expectEqualStrings(win_7d, week.name);
    try std.testing.expectEqual(@as(i64, 0), week.pct);
    try std.testing.expectEqual(@as(i64, 1795688627), week.reset);
}

test "parse ignores the response's rounded percentage and unknown units or types" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // usage=200, currentValue=150 is 75% whatever `percentage` claims; the
    // RATE_LIMIT entry and the unknown (unit 4) entry are skipped, not errors.
    const raw =
        \\{"code":200,"data":{"limits":[
        \\{"type":"RATE_LIMIT","unit":3,"number":5,"usage":200,"currentValue":190,"percentage":1,"nextResetTime":1795342550377},
        \\{"type":"CREDIT_LIMIT","unit":4,"number":5,"usage":200,"currentValue":190,"percentage":1,"nextResetTime":1795342550377},
        \\{"type":"CREDIT_LIMIT","unit":3,"number":5,"usage":200,"currentValue":150,"percentage":50,"nextResetTime":1795342550377},
        \\{"type":"CREDIT_LIMIT","unit":6,"number":1,"usage":0,"currentValue":0,"nextResetTime":1795688626984}],
        \\"level":"pro"},"success":true}
    ;
    const parsed = try std.json.parseFromSliceLeaky(Value, a, raw, .{});
    const reading = try parse(a, parsed);
    try std.testing.expectEqualStrings("pro", reading.level);
    try std.testing.expectEqual(@as(i64, 75), reading.windows[0].?.pct);
    // A zero limit cannot name a percentage: the weekly window is absent.
    try std.testing.expect(reading.windows[1] == null);
}

test "an idle window with no nextResetTime records pct 0 and no reset" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The API leaves `nextResetTime` out while a window sits idle: the sample
    // is still worth recording, and the log format already says "no reset" by
    // omitting the `@reset` half.
    const idle =
        \\{"code":200,"data":{"limits":[
        \\{"type":"CREDIT_LIMIT","unit":3,"number":5,"usage":2000,"currentValue":0,"percentage":0},
        \\{"type":"CREDIT_LIMIT","unit":6,"number":1,"usage":10000,"currentValue":5,"percentage":1,"nextResetTime":1795688626984}],
        \\"level":"lite"},"success":true}
    ;
    const parsed = try std.json.parseFromSliceLeaky(Value, a, idle, .{});
    const reading = try parse(a, parsed);
    try std.testing.expectEqual(@as(i64, 0), reading.windows[0].?.pct);
    try std.testing.expectEqual(@as(i64, quota.absent), reading.windows[0].?.reset);
    try std.testing.expectEqual(@as(i64, 0), reading.windows[1].?.pct);
    try std.testing.expectEqual(@as(i64, 1795688627), reading.windows[1].?.reset);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &path_buf, io);
    try tryRecordResponse(a, io, dir, idle, 1000, 0);
    const log = try tmp.dir.readFileAlloc(io, log_name, a, .limited(4096));
    try std.testing.expectEqualStrings("1000\t" ++ win_5h ++ "=0\t" ++ win_7d ++ "=0@1795688627\n", log);
}

test "a failed payload records nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &path_buf, io);

    try std.testing.expectError(error.ApiFailed, tryRecordResponse(a, io, dir, "{\"code\":500,\"msg\":\"boom\",\"data\":{\"limits\":[]},\"success\":false}", 1000, 0));
    try std.testing.expectError(error.ApiFailed, tryRecordResponse(a, io, dir, "{\"code\":200,\"data\":{\"limits\":[]},\"success\":false}", 1000, 0));
    try std.testing.expectError(error.BadPayload, tryRecordResponse(a, io, dir, "not json at all", 1000, 0));
    try std.testing.expectError(error.BadPayload, tryRecordResponse(a, io, dir, "", 1000, 0));
    // Nothing in the response is known: not an error per entry, but nothing to
    // record either.
    try std.testing.expectError(error.NoQuotaWindows, tryRecordResponse(a, io, dir, "{\"code\":200,\"data\":{\"limits\":[]},\"success\":true}", 1000, 0));
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(io, log_name, .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(io, level_name, .{}));
}

test "tryRecordResponse records the sample and the plan level" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &path_buf, io);

    try tryRecordResponse(a, io, dir, sample_response, 1000, 0);
    const log = try tmp.dir.readFileAlloc(io, log_name, a, .limited(4096));
    try std.testing.expectEqualStrings("1000\t" ++ win_5h ++ "=0@1795342550\t" ++ win_7d ++ "=0@1795688627\n", log);
    try std.testing.expectEqualStrings("lite", try tmp.dir.readFileAlloc(io, level_name, a, .limited(64)));

    // A failed response after a good one leaves the good sample in place.
    try std.testing.expectError(error.ApiFailed, tryRecordResponse(a, io, dir, "{\"code\":500,\"success\":false}", 1100, 0));
    try std.testing.expectEqualStrings("1000\t" ++ win_5h ++ "=0@1795342550\t" ++ win_7d ++ "=0@1795688627\n", try tmp.dir.readFileAlloc(io, log_name, a, .limited(4096)));
}

test "the level file moves only after the record lands, and atomically" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &path_buf, io);
    const pro =
        \\{"code":200,"data":{"limits":[
        \\{"type":"CREDIT_LIMIT","unit":3,"number":5,"usage":2000,"currentValue":5,"percentage":1,"nextResetTime":1795342550377},
        \\{"type":"CREDIT_LIMIT","unit":6,"number":1,"usage":10000,"currentValue":5,"percentage":1,"nextResetTime":1795688626984}],
        \\"level":"pro"},"success":true}
    ;

    // A good lite sample lands first; then a pro sample whose record cannot
    // land (the state lock is held, so nothing is appended and the timestamp
    // check fails) must not repaint the level.
    try tryRecordResponse(a, io, dir, sample_response, 1000, 0);
    const lock = try tmp.dir.createFile(io, "quota-zai.state", .{ .truncate = false, .read = true, .lock = .exclusive });
    try std.testing.expectError(error.SampleNotRecorded, tryRecordResponse(a, io, dir, pro, 5000, 0));
    try std.testing.expectEqualStrings("lite", readLevel(a, io, dir));
    // The atomic replace never leaves its temp behind.
    try expectNoTmp(io, tmp.dir);
    lock.close(io);

    // Once the record lands, the level moves and no temp remains either.
    try tryRecordResponse(a, io, dir, pro, 6000, 0);
    try std.testing.expectEqualStrings("pro", readLevel(a, io, dir));
    try expectNoTmp(io, tmp.dir);
}

test "keyFromFile reads the trimmed file GAZE_ZAI_KEY_FILE names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &path_buf, io);
    const key_path = try std.fs.path.join(a, &.{ dir, "zai-key" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = key_path, .data = " sk-zai-test-key \r\n" });

    var env: std.process.Environ.Map = .init(a);
    try env.put(key_file_env, key_path);
    try std.testing.expectEqualStrings("sk-zai-test-key", keyFromFile(a, io, &env).?);
    // No setting, or one naming a missing file, is no key; APPDATA is not consulted.
    var unset: std.process.Environ.Map = .init(a);
    try unset.put("APPDATA", dir);
    try std.testing.expect(keyFromFile(a, io, &unset) == null);
    var missing: std.process.Environ.Map = .init(a);
    try missing.put(key_file_env, try std.fs.path.join(a, &.{ dir, "absent" }));
    try std.testing.expect(keyFromFile(a, io, &missing) == null);

    // An empty or whitespace-only file counts as no key.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = key_path, .data = "" });
    try std.testing.expect(keyFromFile(a, io, &env) == null);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = key_path, .data = "  \r\n" });
    try std.testing.expect(keyFromFile(a, io, &env) == null);
}

test "peak is Mon-Fri 06:00-10:00 UTC, endpoints included at the open side" {
    // 1970-01-01 was a Thursday, so these anchors need no calendar: day 4 is
    // Monday, day 8 Friday, day 2 Saturday, day 3 Sunday.
    try std.testing.expect(!isPeak(4 * 86400 + 5 * 3600 + 3599)); // Mon 05:59:59
    try std.testing.expect(isPeak(4 * 86400 + 6 * 3600)); // Mon 06:00:00
    try std.testing.expect(isPeak(4 * 86400 + 10 * 3600 - 1)); // Mon 09:59:59
    try std.testing.expect(!isPeak(4 * 86400 + 10 * 3600)); // Mon 10:00:00
    try std.testing.expect(!isPeak(2 * 86400 + 6 * 3600)); // Sat 06:00
    try std.testing.expect(!isPeak(3 * 86400 + 7 * 3600)); // Sun 07:00
    try std.testing.expect(isPeak(8 * 86400 + 8 * 3600)); // Fri 08:00
}

var fetch_calls: usize = 0;

fn countingFetch(a: Allocator, io: Io, key: []const u8, timeout_ms: i64) anyerror![]const u8 {
    _ = a;
    _ = io;
    _ = key;
    _ = timeout_ms;
    fetch_calls += 1;
    return "not json";
}

test "a fresh attempt stamp stands the fetch down; no minimum always fetches" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &path_buf, io);
    // The key file, so key resolution succeeds without touching real state.
    const key_path = try std.fs.path.join(a, &.{ dir, "zai-key" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = key_path, .data = "sk-zai-test-key" });
    var env: std.process.Environ.Map = .init(a);
    try env.put(key_file_env, key_path);
    // A log old enough to ask for a refresh, and an attempt stamp from just now.
    try tmp.dir.writeFile(io, .{ .sub_path = log_name, .data = "1000\t" ++ win_7d ++ "=1@9000\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = attempt_name, .data = "" });

    fetch_calls = 0;
    try refreshUsing(a, io, &env, .{ .directory = dir, .min_attempt_age_s = 300 }, countingFetch);
    try std.testing.expectEqual(@as(usize, 0), fetch_calls);
    // `--refresh` (and the CLI) pass no minimum: the fetch runs and fails on
    // the payload, not on the stamp.
    try std.testing.expectError(error.BadPayload, refreshUsing(a, io, &env, .{ .directory = dir }, countingFetch));
    try std.testing.expectEqual(@as(usize, 1), fetch_calls);
}

test "the fetch sends the key in a header std.http writes and follows no redirect" {
    var writer: Io.Writer = undefined;
    const uri: std.Uri = undefined;
    const auth = [_]std.http.Header{.{ .name = "Authorization", .value = "sk-zai-test-key" }};
    const opts = fetchOptions(&writer, uri, &auth);
    // std.http never sends privileged_headers; a key there is a key not sent.
    try std.testing.expectEqual(@as(usize, 0), opts.privileged_headers.len);
    // The very slice the caller built, not a copy that could drift.
    try std.testing.expectEqual(auth[0].name.ptr, opts.extra_headers[0].name.ptr);
    try std.testing.expectEqualStrings("Authorization", opts.extra_headers[0].name);
    try std.testing.expectEqualStrings("sk-zai-test-key", opts.extra_headers[0].value);
    const redirects = opts.redirect_behavior;
    try std.testing.expectEqual(@as(@TypeOf(redirects), .unhandled), redirects);
}

test "the default ratio comes from the plan's credit limits" {
    try std.testing.expectApproxEqAbs(@as(f64, 0.2), defaultRatio("lite"), 1e-9);
    // Lite is the only plan whose limits gaze has observed; an unknown level
    // (or none at all yet) borrows lite's shape rather than an invented number.
    try std.testing.expectEqual(defaultRatio("lite"), defaultRatio("pro"));
    try std.testing.expectEqual(defaultRatio("lite"), defaultRatio(""));
}

test "parseArgs validates flags and timeout" {
    const def = (try parseArgs(&.{})).?;
    try std.testing.expectEqual(@as(i64, 15_000), def.timeout_ms);
    const custom = (try parseArgs(&.{ "--directory", "D:\\q", "--timeout", "7.5", "--input", "r.json" })).?;
    try std.testing.expectEqualStrings("D:\\q", custom.directory.?);
    try std.testing.expectEqualStrings("r.json", custom.input.?);
    try std.testing.expectEqual(@as(i64, 7500), custom.timeout_ms);
    try std.testing.expect((try parseArgs(&.{"--help"})) == null);
    try std.testing.expectError(error.InvalidTimeout, parseArgs(&.{ "--timeout", "0" }));
    try std.testing.expectError(error.MissingArgument, parseArgs(&.{"--directory"}));
    try std.testing.expectError(error.UnknownArgument, parseArgs(&.{ "--wat", "x" }));
}

fn expectNoTmp(io: Io, dir: Io.Dir) !void {
    var it = dir.iterate();
    while (try it.next(io)) |e| try std.testing.expect(!std.mem.endsWith(u8, e.name, ".tmp"));
}
