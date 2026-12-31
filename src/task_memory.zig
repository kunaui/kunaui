const std = @import("std");
const os = @import("builtin").os.tag;
const windows = std.os.windows;
const mib = 1024 * 1024;

pub const supported = os == .linux or os == .macos or os == .windows;

/// 只统计 Kunaui 主进程，分析子进程有各自的工作集。
pub fn residentMiB(io: std.Io) ?usize {
    if (os == .windows) {
        var counters: ProcessMemoryCounters = undefined;
        counters.cb = @sizeOf(ProcessMemoryCounters);
        if (K32GetProcessMemoryInfo(windows.current_process, &counters, counters.cb) == .FALSE) return null;
        return counters.workingSetMiB();
    }
    if (os == .macos) {
        const task = std.c.mach_task_self();
        if (task == std.c.TASK.NULL) return null;
        var info: std.c.task_vm_info_data_t = undefined;
        var count = std.c.TASK.VM.INFO_COUNT;
        if (std.c.task_info(task, std.c.TASK.VM.INFO, @ptrCast(&info), &count) != 0) return null;
        return @intCast(info.resident_size / mib);
    }
    if (os != .linux) return null;
    var buf: [512]u8 = undefined;
    const data = std.Io.Dir.cwd().readFile(io, "/proc/self/statm", &buf) catch return null;
    var parts = std.mem.tokenizeScalar(u8, data, ' ');
    _ = parts.next();
    const pages = std.fmt.parseInt(usize, parts.next() orelse return null, 10) catch return null;
    return pages * std.heap.pageSize() / mib;
}

// Win32 PROCESS_MEMORY_COUNTERS 的前两项为 DWORD，其余为 SIZE_T。
const ProcessMemoryCounters = extern struct {
    cb: u32,
    PageFaultCount: u32,
    PeakWorkingSetSize: usize,
    WorkingSetSize: usize,
    QuotaPeakPagedPoolUsage: usize,
    QuotaPagedPoolUsage: usize,
    QuotaPeakNonPagedPoolUsage: usize,
    QuotaNonPagedPoolUsage: usize,
    PagefileUsage: usize,
    PeakPagefileUsage: usize,

    fn workingSetMiB(counters: *const ProcessMemoryCounters) usize {
        return counters.WorkingSetSize / mib;
    }
};

extern "kernel32" fn K32GetProcessMemoryInfo(process: windows.HANDLE, counters: *ProcessMemoryCounters, size: u32) callconv(.winapi) windows.BOOL;

test "任务中心内存 · Windows 当前工作集超过 4 GiB 时按完整字节数换算" {
    if (@sizeOf(usize) != 8) return error.SkipZigTest;
    try std.testing.expectEqual(72, @sizeOf(ProcessMemoryCounters));
    try std.testing.expectEqual(16, @offsetOf(ProcessMemoryCounters, "WorkingSetSize"));
    var counters = std.mem.zeroes(ProcessMemoryCounters);
    counters.PeakWorkingSetSize = 8192 * mib;
    counters.WorkingSetSize = 5123 * mib + mib - 1;
    try std.testing.expectEqual(5123, counters.workingSetMiB());
}

test "任务中心内存 · 可读取当前进程的常驻内存" {
    if (!supported) return error.SkipZigTest;
    const rss = residentMiB(std.testing.io) orelse return error.MissingResidentMemory;
    try std.testing.expect(rss > 0);
}
