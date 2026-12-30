//! Scheduled quota alerts and the Claude UserPromptSubmit inbox.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const cache = @import("cache.zig");
const hoot = @import("hoot.zig");
const quota = @import("quota.zig");
const report = @import("quota_report.zig");
const sources = @import("sources.zig");
const stdio = @import("stdio.zig");

pub const usage =
    \\gaze quota-alerts check   check quota logs after the collectors (every minute)
    \\gaze quota-alerts inbox   UserPromptSubmit hook, once per active refill per session
    \\
    \\Check hoots on early weekly drops of at least 20 points and on unconfirmed
    \\readings. Codex, Agy and Z AI use collector answers. Claude uses reconciled logs.
    \\The status line marks active refills as "refill:<tool>".
    \\Uses GAZE_QUOTA_DIR, GAZE_SOURCES and the GAZE_QUOTA_NOW test clock.
    \\
;

const Tool = enum {
    claude,
    codex,
    agy,
    zai,

    fn label(self: Tool) []const u8 {
        return switch (self) {
            .claude => "Claude",
            .codex => "Codex",
            .agy => "Antigravity (agy)",
            .zai => "Z AI (zai)",
        };
    }

    fn weekly(self: Tool, name: []const u8) bool {
        return switch (self) {
            .claude => std.mem.eql(u8, name, "7d"),
            .codex => std.mem.eql(u8, name, "7d") or std.mem.endsWith(u8, name, ".7d"),
            .agy => std.mem.endsWith(u8, name, "-weekly"),
            .zai => std.mem.eql(u8, name, "zai-7d"),
        };
    }
};
const tools = std.enums.values(Tool);
const state_name = "quota-alerts.state";
const state_version = 2;
// Includes 256 escaped 128-byte session IDs and their u64 delivery IDs.
// Even 65 active windows marked seen by every session fit under 512 KiB.
const state_limit = 2 * 1024 * 1024;
const log_chunk_size = 64 * 1024;
const max_sessions = 256;
const session_limit = 128;
const stale_s = 30 * 60;
const confirm_delay_s = 5 * 60;
const outage_s = confirm_delay_s + 60;
const refill_drop = 20;
const expiry_pct = 80;

const Cursor = struct { offset: u64, length: usize, fingerprint: u64 };
const Source = struct {
    cursor: ?Cursor = null,
    missing_since: ?i64 = null,
    windows: []quota.Window = &.{},
    observed: ?i64 = null,
    failing_since: ?i64 = null,
    warned: bool = false,
};
const Seen = struct { session: []const u8, ids: []const u64 = &.{} };
pub const Event = struct {
    id: u64,
    tool: Tool,
    window: []const u8,
    from: i64,
    to: i64,
    reset: i64,
    reset_unknown: bool = false,

    fn active(self: Event, now: i64) bool {
        return self.reset > now;
    }

    fn message(self: Event, a: Allocator) ![]const u8 {
        const ends = if (self.reset_unknown) "Reset time unknown." else try std.fmt.allocPrint(a, "Quota ends {s} UTC.", .{try report.fmtAt(a, self.reset, 0)});
        return std.fmt.allocPrint(a, "{s} weekly quota ({s}) refilled from {d}% to {d}% used. {s}", .{
            self.tool.label(), self.window, self.from, self.to, ends,
        });
    }
};
const State = struct {
    version: u8,
    checked_at: i64,
    awake_at: ?i64,
    serial: u64,
    source: [tools.len]Source,
    events: []Event,
    seen: []Seen,
};

fn load(a: Allocator, io: Io, dir: Io.Dir) !?State {
    const data = dir.readFileAlloc(io, state_name, a, .limited(state_limit)) catch |err| switch (err) {
        error.FileNotFound, error.StreamTooLong => return null,
        else => return err,
    };
    const end = std.mem.indexOfScalar(u8, data[0..@min(data.len, 17)], '\n') orelse return null;
    const fingerprint = std.fmt.parseInt(u64, data[0..end], 16) catch return null;
    const body = data[end + 1 ..];
    if (std.hash.Wyhash.hash(0, body) != fingerprint) return null;
    const state = std.json.parseFromSliceLeaky(State, a, body, .{}) catch return null;
    if (state.version != state_version or state.checked_at < 0 or state.seen.len > max_sessions) return null;
    if (state.awake_at) |at| if (at < 0) return null;
    var previous_id: u64 = 0;
    for (state.events) |event| {
        if (event.id <= previous_id or event.id > state.serial or event.reset <= 0 or
            event.from < refill_drop or event.from > 100 or event.to < 0 or event.to >= expiry_pct or event.from - event.to < refill_drop or
            !validWindow(event.window) or !event.tool.weekly(event.window)) return null;
        previous_id = event.id;
    }
    for (tools, state.source) |tool, source| {
        for (source.windows) |window| {
            if (!validWindow(window.name) or window.pct < 0 or window.pct > 100 or
                (tool != .claude and window.observed_at < 0)) return null;
        }
        if (source.missing_since) |at| if (at < 0) return null;
        if (source.observed) |at| if (at < 0) return null;
        if (source.failing_since) |at| if (at < 0) return null;
    }
    for (state.seen) |seen| {
        if (!validSession(seen.session)) return null;
        for (seen.ids) |id| if (id == 0 or id > state.serial) return null;
    }
    return state;
}

fn validWindow(name: []const u8) bool {
    var safe: [quota.max_name_len]u8 = undefined;
    return std.mem.eql(u8, name, quota.writeName(&safe, name) catch return false);
}

fn validSession(session: []const u8) bool {
    if (session.len == 0 or session.len > session_limit) return false;
    for (session) |c| if (std.ascii.isControl(c)) return false;
    return true;
}

fn save(a: Allocator, io: Io, dir: Io.Dir, state: State) !void {
    const data = try std.json.Stringify.valueAlloc(a, state, .{});
    var header: [17]u8 = undefined;
    const checksum = try std.fmt.bufPrint(&header, "{x}\n", .{std.hash.Wyhash.hash(0, data)});
    if (data.len + checksum.len >= state_limit) return error.StateTooLarge;
    var file = try dir.createFileAtomic(io, state_name, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, checksum);
    try file.file.writeStreamingAll(io, data);
    try file.replace(io);
}

fn lock(io: Io, dir: Io.Dir) !Io.File {
    // The lock stays in place while the data file is atomically replaced.
    return dir.createFile(io, "quota-alerts.lock", .{ .truncate = false, .lock = .exclusive });
}

pub fn active(a: Allocator, io: Io, path: []const u8, now: i64, enabled: sources.Sources) []const Event {
    const dir = Io.Dir.cwd().openDir(io, path, .{}) catch return &.{};
    defer dir.close(io);
    const state = (load(a, io, dir) catch return &.{}) orelse return &.{};
    var count: usize = 0;
    for (state.events) |event| {
        if (!event.active(now) or !enabled.allows(@tagName(event.tool))) continue;
        state.events[count] = event;
        count += 1;
    }
    return state.events[0..count];
}

const Note = struct { level: []const u8, message: []const u8 };
const Notify = *const fn (Allocator, Io, []const u8, []const u8, []const u8) void;

fn check(a: Allocator, io: Io, path: []const u8, now: i64, awake: ?i64, enabled: sources.Sources, notify: Notify) !void {
    const dir = try Io.Dir.cwd().openDir(io, path, .{});
    defer dir.close(io);
    const notes = try update(a, io, dir, now, awake, enabled);
    for (notes) |note| notify(a, io, note.message, "gaze", note.level);
}

fn update(a: Allocator, io: Io, dir: Io.Dir, now: i64, awake: ?i64, enabled: sources.Sources) ![]const Note {
    const held = try lock(io, dir);
    defer held.close(io);
    const old = try load(a, io, dir);
    var state = old orelse State{ .version = state_version, .checked_at = now, .awake_at = awake, .serial = 0, .source = @splat(.{}), .events = &.{}, .seen = &.{} };
    if (now < 0) return &.{};
    const gap = now - state.checked_at;
    const resumed = if (awake != null and state.awake_at != null)
        awake.? < state.awake_at.? or gap - (awake.? - state.awake_at.?) > 2
    else
        false;
    var events = std.ArrayList(Event).fromOwnedSlice(state.events);
    var notes: std.ArrayList(Note) = .empty;
    for (tools, &state.source) |tool, *source| {
        if (!enabled.allows(@tagName(tool))) continue;
        var next = source.*;
        next.windows = try a.dupe(quota.Window, source.windows);
        var next_events = std.ArrayList(Event).fromOwnedSlice(try a.dupe(Event, events.items));
        var serial = state.serial;
        const note_count = notes.items.len;
        if (resumed or gap < 0 or gap > outage_s) next.failing_since = null;
        replay(a, io, dir, tool, now, if (old != null) state.checked_at else null, &next, &next_events, &serial, &notes) catch {
            notes.shrinkRetainingCapacity(note_count);
            continue;
        };
        source.* = next;
        events = next_events;
        state.serial = serial;
    }
    state.checked_at = now;
    state.awake_at = awake;
    state.events = events.items;
    state.seen = try pruneSeen(a, state);
    try save(a, io, dir, state);
    return notes.items;
}

fn dropTool(events: *std.ArrayList(Event), tool: Tool) void {
    var i: usize = 0;
    while (i < events.items.len) {
        if (events.items[i].tool != tool) i += 1 else _ = events.orderedRemove(i);
    }
}

fn hasSeen(seen: Seen, id: u64) bool {
    return std.mem.indexOfScalar(u64, seen.ids, id) != null;
}

fn pruneSeen(a: Allocator, state: State) ![]Seen {
    var count: usize = 0;
    for (state.seen) |seen| {
        var ids: std.ArrayList(u64) = .empty;
        for (state.events) |event| {
            if (hasSeen(seen, event.id)) try ids.append(a, event.id);
        }
        if (ids.items.len == 0) continue;
        state.seen[count] = .{ .session = seen.session, .ids = ids.items };
        count += 1;
    }
    return state.seen[0..count];
}

fn validCursor(io: Io, file: Io.File, size: u64, cursor: Cursor) !bool {
    if (cursor.offset > size or cursor.length == 0 or cursor.length > quota.max_line or cursor.length > cursor.offset)
        return false;
    var buf: [quota.max_line]u8 = undefined;
    const line = buf[0..cursor.length];
    const start = cursor.offset - cursor.length;
    if (start != 0) {
        var separator: [1]u8 = undefined;
        if (try file.readPositionalAll(io, &separator, start - 1) != 1 or separator[0] != '\n') return false;
    }
    return try file.readPositionalAll(io, line, start) == line.len and line[line.len - 1] == '\n' and
        std.hash.Wyhash.hash(0, line) == cursor.fingerprint;
}

fn replay(
    a: Allocator,
    io: Io,
    dir: Io.Dir,
    tool: Tool,
    now: i64,
    previous_check: ?i64,
    source: *Source,
    events: *std.ArrayList(Event),
    serial: *u64,
    notes: *std.ArrayList(Note),
) !void {
    const name = switch (tool) {
        inline else => |t| "quota-" ++ @tagName(t) ++ ".log",
    };
    const file = dir.openFile(io, name, .{ .allow_directory = false }) catch |err| switch (err) {
        error.FileNotFound => {
            if (source.cursor == null and source.missing_since == null) source.missing_since = now;
            source.failing_since = null;
            return;
        },
        else => return err,
    };
    defer file.close(io);
    const size = (try file.stat(io)).size;
    const saved_cursor = source.cursor;
    const found_cursor = if (saved_cursor) |saved| try validCursor(io, file, size, saved) else false;
    if (saved_cursor != null and !found_cursor) {
        dropTool(events, tool);
        source.* = .{};
    }
    const first_seen_after = if (saved_cursor != null or previous_check == null) null else source.missing_since orelse previous_check;
    var offset = if (found_cursor) source.cursor.?.offset else 0;
    var chunk: [log_chunk_size]u8 = undefined;
    var reader = file.reader(io, &chunk);
    try reader.seekTo(offset);
    var windows = std.ArrayList(quota.Window).fromOwnedSlice(source.windows);
    var names: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer names.deinit(a);
    for (windows.items) |w| try names.put(a, w.name, w.name);
    while (offset < size) {
        const line = reader.interface.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => break,
            error.StreamTooLong => {
                offset += reader.interface.discardDelimiterInclusive('\n') catch |skip_err| switch (skip_err) {
                    error.EndOfStream => break,
                    else => return skip_err,
                };
                continue;
            },
            else => return err,
        };
        offset += line.len;
        if (offset > size) break;
        if (line.len > quota.max_line) continue;
        source.cursor = .{ .offset = offset, .length = line.len, .fingerprint = std.hash.Wyhash.hash(0, line) };
        var raw: [quota.max_windows]quota.Window = undefined;
        const row = report.parseNamedLine(line[0 .. line.len - 1], @tagName(tool), tool != .claude, &raw) orelse continue;
        const announce = found_cursor or (first_seen_after != null and row.now >= first_seen_after.?);
        var reconciled: [quota.max_windows]quota.Window = undefined;
        const current = if (tool == .claude)
            quota.reconcileSample(row, windows.items, &reconciled).windows
        else
            row.windows;
        // Names must survive the next read of the reusable chunk.
        var answers: [quota.max_windows]quota.Window = undefined;
        var answered: usize = 0;
        for (current) |w| {
            if (tool != .claude) if (findWindow(windows.items, w.name)) |old| if (outdated(old, w, row.now)) continue;
            const answer = &answers[answered];
            answered += 1;
            const entry = try names.getOrPut(a, w.name);
            if (!entry.found_existing) {
                entry.value_ptr.* = try a.dupe(u8, w.name);
                entry.key_ptr.* = entry.value_ptr.*;
            }
            answer.* = w;
            answer.name = entry.value_ptr.*;
            if (tool == .claude) continue;
            answer.observed_at = row.now;
            answer.answered_reset = w.reset;
            if (findWindow(windows.items, w.name)) |old| {
                if (old.reset > row.now and w.reset > row.now and
                    @abs(@as(i128, w.reset) - old.reset) <= quota.reset_tolerance_s)
                    answer.reset = old.reset;
            }
        }
        const readings = answers[0..answered];
        if (announce and readings.len != 0) try applyRow(a, tool, row.now, windows.items, readings, events, serial, notes);

        if (tool == .claude) {
            windows.clearRetainingCapacity();
        } else if (readings.len != 0) {
            var i: usize = 0;
            while (i < windows.items.len) {
                const w = windows.items[i];
                const reset = w.answered_reset orelse w.reset;
                if (reset != quota.absent and reset <= row.now and findWindow(readings, w.name) == null) {
                    _ = windows.orderedRemove(i);
                } else i += 1;
            }
        }
        for (readings) |w| {
            for (windows.items) |*previous| {
                if (!std.mem.eql(u8, previous.name, w.name)) continue;
                previous.* = w;
                break;
            } else try windows.append(a, w);
        }
        if (tool == .claude or readings.len == 0) continue;
        var oldest = row.now;
        for (windows.items) |w| oldest = @min(oldest, w.observed_at);
        const confirmed = oldest > (source.observed orelse -1) or readings.len == windows.items.len;
        source.observed = oldest;
        if (confirmed and row.now - oldest < stale_s) {
            source.warned = false;
            source.failing_since = null;
        }
    }
    source.windows = windows.items;
    if (source.cursor != null) source.missing_since = null;
    if (source.cursor == null and source.missing_since == null) source.missing_since = previous_check orelse now;
    if (tool != .claude and source.cursor != null) {
        // Start monitoring at discovery when the log has no collector answers.
        // Session and legacy timestamps supply no evidence of confirmation.
        const observed = source.observed orelse now;
        source.observed = observed;
        try checkConfirmation(a, tool, now, observed, source, notes);
    }
    var i: usize = 0;
    while (i < events.items.len) {
        const event = events.items[i];
        if (event.tool == tool and !event.active(now)) {
            _ = events.orderedRemove(i);
        } else i += 1;
    }
}

/// A server can keep serving the week before a refill for a few minutes. A
/// running window's reset never moves back, so such an answer is skipped until
/// nothing newer has been answered for `stale_s`.
fn outdated(old: quota.Window, w: quota.Window, at: i64) bool {
    const reset = old.answered_reset orelse old.reset;
    return w.reset > at and reset -| w.reset > quota.reset_tolerance_s and at - old.observed_at < stale_s;
}

fn applyRow(
    a: Allocator,
    tool: Tool,
    at: i64,
    previous: []const quota.Window,
    current: []const quota.Window,
    events: *std.ArrayList(Event),
    serial: *u64,
    notes: *std.ArrayList(Note),
) !void {
    // Expire before inspecting changes. A later reset can extend a still
    // running week, but cannot bring back an event whose reset already passed.
    var i: usize = 0;
    while (i < events.items.len) {
        const event = &events.items[i];
        if (event.tool == tool) {
            const window = findWindow(current, event.window);
            if (!event.active(at) or (window != null and window.?.pct >= expiry_pct)) {
                _ = events.orderedRemove(i);
                continue;
            }
            // Inside the reset's jitter allowance a later reset can already
            // describe the next week. Let this event end on its old reset.
            if (window) |w| if (w.reset > at and (event.reset_unknown or event.reset - at > quota.reset_tolerance_s)) {
                event.reset = w.reset;
                event.reset_unknown = false;
            };
        }
        i += 1;
    }
    for (current) |window| {
        if (!tool.weekly(window.name)) continue;
        const unknown = tool == .zai and window.reset == quota.absent and window.pct == 0;
        if (!unknown and window.reset <= at) continue;
        const old = findWindow(previous, window.name) orelse continue;
        if ((old.answered_reset orelse old.reset) -| quota.reset_tolerance_s <= at or old.pct - window.pct < refill_drop) continue;
        if (!unknown and @as(i128, window.reset) - old.reset < -quota.reset_tolerance_s) continue;
        serial.* = try std.math.add(u64, serial.*, 1);
        const event = Event{ .id = serial.*, .tool = tool, .window = window.name, .from = old.pct, .to = window.pct, .reset = if (unknown) at +| (7 * 86400) else window.reset, .reset_unknown = unknown };
        try notes.append(a, .{ .level = "alert", .message = try event.message(a) });
        if (window.pct < expiry_pct) {
            for (events.items, 0..) |existing, index| {
                if (existing.tool == tool and std.mem.eql(u8, existing.window, window.name)) {
                    _ = events.orderedRemove(index);
                    break;
                }
            }
            try events.append(a, event);
        }
    }
}

fn findWindow(windows: []const quota.Window, name: []const u8) ?quota.Window {
    for (windows) |w| if (std.mem.eql(u8, w.name, name)) return w;
    return null;
}

fn checkConfirmation(a: Allocator, tool: Tool, now: i64, observed: i64, source: *Source, notes: *std.ArrayList(Note)) !void {
    if (now - observed < stale_s) {
        source.failing_since = null;
        return;
    }
    const since = source.failing_since orelse {
        source.failing_since = now;
        return;
    };
    if (source.warned or now - since < confirm_delay_s) return;
    source.warned = true;
    try notes.append(a, .{
        .level = "warn",
        .message = try std.fmt.allocPrint(a, "{s} quota reading has been unconfirmed for {d} minutes.", .{
            tool.label(), @divTrunc(now - observed, 60),
        }),
    });
}

fn readSession(a: Allocator, input: *Io.Reader) ![]const u8 {
    // The prompt can be large. Stream past it and keep only the session id.
    var json = std.json.Reader.init(a, input);
    defer json.deinit();
    const payload = try std.json.parseFromTokenSourceLeaky(struct { session_id: []const u8 }, a, &json, .{
        .ignore_unknown_fields = true,
        .max_value_len = session_limit,
    });
    return payload.session_id;
}

fn inbox(a: Allocator, io: Io, path: []const u8, now: i64, session: []const u8, enabled: sources.Sources) ![]const u8 {
    if (!validSession(session)) return "";
    const dir = try Io.Dir.cwd().openDir(io, path, .{});
    defer dir.close(io);
    const held = try lock(io, dir);
    defer held.close(io);
    var state = (try load(a, io, dir)) orelse return "";
    var seen = std.ArrayList(Seen).fromOwnedSlice(try pruneSeen(a, state));
    const index = for (seen.items, 0..) |mark, i| {
        if (std.mem.eql(u8, mark.session, session)) break i;
    } else seen.items.len;
    const mark = if (index < seen.items.len) seen.items[index] else Seen{ .session = session };
    var output: std.Io.Writer.Allocating = .init(a);
    var delivered: std.ArrayList(u64) = .empty;
    try delivered.appendSlice(a, mark.ids);
    for (state.events) |event| {
        if (hasSeen(mark, event.id) or !event.active(now) or !enabled.allows(@tagName(event.tool))) continue;
        try output.writer.print("{s} Inform the user, propose fitting `may` items for {s}, and wait for the user's go. Start nothing.\n", .{
            try event.message(a), event.tool.label(),
        });
        try delivered.append(a, event.id);
    }
    if (output.written().len == 0) return "";
    if (index < seen.items.len) _ = seen.orderedRemove(index);
    if (seen.items.len == max_sessions) _ = seen.orderedRemove(0);
    try seen.append(a, .{ .session = session, .ids = delivered.items });
    state.seen = seen.items;
    try save(a, io, dir, state);
    return output.written();
}

extern "kernel32" fn QueryUnbiasedInterruptTime(ticks: *u64) callconv(.winapi) std.os.windows.BOOL;

fn awakeSeconds(io: Io) ?i64 {
    if (@import("builtin").os.tag == .windows) {
        // Zig's Windows awake clock uses QPC, which includes suspended time.
        var ticks: u64 = undefined;
        if (!QueryUnbiasedInterruptTime(&ticks).toBool()) return null;
        return @intCast(ticks / (std.time.ns_per_s / 100));
    }
    const ts = Io.Timestamp.now(io, .awake);
    return std.math.cast(i64, @divTrunc(ts.nanoseconds, std.time.ns_per_s));
}

pub fn run(init: std.process.Init, args: []const []const u8) void {
    const io = init.io;
    if (args.len != 1 or (!std.mem.eql(u8, args[0], "check") and !std.mem.eql(u8, args[0], "inbox"))) {
        stdio.write(io, usage) catch {};
        return;
    }
    const a = init.arena.allocator();
    const env = init.environ_map;
    const path = quota.stateDir(a, env) catch return;
    const clock_override = env.get("GAZE_QUOTA_NOW");
    const now = if (clock_override) |raw| std.fmt.parseInt(i64, raw, 10) catch return else cache.nowSeconds(io);
    const enabled = sources.parse(a, env.get(sources.env_name)) catch return;
    if (std.mem.eql(u8, args[0], "check")) {
        check(a, io, path, now, if (clock_override == null) awakeSeconds(io) else null, enabled, hoot.send) catch {};
        return;
    }
    const stdin = Io.File.stdin();
    if (stdin.isTty(io) catch false) return;
    var buffer: [4096]u8 = undefined;
    var reader = stdin.readerStreaming(io, &buffer);
    const session = readSession(a, &reader.interface) catch return;
    const output = inbox(a, io, path, now, session, enabled) catch return;
    if (output.len > 0) stdio.write(io, output) catch {};
}

const TestLog = struct {
    tmp: std.testing.TmpDir,
    path: []const u8,
    a: Allocator,
    const io = std.testing.io;

    fn init(a: Allocator) !TestLog {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const path = try tmp.dir.realPathFileAlloc(io, ".", a);
        notes_len = 0;
        return .{ .tmp = tmp, .path = path, .a = a };
    }

    fn write(self: TestLog, tool: Tool, data: []const u8) !void {
        const name = try std.fmt.allocPrint(self.a, "quota-{s}.log", .{@tagName(tool)});
        try self.tmp.dir.writeFile(io, .{ .sub_path = name, .data = data });
    }

    fn writeAnswers(self: TestLog, tool: Tool, data: []const u8) !void {
        var out: Io.Writer.Allocating = .init(self.a);
        var lines = std.mem.tokenizeScalar(u8, data, '\n');
        while (lines.next()) |line| {
            try out.writer.writeAll(line);
            var fields = std.mem.tokenizeScalar(u8, line, ' ');
            _ = fields.next();
            while (fields.next()) |field| {
                if (field[0] != '!') try out.writer.print(" {s}{s}", .{ quota.answer_prefix, field });
            }
            try out.writer.writeByte('\n');
        }
        try self.write(tool, out.written());
    }

    fn tick(self: TestLog, now: i64) !void {
        try check(self.a, io, self.path, now, null, .{}, recordNote);
    }

    fn messages(self: TestLog, now: i64, session: []const u8) ![]const u8 {
        const raw = try std.json.Stringify.valueAlloc(self.a, .{ .session_id = session, .prompt = "hello" }, .{});
        var input = Io.Reader.fixed(raw);
        return inbox(self.a, io, self.path, now, try readSession(self.a, &input), .{});
    }
};
var test_notes: [8]Note = undefined;
var notes_len: usize = 0;

fn recordNote(a: Allocator, io: Io, message: []const u8, tag: []const u8, level: []const u8) void {
    _ = a;
    _ = io;
    std.debug.assert(std.mem.eql(u8, tag, "gaze"));
    test_notes[notes_len] = .{ .message = message, .level = level };
    notes_len += 1;
}

test "weekly refill threshold, reset jitter and scheduled boundary" {
    const cases = [_]struct { first: []const u8, next: []const u8, count: usize }{
        .{ .first = "1000 7d=70@5000\n", .next = "1100 7d=50@5000 !direct\n", .count = 1 },
        .{ .first = "1000 7d=70@5000\n", .next = "1100 7d=50@6000\n", .count = 1 },
        .{ .first = "1000 7d=70@1100\n", .next = "1100 7d=50@6000\n", .count = 0 },
        .{ .first = "1000 7d=70@1220\n", .next = "1100 7d=50@6000\n", .count = 0 },
        .{ .first = "1000 7d=70@5000\n", .next = "1100 7d=51@5000 !direct\n", .count = 0 },
        .{ .first = "1000 5h=70@5000\n", .next = "1100 5h=0@5000 !direct\n", .count = 0 },
        .{ .first = "1000 7d=70@5000\n", .next = "1100 7d=20@4880\n", .count = 1 },
        .{ .first = "1000 7d=70@5000\n", .next = "1100 7d=20@4879\n", .count = 0 },
        .{ .first = "1000 fast.7d=70@5000\n", .next = "1100 fast.7d=20@5000 !direct\n", .count = 1 },
        .{ .first = "1000 7d=70@5000\n", .next = "1000 7d=20@5000 !direct\n", .count = 1 },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var fixture = try TestLog.init(arena.allocator());
        defer fixture.tmp.cleanup();
        try fixture.writeAnswers(.codex, case.first);
        try fixture.tick(1000);
        try fixture.writeAnswers(.codex, try std.mem.concat(fixture.a, u8, &.{ case.first, case.next }));
        try fixture.tick(1100);
        try fixture.tick(1101);
        try std.testing.expectEqual(case.count, notes_len);
    }
}

test "answers that flip back to the week before a refill add no second alert" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fixture = try TestLog.init(arena.allocator());
    defer fixture.tmp.cleanup();
    const before = "1000 7d=81@500000\n";
    const flips = before ++ "1060 7d=0@600000\n1120 7d=81@500000\n1180 7d=0@600120\n1240 7d=81@500000\n1300 7d=0@600240\n";
    try fixture.writeAnswers(.codex, before);
    try fixture.tick(1000);
    try fixture.writeAnswers(.codex, flips);
    try fixture.tick(1300);
    try std.testing.expectEqual(@as(usize, 1), notes_len);
    try std.testing.expectEqual(@as(usize, 1), active(fixture.a, TestLog.io, fixture.path, 1300, .{}).len);
    // An old week that stays for half an hour is the real one again.
    try fixture.writeAnswers(.codex, flips ++ "3099 7d=81@500000\n");
    try fixture.tick(3099);
    try std.testing.expectEqual(@as(usize, 1), active(fixture.a, TestLog.io, fixture.path, 3099, .{}).len);
    try fixture.writeAnswers(.codex, flips ++ "3099 7d=81@500000\n3100 7d=81@500000\n");
    try fixture.tick(3100);
    try std.testing.expectEqual(@as(usize, 0), active(fixture.a, TestLog.io, fixture.path, 3100, .{}).len);
    try std.testing.expectEqual(@as(usize, 1), notes_len);
}

test "inbox delivers each refill once to each session and expires on usage or reset" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fixture = try TestLog.init(arena.allocator());
    defer fixture.tmp.cleanup();
    const before = "1000 gemini-weekly=90@5000\n";
    const refill = before ++ "1100 gemini-weekly=55@5000 !direct\n";
    const again = refill ++ "1200 gemini-weekly=35@5500\n";
    try fixture.writeAnswers(.agy, before);
    try fixture.tick(1000);
    try fixture.writeAnswers(.agy, refill);
    try fixture.tick(1100);
    try std.testing.expectEqual(@as(usize, 1), notes_len);
    try std.testing.expectEqualStrings("alert", test_notes[0].level);
    try std.testing.expect(std.mem.indexOf(u8, test_notes[0].message, "from 90% to 55% used. Quota ends") != null);
    for ([_][]const u8{ "first", "second" }) |session| {
        const message = try fixture.messages(1100, session);
        try std.testing.expect(std.mem.indexOf(u8, message, "propose fitting `may` items") != null);
        try std.testing.expect(std.mem.endsWith(u8, message, "Start nothing.\n"));
        try std.testing.expectEqualStrings("", try fixture.messages(1100, session));
    }
    try fixture.writeAnswers(.agy, again);
    try fixture.tick(1200);
    try std.testing.expectEqual(@as(usize, 2), notes_len);
    try std.testing.expectEqual(@as(usize, 1), active(fixture.a, TestLog.io, fixture.path, 5000, .{}).len);
    try std.testing.expectEqual(@as(usize, 0), active(fixture.a, TestLog.io, fixture.path, 5500, .{}).len);
    try std.testing.expectEqualStrings("", try fixture.messages(5500, "after-reset"));
    try std.testing.expect(std.mem.indexOf(u8, try fixture.messages(1200, "first"), "from 55% to 35%") != null);
    try fixture.writeAnswers(.agy, again ++ "1300 gemini-weekly=80@5500\n");
    try fixture.tick(1300);
    try std.testing.expectEqual(@as(usize, 0), active(fixture.a, TestLog.io, fixture.path, 1300, .{}).len);
    try std.testing.expectEqualStrings("", try fixture.messages(1300, "after-80"));
    const third = again ++ "1300 gemini-weekly=80@5500\n1400 gemini-weekly=40@5500 !direct\n";
    try fixture.writeAnswers(.agy, third);
    try fixture.tick(1400);
    try fixture.writeAnswers(.agy, third ++ "5450 gemini-weekly=0@15000\n");
    try fixture.tick(5450);
    try std.testing.expectEqual(@as(usize, 3), notes_len);
    try std.testing.expectEqual(@as(usize, 1), active(fixture.a, TestLog.io, fixture.path, 5499, .{}).len);
    try std.testing.expectEqual(@as(usize, 0), active(fixture.a, TestLog.io, fixture.path, 5500, .{}).len);
}

test "first run and damaged state seed without replaying old refills" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fixture = try TestLog.init(arena.allocator());
    defer fixture.tmp.cleanup();
    const old_log = "1000 zai-7d=90@6000\n1100 zai-7d=45@6000 !direct\n";
    try fixture.writeAnswers(.zai, old_log);
    try fixture.tick(1100);
    try std.testing.expectEqualStrings("", try fixture.messages(1100, "session"));
    try fixture.writeAnswers(.zai, old_log ++ "1200 zai-7d=15@6000 !direct\n");
    try fixture.tmp.dir.writeFile(TestLog.io, .{ .sub_path = state_name, .data = "{\"version\":1,\"events\":[" });
    try std.testing.expectEqualStrings("", try fixture.messages(1200, "session"));
    try std.testing.expectEqual(@as(usize, 0), active(fixture.a, TestLog.io, fixture.path, 1200, .{}).len);
    try fixture.tick(1200);
    try fixture.tick(1201);
    try std.testing.expectEqual(@as(usize, 0), notes_len);
}

test "only answered windows confirm, and rollback does not clear a warning" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fixture = try TestLog.init(arena.allocator());
    defer fixture.tmp.cleanup();
    const io = TestLog.io;
    const weekly: quota.Window = .{ .name = "gemini-weekly", .pct = 60, .reset = 20000 };
    const short: quota.Window = .{ .name = "gemini-5h", .pct = 30, .reset = 20000 };
    const sample: quota.Sample = .{ .now = 1000, .source = "agy", .windows = &.{ short, weekly }, .direct = true };
    quota.record(fixture.a, io, fixture.path, sample, 300);
    try fixture.tick(1000);
    // An unchanged collector answer must be recorded even during deduplication.
    var next = sample;
    next.now = 1060;
    quota.record(fixture.a, io, fixture.path, next, 300);
    try fixture.tick(2800);
    try fixture.tick(2860);
    next.now = 3100;
    next.windows = &.{short};
    quota.record(fixture.a, io, fixture.path, next, 300);
    try fixture.tick(3159);
    try std.testing.expectEqual(@as(usize, 0), notes_len);
    try fixture.tick(3160);
    try std.testing.expectEqual(@as(usize, 1), notes_len);
    try std.testing.expectEqualStrings("warn", test_notes[0].level);
    try fixture.tick(2700);
    try fixture.tick(2860);
    next.now = 2960;
    next.windows = &.{weekly};
    next.direct = false;
    quota.record(fixture.a, io, fixture.path, next, 0);
    try fixture.tick(3160);
    try fixture.tick(3161);
    try std.testing.expectEqual(@as(usize, 1), notes_len);

    next.now = 3200;
    next.direct = true;
    next.windows = &.{ short, weekly };
    quota.record(fixture.a, io, fixture.path, next, 300);
    try fixture.tick(3200);
    try fixture.tick(5000);
    try fixture.tick(5300);
    try std.testing.expectEqual(@as(usize, 2), notes_len);
}

test "legacy direct markers and session rows cannot produce a collector refill" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fixture = try TestLog.init(arena.allocator());
    defer fixture.tmp.cleanup();
    const first = "1000 7d=90@9000 !direct\n";
    try fixture.write(.codex, first);
    try fixture.tick(1000);
    try fixture.write(.codex, first ++ "1060 7d=40@9000 !direct\n");
    try fixture.tick(1060);
    try fixture.tick(2800);
    try fixture.tick(3100);
    try std.testing.expectEqual(@as(usize, 1), notes_len);
    try std.testing.expectEqualStrings("warn", test_notes[0].level);
}

test "unconfirmed check skips Claude, missing logs, and disabled sources" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fixture = try TestLog.init(arena.allocator());
    defer fixture.tmp.cleanup();
    try fixture.write(.claude, "1000 7d=70@9000\n");
    try fixture.write(.codex, "1000 7d=70@9000\n");
    const enabled = try sources.parse(fixture.a, "claude,zai");
    for ([_]i64{ 2800, 3100 }) |now| try check(fixture.a, TestLog.io, fixture.path, now, null, enabled, recordNote);
    try std.testing.expectEqual(@as(usize, 0), notes_len);
}

test "the first failing check after sleep starts a new wait" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fixture = try TestLog.init(arena.allocator());
    defer fixture.tmp.cleanup();
    try fixture.writeAnswers(.codex, "1000 7d=70@9000\n");
    try check(fixture.a, TestLog.io, fixture.path, 2800, 1200, .{}, recordNote);
    try check(fixture.a, TestLog.io, fixture.path, 3100, 1210, .{}, recordNote);
    try std.testing.expectEqual(@as(usize, 0), notes_len);
    try check(fixture.a, TestLog.io, fixture.path, 3400, 1510, .{}, recordNote);
    try std.testing.expectEqual(@as(usize, 1), notes_len);
}

test "a source appearing after a check alerts on its new rows in append order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fixture = try TestLog.init(arena.allocator());
    defer fixture.tmp.cleanup();
    try fixture.tick(1000);
    const first = "1100 gemini-weekly=90@9900\n1200 gemini-weekly=40@9900 !direct\n";
    try fixture.writeAnswers(.agy, first);
    try fixture.tick(1250);
    try std.testing.expectEqual(@as(usize, 1), notes_len);
    // A confirmed rise followed by a refill stamped a second earlier.
    try fixture.writeAnswers(.agy, first ++ "1300 gemini-weekly=70@9900 !direct\n1299 gemini-weekly=30@9900 !direct\n");
    try fixture.tick(1300);
    try fixture.tick(1301);
    try std.testing.expectEqual(@as(usize, 2), notes_len);
    try std.testing.expectEqual(@as(i64, 30), active(fixture.a, TestLog.io, fixture.path, 1301, .{})[0].to);
}

test "session-first drops and stale redraws cannot change a collector refill" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fixture = try TestLog.init(arena.allocator());
    defer fixture.tmp.cleanup();
    const a = fixture.a;
    const io = TestLog.io;
    const full: quota.Window = .{ .name = "gemini-weekly", .pct = 90, .reset = 9000 };
    const refilled: quota.Window = .{ .name = "gemini-weekly", .pct = 40, .reset = 9000 };
    const short: quota.Window = .{ .name = "gemini-5h", .pct = 10, .reset = 6000 };
    var advanced = short;
    advanced.pct += 1;
    quota.record(a, io, fixture.path, .{ .source = "agy", .now = 1000, .windows = &.{ short, full }, .direct = true }, 0);
    try fixture.tick(1000);
    quota.record(a, io, fixture.path, .{ .source = "agy", .now = 1060, .windows = &.{ advanced, refilled } }, 0);
    try fixture.tick(1060);
    try std.testing.expectEqual(@as(usize, 0), notes_len);
    quota.record(a, io, fixture.path, .{ .source = "agy", .now = 1120, .windows = &.{refilled}, .direct = true }, 300);
    try fixture.tick(1120);
    try std.testing.expectEqual(@as(usize, 1), notes_len);
    var drifted = full;
    drifted.reset += 121;
    quota.record(a, io, fixture.path, .{ .source = "agy", .now = 1121, .windows = &.{drifted} }, 0);
    try fixture.tick(1121);
    // The old payload is allowed to raise the displayed level.
    const log = try fixture.tmp.dir.readFileAlloc(io, "quota-agy.log", a, .limited(4096));
    try std.testing.expect(std.mem.indexOf(u8, log, "1121\tgemini-weekly=90@9121") != null);
    quota.record(a, io, fixture.path, .{ .source = "agy", .now = 1180, .windows = &.{refilled}, .direct = true }, 300);
    const confirmed = try fixture.tmp.dir.readFileAlloc(io, "quota-agy.log", a, .limited(4096));
    try std.testing.expect(std.mem.indexOf(u8, confirmed, "1180\tgemini-weekly=90@9121") != null);
    try std.testing.expect(std.mem.endsWith(u8, confirmed, "\t!answer=gemini-weekly=40@9000\n"));
    try fixture.tick(1180);
    const event = active(a, io, fixture.path, 1180, .{})[0];
    try std.testing.expectEqual(@as(i64, 9000), event.reset);
    try std.testing.expectEqual(@as(i64, 40), event.to);
    try std.testing.expectEqual(@as(usize, 1), notes_len);

    // A genuine rise and another drop still yield a second refill.
    quota.record(a, io, fixture.path, .{ .source = "agy", .now = 1240, .windows = &.{full}, .direct = true }, 300);
    try fixture.tick(1240);
    try std.testing.expectEqual(@as(usize, 0), active(a, io, fixture.path, 1240, .{}).len);
    quota.record(a, io, fixture.path, .{ .source = "agy", .now = 1300, .windows = &.{refilled}, .direct = true }, 300);
    try fixture.tick(1300);
    try std.testing.expectEqual(@as(usize, 2), notes_len);
}

test "separate confirmations preserve the observation time of each window" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fixture = try TestLog.init(arena.allocator());
    defer fixture.tmp.cleanup();
    const windows = [_]quota.Window{ .{ .name = "5h", .pct = 30, .reset = 9000 }, .{ .name = "7d", .pct = 60, .reset = 20000 } };
    try fixture.tmp.dir.writeFile(TestLog.io, .{ .sub_path = "quota-codex.state", .data = "1000\t5h=30@9000 7d=60@20000" });
    try fixture.write(.codex, "1000 5h=30@9000 7d=60@20000\n");
    try fixture.tick(1000);
    quota.record(fixture.a, TestLog.io, fixture.path, .{ .source = "codex", .now = 2740, .windows = windows[0..1] }, 300);
    quota.record(fixture.a, TestLog.io, fixture.path, .{ .source = "codex", .now = 2800, .windows = windows[1..] }, 300);
    try fixture.tick(2800);
    try fixture.tick(3100);
    const log = try fixture.tmp.dir.readFileAlloc(TestLog.io, "quota-codex.log", fixture.a, .limited(4096));
    try std.testing.expect(std.mem.endsWith(u8, log, "2800\t7d=60@20000\t5h=30@9000\t!obs=2740\n"));
}

test "resetless Z AI refill delivers immediately and resolves or expires" {
    for ([_]enum { reset, usage, timeout }{ .reset, .usage, .timeout }) |end| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var fixture = try TestLog.init(arena.allocator());
        defer fixture.tmp.cleanup();
        const first = "1000 zai-7d=75@9000\n";
        const refill = first ++ "2000 zai-7d=0\n";
        try fixture.writeAnswers(.zai, first);
        try fixture.tick(1000);
        try fixture.writeAnswers(.zai, refill);
        try fixture.tick(2000);
        try std.testing.expectEqual(@as(usize, 1), notes_len);
        try std.testing.expect(std.mem.endsWith(u8, test_notes[0].message, "Reset time unknown."));
        try std.testing.expect(std.mem.indexOf(u8, try fixture.messages(2000, "session"), "Reset time unknown.") != null);
        const expiry: i64 = switch (end) {
            .timeout => 2000 + 7 * 86400,
            .usage => 2100,
            .reset => 12000,
        };
        if (end != .timeout) {
            try fixture.writeAnswers(.zai, if (end == .usage) refill ++ "2100 zai-7d=80@12000\n" else refill ++ "2100 zai-7d=1@12000\n");
            try fixture.tick(2100);
        }
        try std.testing.expectEqual(@as(usize, 0), active(fixture.a, TestLog.io, fixture.path, expiry, .{}).len);
        if (end == .reset) {
            const event = active(fixture.a, TestLog.io, fixture.path, expiry - 1, .{})[0];
            try std.testing.expect(!event.reset_unknown);
            try std.testing.expectEqualStrings("", try fixture.messages(2100, "session"));
        }
        try std.testing.expectEqual(@as(usize, 1), notes_len);
    }
}

test "filtering preserves events, warning history and undelivered notices" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fixture = try TestLog.init(arena.allocator());
    defer fixture.tmp.cleanup();
    const a = fixture.a;
    const io = TestLog.io;
    const claude = try sources.parse(a, "claude");
    try fixture.writeAnswers(.codex, "1000 7d=90@9000\n");
    try fixture.write(.claude, "1000 7d=90@9000\n");
    try fixture.tick(1000);
    try fixture.writeAnswers(.codex, "1000 7d=90@9000\n1060 7d=40@9000 !direct\n");
    try fixture.write(.claude, "1000 7d=90@9000\n1060 7d=40@12000\n");
    try fixture.tick(1060);
    try fixture.tick(2860);
    try fixture.tick(3160);
    try check(a, io, fixture.path, 3220, null, claude, recordNote);
    const state = (try load(a, io, fixture.tmp.dir)).?;
    try std.testing.expect(state.source[@backingInt(Tool.codex)].warned);
    const marks = active(a, io, fixture.path, 3220, claude);
    try std.testing.expectEqual(@as(usize, 1), marks.len);
    try std.testing.expectEqual(Tool.claude, marks[0].tool);
    const filtered = try inbox(a, io, fixture.path, 3220, "session", claude);
    try std.testing.expect(std.mem.startsWith(u8, filtered, "Claude"));
    const other = try fixture.messages(3220, "session");
    try std.testing.expect(std.mem.startsWith(u8, other, "Codex"));
    try std.testing.expectEqualStrings("", try fixture.messages(3220, "session"));
}

test "skipped expiry preserves the event and its seen marks until replay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fixture = try TestLog.init(arena.allocator());
    defer fixture.tmp.cleanup();
    const a = fixture.a;
    const io = TestLog.io;
    const before = "1000 7d=90@5000\n";
    const refill = before ++ "1100 7d=40@5000\n";
    try fixture.writeAnswers(.codex, before);
    try fixture.tick(1000);
    try fixture.writeAnswers(.codex, refill);
    try fixture.tick(1100);
    try std.testing.expect((try fixture.messages(1100, "already-told")).len != 0);
    try fixture.writeAnswers(.codex, refill ++ "4000 7d=41@8000\n");
    try check(a, io, fixture.path, 5100, null, try sources.parse(a, "claude"), recordNote);
    try std.testing.expectEqual(@as(usize, 0), active(a, io, fixture.path, 5100, .{}).len);
    try std.testing.expectEqualStrings("", try fixture.messages(5100, "already-told"));
    try fixture.tick(5160);
    try std.testing.expectEqual(@as(i64, 8000), active(a, io, fixture.path, 5160, .{})[0].reset);
    try std.testing.expectEqualStrings("", try fixture.messages(5160, "already-told"));
    try std.testing.expect((try fixture.messages(5160, "new-session")).len != 0);
    try std.testing.expectEqual(@as(usize, 1), notes_len);
}

test "a valid cursor resumes across chunks and does not consume a partial row" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fixture = try TestLog.init(arena.allocator());
    defer fixture.tmp.cleanup();
    try fixture.writeAnswers(.codex, "1000 7d=90@9000\n");
    try fixture.tick(1000);
    const io = TestLog.io;
    const file = try fixture.tmp.dir.openFile(io, "quota-codex.log", .{ .mode = .read_write });
    defer file.close(io);
    var at = (try file.stat(io)).size;
    const session_row = "1100 7d=90@9000\n";
    var filler: [session_row.len * 1024]u8 = undefined;
    for (0..1024) |i| @memcpy(filler[i * session_row.len ..][0..session_row.len], session_row);
    for (0..(1024 * 1024 / filler.len + 1)) |_| {
        try file.writePositionalAll(io, &filler, at);
        at += filler.len;
    }
    const refill = "1200 7d=40@9000 !answer=7d=40@9000";
    try file.writePositionalAll(io, refill, at);
    try fixture.tick(1200);
    try std.testing.expectEqual(@as(usize, 0), notes_len);
    try file.writePositionalAll(io, "\n", at + refill.len);
    try fixture.tick(1201);
    try fixture.tick(1202);
    try std.testing.expectEqual(@as(usize, 1), notes_len);
    // Replacing the log invalidates the cursor and seeds the replacement quietly.
    try fixture.writeAnswers(.codex, "1300 7d=90@9000\n1400 7d=40@9000\n");
    try fixture.tick(1400);
    try std.testing.expectEqual(@as(usize, 1), notes_len);
    try std.testing.expectEqual(@as(usize, 0), active(fixture.a, io, fixture.path, 1400, .{}).len);
}

test "oversized state is damaged and seeds silently" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fixture = try TestLog.init(arena.allocator());
    defer fixture.tmp.cleanup();
    const io = TestLog.io;
    {
        const file = try fixture.tmp.dir.createFile(io, state_name, .{});
        defer file.close(io);
        try file.setLength(io, state_limit + 1);
    }
    try fixture.writeAnswers(.codex, "1000 7d=90@9000\n1100 7d=40@9000\n");
    try std.testing.expectEqual(@as(usize, 0), active(fixture.a, io, fixture.path, 1100, .{}).len);
    try std.testing.expectEqualStrings("", try fixture.messages(1100, "session"));
    try fixture.tick(1100);
    try std.testing.expectEqual(@as(usize, 0), notes_len);
}

test "active windows have no event cap and new sessions displace the oldest mark" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fixture = try TestLog.init(arena.allocator());
    defer fixture.tmp.cleanup();
    const a = fixture.a;
    var events: std.ArrayList(Event) = .empty;
    var notes: std.ArrayList(Note) = .empty;
    var serial: u64 = 0;
    for (0..65) |i| {
        const name = try std.fmt.allocPrint(a, "bucket{d}.7d", .{i});
        try applyRow(a, .codex, 1000, &.{.{ .name = name, .pct = 90, .reset = 9000 }}, &.{.{ .name = name, .pct = 40, .reset = 9000 }}, &events, &serial, &notes);
    }
    try std.testing.expectEqual(@as(usize, 65), events.items.len);
    const marks = try a.alloc(Seen, max_sessions);
    for (marks, 0..) |*mark, i| mark.* = .{ .session = try std.fmt.allocPrint(a, "session{d}", .{i}), .ids = &.{1} };
    try save(a, TestLog.io, fixture.tmp.dir, .{ .version = state_version, .checked_at = 1000, .awake_at = null, .serial = serial, .source = @splat(.{}), .events = events.items, .seen = marks });
    try std.testing.expect((try fixture.messages(1000, "new")).len > 0);
    try std.testing.expectEqualStrings("", try fixture.messages(1000, "new"));
    const state = (try load(a, TestLog.io, fixture.tmp.dir)).?;
    try std.testing.expectEqual(@as(usize, max_sessions), state.seen.len);
    try std.testing.expectEqualStrings("session1", state.seen[0].session);
    try fixture.write(.codex, "");
    try fixture.tick(9000);
    try std.testing.expectEqual(@as(usize, 0), (try load(a, TestLog.io, fixture.tmp.dir)).?.seen.len);
}

test "an unreadable Codex log leaves its event and delivery intact while Claude alerts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fixture = try TestLog.init(arena.allocator());
    defer fixture.tmp.cleanup();
    const io = TestLog.io;
    const codex = "1000 7d=90@9000\n";
    try fixture.writeAnswers(.codex, codex);
    try fixture.write(.claude, "1000 7d=90@9000\n");
    try fixture.tick(1000);
    try fixture.writeAnswers(.codex, codex ++ "1100 7d=40@9000\n");
    try fixture.tick(1100);
    try std.testing.expect((try fixture.messages(1100, "session")).len != 0);
    const before = (try load(fixture.a, io, fixture.tmp.dir)).?;
    const dir = fixture.tmp.dir;
    try dir.rename("quota-codex.log", dir, "saved.log", io);
    try dir.createDir(io, "quota-codex.log", .default_dir);
    try fixture.write(.claude, "1000 7d=90@9000\n1200 7d=40@10000\n");
    try fixture.tick(1200);
    const after = (try load(fixture.a, io, dir)).?;
    const idx = @backingInt(Tool.codex);
    try std.testing.expectEqualDeep(before.source[idx], after.source[idx]);
    try std.testing.expectEqualDeep(before.events[0], after.events[0]);
    try std.testing.expectEqualDeep(before.seen, after.seen);
    try std.testing.expectEqual(@as(usize, 2), notes_len);
    try std.testing.expect(std.mem.startsWith(u8, test_notes[1].message, "Claude"));
    try fixture.tick(1201);
    try std.testing.expectEqual(@as(usize, 2), notes_len);
}

test "retiring an omitted expired Codex window lets a later outage warn again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fixture = try TestLog.init(arena.allocator());
    defer fixture.tmp.cleanup();
    const seed = "1000 7d=40@20000 fast.7d=20@5000\n";
    const omitted = seed ++ "2800 7d=40@20000\n";
    try fixture.writeAnswers(.codex, seed);
    try fixture.tick(1000);
    try fixture.writeAnswers(.codex, omitted);
    try fixture.tick(2800);
    try fixture.tick(3100);
    try std.testing.expectEqual(@as(usize, 1), notes_len);
    try fixture.writeAnswers(.codex, omitted ++ "5060 7d=40@20000\n");
    try fixture.tick(5060);
    try fixture.tick(6860);
    try fixture.tick(7160);
    try std.testing.expectEqual(@as(usize, 2), notes_len);
    for (test_notes[0..notes_len]) |note| try std.testing.expectEqualStrings("warn", note.level);
}

test "scheduled reset boundary uses the preceding collector's raw reset" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fixture = try TestLog.init(arena.allocator());
    defer fixture.tmp.cleanup();
    const seed = "4700 7d=90@5000\n4800 7d=90@4900\n";
    try fixture.writeAnswers(.codex, seed);
    try fixture.tick(4800);
    try fixture.writeAnswers(.codex, seed ++ "4860 7d=40@11000\n");
    try fixture.tick(4860);
    try std.testing.expectEqual(@as(usize, 0), notes_len);
}
