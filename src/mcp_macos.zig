const std = @import("std");
const c = std.c;
const Address = c.sockaddr.un;
extern "c" fn getpeereid(fd: c_int, uid: *c.uid_t, gid: *c.gid_t) c_int;

// Darwin 没有抽象套接字。十六进制保留连接名的大小写，最长路径含 NUL 为 104 字节。
fn address(uid: c.uid_t, name: []const u8) Address {
    var addr: Address = .{ .path = @splat(0) };
    const path = socketPath(&addr.path, uid, name);
    addr.len = @intCast(@offsetOf(Address, "path") + path.len);
    return addr;
}

fn socketPath(buf: *[104]u8, uid: u32, name: []const u8) [:0]const u8 {
    return std.mem.printSentinel(buf, "/tmp/kunaui-{d}/{x}", .{ uid, name }, 0) catch unreachable;
}

fn pathOf(addr: *const Address) [:0]const u8 {
    return addr.path[0 .. addr.len - @offsetOf(Address, "path") :0];
}

fn privateDir(uid: c.uid_t, create: bool) !void {
    var buf: [24]u8 = undefined;
    const path = std.mem.printSentinel(&buf, "/tmp/kunaui-{d}", .{uid}, 0) catch unreachable;
    if (create and c.mkdir(path.ptr, 0o700) != 0 and c.errno(-1) != .EXIST) return error.ListenFailed;
    var stat: c.Stat = undefined;
    if (c.fstatat(c.AT.FDCWD, path.ptr, &stat, c.AT.SYMLINK_NOFOLLOW) != 0) return error.ChannelUnavailable;
    if (!c.S.ISDIR(stat.mode) or stat.uid != uid or stat.mode & 0o077 != 0) return error.PermissionDenied;
}

fn sameUser(fd: c_int) bool {
    var uid: c.uid_t = undefined;
    var gid: c.gid_t = undefined;
    return getpeereid(fd, &uid, &gid) == 0 and uid == c.geteuid();
}

fn configure(fd: c_int, nonblocking: bool) !void {
    if (c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) < 0) return error.SocketFailed;
    if (nonblocking) {
        const flags = c.fcntl(fd, c.F.GETFL);
        const nonblock: c_int = @bitCast(c.O{ .NONBLOCK = true });
        if (flags < 0 or c.fcntl(fd, c.F.SETFL, flags | nonblock) < 0) return error.SocketFailed;
    }
}

fn socket(nonblocking: bool) !c_int {
    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = c.close(fd);
    try configure(fd, nonblocking);
    return fd;
}

fn removeSocket(path: [:0]const u8) !void {
    var stat: c.Stat = undefined;
    if (c.fstatat(c.AT.FDCWD, path.ptr, &stat, c.AT.SYMLINK_NOFOLLOW) != 0) {
        if (c.errno(-1) == .NOENT) return;
        return error.ListenFailed;
    }
    if (!c.S.ISSOCK(stat.mode) or stat.uid != c.geteuid()) return error.ChannelInUse;
    if (c.unlink(path.ptr) != 0) return error.ListenFailed;
}

// 持锁直到停止监听。进程崩溃时内核释放锁，下次启动才能清理遗留套接字。
pub const Endpoint = struct {
    lock: c_int = -1,
    addr: Address = undefined,

    fn lockPath(self: *const Endpoint, buf: *[110]u8) [:0]const u8 {
        return std.mem.printSentinel(buf, "{s}.lock", .{pathOf(&self.addr)}, 0) catch unreachable;
    }

    fn unlock(self: *Endpoint) void {
        var buf: [110]u8 = undefined;
        _ = c.unlink(self.lockPath(&buf).ptr);
        _ = c.close(self.lock);
        self.lock = -1;
    }

    pub fn listen(self: *Endpoint, name: []const u8) !c_int {
        const uid = c.geteuid();
        try privateDir(uid, true);
        self.addr = address(uid, name);
        var buf: [110]u8 = undefined;
        const lock = c.open(self.lockPath(&buf).ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .EXLOCK = true, .NONBLOCK = true, .NOFOLLOW = true, .CLOEXEC = true }, @as(c_int, 0o600));
        if (lock < 0) return if (c.errno(lock) == .AGAIN) error.ChannelInUse else error.ListenFailed;
        var stat: c.Stat = undefined;
        if (c.fstat(lock, &stat) != 0 or !c.S.ISREG(stat.mode) or stat.uid != uid or stat.nlink != 1 or stat.size != 0) {
            _ = c.close(lock);
            return error.ChannelInUse;
        }
        self.lock = lock;
        errdefer self.unlock();
        const fd = try socket(true);
        errdefer _ = c.close(fd);
        const path = pathOf(&self.addr);
        try removeSocket(path);
        if (c.bind(fd, @ptrCast(&self.addr), self.addr.len) != 0) return error.ListenFailed;
        errdefer removeSocket(path) catch {};
        if (c.listen(fd, 1) != 0) return error.ListenFailed;
        return fd;
    }

    pub fn deinit(self: *Endpoint) void {
        if (self.lock < 0) return;
        removeSocket(pathOf(&self.addr)) catch {};
        self.unlock();
    }
};

pub fn connect(name: []const u8) !c_int {
    const uid = c.geteuid();
    try privateDir(uid, false);
    const addr = address(uid, name);
    const fd = try socket(false);
    errdefer _ = c.close(fd);
    if (c.connect(fd, @ptrCast(&addr), addr.len) != 0) return error.ChannelUnavailable;
    if (!sameUser(fd)) return error.PermissionDenied;
    return fd;
}

pub fn accept(listener: c_int) ?c_int {
    const fd = c.accept(listener, null, null);
    if (fd < 0) return null;
    configure(fd, true) catch {
        _ = c.close(fd);
        return null;
    };
    if (sameUser(fd)) return fd;
    _ = c.close(fd);
    return null;
}

test "macOS MCP · 最长连接名可用且在大小写不敏感的文件系统中仍能区分" {
    const label: [40]u8 = @splat('A');
    var buf: [104]u8 = undefined;
    const longest = socketPath(&buf, std.math.maxInt(u32), &label);
    try std.testing.expectEqual(103, longest.len);
    try std.testing.expectEqual(0, buf[103]);
    var other: [104]u8 = undefined;
    try std.testing.expect(!std.ascii.eqlIgnoreCase(socketPath(&buf, 501, "Main"), socketPath(&other, 501, "main")));
}

test "macOS MCP · 区分大小写、拒绝重复监听，非阻塞地接收同一用户" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    var buf: [40]u8 = undefined;
    const name = try std.fmt.bufPrint(&buf, "Mac-{d}", .{c.getpid()});
    var first: Endpoint = .{};
    defer first.deinit();
    const fd = try first.listen(name);
    defer _ = c.close(fd);
    var second: Endpoint = .{};
    defer second.deinit();
    try std.testing.expectError(error.ChannelInUse, second.listen(name));
    var lower: [40]u8 = undefined;
    const other = try second.listen(std.ascii.lowerString(&lower, name));
    defer _ = c.close(other);
    try std.testing.expect(accept(fd) == null);
    const client = try connect(name);
    defer _ = c.close(client);
    const peer = accept(fd) orelse return error.MissingPeer;
    defer _ = c.close(peer);
    try std.testing.expect(accept(other) == null);
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(c.E.AGAIN, c.errno(c.read(peer, &byte, 1)));
}

test "macOS MCP · 恢复遗留套接字，停止后释放名称，保留同名普通文件" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    var buf: [40]u8 = undefined;
    const name = try std.fmt.bufPrint(&buf, "stale-{d}", .{c.getpid()});
    var endpoint: Endpoint = .{};
    defer endpoint.deinit();
    const old = try endpoint.listen(name);
    _ = c.close(old);
    _ = c.close(endpoint.lock);
    endpoint.lock = -1;
    const fd = try endpoint.listen(name);
    _ = c.close(fd);
    endpoint.deinit();
    const path = pathOf(&endpoint.addr);
    const file = c.open(path.ptr, .{ .CREAT = true, .EXCL = true, .CLOEXEC = true }, @as(c_int, 0o600));
    if (file < 0) return error.PathNotReleased;
    defer _ = c.unlink(path.ptr);
    defer _ = c.close(file);
    try std.testing.expectError(error.ChannelInUse, endpoint.listen(name));
    var stat: c.Stat = undefined;
    try std.testing.expect(c.fstat(file, &stat) == 0 and stat.nlink == 1);
}
