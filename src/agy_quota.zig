//! Explicit Agy quota collection, never called by the status-line render path.
//! Agy owns authentication and quota fetching; this module launches a hidden
//! Agy session long enough for its statusLine hook to emit a quota payload.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const quota = @import("quota.zig");
const cache = @import("cache.zig");
const main = @import("main.zig");

pub const usage =
    \\gaze agy-quota [options]
    \\  --timeout <seconds>  positive deadline (default 15)
    \\  --agy <path>         Agy executable (default agy)
    \\  --directory <path>   override GAZE_QUOTA_DIR
    \\  --input <file>       record a saved statusLine payload
    \\  -h, --help           this text
    \\
    \\Starts a hidden Agy session until its statusLine reports quota, then exits.
    \\Writes quota-agy.log through gaze's writer.
    \\
;

pub const Options = struct {
    agy: []const u8 = "agy",
    directory: ?[]const u8 = null,
    input: ?[]const u8 = null,
    timeout_ms: i64 = 15_000,
};

var dump_seq: std.atomic.Value(u32) = .init(0);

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
        try Io.File.stderr().writeStreamingAll(io, usage);
        std.process.exit(2);
    } orelse {
        try Io.File.stdout().writeStreamingAll(io, usage);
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
    Io.File.stderr().writeStreamingAll(io, line) catch {};
}

pub fn refresh(a: Allocator, io: Io, env: *const std.process.Environ.Map, opts: Options) !void {
    const directory = opts.directory orelse try quota.stateDir(a, env);
    if (opts.input) |path| {
        const raw = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20));
        const now = cache.nowSeconds(io);
        if (!try tryRecordPayload(a, io, directory, raw, now, 0)) return error.NoQuotaInPayload;
        return;
    }

    const tmp_dir = main.tmpDir(env);
    const seq = dump_seq.fetchAdd(1, .monotonic);
    const dump_path = try std.fmt.allocPrint(a, "{s}{c}gaze-agy-quota-{d}-{d}.json", .{
        tmp_dir,
        std.fs.path.sep,
        cache.nowSeconds(io),
        seq,
    });
    defer Io.Dir.cwd().deleteFile(io, dump_path) catch {};

    var child_env = try env.clone(a);
    defer child_env.deinit();
    try child_env.put("GAZE_DUMP_PAYLOAD", dump_path);
    try child_env.put("GAZE_QUOTA_DIR", directory);

    var child = try std.process.spawn(io, .{
        .argv = &.{opts.agy},
        .environ_map = &child_env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .create_no_window = true,
    });
    defer child.kill(io);

    const poll_ms: i64 = 50;
    var elapsed_ms: i64 = 0;
    while (elapsed_ms < opts.timeout_ms) : (elapsed_ms += poll_ms) {
        if (Io.Dir.cwd().readFileAlloc(io, dump_path, a, .limited(1 << 20)) catch null) |raw| {
            const now = cache.nowSeconds(io);
            if (try tryRecordPayload(a, io, directory, raw, now, 5)) return;
        }
        try io.sleep(.fromMilliseconds(poll_ms), .awake);
    }
    return error.AgyTimeout;
}

fn tryRecordPayload(
    a: Allocator,
    io: Io,
    directory: []const u8,
    raw: []const u8,
    now: i64,
    min_interval_s: i64,
) !bool {
    if (raw.len == 0) return false;
    const json = if (std.mem.startsWith(u8, raw, "\xef\xbb\xbf")) raw[3..] else raw;
    const parsed = std.json.parseFromSlice(std.json.Value, a, json, .{}) catch return false;
    defer parsed.deinit();

    var win_buf: [quota.max_windows]quota.Window = undefined;
    const q = main.collectQuota(parsed.value, &win_buf, now);
    if (!std.mem.eql(u8, q.source, "agy") or !hasUsableWindow(q.windows)) return false;

    quota.record(a, io, directory, .{ .source = "agy", .now = now, .windows = q.windows }, min_interval_s);
    const log_path = try std.fs.path.join(a, &.{ directory, "quota-agy.log" });
    const ts = quota.lastLogTime(io, log_path) orelse return error.SampleNotRecorded;
    if (@abs(@as(i128, now) - ts) > 310) return error.SampleNotRecorded;
    return true;
}

fn hasUsableWindow(windows: []const quota.Window) bool {
    for (windows) |w| {
        if (w.pct != quota.absent or w.reset != quota.absent) return true;
    }
    return false;
}

test "parseArgs validates flags and timeout" {
    const def = (try parseArgs(&.{})).?;
    try std.testing.expectEqualStrings("agy", def.agy);
    try std.testing.expectEqual(@as(i64, 15_000), def.timeout_ms);

    const custom = (try parseArgs(&.{ "--agy", "custom-agy", "--timeout", "7.5", "--directory", "D:\\q" })).?;
    try std.testing.expectEqualStrings("custom-agy", custom.agy);
    try std.testing.expectEqual(@as(i64, 7500), custom.timeout_ms);
    try std.testing.expectEqualStrings("D:\\q", custom.directory.?);

    try std.testing.expect((try parseArgs(&.{"--help"})) == null);
    try std.testing.expectError(error.InvalidTimeout, parseArgs(&.{ "--timeout", "0" }));
    try std.testing.expectError(error.MissingArgument, parseArgs(&.{"--agy"}));
}

test "tryRecordPayload records Agy quota and rejects non-Agy payloads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path_buf[0..try tmp.dir.realPath(io, &path_buf)];

    try std.testing.expect(!try tryRecordPayload(a, io, dir, "{\"rate_limits\":{\"five_hour\":{\"used_percentage\":10}}}", 1000, 0));
    try std.testing.expect(!try tryRecordPayload(a, io, dir, "{\"quota\":{}}", 1000, 0));

    const payload = "{\"quota\":{\"gemini-5h\":{\"remaining_fraction\":0.66,\"reset_time\":10000}}}";
    try std.testing.expect(try tryRecordPayload(a, io, dir, payload, 1000, 0));
    const log = try tmp.dir.readFileAlloc(io, "quota-agy.log", a, .limited(4096));
    try std.testing.expectEqualStrings("1000\tgemini-5h=34@10000\n", log);
}
