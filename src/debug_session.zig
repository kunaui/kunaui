const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const posix = std.posix;
const os = @import("builtin").os.tag;
pub const supported = os == .linux or os == .macos or os == .windows;
const c = std.c;
const Allocator = std.mem.Allocator;
const tools = @import("tool_discovery.zig");
pub const Phase = enum { idle, connecting, stopped, running, closed, failed };
pub const RequestKind = enum { remote, launch, attach, reconnect };
pub const Request = struct {
    kind: RequestKind = .remote,
    path: []const u8 = "",
    args: []const u8 = "",
    cwd: []const u8 = "",
    pid: ?u64 = null,
    endpoint: []const u8 = "",
    slice: ?@import("macho_slice.zig").Arch = null,
};
pub const LifecycleEvent = enum { begin, reconnect, running, stopped, closed, failed };

pub fn transition(phase: Phase, event: LifecycleEvent) !Phase {
    return switch (event) {
        .begin => switch (phase) {
            .idle, .closed, .failed => .connecting,
            else => error.InvalidTransition,
        },
        .reconnect => switch (phase) {
            .closed, .failed => .connecting,
            else => error.InvalidTransition,
        },
        .running => switch (phase) {
            .connecting, .stopped, .running => .running,
            else => error.InvalidTransition,
        },
        .stopped => switch (phase) {
            .connecting, .running, .stopped => .stopped,
            else => error.InvalidTransition,
        },
        .closed => switch (phase) {
            .connecting, .running, .stopped, .closed, .failed => .closed,
            else => error.InvalidTransition,
        },
        .failed => switch (phase) {
            .connecting, .running, .stopped, .failed => .failed,
            else => error.InvalidTransition,
        },
    };
}

pub fn parsePid(text: []const u8) !u64 {
    if (text.len == 0) return error.BadPid;
    for (text) |ch| if (!std.ascii.isDigit(ch)) return error.BadPid;
    const pid = std.fmt.parseInt(u64, text, 10) catch return error.BadPid;
    if (pid == 0) return error.BadPid;
    return pid;
}

pub fn validateArguments(args: []const u8) !void {
    for (args) |ch| if (ch == 0 or ch == '\n' or ch == '\r' or ch == ';' or ch == '&' or ch == '|' or ch == '>' or ch == '<' or ch == '`' or ch == '$') return error.UnsafeArguments;
}

pub fn validateRequest(request: Request) !void {
    if (request.path.len == 0) return error.MissingTarget;
    for (request.path) |ch| if (ch == 0) return error.InvalidRequest;
    for (request.cwd) |ch| if (ch == 0) return error.InvalidRequest;
    try validateArguments(request.args);
    switch (request.kind) {
        .remote, .reconnect => if (request.endpoint.len == 0) return error.BadEndpoint,
        .launch => {},
        .attach => if (request.pid == null or request.pid.? == 0 or (os == .windows and request.pid.? > std.math.maxInt(u32))) return error.BadPid,
    }
}

const Frame = struct { pc: u64, va: ?u64, module: []const u8, name: []const u8 };
const Thread = struct { id: u64, name: []const u8 };
const Register = struct { name: []const u8, value: []const u8 };
const Memory = struct { address: ?u64 = null, value: []const u8 = "", message: []const u8 = "" };
pub const Snapshot = struct {
    state: Phase = .idle,
    pid: u64 = 0,
    tid: u64 = 0,
    message: []const u8 = "",
    reason: []const u8 = "",
    frames: []const Frame = &.{},
    frame: usize = 0,
    threads: []const Thread = &.{},
    registers: []const Register = &.{},
    breaks: []const u64 = &.{},
    disabled: []const u64 = &.{},
    watch_revision: u64 = 0,
    memory: []const Memory = &.{},
};

pub fn endpoint(buf: []u8, host: []const u8, port: []const u8) ![]const u8 {
    if (host.len == 0 or host.len > 253 or port.len == 0) return error.BadEndpoint;
    for (host) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.findScalar(u8, ".-:", ch) == null) return error.BadEndpoint;
    for (port) |ch| if (!std.ascii.isDigit(ch)) return error.BadEndpoint;
    const number = std.fmt.parseInt(u16, port, 10) catch return error.BadEndpoint;
    if (number == 0) return error.BadEndpoint;
    if (std.mem.findScalar(u8, host, ':') != null) {
        _ = std.Io.net.Ip6Address.parse(host, number) catch return error.BadEndpoint;
        return std.fmt.bufPrint(buf, "[{s}]:{d}", .{ host, number });
    }
    return std.fmt.bufPrint(buf, "{s}:{d}", .{ host, number });
}

const Link = if (os == .windows) @import("debug_windows.zig") else SocketLink;

fn startLink(io: std.Io, request: Request) !Link {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try std.process.executablePath(io, &buf);
    var pid_buf: [24]u8 = undefined;
    const pid = if (request.pid) |value| try std.fmt.bufPrint(&pid_buf, "{d}", .{value}) else "";
    const arch = if (request.slice) |slice| @tagName(slice) else "";
    const args = [_][]const u8{ buf[0..n], @tagName(request.kind), request.path, request.args, request.cwd, pid, request.endpoint, arch };
    return Link.start(io, @embedFile("lldb_bridge.py"), args);
}

const SocketLink = struct {
    child: std.process.Child,
    fd: c_int,
    io: std.Io,

    fn start(io: std.Io, script: []const u8, args: [8][]const u8) !SocketLink {
        var sockets: [2]c_int = undefined;
        const flags = if (os == .macos) c.SOCK.STREAM else c.SOCK.STREAM | c.SOCK.CLOEXEC;
        if (c.socketpair(c.AF.UNIX, flags, 0, &sockets) != 0) return error.SocketPair;
        errdefer _ = c.close(sockets[0]);
        defer _ = c.close(sockets[1]);
        // Darwin 的 socketpair 不接受 SOCK_CLOEXEC。
        if (os == .macos) for (sockets) |fd| {
            if (c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) < 0) return error.SocketPair;
        };
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const python = tools.executable(io, arena.allocator(), "python3", "KUNA_PYTHON") catch |err| switch (err) {
            error.InvalidAbsolutePath => return error.InvalidPythonPath,
            error.ToolNotFound => return error.PythonNotFound,
            else => return err,
        };
        const argv = [_][]const u8{ python, "-I", "-u", "-c", script } ++ args;
        const child = try std.process.spawn(io, .{
            .argv = &argv,
            .stdin = .{ .file = .{ .handle = sockets[1], .flags = .{ .nonblocking = false } } },
            .stdout = .ignore,
            .stderr = .ignore,
        });
        return .{ .fd = sockets[0], .child = child, .io = io };
    }

    fn receive(self: *SocketLink, buf: []u8) !?usize {
        const n = c.recv(self.fd, buf.ptr, buf.len, c.MSG.DONTWAIT);
        if (n < 0) return switch (c.errno(n)) {
            .AGAIN, .INTR => null,
            else => error.ReceiveFailed,
        };
        return @intCast(n);
    }

    fn send(self: *SocketLink, bytes: []const u8) bool {
        if (!supported) unreachable;
        return c.send(self.fd, bytes.ptr, bytes.len, c.MSG.DONTWAIT | c.MSG.NOSIGNAL) == bytes.len;
    }

    fn close(self: *SocketLink, graceful: bool) void {
        if (!supported) unreachable;
        // 切换文件或关闭窗口时，先给 LLDB 机会分离进程。
        if (graceful and self.send("detach\n")) {
            var fds = [_]posix.pollfd{.{ .fd = self.fd, .events = 0, .revents = 0 }};
            _ = posix.poll(&fds, 450) catch 0;
        }
        _ = c.close(self.fd);
        self.child.kill(self.io);
    }
};

pub const Session = struct {
    host: ui.TextBuffer = .{},
    port: ui.TextBuffer = .{},
    target_path: ui.TextBuffer = .{},
    arguments: ui.TextBuffer = .{},
    working_directory: ui.TextBuffer = .{},
    pid: ui.TextBuffer = .{},
    status: ui.TextBuffer = .{},
    request_kind: RequestKind = .remote,
    section: enum { stack, threads, registers, breaks, memory } = .stack,
    watches: @import("debug_workflow.zig").Watches = .{},
    watch_input: ui.TextBuffer = .{},
    watch_error: []const u8 = "",
    follow: bool = true,
    phase: Phase = .idle,
    data: Snapshot = .{},
    parsed: ?std.json.Parsed(Snapshot) = null,
    link: ?Link = null,
    input: std.ArrayList(u8) = .empty,
    due: ?f64 = null,
    seek: ?u64 = null,

    pub fn deinit(s: *Session, a: Allocator) void {
        if (s.link) |*l| l.close(s.online());
        if (s.parsed) |p| p.deinit();
        s.input.deinit(a);
        s.host.deinit();
        s.port.deinit();
        s.target_path.deinit();
        s.arguments.deinit();
        s.working_directory.deinit();
        s.pid.deinit();
        s.status.deinit();
        s.watch_input.deinit();
    }

    pub fn open(s: *Session) void {
        if (s.host.text().len == 0) s.host.set("127.0.0.1");
        if (s.port.text().len == 0) s.port.set("1234");
    }

    pub fn request(s: *const Session, endpoint_text: []const u8, pid_value: ?u64) Request {
        var value: Request = .{ .kind = s.request_kind, .path = s.target_path.text() };
        switch (s.request_kind) {
            .launch => {
                value.args = s.arguments.text();
                value.cwd = s.working_directory.text();
            },
            .attach => value.pid = pid_value,
            .remote, .reconnect => value.endpoint = endpoint_text,
        }
        return value;
    }

    pub fn online(s: *const Session) bool {
        return s.phase == .stopped or s.phase == .running;
    }

    pub fn pc(s: *const Session) ?u64 {
        if (s.phase != .stopped or s.data.frames.len == 0) return null;
        return s.data.frames[0].va;
    }

    pub fn hasBreakpoint(s: *const Session, address: u64) bool {
        return s.online() and std.mem.findScalar(u64, s.data.breaks, address) != null;
    }

    pub fn marked(s: *const Session, address: u64) bool {
        return s.hasBreakpoint(address) and std.mem.findScalar(u64, s.data.disabled, address) == null;
    }

    pub fn reading(s: *const Session, index: usize) ?Memory {
        if (s.phase != .stopped or s.data.watch_revision != s.watches.revision or index >= s.data.memory.len) return null;
        return s.data.memory[index];
    }

    pub fn connect(s: *Session, w: *W, ctx: *ui.Context) void {
        if (!supported) return;
        if (s.link != null or w.inventory == null or w.offline) return;
        var buf: [270]u8 = undefined;
        const remote = if (s.request_kind == .remote or s.request_kind == .reconnect)
            (endpoint(&buf, s.host.text(), s.port.text()) catch return s.status.set("请填写主机名或 IP，端口范围为 1–65535。"))
        else
            "";
        if (s.target_path.text().len == 0) s.target_path.set(w.inventory.?.request.path);
        const pid_value = if (s.request_kind == .attach) parsePid(s.pid.text()) catch return s.status.set("请填写有效的 PID。") else null;
        var request_value = s.request(remote, pid_value);
        request_value.slice = w.inventory.?.request.slice;
        validateRequest(request_value) catch |err| return s.status.set(switch (err) {
            error.MissingTarget => "请填写目标文件路径。",
            error.UnsafeArguments => "参数只允许作为纯文本传递，不能包含 shell 控制符。",
            error.BadPid => "请填写有效的 PID。",
            else => "调试请求无效。",
        });
        s.link = startLink(w.engine.io, request_value) catch |err| {
            s.phase = .failed;
            if (os == .windows) return s.status.set(switch (err) {
                error.PythonNotFound, error.InvalidPythonPath, error.FileNotFound => "找不到 Python 3，请将 python.exe 加入 PATH，或将 KUNA_PYTHON 设为解释器的绝对路径。",
                else => ctx.print("无法启动调试桥接进程 · {s}", .{@errorName(err)}),
            });
            return s.status.set(ctx.print("启动失败 · {s} · 请检查 KUNA_PYTHON、KUNA_LLDB_PYTHON，或安装 Xcode LLDB", .{@errorName(err)}));
        };
        s.phase = .connecting;
        s.status.clear();
        s.due = ctx.time + 20;
        s.section = .stack;
        ctx.frameIn(0.03);
    }

    fn finish(s: *Session, phase: Phase, message: []const u8) void {
        s.status.set(message);
        if (s.link) |*l| l.close(false);
        s.link = null;
        s.due = null;
        s.seek = null;
        s.phase = phase;
        s.input.clearRetainingCapacity();
        if (s.parsed) |p| p.deinit();
        s.parsed = null;
        s.data = .{};
    }

    fn sendRaw(s: *Session, ctx: *ui.Context, bytes: []const u8) void {
        if (s.link == null or s.due != null) return;
        if (!s.link.?.send(bytes)) return s.finish(.failed, "LLDB 通道已关闭");
        s.due = ctx.time + 10;
        ctx.frameIn(0.02);
    }

    pub fn send(s: *Session, ctx: *ui.Context, command: []const u8, value: ?u64) void {
        if (s.link == null) return;
        if (s.phase == .connecting and std.mem.eql(u8, command, "detach")) return s.finish(.closed, "连接已取消");
        if (s.due != null) return;
        const bytes = if (value) |n| ctx.print("{s} {d}\n", .{ command, n }) else ctx.print("{s}\n", .{command});
        if (!s.link.?.send(bytes)) return s.finish(.failed, "LLDB 通道已关闭");
        s.due = ctx.time + 10;
        ctx.frameIn(0.02);
    }

    pub fn selectFrame(s: *Session, ctx: *ui.Context, index: usize) void {
        if (s.phase != .stopped or index >= s.data.frames.len) return;
        s.send(ctx, "frame", index);
    }

    // 分块接收，字符串由当前快照持有。
    pub fn receive(s: *Session, a: Allocator, chunk: []const u8) !void {
        var bytes = chunk;
        while (bytes.len != 0) {
            const n = std.mem.findScalar(u8, bytes, '\n') orelse bytes.len;
            if (s.input.items.len + n > 256 * 1024) return error.MessageTooLarge;
            try s.input.appendSlice(a, bytes[0..n]);
            if (n == bytes.len) return;
            bytes = bytes[n + 1 ..];
            const parsed = try std.json.parseFromSlice(Snapshot, a, s.input.items, .{ .allocate = .alloc_always });
            s.input.clearRetainingCapacity();
            const update = parsed.value;
            if (update.state == .failed or update.state == .closed) {
                defer parsed.deinit();
                return s.finish(update.state, update.message);
            }
            const before = s.pc();
            if (s.parsed) |p| p.deinit();
            s.parsed = parsed;
            s.data = update;
            s.phase = update.state;
            if (s.phase != .stopped) {
                s.data.memory = &.{};
                s.data.registers = &.{};
                s.data.frame = 0;
            }
            s.status.set(update.message);
            s.due = null;
            if (s.follow and (s.pc() != before or s.pc() == null)) s.seek = s.pc();
        }
    }

    pub fn sync(s: *Session, w: *W, ctx: *ui.Context, closing: bool) void {
        if (!supported) return;
        if (s.link == null) return;
        var buf: [16384]u8 = undefined;
        for (0..16) |_| {
            const n = (s.link.?.receive(&buf) catch return s.finish(.failed, "调试通道读取失败")) orelse break;
            if (n == 0) {
                if (os == .windows) {
                    const detail = s.link.?.diagnostic();
                    if (detail.len > 0) return s.finish(.failed, ctx.print("调试桥接进程退出 · {s}", .{detail}));
                }
                return s.finish(.failed, "LLDB 意外退出，请检查运行库或设备连接");
            }
            s.receive(w.engine.gpa, buf[0..n]) catch return s.finish(.failed, "LLDB 返回了无效数据");
            if (s.link == null) return;
        }
        if (s.due != null and ctx.time >= s.due.?) return s.finish(.failed, switch (s.request_kind) {
            .remote, .reconnect => "LLDB 请求超时，请检查端口与远程调试服务状态",
            .launch, .attach => "LLDB 请求超时，请检查本地进程和调试权限",
        });
        // 仅在暂停时同步变更，后续单步由桥接进程随快照刷新。
        if (s.phase == .stopped and s.due == null and s.data.watch_revision != s.watches.revision) {
            const items = s.watches.request(ctx.alloc()) catch return s.finish(.failed, "无法准备内存观察");
            const command = ctx.print("watches {d} {s}\n", .{ s.watches.revision, items });
            s.sendRaw(ctx, command);
        }
        if (s.seek) |va| {
            if (!closing and w.database == null and w.dialog == null and w.menu == null and w.loading != .functions) {
                s.seek = null;
                if (s.follow and w.selected_address != va) w.openAt(va, .assembly);
            }
        }
        if (!s.online() and s.phase != .connecting) return;
        ctx.frameIn(if (s.due != null) 0.03 else 0.12);
    }
};
