const std = @import("std");
const ui = @import("nanoui").ui;
const v = @import("style.zig");
const W = @import("workspace.zig").Workspace;
const project = @import("project.zig");
const recovery_status = @import("recovery_status.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const delay = 5;
const windows = @import("builtin").os.tag == .windows;
const marker_permissions: Io.File.Permissions = if (windows) .default_file else .fromMode(0o600);

// 锁文件不随 SQLite 快照的原子替换而改变。
pub const status_limits: recovery_status.Limits = .{};

pub const Draft = struct {
    path: []const u8,
    marker: []const u8,
    lock: Io.File,

    fn create(w: *W, dir: []const u8) !Draft {
        const a = w.engine.gpa;
        const io = w.engine.io;
        var key: [16]u8 = undefined;
        io.random(&key);
        const name = std.fmt.bytesToHex(key, .lower) ++ ".kdb".*;
        const path = try std.fs.path.join(a, &.{ dir, &name });
        errdefer a.free(path);
        const marker = try std.mem.concat(a, u8, &.{ path, ".lock" });
        errdefer a.free(marker);
        const cwd = Io.Dir.cwd();
        const file = try cwd.createFile(io, marker, .{
            .exclusive = true,
            .permissions = marker_permissions,
            .lock = .exclusive,
            .lock_nonblocking = true,
        });
        errdefer {
            file.close(io);
            cwd.deleteFile(io, marker) catch {};
        }
        try file.writeStreamingAll(io, w.inventory.?.request.path);
        try file.sync(io);
        return .{ .path = path, .marker = marker, .lock = file };
    }

    fn valid(name: []const u8) bool {
        if (name.len != 36 or !std.mem.endsWith(u8, name, ".kdb")) return false;
        for (name[0..32]) |ch| if (!std.ascii.isHex(ch)) return false;
        return true;
    }

    fn deletingPath(a: Allocator, marker: []const u8) ![]u8 {
        return std.mem.concat(a, u8, &.{ marker, ".deleting" });
    }

    fn deleting(io: Io, path: []const u8) bool {
        const file = Io.Dir.cwd().openFile(io, path, .{ .follow_symlinks = false }) catch return false;
        file.close(io);
        return true;
    }

    pub fn acquire(w: *W, path: []const u8) !Draft {
        if (!valid(std.fs.path.basename(path))) return error.InvalidDraft;
        const a = w.engine.gpa;
        const owned = try a.dupe(u8, path);
        errdefer a.free(owned);
        const marker = try std.mem.concat(a, u8, &.{ path, ".lock" });
        errdefer a.free(marker);
        const removing = try deletingPath(a, marker);
        defer a.free(removing);
        if (deleting(w.engine.io, removing)) return error.WouldBlock;
        const file = try Io.Dir.cwd().openFile(w.engine.io, marker, .{ .lock = .exclusive, .lock_nonblocking = true, .follow_symlinks = false });
        if (deleting(w.engine.io, removing)) {
            file.close(w.engine.io);
            return error.WouldBlock;
        }
        return .{ .path = owned, .marker = marker, .lock = file };
    }

    pub fn release(d: Draft, io: Io, a: Allocator, erase: bool) !void {
        defer a.free(d.path);
        defer a.free(d.marker);
        if (!erase) {
            d.lock.close(io);
            return;
        }
        const cwd = Io.Dir.cwd();
        const removing = try deletingPath(a, d.marker);
        defer a.free(removing);
        const tombstone = try cwd.createFile(io, removing, .{ .exclusive = true, .permissions = marker_permissions });
        tombstone.close(io);
        errdefer cwd.deleteFile(io, removing) catch {};
        d.lock.close(io);
        cwd.deleteFile(io, d.path) catch |err| if (err != error.FileNotFound) return err;
        try cwd.deleteFile(io, d.marker);
        try cwd.deleteFile(io, removing);
    }
};

const Entry = struct {
    path: []const u8,
    source: []const u8,
    modified: i64,
    size: u64,

    fn newer(_: void, a: Entry, b: Entry) bool {
        return a.modified > b.modified;
    }
};

pub const State = struct {
    directory: ?[:0]const u8 = null,
    current: ?Draft = null,
    entries: std.ArrayList(Entry) = .empty,
    confirm: ?usize = null,
    pending: bool = false,
    due: ?f64 = null,
    saved: bool = false,
    problem: ?anyerror = null,
    prompt: bool = false,
    status: recovery_status.Report = .{},

    pub fn init(self: *State, w: *W, base: []const u8) void {
        self.prepare(w, base) catch |err| {
            self.problem = err;
            return;
        };
        self.scan(w);
        self.prompt = self.entries.items.len > 0;
    }

    fn prepare(self: *State, w: *W, base: []const u8) !void {
        const a = w.engine.gpa;
        const io = w.engine.io;
        const path = try std.fs.path.join(a, &.{ base, "recovery" });
        defer a.free(path);
        const cwd = Io.Dir.cwd();
        _ = try cwd.createDirPathStatus(io, path, if (windows) .default_dir else .fromMode(0o700));
        self.directory = try cwd.realPathFileAlloc(io, path, a);
    }

    pub fn contains(self: *const State, w: *W, path: []const u8) bool {
        const dir = self.directory orelse return false;
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const n = Io.Dir.cwd().realPathFile(w.engine.io, std.fs.path.dirname(path) orelse ".", &buf) catch return false;
        if (windows) return std.os.windows.eqlIgnoreCaseWtf8(dir, buf[0..n]);
        return std.mem.eql(u8, dir, buf[0..n]);
    }

    fn clear(self: *State, a: Allocator) void {
        for (self.entries.items) |entry| {
            a.free(entry.path);
            a.free(entry.source);
        }
        self.entries.clearRetainingCapacity();
        self.confirm = null;
    }

    pub fn deinit(self: *State, w: *W) void {
        const a = w.engine.gpa;
        if (self.current) |d| d.release(w.engine.io, a, false) catch unreachable;
        if (self.directory) |dir| a.free(dir);
        self.clear(a);
        self.entries.deinit(a);
    }

    pub fn scan(self: *State, w: *W) void {
        self.clear(w.engine.gpa);
        self.collect(w) catch |err| {
            self.problem = err;
        };
        std.mem.sortUnstable(Entry, self.entries.items, {}, Entry.newer);
        const now = Io.Timestamp.now(w.engine.io, .real).toSeconds();
        self.status = recovery_status.inspect(self.entries.items, now, status_limits);
    }

    fn collect(self: *State, w: *W) !void {
        const root = self.directory orelse return;
        const io = w.engine.io;
        const a = w.engine.gpa;
        const cwd = Io.Dir.cwd();
        var dir = try cwd.openDir(io, root, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |file| {
            if (file.kind != .file or !Draft.valid(file.name)) continue;
            const path = try std.fs.path.join(a, &.{ root, file.name });
            defer a.free(path);
            const d = Draft.acquire(w, path) catch |err| switch (err) {
                error.WouldBlock, error.FileNotFound => continue,
                else => return err,
            };
            defer d.release(io, a, false) catch unreachable;
            const stat = try cwd.statFile(io, path, .{ .follow_symlinks = false });
            if (stat.kind != .file) continue;
            var reader = d.lock.reader(io, &.{});
            const source = try reader.interface.allocRemaining(a, .limited(Io.Dir.max_path_bytes));
            errdefer a.free(source);
            try self.entries.ensureUnusedCapacity(a, 1);
            self.entries.appendAssumeCapacity(.{ .path = try a.dupe(u8, path), .source = source, .modified = stat.mtime.toSeconds(), .size = stat.size });
        }
    }

    pub fn changed(self: *State) void {
        self.pending = true;
        self.saved = false;
    }

    pub fn discard(self: *State, w: *W) void {
        if (self.current) |d| d.release(w.engine.io, w.engine.gpa, true) catch |err| {
            self.problem = err;
        };
        self.current = null;
        self.pending = false;
        self.saved = false;
        self.due = null;
    }

    pub fn failed(self: *State, err: anyerror) void {
        self.problem = err;
        self.pending = true;
        self.due = null;
    }

    pub fn completed(self: *State) void {
        self.problem = null;
        self.saved = !self.pending;
    }

    // 按首个未保存改动计时，连续编辑不会无限推迟。
    pub fn tick(self: *State, w: *W, c: *ui.Context) void {
        const dir = self.directory orelse return;
        if (self.prompt and w.dialog == null and w.database == null and w.loading != .functions) {
            self.prompt = false;
            if (self.entries.items.len != 0) {
                w.openDialog(.recovery);
                c.changed = true;
                c.frameIn(0);
            }
        }
        if (w.inventory == null or !w.book.dirty or !self.pending) return;
        if (self.due == null) self.due = c.time + @as(f64, if (self.problem == null) delay else 30);
        const left = self.due.? - c.time;
        if (left > 0) return c.frameIn(@floatCast(left));
        if (w.database != null or w.loading != null or w.dialog != null or w.menu != null or c.input.down) return;
        if (self.current == null) self.current = Draft.create(w, dir) catch |err| {
            self.failed(err);
            return c.frameIn(30);
        };
        w.database = project.Job.start(w, self.current.?.path, .autosave) catch |err| {
            self.failed(err);
            return c.frameIn(30);
        };
        self.pending = false;
        self.due = null;
        c.frameIn(0.05);
    }
};

pub fn view(w: *W, c: *ui.Context) void {
    const state = &w.recovery;
    if (state.problem) |err| ui.text(c, c.print("恢复文件操作失败 · {s}", .{@errorName(err)}), .{ .size = 13, .color = v.red, .wrap = true });
    ui.text(c, "修改后约 5 秒自动保存。恢复副本可另存为数据库，不会覆盖原库。", .{ .size = 13, .color = v.muted, .wrap = true });
    const list = ui.div(c).column().wFull().grow().gap(8).scrollY();
    defer list.end();
    if (state.entries.items.len == 0) {
        const empty = ui.div(c).column().wFull().pt(80).itemsCenter().gap(12);
        defer empty.end();
        ui.icon(c, "checkmark", .{ .size = 24, .color = v.mint });
        v.text(c, "没有待恢复的工作区", 15, v.ink);
        return;
    }
    const now = Io.Timestamp.now(w.engine.io, .real).toSeconds();
    for (state.entries.items, 0..) |entry, idx| {
        ui.key(c, entry.path);
        const box = ui.div(c).column().wFull().gap(7).p(12).rounded(8).bg(v.bg);
        defer box.end();
        // 删除会刷新列表，当前帧继续使用原标签。
        const source = c.print("{s}", .{entry.source});
        ui.text(c, std.fs.path.basename(source), .{ .size = 15, .color = v.ink, .weight = .semibold, .truncate = .ellipsis });
        ui.text(c, source, .{ .size = 12, .color = v.muted, .truncate = .ellipsis });
        const row = ui.div(c).row().wFull().itemsCenter().gap(6);
        defer row.end();
        const minutes = @divFloor(@max(0, now - entry.modified), 60);
        const age = if (minutes < 1) "刚刚" else if (minutes < 60) c.print("{d} 分钟前", .{minutes}) else if (minutes < 1440) c.print("{d} 小时前", .{@divFloor(minutes, 60)}) else c.print("{d} 天前", .{@divFloor(minutes, 1440)});
        v.text(c, age, 12, v.mint);
        if (c.size.w >= 500) v.mono(c, c.print("{d} KiB", .{entry.size / 1024}), 12, v.muted);
        v.space(c);
        if (state.confirm == idx) {
            if (v.button(c, "", "取消", "", false)) state.confirm = null;
            if (v.button(c, "", "确认删除", "", false)) {
                const d = Draft.acquire(w, entry.path) catch |err| {
                    state.problem = err;
                    return;
                };
                d.release(w.engine.io, w.engine.gpa, true) catch |err| {
                    state.problem = err;
                    return;
                };
                state.scan(w);
                return;
            }
        } else {
            if (v.button(c, "", "删除", "", false)) state.confirm = idx;
            if (v.button(c, "", "恢复", "", true)) {
                w.dismiss(c);
                w.openSelected(entry.path);
                return;
            }
        }
    }
}
