//! Is a fullscreen app (a game, a presentation) in front of the user right now?
//!
//! An automatic Agy refresh launches an Agy session, and Agy's self-updater
//! opens a console of its own. With Windows Terminal as the default terminal
//! that console becomes a visible window that takes focus, so automatic
//! refreshes ask this first. user32 and shell32 load lazily: only the quota
//! report reaches this, never a render.
const std = @import("std");
const builtin = @import("builtin");

const is_windows = builtin.os.tag == .windows;
const HANDLE = *anyopaque;
const HWND = *anyopaque;
const BOOL = i32;

pub const Rect = extern struct { left: i32 = 0, top: i32 = 0, right: i32 = 0, bottom: i32 = 0 };
const MONITORINFO = extern struct { cbSize: u32, rcMonitor: Rect = .{}, rcWork: Rect = .{}, dwFlags: u32 = 0 };

extern "kernel32" fn LoadLibraryA(lpLibFileName: [*:0]const u8) callconv(.winapi) ?HANDLE;
extern "kernel32" fn GetProcAddress(hModule: HANDLE, lpProcName: [*:0]const u8) callconv(.winapi) ?*anyopaque;

fn proc(comptime T: type, mod: HANDLE, name: [*:0]const u8) ?T {
    const p = GetProcAddress(mod, name) orelse return null;
    return @ptrCast(@alignCast(p));
}

// QUERY_USER_NOTIFICATION_STATE: 2 busy (a fullscreen app), 3 D3D fullscreen,
// 4 presentation mode. A borderless-windowed game reports 2.
pub fn busyState(state: i32) bool {
    return state == 2 or state == 3 or state == 4;
}

/// The foreground window covers its whole monitor: the shape of a
/// borderless game even when the notification state misses it.
pub fn coversMonitor(win: Rect, mon: Rect) bool {
    if (mon.right <= mon.left or mon.bottom <= mon.top) return false;
    return win.left <= mon.left and win.top <= mon.top and win.right >= mon.right and win.bottom >= mon.bottom;
}

/// True while a fullscreen app has focus. Any failure answers false, so a
/// broken probe costs a popup, never a quota that stops refreshing.
pub fn busy() bool {
    if (!is_windows) return false;
    if (LoadLibraryA("shell32.dll")) |shell32| {
        if (proc(*const fn (*i32) callconv(.winapi) i32, shell32, "SHQueryUserNotificationState")) |query| {
            var state: i32 = 0;
            if (query(&state) == 0 and busyState(state)) return true;
        }
    }
    const user32 = LoadLibraryA("user32.dll") orelse return false;
    const getForeground = proc(*const fn () callconv(.winapi) ?HWND, user32, "GetForegroundWindow") orelse return false;
    const getRect = proc(*const fn (HWND, *Rect) callconv(.winapi) BOOL, user32, "GetWindowRect") orelse return false;
    const fromWindow = proc(*const fn (HWND, u32) callconv(.winapi) ?HANDLE, user32, "MonitorFromWindow") orelse return false;
    const monitorInfo = proc(*const fn (HANDLE, *MONITORINFO) callconv(.winapi) BOOL, user32, "GetMonitorInfoW") orelse return false;
    const getClass = proc(*const fn (HWND, [*]u16, i32) callconv(.winapi) i32, user32, "GetClassNameW") orelse return false;

    const hwnd = getForeground() orelse return false;
    // The desktop itself covers the monitor too.
    var class_buf: [64]u16 = undefined;
    const n = getClass(hwnd, &class_buf, class_buf.len);
    if (n > 0) {
        const class = class_buf[0..@intCast(n)];
        if (std.mem.eql(u16, class, std.unicode.utf8ToUtf16LeStringLiteral("Progman")) or
            std.mem.eql(u16, class, std.unicode.utf8ToUtf16LeStringLiteral("WorkerW"))) return false;
    }
    var win: Rect = .{};
    if (getRect(hwnd, &win) == 0) return false;
    const monitor = fromWindow(hwnd, 2) orelse return false; // MONITOR_DEFAULTTONEAREST
    var info: MONITORINFO = .{ .cbSize = @sizeOf(MONITORINFO) };
    if (monitorInfo(monitor, &info) == 0) return false;
    return coversMonitor(win, info.rcMonitor);
}

test "busyState counts fullscreen, D3D and presentation only" {
    try std.testing.expect(!busyState(1)); // not present
    try std.testing.expect(busyState(2));
    try std.testing.expect(busyState(3));
    try std.testing.expect(busyState(4));
    try std.testing.expect(!busyState(5)); // accepts notifications
}

test "coversMonitor needs the whole monitor" {
    const mon: Rect = .{ .right = 2560, .bottom = 1080 };
    try std.testing.expect(coversMonitor(.{ .right = 2560, .bottom = 1080 }, mon));
    try std.testing.expect(coversMonitor(.{ .left = -8, .top = -8, .right = 2568, .bottom = 1088 }, mon));
    try std.testing.expect(!coversMonitor(.{ .right = 2560, .bottom = 1040 }, mon));
    try std.testing.expect(!coversMonitor(.{ .right = 100, .bottom = 100 }, .{}));
}
