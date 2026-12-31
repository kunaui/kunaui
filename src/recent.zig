const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const v = @import("style.zig");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const limit = 10;
const capacity = 2 * limit;
const isDatabase = @import("project.zig").isDatabase;

pub const Filter = enum { all, pinned, database, binary };

// 会话只引用最近项目的下标，移除记录时一同清除。
const History = struct {
    paths: []const []const u8,
    pinned: usize = 0,
    session: []const usize = &.{},
};

const Track = struct {
    previous: bool = false,
    current: bool = false,
    closed: bool = false,
    blocked: bool = false,
    selected: bool = false,
};

const Info = struct {
    status: enum { available, missing, unavailable },
    size: u64 = 0,

    fn read(io: std.Io, path: []const u8) Info {
        const stat = Dir.cwd().statFile(io, path, .{}) catch |err| return .{
            .status = if (err == error.FileNotFound) .missing else .unavailable,
        };
        if (stat.kind != .file) return .{ .status = .unavailable };
        return .{ .status = .available, .size = stat.size };
    }
};

pub fn storagePath(a: Allocator) ![]const u8 {
    return @import("desktop_paths.zig").file(a, .state, "recent.json");
}

pub const List = struct {
    file: ?[]const u8 = null,
    paths: [capacity][]const u8 = undefined,
    info: [capacity]Info = undefined,
    track: [capacity]Track = @splat(.{}),
    started: bool = false,
    len: usize = 0,
    pinned: usize = 0,
    warning: bool = false,
    query: ui.TextBuffer = .{},
    filter: Filter = .all,
    indices: [capacity]usize = undefined,
    count: usize = 0,
    cursor: usize = 0,
    reveal: bool = true,
    block_keys: bool = false,
    resume_cursor: usize = 0,

    pub fn load(self: *List, a: Allocator, io: std.Io, file: []const u8) void {
        self.file = a.dupe(u8, file) catch @panic("OOM");
        const bytes = Dir.cwd().readFileAlloc(io, file, a, .limited(256 * 1024)) catch |err| {
            self.warning = err != error.FileNotFound;
            return;
        };
        defer a.free(bytes);
        const json = std.mem.trimStart(u8, bytes, " \r\n\t");
        if (std.mem.startsWith(u8, json, "[")) {
            const old = std.json.parseFromSlice([]const []const u8, a, json, .{}) catch {
                self.warning = true;
                return;
            };
            defer old.deinit();
            self.restore(a, .{ .paths = old.value });
        } else {
            const saved = std.json.parseFromSlice(History, a, json, .{}) catch {
                self.warning = true;
                return;
            };
            defer saved.deinit();
            self.restore(a, saved.value);
        }
        self.refresh(io);
        self.rebuild();
    }

    fn restore(self: *List, a: Allocator, history: History) void {
        for (history.paths, 0..) |path, i| {
            if (i < history.pinned and self.pinned == limit) continue;
            if (!std.fs.path.isAbsolute(path) or path.len > Dir.max_path_bytes or std.mem.findScalar(u8, path, 0) != null or self.index(path) != null) continue;
            self.paths[self.len] = a.dupe(u8, path) catch @panic("OOM");
            if (history.session.len <= capacity) self.track[self.len].previous = std.mem.findScalar(usize, history.session, i) != null;
            self.len += 1;
            if (i < history.pinned) self.pinned += 1;
            if (self.len - self.pinned == limit) break;
        }
    }

    pub fn refresh(self: *List, io: std.Io) void {
        for (self.paths[0..self.len], 0..) |path, i| self.info[i] = Info.read(io, path);
    }

    pub fn reset(self: *List) void {
        self.query.clear();
        self.filter = .all;
        self.rebuild();
    }

    pub fn rebuild(self: *List) void {
        const needle = std.mem.trim(u8, self.query.text(), " \t\r\n");
        self.count = 0;
        self.cursor = 0;
        self.reveal = true;
        for (self.paths[0..self.len], 0..) |path, i| {
            const include = switch (self.filter) {
                .all => true,
                .pinned => i < self.pinned,
                .database => isDatabase(path),
                .binary => !isDatabase(path),
            };
            if (!include or (needle.len > 0 and std.ascii.findIgnoreCase(path, needle) == null)) continue;
            self.indices[self.count] = i;
            self.count += 1;
        }
    }

    pub fn deinit(self: *List, a: Allocator) void {
        if (self.file) |file| a.free(file);
        self.query.deinit();
        for (self.paths[0..self.len]) |p| a.free(p);
        self.* = .{};
    }

    fn index(self: *const List, path: []const u8) ?usize {
        for (self.paths[0..self.len], 0..) |p, i| if (std.mem.eql(u8, p, path)) return i;
        return null;
    }

    fn persist(self: *List, w: *W) !void {
        const file = self.file orelse return;
        const a = w.engine.gpa;
        const io = w.engine.io;
        const paths = self.paths[0..self.len];
        var indices: [capacity]usize = undefined;
        var n: usize = 0;
        for (self.track[0..self.len], 0..) |track, i| {
            if (if (self.started) track.current else track.previous) {
                indices[n] = i;
                n += 1;
            }
        }
        const bytes = if (self.pinned == 0 and n == 0)
            try std.json.Stringify.valueAlloc(a, paths, .{})
        else
            try std.json.Stringify.valueAlloc(a, History{ .paths = paths, .pinned = self.pinned, .session = indices[0..n] }, .{});
        defer a.free(bytes);
        var out = try Dir.cwd().createFileAtomic(io, file, .{
            .replace = true,
            .make_path = true,
            .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600),
        });
        defer out.deinit(io);
        try out.file.writeStreamingAll(io, bytes);
        try out.replace(io);
        self.warning = false;
    }

    // 跨窗口只同步项目，保留各自的查询和筛选。
    pub fn syncFrom(self: *List, a: Allocator, other: *const List) void {
        var tracks = other.track;
        const active = if (self.resume_cursor < self.len) other.index(self.paths[self.resume_cursor]) else null;
        for (other.paths[0..other.len], 0..) |path, i| {
            if (self.index(path)) |old| {
                tracks[i].selected = self.track[old].selected;
                tracks[i].blocked = self.track[old].blocked;
            } else {
                tracks[i].selected = false;
                tracks[i].blocked = false;
            }
        }
        self.resume_cursor = active orelse 0;
        self.track = tracks;
        for (self.paths[0..self.len]) |path| a.free(path);
        self.len = other.len;
        self.pinned = other.pinned;
        self.started = other.started;
        for (other.paths[0..other.len], 0..) |path, i| {
            self.paths[i] = a.dupe(u8, path) catch @panic("OOM");
            self.info[i] = other.info[i];
        }
        self.rebuild();
    }

    fn changed(self: *List, w: *W) void {
        self.rebuild();
        if (w.windows) |windows| windows.update(w, .recent);
        self.persist(w) catch {
            self.warning = true;
        };
    }

    fn projectIndex(self: *const List, w: *const W) ?usize {
        const inv = w.inventory orelse return null;
        if (w.recovered) return null;
        if (w.database_path.text().len == 0) return self.index(inv.request.path);
        if (self.index(w.database_path.text())) |idx| return idx;
        var buf: [Dir.max_path_bytes]u8 = undefined;
        const n = Dir.cwd().realPathFile(w.engine.io, w.database_path.text(), &buf) catch return null;
        return self.index(buf[0..n]);
    }

    pub fn closeWindow(self: *List, w: *const W) void {
        if (self.projectIndex(w)) |i| self.track[i].closed = true;
    }

    // 只在成功打开或保存后更新，保留本次退出时依次关闭的窗口。
    fn capture(self: *List, w: *W, index_now: usize) bool {
        const group = w.windows orelse return false;
        self.started = true;
        var current: [capacity]bool = @splat(false);
        current[index_now] = true;
        for (group.items.items) |state| {
            const other = &state.workspace;
            if (other != w) {
                if (self.projectIndex(other)) |i| current[i] = true;
            }
        }
        var modified = false;
        for (self.track[0..self.len], 0..) |*t, i| {
            const included = current[i] or t.closed;
            modified = modified or t.current != included;
            t.current = included;
        }
        return modified;
    }

    pub fn remember(self: *List, w: *W, path: []const u8) void {
        const a = w.engine.gpa;
        var buf: [Dir.max_path_bytes]u8 = undefined;
        const n = Dir.cwd().realPathFile(w.engine.io, path, &buf) catch return;
        const canonical = buf[0..n];
        const existing = self.index(canonical);
        const i = existing orelse blk: {
            if (self.len - self.pinned == limit) self.dropLast(a);
            self.paths[self.len] = a.dupe(u8, canonical) catch @panic("OOM");
            self.track[self.len] = .{};
            self.len += 1;
            break :blk self.len - 1;
        };
        self.info[i] = Info.read(w.engine.io, canonical);
        const target = if (i < self.pinned) 0 else self.pinned;
        const session_changed = self.capture(w, i);
        if (existing != null and i == target and !self.warning and !session_changed) return;
        self.move(i, target);
        self.changed(w);
    }

    fn move(self: *List, from: usize, to: usize) void {
        if (from == to) return;
        const path = self.paths[from];
        const info = self.info[from];
        const track = self.track[from];
        if (from > to) {
            std.mem.copyBackwards([]const u8, self.paths[to + 1 .. from + 1], self.paths[to..from]);
            std.mem.copyBackwards(Info, self.info[to + 1 .. from + 1], self.info[to..from]);
            std.mem.copyBackwards(Track, self.track[to + 1 .. from + 1], self.track[to..from]);
        } else {
            std.mem.copyForwards([]const u8, self.paths[from..to], self.paths[from + 1 .. to + 1]);
            std.mem.copyForwards(Info, self.info[from..to], self.info[from + 1 .. to + 1]);
            std.mem.copyForwards(Track, self.track[from..to], self.track[from + 1 .. to + 1]);
        }
        self.paths[to] = path;
        self.info[to] = info;
        self.track[to] = track;
    }

    fn dropLast(self: *List, a: Allocator) void {
        self.len -= 1;
        a.free(self.paths[self.len]);
    }

    pub fn togglePin(self: *List, w: *W, i: usize) void {
        if (i < self.pinned) {
            self.pinned -= 1;
            self.move(i, self.pinned);
            if (self.len - self.pinned > limit) self.dropLast(w.engine.gpa);
        } else {
            if (self.pinned == limit) return;
            self.move(i, 0);
            self.pinned += 1;
        }
        self.changed(w);
    }

    fn remove(self: *List, w: *W, i: usize) void {
        if (i < self.pinned) self.pinned -= 1;
        self.move(i, self.len - 1);
        self.dropLast(w.engine.gpa);
        self.changed(w);
    }

    pub fn activate(self: *List, w: *W, c: *ui.Context, i: usize) void {
        const path = self.paths[i];
        self.info[i] = Info.read(w.engine.io, path);
        w.dismiss(c);
        if (self.info[i].status == .available or hasDatabase(w, path)) return w.open(path);
        w.openDialog(.open);
        w.input.set(path);
        w.input.want_selection = .{ 0, path.len };
        w.dialog_error = "文件不可用，请浏览或输入新路径。";
    }
};

pub fn hasDatabase(w: *W, path: []const u8) bool {
    if (@import("project.zig").isDatabase(path)) return false;
    var buf: [Dir.max_path_bytes]u8 = undefined;
    const name = std.fmt.bufPrint(&buf, "{s}.kdb", .{path}) catch return false;
    const stat = Dir.cwd().statFile(w.engine.io, name, .{ .follow_symlinks = false }) catch return false;
    return stat.kind == .file;
}

pub fn suggest(w: *W, buf: *[Dir.max_path_bytes]u8) []const u8 {
    const current = w.database_path.text();
    if (current.len > 0) return current;
    const suffix = if (w.recovered) ".recovered.kdb" else ".kdb";
    const name = std.fmt.bufPrint(buf, "{s}{s}", .{ w.inventory.?.request.path, suffix }) catch return "";
    if (!w.recovered) return name;
    // 恢复副本只预填尚未占用的路径。
    _ = Dir.cwd().statFile(w.engine.io, name, .{ .follow_symlinks = false }) catch |err| return if (err == error.FileNotFound) name else "";
    return "";
}

pub fn choice(w: *W, c: *ui.Context) void {
    const path = w.pending_open.text();
    const database = c.print("{s}.kdb", .{path});
    const file = ui.div(c).column().wFull().p(12).rounded(8).bg(v.bg).gap(5).tooltip(database, .{});
    ui.text(c, std.fs.path.basename(database), .{ .size = 14, .color = v.mint, .mono = true, .truncate = .ellipsis });
    ui.text(c, std.fs.path.dirname(database) orelse ".", .{ .size = 12, .color = v.muted, .truncate = .ellipsis });
    file.end();
    ui.text(c, "打开数据库可恢复标注和分析结果。重新分析后保存将覆盖同名数据库，要保留原库请用“另存为”。", .{ .wrap = true, .size = 13, .color = v.muted });
    const row = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer row.end();
    if (v.button(c, "", "取消", "", false)) return w.dismiss(c);
    v.space(c);
    if (v.button(c, "", "重新分析", "", false)) {
        w.dismiss(c);
        return w.openSelected(path);
    }
    if (v.button(c, "", "打开数据库", "", true) or c.input.key == .enter or c.shortcut(.{ .key = ui.Shortcut.enter })) {
        w.dismiss(c);
        w.openSelected(database);
    }
}

pub fn view(w: *W, c: *ui.Context, home: bool) void {
    const list = &w.recent;
    if (!home) {
        const header = ui.div(c).row().wFull().itemsCenter().gap(8);
        if (list.warning) v.text(c, "无法读写本地记录", 12, v.gold);
        v.space(c);
        if (list.len > list.pinned and v.button(c, "", if (list.pinned == 0) "清空记录" else "清空未固定记录", "", false)) {
            while (list.len > list.pinned) list.dropLast(w.engine.gpa);
            list.changed(w);
        }
        header.end();
        if (list.len == 0) return v.text(c, "暂无最近打开的文件", 14, v.muted);
        for (0..list.len) |i| if (projectRow(w, c, i, false, false)) return;
        return;
    }
    const body = ui.div(c).column().wFull().grow().clip();
    defer body.end();
    const h = if (body.interaction().rect) |r| r.h else 0;
    const target = @as(f32, @floatFromInt(list.cursor)) * 66;
    var rows = ui.list(c, .{ .count = list.count, .row_height = 66, .scroll_to = if (list.reveal) @max(0, target - @max(0, h - 66) / 2) else null });
    defer rows.end();
    list.reveal = false;
    while (rows.next()) |idx| if (projectRow(w, c, list.indices[idx], true, idx == list.cursor)) return;
}

fn projectRow(w: *W, c: *ui.Context, i: usize, home: bool, selected: bool) bool {
    const list = &w.recent;
    const path = list.paths[i];
    const info = list.info[i];
    const db = isDatabase(path);
    const pinned = i < list.pinned;
    const wide = c.size.w >= 680;
    const accent = if (info.status != .available) v.gold else if (db) v.mint else v.blue;
    ui.key(c, path);
    const box = ui.div(c).row().wFull().h(60).rounded(5).px(9).bg(if (selected) v.selected else if (home) v.bg else v.panel).itemsCenter().gap(6);
    defer box.end();
    const hit = ui.div(c).row().w(0).grow().hFull().itemsCenter().gap(if (wide) 12 else 7).px(if (wide) 8 else 2).rounded(6).hover(v.hover).control().tooltip(path, .{});
    c.addA11y(hit.index, .button, path, "", selected, true);
    ui.div(c).size(3, 24).rounded(1).bg(if (selected) v.accent else ui.Color.transparent).end();
    const icon = ui.div(c).size(if (wide) 34 else 26, 34).center();
    ui.icon(c, if (db) "internaldrive" else "doc", .{ .size = 17, .color = accent });
    icon.end();
    const details = ui.div(c).column().w(0).grow().gap(4).clip();
    ui.text(c, std.fs.path.basename(path), .{ .size = 14, .weight = .semibold, .color = v.ink, .truncate = .ellipsis });
    ui.text(c, std.fs.path.dirname(path) orelse ".", .{ .size = 12, .color = v.muted, .truncate = .ellipsis });
    details.end();
    switch (info.status) {
        .missing => v.text(c, "文件缺失", 12, v.gold),
        .unavailable => v.text(c, "不可用", 12, v.gold),
        .available => if (wide and home) v.mono(c, c.print("{Bi:.1}", .{info.size}), 12, v.muted),
    }
    if (wide) {
        const tag = ui.div(c).row().w(62).h(24).center();
        v.text(c, if (db) "数据库" else "二进制", 12, v.muted);
        tag.end();
    }
    const clicked = hit.clicked();
    hit.end();
    if (clicked) {
        list.activate(w, c, i);
        return true;
    }
    const enabled = pinned or list.pinned < limit;
    const pin = ui.div(c).row().w(if (wide) 60 else 46).h(30).rounded(6).center().hover(v.hover).control().tooltip(if (pinned) "取消固定" else if (enabled) "固定到顶部" else "最多固定 10 个项目", .{});
    v.text(c, if (pinned) "已固定" else "固定", 12, if (pinned) v.mint else if (enabled) v.muted else v.faint);
    const toggle = enabled and pin.clicked();
    pin.end();
    if (toggle) {
        list.togglePin(w, i);
        return true;
    }
    if (v.tool(c, "xmark", "移除记录，保留文件", true)) {
        list.remove(w, i);
        return true;
    }
    return false;
}
