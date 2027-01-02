const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const Session = @import("mcp_rpc.zig").Session;
const c = std.c;
const A = std.mem.Allocator;
const linux = @import("builtin").os.tag == .linux;
const macos = @import("builtin").os.tag == .macos;
const darwin = @import("mcp_macos.zig");
const windows = @import("builtin").os.tag == .windows;
const pipe = @import("mcp_windows.zig");
pub const supported = linux or macos or windows;
const Descriptor = if (windows) isize else c_int;

fn handle(fd: Descriptor) std.os.windows.HANDLE {
    return @ptrFromInt(@as(usize, @intCast(fd)));
}

// 每个连接单独握手，按行处理；发送完上一条再复用响应内存。
const Channel = struct {
    session: Session = .{},
    input: [64 * 1024]u8 = undefined,
    start: usize = 0,
    end: usize = 0,
    arena: std.heap.ArenaAllocator,
    output: []const u8 = "",
    scanned: usize = 0,

    // Windows 中继在 stdin 结束时标记半关闭。先发送完整响应，等客户端读完再释放实例。
    input_state: enum { reading, draining, acknowledged } = .reading,

    fn receive(ch: *Channel, fd: Descriptor) !void {
        if (windows and ch.input_state == .draining) return error.Closed;
        if (ch.start != 0) {
            const left = ch.end - ch.start;
            std.mem.copyForwards(u8, ch.input[0..left], ch.input[ch.start..ch.end]);
            ch.start = 0;
            ch.end = left;
        }
        if (ch.end == ch.input.len) return error.RequestTooLarge;
        const space = ch.input[ch.end..];
        if (windows) {
            const n = try pipe.read(handle(fd), space);
            if (ch.input_state == .acknowledged) return error.Closed;
            const eof = space[n - 1] == 0;
            if (eof) ch.input_state = .draining;
            ch.end += n - @intFromBool(eof);
            return;
        }
        const n = c.read(fd, space.ptr, space.len);
        if (n < 0) return ioError(n);
        if (n == 0) return error.Closed;
        ch.end += @intCast(n);
    }

    fn cancelPending(ch: *Channel, w: *W) void {
        const pending = ch.session.pending orelse return;
        if (w.mcp.approval != null) {
            w.mcp.cancelProposal();
        } else if (w.types.batch != null and w.types.sequence == pending.sequence) {
            w.cancel();
            w.mcp.activity.record(pending.name, pending.address, .{ .problem = error.EditCancelled });
        }
        ch.session.pending = null;
    }

    // 等待用户期间仍处理断开和取消，后续调用留在队列。
    fn checkPending(ch: *Channel, fd: Descriptor, w: *W) !void {
        ch.receive(fd) catch |err| if (err != error.WouldBlock) return err;
        if (windows and ch.input_state == .draining) return error.Closed;
        while (std.mem.findScalarPos(u8, ch.input[0..ch.end], ch.scanned, '\n')) |end| {
            const line = ch.input[ch.scanned..end];
            if (ch.session.cancelled(ch.arena.allocator(), line)) {
                const tail = ch.input[end + 1 .. ch.end];
                std.mem.copyForwards(u8, ch.input[ch.scanned..][0..tail.len], tail);
                ch.end = ch.scanned + tail.len;
                ch.cancelPending(w);
                return;
            }
            ch.scanned = end + 1;
        }
    }

    fn pump(ch: *Channel, fd: Descriptor, w: *W) !void {
        if (ch.output.len != 0) {
            if (windows) {
                const n = try pipe.write(handle(fd), ch.output);
                ch.output = ch.output[n..];
                return;
            }
            const n = c.send(fd, ch.output.ptr, ch.output.len, c.MSG.NOSIGNAL);
            if (n < 0) return ioError(n);
            if (n == 0) return error.Closed;
            ch.output = ch.output[@intCast(n)..];
            return;
        }
        if (ch.session.pending) |pending| {
            if (w.mcp.approval != null or (w.types.batch != null and w.types.sequence == pending.sequence)) try ch.checkPending(fd, w);
            if (ch.session.pending == null) return;
            ch.output = try ch.session.finishEdit(ch.arena.allocator(), w) orelse return error.WouldBlock;
            return;
        }
        if (std.mem.findScalar(u8, ch.input[ch.start..ch.end], '\n')) |len| {
            const line = ch.input[ch.start..][0..len];
            ch.start += len + 1;
            ch.scanned = 0;
            _ = ch.arena.reset(.{ .retain_with_limit = 128 * 1024 });
            ch.output = try ch.session.request(ch.arena.allocator(), w, line) orelse "";
            return;
        }
        if (windows and ch.input_state == .draining) {
            _ = try pipe.write(handle(fd), "\x00");
            ch.input_state = .acknowledged;
            return;
        }
        try ch.receive(fd);
    }
};

fn ioError(n: isize) !void {
    return switch (c.errno(n)) {
        .INTR => {},
        .AGAIN => error.WouldBlock,
        else => error.ChannelFailed,
    };
}

pub fn run(init: std.process.Init.Minimal, args: []const []const u8) !void {
    const has_option = args.len == 4 and std.mem.eql(u8, args[1], "--mcp");
    const source = has_option and std.mem.eql(u8, args[3], "--allow-source");
    const edit = source or (has_option and std.mem.eql(u8, args[3], "--allow-edits"));
    const live = std.mem.eql(u8, args[1], "--mcp-connect");
    if (live or args.len == 2) {
        if (!supported) return error.UnsupportedPlatform;
        if (live and args.len != 3) return error.ExpectedProjectOrChannel;
        const name = if (live) args[2] else "main";
        if (!validName(name)) return error.InvalidName;
        if (windows) return pipe.relay(name);
        return relay(name);
    }
    if ((!edit and args.len != 3) or args[2].len == 0 or std.mem.startsWith(u8, args[2], "--")) return error.ExpectedProjectOrChannel;
    const a = std.heap.smp_allocator;
    var threaded = std.Io.Threaded.init(a, .{ .argv0 = .init(init.args), .environ = init.environ });
    defer threaded.deinit();
    var w = W.init(a, threaded.io());
    defer w.deinit();
    var session: Session = .{ .headless = true, .allow_edits = edit, .allow_source = source };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (edit) {
        const path = args[2];
        if (std.ascii.endsWithIgnoreCase(path, ".kdb")) {
            session.destination = path;
            session.revision = try @import("database.zig").Revision.read(threaded.io(), path);
        } else {
            session.destination = try std.fmt.bufPrint(&buffer, "{s}.kdb", .{path});
        }
    }
    w.openConfirmed(args[2]);
    // 独立模式直接使用标准流，不连接窗口。
    var input: [64 * 1024]u8 = undefined;
    var reader = std.Io.File.stdin().readerStreaming(threaded.io(), &input);
    while (true) {
        const line = reader.interface.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => return,
            error.StreamTooLong => return error.RequestTooLarge,
            error.ReadFailed => return reader.err.?,
        };
        _ = arena.reset(.{ .retain_with_limit = 128 * 1024 });
        const reply = try session.request(arena.allocator(), &w, line[0 .. line.len - 1]) orelse continue;
        try std.Io.File.stdout().writeStreamingAll(threaded.io(), reply);
    }
}

pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 40) return false;
    for (name) |b| if (!std.ascii.isAlphanumeric(b) and b != '-' and b != '_') return false;
    return true;
}

// Linux 抽象套接字随进程释放。两端都核对系统用户。
fn sameUser(fd: c_int) bool {
    var cred: extern struct { pid: i32, uid: u32, gid: u32 } = undefined;
    var len: c.socklen_t = @sizeOf(@TypeOf(cred));
    return c.getsockopt(fd, c.SOL.SOCKET, c.SO.PEERCRED, &cred, &len) == 0 and len == @sizeOf(@TypeOf(cred)) and cred.uid == c.getuid();
}

fn socket(name: []const u8, server: bool) !c_int {
    var addr: c.sockaddr.un = .{ .path = @splat(0) };
    const bytes = try std.fmt.bufPrint(addr.path[1..], "kunaui.{d}.{s}", .{ c.getuid(), name });
    const len: c.socklen_t = @intCast(@offsetOf(c.sockaddr.un, "path") + 1 + bytes.len);
    const flags: u32 = if (server) c.SOCK.NONBLOCK else 0;
    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM | c.SOCK.CLOEXEC | flags, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = c.close(fd);
    if (server) {
        if (c.bind(fd, @ptrCast(&addr), len) != 0) return error.ChannelInUse;
        if (c.listen(fd, 1) != 0) return error.ListenFailed;
    } else {
        if (c.connect(fd, @ptrCast(&addr), len) != 0) return error.ChannelUnavailable;
        if (!sameUser(fd)) return error.PermissionDenied;
    }
    return fd;
}

// 客户端只转发字节，协议和工作区状态留在窗口内。
fn relay(name: []const u8) !void {
    const fd = if (macos) try darwin.connect(name) else try socket(name, false);
    defer _ = c.close(fd);
    var fds = [_]std.posix.pollfd{
        .{ .fd = 0, .events = c.POLL.IN, .revents = 0 },
        .{ .fd = fd, .events = c.POLL.IN, .revents = 0 },
    };
    var buf: [16384]u8 = undefined;
    var input: [8192]u8 = undefined;
    var pending: []const u8 = "";
    var eof = false;
    while (true) {
        fds[0].fd = if (eof or pending.len != 0) -1 else 0;
        fds[1].events = if (pending.len == 0) c.POLL.IN else c.POLL.IN | c.POLL.OUT;
        _ = try std.posix.poll(&fds, -1);
        if (fds[1].revents & (c.POLL.IN | c.POLL.HUP | c.POLL.ERR) != 0) {
            const n = try std.posix.read(fd, &buf);
            if (n == 0) return;
            var out = buf[0..n];
            while (out.len > 0) {
                const written = c.write(1, out.ptr, out.len);
                if (written < 0) try ioError(written) else out = out[@intCast(written)..];
            }
        }
        if (fds[0].revents != 0) {
            pending = input[0..try std.posix.read(0, &input)];
            if (pending.len == 0) {
                eof = true;
                _ = c.shutdown(fd, c.SHUT.WR);
            }
        }
        if (pending.len != 0) {
            const sent = c.send(fd, pending.ptr, pending.len, c.MSG.DONTWAIT | c.MSG.NOSIGNAL);
            if (sent < 0) {
                if (c.errno(sent) != .AGAIN and c.errno(sent) != .INTR) return error.ChannelFailed;
            } else pending = pending[@intCast(sent)..];
        }
    }
}

pub const Server = struct {
    activity: @import("mcp_activity.zig").Log = .{},
    review: @import("mcp_review.zig").State = .{},
    shared: @import("mcp_selection.zig").State = .{},
    approval: ?@import("mcp_approval.zig").Proposal = null,
    require_review: bool = false,
    serial: u64 = 0,
    history: @import("mcp_history.zig").History = .{},
    paused: bool = false,
    undo_sequence: ?u64 = null,
    listener: Descriptor = -1,
    endpoint: if (macos) darwin.Endpoint else void = if (macos) .{} else {},
    allow_edits: bool = false,
    allow_source: bool = false,
    client: Descriptor = -1,
    channel: ?*Channel = null,
    name_buf: [40]u8 = undefined,
    name_len: usize = 0,

    pub fn editing(self: *const Server) bool {
        if (self.undo_sequence != null or self.approval != null) return true;
        const ch = self.channel orelse return false;
        return ch.session.pending != null;
    }

    pub fn pending(self: *const Server) ?[]const u8 {
        if (self.undo_sequence != null) return "undo_edit";
        const ch = self.channel orelse return null;
        return (ch.session.pending orelse return null).name;
    }

    pub fn undo(self: *Server, w: *W) void {
        if (self.editing() or self.history.len == 0 or !self.allow_edits) return;
        const result = @import("mcp_source.zig").start(w.engine.gpa, w, .undo_edit, .{ .object = .empty }, self.allow_source) catch |err| {
            self.activity.record("undo_edit", null, .{ .problem = err });
            return;
        };
        if (result == .pending) {
            self.undo_sequence = w.types.sequence;
        } else {
            self.activity.record("undo_edit", null, .{ .changed = result == .committed });
        }
    }

    pub fn name(self: *const Server) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn start(self: *Server, label: []const u8) !void {
        if (!supported) return error.UnsupportedPlatform;
        if (self.listener >= 0) return error.ChannelInUse;
        if (!validName(label)) return error.InvalidName;
        self.listener = if (windows)
            @intCast(@intFromPtr(try pipe.listen(label)))
        else if (macos)
            try self.endpoint.listen(label)
        else
            try socket(label, true);
        @memcpy(self.name_buf[0..label.len], label);
        self.name_len = label.len;
    }

    fn cancelProposal(self: *Server) void {
        const proposal = self.approval orelse return;
        if (self.channel) |ch| if (ch.session.pending) |p| {
            self.activity.record(p.name, p.address, .{ .problem = error.EditCancelled });
        };
        proposal.staged.tx.abort();
        self.approval = null;
    }

    fn disconnect(self: *Server, a: A) void {
        self.cancelProposal();
        self.shared.clear(a);
        if (self.channel) |ch| {
            if (linux or macos) _ = c.close(self.client);
            if (windows) pipe.disconnect(handle(self.client));
            ch.arena.deinit();
            a.destroy(ch);
            self.channel = null;
            self.client = -1;
        }
    }

    pub fn deinit(self: *Server, a: A) void {
        self.disconnect(a);
        self.shared.deinit(a);
        self.history.deinit();
        if ((linux or macos) and self.listener >= 0) _ = c.close(self.listener);
        if (macos) self.endpoint.deinit();
        if (windows and self.listener >= 0) std.os.windows.CloseHandle(handle(self.listener));
        self.* = .{};
    }

    fn accept(self: *Server) ?Descriptor {
        if (windows) {
            if (self.client >= 0 or !pipe.accept(handle(self.listener))) return null;
            return self.listener;
        }
        const fd = if (macos) darwin.accept(self.listener) orelse return null else blk: {
            const peer = c.accept4(self.listener, null, null, c.SOCK.CLOEXEC | c.SOCK.NONBLOCK);
            if (peer < 0) return null;
            if (sameUser(peer)) break :blk peer;
            _ = c.close(peer);
            return null;
        };
        if (self.client < 0) return fd;
        _ = c.close(fd);
        return null;
    }

    pub fn poll(self: *Server, w: *W, ctx: *ui.Context) void {
        if (!supported or self.listener < 0) return;
        const a = w.engine.gpa;
        ctx.frameIn(if (self.client < 0) 0.15 else 0.04);
        // 本地撤销与远端编辑共用同一个事务队列。
        if (self.undo_sequence) |seq| {
            if (w.types.sequence == seq and w.types.batch != null) return;
            self.undo_sequence = null;
            if (w.types.committed == seq) {
                self.activity.record("undo_edit", null, .{ .changed = true });
            } else self.activity.record("undo_edit", null, .{ .problem = if (w.types.message.text().len > 0) error.Rejected else error.EditCancelled });
            ctx.changed = true;
            return;
        }
        const before = self.activity.total;
        const was_editing = self.editing();
        const connected = self.client >= 0;
        const waiting = self.approval != null;
        defer if (self.activity.total != before or self.editing() != was_editing or connected != (self.client >= 0) or waiting != (self.approval != null)) {
            ctx.changed = true;
        };
        if (self.accept()) |fd| {
            const ch = a.create(Channel) catch {
                if (windows) pipe.disconnect(handle(fd)) else _ = c.close(fd);
                return;
            };
            ch.* = .{ .arena = .init(a), .session = .{ .allow_edits = self.allow_edits, .allow_source = self.allow_source } };
            // Default connections start on the visible project. Keep the choice stable across subsequent UI switches.
            if (w.host) |host| {
                const active = &host.current().workspace;
                if (active != w and active.inventory != null and active.database_path.text().len > 0 and std.mem.eql(u8, self.name(), "main")) {
                    ch.session.selection.id = active.inventory.?.generation;
                }
            }
            self.channel = ch;
            self.client = fd;
        }
        const ch = self.channel orelse return;
        for (0..8) |_| {
            ch.pump(self.client, w) catch |err| {
                if (err != error.WouldBlock) {
                    ch.cancelPending(w);
                    self.disconnect(a);
                }
                return;
            };
        }
        ctx.changed = true;
    }
};
