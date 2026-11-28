//! Which quota sources a person uses. `GAZE_SOURCES` (or `--sources`) is a
//! comma list of tool names; unset or empty is auto: every source that has
//! data shows, and one that never sampled stays out of the way.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const known = [_][]const u8{ "claude", "codex", "agy", "zai" };
pub const env_name = "GAZE_SOURCES";
/// The status line's own list, for a line that shows fewer tools than the
/// report. Unset falls back to `env_name`.
pub const line_env_name = "GAZE_LINE_SOURCES";

pub const Sources = struct {
    /// Null is auto. Otherwise the listed tools, each one of `known`.
    list: ?[]const []const u8 = null,

    pub fn isAuto(self: Sources) bool {
        return self.list == null;
    }

    /// Whether `tool` may show at all. Auto allows everything; whether there
    /// is anything to show is the caller's question.
    pub fn allows(self: Sources, tool: []const u8) bool {
        const list = self.list orelse return true;
        for (list) |t| if (std.mem.eql(u8, t, tool)) return true;
        return false;
    }
};

/// Parse a comma list, case and spaces ignored, duplicates kept once. Null,
/// empty or `auto` is auto; any name outside `known` is an error.
pub fn parse(a: Allocator, raw: ?[]const u8) !Sources {
    const text = std.mem.trim(u8, raw orelse return .{}, " \t");
    if (text.len == 0 or std.ascii.eqlIgnoreCase(text, "auto")) return .{};
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, ',');
    while (it.next()) |part| {
        const name = std.mem.trim(u8, part, " \t");
        if (name.len == 0) continue;
        const k = for (known) |k| {
            if (std.ascii.eqlIgnoreCase(k, name)) break k;
        } else return error.UnknownSource;
        const dup = for (out.items) |seen| {
            if (std.mem.eql(u8, seen, k)) break true;
        } else false;
        if (!dup) try out.append(a, k);
    }
    if (out.items.len == 0) return .{};
    return .{ .list = try out.toOwnedSlice(a) };
}

test "unset, empty and auto are auto; a list allows only its names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]?[]const u8{ null, "", "  ", "auto", "AUTO", " , " }) |raw| {
        const s = try parse(a, raw);
        try std.testing.expect(s.isAuto());
        try std.testing.expect(s.allows("codex"));
    }
    const s = try parse(a, " Claude, zai ,claude");
    try std.testing.expect(!s.isAuto());
    try std.testing.expectEqual(@as(usize, 2), s.list.?.len);
    try std.testing.expect(s.allows("claude") and s.allows("zai"));
    try std.testing.expect(!s.allows("agy") and !s.allows("codex"));
    try std.testing.expectError(error.UnknownSource, parse(a, "claude,gpt"));
}
