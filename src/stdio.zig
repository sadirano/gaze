//! The standard output and error streams, as Zig must drive them on Windows.
//!
//! Zig 0.17 treats the standard handles as synchronous, but Git Bash (MSYS)
//! hands a child a pipe opened for overlapped I/O. Once ~64 KB fills it, a write
//! comes back PENDING, which the synchronous path treats as unreachable: a
//! panic in Debug, "Unexpected" in ReleaseFast. PowerShell and Python pipes are
//! synchronous, so it hides until someone pipes a large output in Git Bash.
//!
//! Every write to either stream goes through `stdout()` or `stderr()` here.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

/// stdout, flagged for the mode its handle was really opened in.
pub fn stdout() Io.File {
    return withMode(Io.File.stdout());
}

/// stderr, flagged for the mode its handle was really opened in.
pub fn stderr() Io.File {
    return withMode(Io.File.stderr());
}

/// `file` with the flag for the mode its handle was really opened in.
///
/// Zig drives a synchronous handle down its blocking path, which treats PENDING
/// as unreachable, and an overlapped one down the path that waits for the write.
pub fn withMode(file: Io.File) Io.File {
    if (builtin.os.tag != .windows) return file;
    const windows = std.os.windows;
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    var mode: windows.FILE.MODE = @bitCast(@as(u32, 0));
    if (windows.ntdll.NtQueryInformationFile(file.handle, &iosb, &mode, @sizeOf(windows.FILE.MODE), .Mode) != .SUCCESS)
        return file;
    return .{ .handle = file.handle, .flags = .{ .nonblocking = mode.IO == .ASYNCHRONOUS } };
}

/// Append to stdout. A reader that closed early (`| head`) got what it wanted:
/// the process ends there, quietly and successfully.
pub fn write(io: Io, bytes: []const u8) !void {
    stdout().writeStreamingAll(io, bytes) catch |err| return readerGone(err);
}

/// A write through `w`'s interface that failed with `err`.
pub fn writeFailed(w: *Io.File.Writer, err: anyerror) anyerror {
    if (w.err) |e| readerGone(e) catch {};
    return err;
}

fn readerGone(err: anyerror) anyerror {
    if (err == error.BrokenPipe) std.process.exit(0);
    return err;
}

/// Every other source, embedded so that a change to any of them recompiles the
/// test that reads them.
const sources = [_]struct { name: []const u8, text: [:0]const u8 }{
    .{ .name = "agy_quota.zig", .text = @embedFile("agy_quota.zig") },
    .{ .name = "cache.zig", .text = @embedFile("cache.zig") },
    .{ .name = "child.zig", .text = @embedFile("child.zig") },
    .{ .name = "codex_e2e.zig", .text = @embedFile("codex_e2e.zig") },
    .{ .name = "codex_peek.zig", .text = @embedFile("codex_peek.zig") },
    .{ .name = "codex_quota.zig", .text = @embedFile("codex_quota.zig") },
    .{ .name = "codex_reset.zig", .text = @embedFile("codex_reset.zig") },
    .{ .name = "db.zig", .text = @embedFile("db.zig") },
    .{ .name = "db_e2e.zig", .text = @embedFile("db_e2e.zig") },
    .{ .name = "db_main.zig", .text = @embedFile("db_main.zig") },
    .{ .name = "dirty.zig", .text = @embedFile("dirty.zig") },
    .{ .name = "git.zig", .text = @embedFile("git.zig") },
    .{ .name = "hoot.zig", .text = @embedFile("hoot.zig") },
    .{ .name = "main.zig", .text = @embedFile("main.zig") },
    .{ .name = "may.zig", .text = @embedFile("may.zig") },
    .{ .name = "pace.zig", .text = @embedFile("pace.zig") },
    .{ .name = "peers.zig", .text = @embedFile("peers.zig") },
    .{ .name = "quota.zig", .text = @embedFile("quota.zig") },
    .{ .name = "quota_alerts.zig", .text = @embedFile("quota_alerts.zig") },
    .{ .name = "quota_report.zig", .text = @embedFile("quota_report.zig") },
    .{ .name = "sources.zig", .text = @embedFile("sources.zig") },
    .{ .name = "sqlite.zig", .text = @embedFile("sqlite.zig") },
    .{ .name = "stdio_e2e.zig", .text = @embedFile("stdio_e2e.zig") },
    .{ .name = "test_codex_server.zig", .text = @embedFile("test_codex_server.zig") },
    .{ .name = "zai_quota.zig", .text = @embedFile("zai_quota.zig") },
};

test "standard-stream guard catches inferred file constructors" {
    try std.testing.expect(findRawStandardStream("var out: Io.File.Writer = .initStreaming(.stdout(), io, &buf);") != null);
    try std.testing.expect(findRawStandardStream("var out: Io.File.Writer = .initStreaming(\n    .stderr(), io, &buf);") != null);
    try std.testing.expect(findRawStandardStream("const out = Io.File.stdout();") != null);
    try std.testing.expect(findRawStandardStream("var out: Io.File.Writer = .initStreaming(stdio.stdout(), io, &buf);") == null);
}

fn findRawStandardStream(source: [:0]const u8) ?usize {
    var tokens = std.zig.Tokenizer.init(source);
    var owner = tokens.next();
    var period = tokens.next();
    var method = tokens.next();
    while (method.tag != .eof) {
        const next = tokens.next();
        if (period.tag == .period and method.tag == .identifier and next.tag == .l_paren) {
            const name = source[method.loc.start..method.loc.end];
            if (std.mem.eql(u8, name, "stdout") or std.mem.eql(u8, name, "stderr")) {
                if (owner.tag == .l_paren or owner.tag == .comma or owner.tag == .equal or
                    owner.tag == .keyword_return or
                    (owner.tag == .identifier and std.mem.eql(u8, source[owner.loc.start..owner.loc.end], "File")))
                    return period.loc.start;
            }
        }
        owner = period;
        period = method;
        method = next;
    }
    return null;
}

test "no source reaches a standard stream without its mode check" {
    for (sources) |source| {
        if (findRawStandardStream(source.text)) |at| {
            std.debug.print("{s}:{d}: standard stream skips the mode check\n", .{ source.name, 1 + std.mem.count(u8, source.text[0..at], "\n") });
            return error.RawStandardStream;
        }
    }
}

test "every source is read by the test above" {
    const io = std.testing.io;
    var dir = try Io.Dir.cwd().openDir(io, "src", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zig") or std.mem.eql(u8, entry.name, "stdio.zig")) continue;
        var listed = false;
        for (sources) |source| listed = listed or std.mem.eql(u8, source.name, entry.name);
        if (!listed) {
            std.debug.print("{s} is not in stdio.zig's list of sources\n", .{entry.name});
            return error.UnlistedSource;
        }
    }
}
