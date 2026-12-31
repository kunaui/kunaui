const std = @import("std");
const win = std.os.windows;
const security = @import("mcp_windows_security.zig");
const Handle = win.HANDLE;
const Bool = win.BOOL;
const pipe_nowait = 0x1;
const pipe_reject_remote_clients = 0x8;
const pipe_access_duplex = 0x3;
const file_flag_first_pipe_instance = 0x80000;
const file_flag_overlapped = 0x40000000;
const security_sqos_present = 0x100000;
const security_identification = 0x10000;
const open_existing = 3;
const generic_read = 0x80000000;
const generic_write = 0x40000000;

extern "kernel32" fn CreateNamedPipeW([*:0]const u16, u32, u32, u32, u32, u32, u32, *const win.SECURITY_ATTRIBUTES) callconv(.winapi) Handle;
extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*const win.SECURITY_ATTRIBUTES, u32, u32, ?Handle) callconv(.winapi) Handle;
extern "kernel32" fn ConnectNamedPipe(Handle, ?*anyopaque) callconv(.winapi) Bool;
extern "kernel32" fn DisconnectNamedPipe(Handle) callconv(.winapi) Bool;
extern "kernel32" fn ReadFile(Handle, [*]u8, u32, *u32, ?*anyopaque) callconv(.winapi) Bool;
extern "kernel32" fn WriteFile(Handle, [*]const u8, u32, *u32, ?*anyopaque) callconv(.winapi) Bool;

// 只使用非阻塞字节管道。一次 poll 只推进有限次读写，不在界面线程等待客户端。
pub fn listen(name: []const u8) !Handle {
    var user: security.User = .{};
    const sid = try user.current();
    var buf: [256]u16 = undefined;
    const path = try security.path(&buf, sid, name);
    var acl: security.Security = .{};
    const attributes = try acl.attributes(sid);
    const h = CreateNamedPipeW(path.ptr, pipe_access_duplex | file_flag_first_pipe_instance, pipe_nowait | pipe_reject_remote_clients, 1, 65536, 65536, 0, &attributes);
    if (h == win.INVALID_HANDLE_VALUE) return switch (win.GetLastError()) {
        .ACCESS_DENIED, .PIPE_BUSY => error.ChannelInUse,
        else => error.ListenFailed,
    };
    return h;
}

pub fn connect(name: []const u8, overlapped: bool) !Handle {
    var user: security.User = .{};
    const sid = try user.current();
    var buf: [256]u16 = undefined;
    const path = try security.path(&buf, sid, name);
    // 即使名称被抢占，也不允许对端模拟本客户端。
    const flags: u32 = if (overlapped) file_flag_overlapped else 0;
    const h = CreateFileW(path.ptr, generic_read | generic_write, 0, null, open_existing, flags | security_sqos_present | security_identification, null);
    if (h == win.INVALID_HANDLE_VALUE) return switch (win.GetLastError()) {
        .ACCESS_DENIED => error.PermissionDenied,
        else => error.ChannelUnavailable,
    };
    errdefer win.CloseHandle(h);
    try security.verify(h, .server, sid);
    return h;
}

pub fn disconnect(h: Handle) void {
    _ = DisconnectNamedPipe(h);
    // PIPE_NOWAIT 下第一次调用把已断开的实例重新置为监听状态。
    _ = ConnectNamedPipe(h, null);
}

pub fn accept(h: Handle) bool {
    if (ConnectNamedPipe(h, null).toBool()) return false;
    switch (win.GetLastError()) {
        .PIPE_CONNECTED => {},
        .NO_DATA => {
            disconnect(h);
            return false;
        },
        else => return false,
    }
    var user: security.User = .{};
    const sid = user.current() catch {
        disconnect(h);
        return false;
    };
    security.verify(h, .client, sid) catch {
        disconnect(h);
        return false;
    };
    return true;
}

pub fn read(h: Handle, dest: []u8) !usize {
    var n: u32 = undefined;
    if (!ReadFile(h, dest.ptr, @intCast(dest.len), &n, null).toBool()) return switch (win.GetLastError()) {
        // PIPE_NOWAIT 的空读是 NO_DATA，已关闭的客户端则是 BROKEN_PIPE。
        .NO_DATA => error.WouldBlock,
        .BROKEN_PIPE, .PIPE_NOT_CONNECTED => error.Closed,
        else => error.ChannelFailed,
    };
    if (n == 0) return error.Closed;
    return n;
}

pub fn write(h: Handle, bytes: []const u8) !usize {
    var n: u32 = undefined;
    if (!WriteFile(h, bytes.ptr, @intCast(@min(bytes.len, 65536)), &n, null).toBool()) return switch (win.GetLastError()) {
        .NO_DATA, .BROKEN_PIPE, .PIPE_NOT_CONNECTED => error.Closed,
        else => error.ChannelFailed,
    };
    if (n == 0) return error.WouldBlock;
    return n;
}

pub fn relay(name: []const u8) !void {
    const h = try connect(name, true);
    defer win.CloseHandle(h);
    try @import("mcp_windows_relay.zig").run(h);
}
