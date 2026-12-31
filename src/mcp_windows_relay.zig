const std = @import("std");
const win = std.os.windows;
const Handle = win.HANDLE;
const Bool = win.BOOL;
const Overlapped = extern struct {
    internal: usize = 0,
    internal_high: usize = 0,
    offset: u64 = 0,
    event: Handle,
};

extern "kernel32" fn ReadFile(Handle, [*]u8, u32, *u32, ?*Overlapped) callconv(.winapi) Bool;
extern "kernel32" fn WriteFile(Handle, [*]const u8, u32, *u32, ?*Overlapped) callconv(.winapi) Bool;
extern "kernel32" fn CreateEventW(?*const win.SECURITY_ATTRIBUTES, Bool, Bool, ?[*:0]const u16) callconv(.winapi) ?Handle;
extern "kernel32" fn GetOverlappedResult(Handle, *Overlapped, *u32, Bool) callconv(.winapi) Bool;
extern "kernel32" fn CancelIoEx(Handle, ?*Overlapped) callconv(.winapi) Bool;
extern "kernel32" fn CancelSynchronousIo(Handle) callconv(.winapi) Bool;
extern "kernel32" fn WaitForSingleObject(Handle, u32) callconv(.winapi) u32;
extern "kernel32" fn WaitForMultipleObjects(u32, [*]const Handle, Bool, u32) callconv(.winapi) u32;

// 标准输入通常是同步匿名管道。单独读取，避免阻塞窗口的响应或关闭通知。
const Input = struct {
    pipe: Handle,
    event: Handle,
    stop: std.atomic.Value(bool) = .init(false),
    eof_sent: bool = false,

    fn upload(in: *Input) void {
        var buf: [8192]u8 = undefined;
        while (!in.stop.load(.acquire)) {
            var len: u32 = undefined;
            if (!ReadFile(std.Io.File.stdin().handle, &buf, buf.len, &len, null).toBool()) len = 0;
            // 命名管道没有单向关闭。NUL 不会出现在合法 JSON 文本中，
            // 用它标记输入结束，等窗口发完已排队的响应后再断开。
            var data: []const u8 = if (len == 0) "\x00" else buf[0..len];
            while (data.len != 0) {
                if (in.stop.load(.acquire)) return;
                var op: Overlapped = .{ .event = in.event };
                var n: u32 = undefined;
                if (!WriteFile(in.pipe, data.ptr, @intCast(data.len), &n, &op).toBool()) {
                    if (win.GetLastError() != .IO_PENDING or !GetOverlappedResult(in.pipe, &op, &n, .TRUE).toBool()) return;
                }
                if (n == 0) return;
                data = data[n..];
            }
            if (len == 0) {
                in.eof_sent = true;
                return;
            }
        }
    }

    fn shutdown(in: *Input, thread: std.Thread) void {
        in.stop.store(true, .release);
        // 线程可能刚通过 stop 检查，正在进入同步读取或异步写入。
        while (WaitForSingleObject(thread.getHandle(), 0) == 258) {
            _ = CancelSynchronousIo(thread.getHandle());
            _ = CancelIoEx(in.pipe, null);
            if (WaitForSingleObject(thread.getHandle(), 10) == 0) break;
        }
        thread.join();
    }
};

pub fn run(pipe: Handle) !void {
    const read_event = CreateEventW(null, .TRUE, .FALSE, null) orelse return error.ChannelFailed;
    defer win.CloseHandle(read_event);
    const write_event = CreateEventW(null, .TRUE, .FALSE, null) orelse return error.ChannelFailed;
    defer win.CloseHandle(write_event);
    var input = Input{ .pipe = pipe, .event = write_event };
    const thread = try std.Thread.spawn(.{}, Input.upload, .{&input});
    defer input.shutdown(thread);
    const wait = [_]Handle{ read_event, thread.getHandle() };
    var draining = false;
    var buf: [16384]u8 = undefined;
    while (true) {
        var op: Overlapped = .{ .event = read_event };
        var n: u32 = undefined;
        if (!ReadFile(pipe, &buf, buf.len, &n, &op).toBool()) {
            if (win.GetLastError() != .IO_PENDING) return;
            if (!draining) switch (WaitForMultipleObjects(wait.len, &wait, .FALSE, std.math.maxInt(u32))) {
                0 => {},
                1 => {
                    draining = input.eof_sent;
                    if (!draining) _ = CancelIoEx(pipe, &op);
                },
                else => {
                    _ = CancelIoEx(pipe, &op);
                    _ = GetOverlappedResult(pipe, &op, &n, .TRUE);
                    return error.ChannelFailed;
                },
            };
            if (!GetOverlappedResult(pipe, &op, &n, .TRUE).toBool()) return;
        }
        if (n == 0) return;
        const eof = buf[n - 1] == 0;
        var data = buf[0 .. n - @as(u32, @intFromBool(eof))];
        while (data.len > 0) {
            var written: u32 = undefined;
            if (!WriteFile(std.Io.File.stdout().handle, data.ptr, @intCast(data.len), &written, null).toBool() or written == 0) return error.WriteFailed;
            data = data[written..];
        }
        if (eof) return;
    }
}
