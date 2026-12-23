//! Collector processes and their descendants.
//!
//! `std.process.Child.kill` ends the child it was given and nothing else, but a
//! collector such as Codex's app-server or the Agy CLI can start processes of
//! its own, and those stayed behind once gaze was gone. On Windows the child is
//! therefore started suspended under gaze's lifetime job, assigned to its own
//! job, and then resumed. This gives each collector independent cleanup and
//! covers gaze exiting even during spawn. Elsewhere, cleanup sends SIGKILL
//! to the child's process group.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const process = std.process;
const windows = std.os.windows;

pub const Child = struct {
    process: process.Child,
    /// Windows only: every process this child starts joins this job.
    job: ?Job = null,

    pub fn stdin(self: Child) ?Io.File {
        return self.process.stdin;
    }

    pub fn stdout(self: Child) ?Io.File {
        return self.process.stdout;
    }

    /// Ends the child and everything it started, and leaves its pipes open.
    /// For right before a read of those pipes is cancelled: their far ends
    /// close by themselves, so the read ends instead of waiting on a child.
    pub fn terminate(self: *Child) void {
        if (builtin.os.tag == .windows) {
            if (self.job) |job| {
                job.close();
                self.job = null;
            }
            return;
        }
        if (self.process.id) |pid| std.posix.kill(-pid, std.posix.SIG.KILL) catch {};
    }

    /// Reap the terminated child and release its local pipe handles.
    pub fn reap(self: *Child, io: Io) void {
        self.process.kill(io);
    }

    /// POSIX: blocks until the child exits, then ends the rest of its
    /// process group. The child stays unreaped, so its pid - the group id -
    /// cannot be reused while the group is signalled; reap it afterwards with
    /// `waitSuccessful` or `reap`, and only then forget its group.
    pub fn awaitExitAndEndGroup(self: *Child) !void {
        if (builtin.os.tag == .windows) @compileError("POSIX only: Windows ends the tree through the job");
        const pid = self.process.id.?;
        while (true) {
            switch (std.posix.errno(posix_wait.exited(pid))) {
                .SUCCESS => break,
                .INTR => continue,
                else => return error.Unexpected,
            }
        }
        std.posix.kill(-pid, std.posix.SIG.KILL) catch {};
    }

    pub fn waitSuccessful(self: *Child, io: Io) !bool {
        if (builtin.os.tag == .windows) {
            const handle = self.process.id.?;
            if (kernel32.WaitForSingleObject(handle, std.math.maxInt(windows.DWORD)) != 0) return error.Unexpected;
            // Zig's Child.Term stores only the low byte of Windows exit codes.
            var code: windows.DWORD = undefined;
            if (!kernel32.GetExitCodeProcess(handle, &code).toBool()) return error.Unexpected;
            _ = try self.process.wait(io);
            return code == 0;
        }
        const term = try self.process.wait(io);
        return term == .exited and term.exited == 0;
    }
};

/// Launch a collector without a console window and give it tree cleanup.
pub fn spawn(io: Io, options: process.SpawnOptions) process.SpawnError!Child {
    var opts = options;
    // A collector runs unattended: it must never show a console window.
    opts.create_no_window = true;
    if (builtin.os.tag != .windows) {
        opts.pgid = 0;
        return .{ .process = try process.spawn(io, opts) };
    }
    try Job.ensureProcessJob(io);
    const job = try Job.create();
    errdefer job.close();
    // Started suspended, so it has run nothing by the time it is in its job.
    opts.start_suspended = true;
    var child = try process.spawn(io, opts);
    errdefer child.kill(io);
    if (!job.assign(child.id.?)) return error.Unexpected;
    if (kernel32.ResumeThread(child.thread_handle) == std.math.maxInt(windows.DWORD)) {
        return error.Unexpected;
    }
    return .{ .process = child, .job = job };
}

/// `waitid(P_PID, pid, WEXITED | WNOWAIT)`, which std does not wrap for libc.
/// Linux gaze links no libc, so it makes the system call itself.
const posix_wait = struct {
    const WEXITED = 4;

    fn exited(pid: std.posix.pid_t) if (builtin.os.tag == .linux) usize else c_int {
        if (builtin.os.tag == .linux) {
            const linux = std.os.linux;
            var info: linux.siginfo_t = undefined;
            return linux.waitid(.PID, pid, &info, WEXITED | 0x1000000, null);
        }
        if (!builtin.os.tag.isDarwin()) @compileError("WNOWAIT is not known for this OS");
        var info: std.c.siginfo_t = undefined;
        const P_PID = 1;
        const WNOWAIT = 0x20;
        return waitid(P_PID, @intCast(pid), &info, WEXITED | WNOWAIT);
    }

    extern "c" fn waitid(idtype: c_int, id: c_uint, info: *std.c.siginfo_t, options: c_int) c_int;
};

const kernel32 = struct {
    extern "kernel32" fn ResumeThread(thread: windows.HANDLE) callconv(.winapi) windows.DWORD;
    extern "kernel32" fn WaitForSingleObject(handle: windows.HANDLE, milliseconds: windows.DWORD) callconv(.winapi) windows.DWORD;
    extern "kernel32" fn GetExitCodeProcess(handle: windows.HANDLE, code: *windows.DWORD) callconv(.winapi) windows.BOOL;
};

const JOBOBJECT_BASIC_LIMIT_INFORMATION = extern struct {
    PerProcessUserTimeLimit: windows.LARGE_INTEGER,
    PerJobUserTimeLimit: windows.LARGE_INTEGER,
    LimitFlags: windows.DWORD,
    MinimumWorkingSetSize: windows.SIZE_T,
    MaximumWorkingSetSize: windows.SIZE_T,
    ActiveProcessLimit: windows.DWORD,
    Affinity: windows.ULONG_PTR,
    PriorityClass: windows.DWORD,
    SchedulingClass: windows.DWORD,
};

const IO_COUNTERS = extern struct {
    ReadOperationCount: windows.ULONGLONG,
    WriteOperationCount: windows.ULONGLONG,
    OtherOperationCount: windows.ULONGLONG,
    ReadTransferCount: windows.ULONGLONG,
    WriteTransferCount: windows.ULONGLONG,
    OtherTransferCount: windows.ULONGLONG,
};

const JOBOBJECT_EXTENDED_LIMIT_INFORMATION = extern struct {
    BasicLimitInformation: JOBOBJECT_BASIC_LIMIT_INFORMATION,
    IoInfo: IO_COUNTERS,
    ProcessMemoryLimit: windows.SIZE_T,
    JobMemoryLimit: windows.SIZE_T,
    PeakProcessMemoryUsed: windows.SIZE_T,
    PeakJobMemoryUsed: windows.SIZE_T,
};

/// A Windows job: the set of a child process and every process it starts.
const Job = if (builtin.os.tag == .windows) struct {
    handle: windows.HANDLE,

    var process_job_mutex: Io.Mutex = .init;
    var process_job: ?Job = null;

    /// `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`
    const kill_on_close: windows.DWORD = 0x2000;
    /// `JobObjectExtendedLimitInformation`
    const extended_limit_information: c_int = 9;

    extern "kernel32" fn CreateJobObjectW(attributes: ?*windows.SECURITY_ATTRIBUTES, name: ?[*:0]const u16) callconv(.winapi) ?windows.HANDLE;
    extern "kernel32" fn SetInformationJobObject(job: windows.HANDLE, class: c_int, info: *const anyopaque, len: windows.DWORD) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn AssignProcessToJobObject(job: windows.HANDLE, process_handle: windows.HANDLE) callconv(.winapi) windows.BOOL;

    fn ensureProcessJob(io: Io) !void {
        process_job_mutex.lockUncancelable(io);
        defer process_job_mutex.unlock(io);
        if (process_job != null) return;

        const job = try create();
        errdefer job.close();
        if (!job.assign(windows.GetCurrentProcess())) return error.Unexpected;
        // Windows closes this handle on gaze's exit. Children inherit job
        // membership at creation, before they can join their individual jobs.
        process_job = job;
    }

    /// A job that ends with its last handle, which stays in this process.
    fn create() !Job {
        const handle = CreateJobObjectW(null, null) orelse return error.Unexpected;
        var limits: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = std.mem.zeroes(JOBOBJECT_EXTENDED_LIMIT_INFORMATION);
        limits.BasicLimitInformation.LimitFlags = kill_on_close;
        if (!SetInformationJobObject(handle, extended_limit_information, &limits, @sizeOf(JOBOBJECT_EXTENDED_LIMIT_INFORMATION)).toBool()) {
            windows.CloseHandle(handle);
            return error.Unexpected;
        }
        return .{ .handle = handle };
    }

    /// Whether `process_handle` and what it starts from now on belong to the job.
    fn assign(self: Job, process_handle: windows.HANDLE) bool {
        return AssignProcessToJobObject(self.handle, process_handle).toBool();
    }

    /// Ends every process left in the job, then forgets the job.
    fn close(self: Job) void {
        windows.CloseHandle(self.handle);
    }
} else struct {};
