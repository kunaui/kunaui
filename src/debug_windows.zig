const std = @import("std");
const windows = std.os.windows;
const Io = std.Io;
const Link = @This();

extern "kernel32" fn PeekNamedPipe(windows.HANDLE, ?*anyopaque, u32, ?*u32, *u32, ?*u32) callconv(.winapi) windows.BOOL;
extern "kernel32" fn SetNamedPipeHandleState(windows.HANDLE, *const u32, ?*const u32, ?*const u32) callconv(.winapi) windows.BOOL;
extern "kernel32" fn WriteFile(windows.HANDLE, [*]const u8, u32, *u32, ?*anyopaque) callconv(.winapi) windows.BOOL;

child: std.process.Child,
io: Io,
stderr: [512]u8 = undefined,
stderr_len: usize = 0,

fn absolute(path: []const u8) bool {
    return switch (std.fs.path.getWin32PathType(u8, path)) {
        .drive_absolute, .unc_absolute, .local_device => true,
        else => false,
    };
}

fn python(io: Io, a: std.mem.Allocator) ![]const u8 {
    const env: std.process.Environ = .{ .block = .global };
    if (env.getWindows(std.unicode.utf8ToUtf16LeStringLiteral("KUNA_PYTHON"))) |wide| {
        const path = try std.unicode.wtf16LeToWtf8Alloc(a, wide);
        if (!absolute(path) or !std.ascii.endsWithIgnoreCase(path, ".exe")) return error.InvalidPythonPath;
        return path;
    }
    // 不从当前分析目录执行同名程序，也不触发应用商店的 Python 占位别名。
    const wide = env.getWindows(std.unicode.utf8ToUtf16LeStringLiteral("PATH")) orelse return error.PythonNotFound;
    var paths = std.mem.splitScalar(u8, try std.unicode.wtf16LeToWtf8Alloc(a, wide), ';');
    while (paths.next()) |entry| {
        const dir = std.mem.trim(u8, entry, " \t\"");
        if (!absolute(dir) or std.ascii.endsWithIgnoreCase(std.mem.trimEnd(u8, dir, "\\/"), "\\Microsoft\\WindowsApps")) continue;
        for ([_][]const u8{ "python.exe", "python3.exe" }) |name| {
            const path = try std.fs.path.join(a, &.{ dir, name });
            Io.Dir.accessAbsolute(io, path, .{}) catch |err| switch (err) {
                error.FileNotFound, error.AccessDenied, error.BadPathName, error.NameTooLong => continue,
                else => return err,
            };
            return path;
        }
    }
    return error.PythonNotFound;
}

pub fn start(io: Io, script: []const u8, args: [8][]const u8) !Link {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const exe = try python(io, arena.allocator());
    const argv = [_][]const u8{ exe, "-I", "-u", "-X", "utf8", "-c", script } ++ args;
    var child = try std.process.spawn(io, .{
        .argv = &argv,
        .create_no_window = true,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    errdefer child.kill(io);
    // 命令按行发送。桥接进程繁忙时，不能让写操作阻塞界面。
    const pipe_nowait: u32 = 1;
    if (!SetNamedPipeHandleState(child.stdin.?.handle, &pipe_nowait, null, null).toBool()) return error.PipeMode;
    return .{ .child = child, .io = io };
}

pub fn send(self: *Link, bytes: []const u8) bool {
    var written: u32 = 0;
    return WriteFile(self.child.stdin.?.handle, bytes.ptr, @intCast(bytes.len), &written, null).toBool() and written == bytes.len;
}

// 每个管道只有一个读取者。null 表示暂时没有数据，0 表示对端关闭。
fn read(self: *Link, file: Io.File, buf: []u8) !?usize {
    var available: u32 = 0;
    if (!PeekNamedPipe(file.handle, null, 0, null, &available, null).toBool()) return 0;
    if (available == 0) return null;
    return try file.readStreaming(self.io, &.{buf[0..@min(buf.len, available)]});
}

fn drainErrors(self: *Link, buf: []u8) !void {
    // LLDB 和 Python 启动诊断不能混入 JSON，也不能在管道写满后卡住子进程。
    for (0..16) |_| {
        const n = try self.read(self.child.stderr.?, buf) orelse return;
        if (n == 0) return;
        const keep = @min(n, self.stderr.len - self.stderr_len);
        @memcpy(self.stderr[self.stderr_len..][0..keep], buf[0..keep]);
        self.stderr_len += keep;
    }
}

pub fn receive(self: *Link, buf: []u8) !?usize {
    try self.drainErrors(buf);
    return self.read(self.child.stdout.?, buf);
}

pub fn diagnostic(self: *const Link) []const u8 {
    const text = std.mem.trim(u8, self.stderr[0..self.stderr_len], " \t\r\n");
    for (0..@min(text.len, 4)) |trim| {
        const prefix = text[0 .. text.len - trim];
        if (std.unicode.utf8ValidateSlice(prefix)) return prefix;
    }
    return "";
}

pub fn close(self: *Link, graceful: bool) void {
    if (graceful) _ = self.send("detach\n");
    self.child.stdin.?.close(self.io);
    self.child.stdin = null;
    defer self.child.kill(self.io);
    // 关闭输入同样触发分离。等待期间继续排空快照，避免阻塞 LLDB 的清理。
    const start_time = Io.Timestamp.now(self.io, .awake);
    const timeout: windows.LARGE_INTEGER = -10 * 10_000;
    var buf: [4096]u8 = undefined;
    while (start_time.durationTo(.now(self.io, .awake)).toMilliseconds() < 450) {
        if (windows.ntdll.NtWaitForSingleObject(self.child.id.?, .FALSE, &timeout) == windows.NTSTATUS.WAIT_0) {
            _ = self.child.wait(self.io) catch return;
            return;
        }
        for (0..16) |_| {
            const n = (self.receive(&buf) catch break) orelse break;
            if (n == 0) break;
        }
    }
}

fn nextLine(link: *Link, buf: []u8) ![]const u8 {
    var len: usize = 0;
    const started = Io.Timestamp.now(link.io, .awake);
    while (started.durationTo(.now(link.io, .awake)).toMilliseconds() < 8000) {
        if (try link.receive(buf[len..])) |n| {
            if (n == 0) return error.BridgeExited;
            len += n;
            if (buf[len - 1] == '\n') return buf[0 .. len - 1];
            if (len == buf.len) return error.LineTooLong;
        } else try link.io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.BridgeTimedOut;
}

const bridge = @embedFile("lldb_bridge.py");
const launch_args = [8][]const u8{
    "C:\\应用 目录\\kunaui.exe",
    "launch",
    "C:\\无效 目录\\<目标>.exe",
    "--file \"C:\\文档 目录\\文件.txt\" \"\"",
    "C:\\工作 目录\\",
    "",
    "",
    "",
};

test "Windows LLDB · 无模块或无效目标时，实际桥接进程返回失败快照并退出" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var link = try start(std.testing.io, bridge, launch_args);
    defer link.close(false);
    var buf: [4096]u8 = undefined;
    const packet = try nextLine(&link, &buf);
    const Failure = struct { state: []const u8, message: []const u8 };
    const response = try std.json.parseFromSlice(Failure, std.testing.allocator, packet, .{});
    defer response.deinit();
    try std.testing.expectEqualStrings("failed", response.value.state);
    const message = response.value.message;
    try std.testing.expect(std.mem.find(u8, message, "KUNA_LLDB_PYTHON") != null or std.mem.eql(u8, message, "无法载入本地目标文件"));
}

test "Windows LLDB · 带空格与中文的启动参数、独立诊断管道和双向 UTF-8" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const script = "__name__ = 'bridge_test'\n" ++ bridge ++ "\n" ++
        \\channel = WindowsChannel()
        \\request = parse_request(sys.argv[1:])
        \\print('诊断' + 'x' * 65536, flush=True)
        \\send(**request)
        \\packet = None
        \\while packet is None:
        \\    packet = channel.poll()
        \\send(command=packet.decode().strip())
    ;
    var link = try start(std.testing.io, script, launch_args);
    defer link.close(false);
    var buf: [4096]u8 = undefined;
    const packet = try nextLine(&link, &buf);
    const Request = struct { path: []const u8, args: []const []const u8, cwd: []const u8 };
    const response = try std.json.parseFromSlice(Request, std.testing.allocator, packet, .{ .ignore_unknown_fields = true });
    defer response.deinit();
    try std.testing.expectEqualStrings(launch_args[2], response.value.path);
    try std.testing.expectEqualStrings(launch_args[4], response.value.cwd);
    const argv = response.value.args;
    try std.testing.expectEqual(3, argv.len);
    try std.testing.expectEqualStrings("C:\\文档 目录\\文件.txt", argv[1]);
    try std.testing.expectEqualStrings("", argv[2]);
    try std.testing.expect(std.mem.startsWith(u8, link.diagnostic(), "诊断"));
    try std.testing.expect(link.send("测试命令\n"));
    const command = try std.json.parseFromSlice(struct { command: []const u8 }, std.testing.allocator, try nextLine(&link, &buf), .{});
    defer command.deinit();
    try std.testing.expectEqualStrings("测试命令", command.value.command);
}
