const std = @import("std");
const ui = @import("nanoui").ui;
const v = @import("style.zig");
const W = @import("workspace.zig").Workspace;
const Allocator = std.mem.Allocator;
const Batch = @import("multi_select.zig").Batch;

pub fn palette() [defaults.len]ui.Color {
    return .{ v.faint, v.red, v.gold, v.mint, v.blue, v.purple };
}
const defaults = [_][]const u8{ "无颜色", "珊瑚红", "琥珀黄", "薄荷绿", "天蓝", "紫罗兰" };
const Names = [defaults.len][]const u8;
const Counts = [defaults.len]usize;

fn valid(name: []const u8) bool {
    return name.len <= 48 and std.mem.findAny(u8, name, "\x00\r\n\t") == null;
}

pub const Saved = struct {
    marks: []const u8 = "",
    names: Names = @splat(""),
    filter: ?u8 = null,

    pub fn describe(self: Saved, a: Allocator) !Saved {
        var result = self;
        for (1..defaults.len) |id| {
            result.names[id] = if (self.names[id].len == 0) defaults[id] else try std.fmt.allocPrint(a, "{s} · {s}", .{ defaults[id], self.names[id] });
        }
        return result;
    }

    pub fn forFunction(self: *const Saved, idx: ?usize) []const u8 {
        if (idx == null or self.marks.len == 0) return "";
        return self.names[self.marks[idx.?] - '0'];
    }
};

pub const State = struct {
    marks: []u8 = &.{},
    reserve: @import("function_append.zig").Reserve = .{},
    names: Names = @splat(""),
    filter: ?u8 = null,
    target: ?usize = null,
    batch: bool = false,
    choice: ?u8 = null,
    totals: Counts = @splat(0),
    scope: Batch = .matches,

    pub fn deinit(self: *State, a: Allocator) void {
        self.reserve.clear(a, &self.marks);
        for (self.names) |name| a.free(name);
        self.* = .{};
    }

    pub fn save(self: *const State, a: Allocator) !Saved {
        var data: Saved = .{ .marks = try a.dupe(u8, self.marks), .filter = self.filter };
        for (&data.names, self.names) |*dest, name| dest.* = try a.dupe(u8, name);
        return data;
    }

    pub fn restore(self: *State, a: Allocator, data: Saved, n: usize) !void {
        if (data.marks.len != 0 and data.marks.len != n) return error.InvalidDatabase;
        for (data.marks) |mark| if (mark < '0' or mark >= '0' + defaults.len) return error.InvalidDatabase;
        if (data.filter) |id| if (id >= defaults.len) return error.InvalidDatabase;
        if (data.names[0].len != 0) return error.InvalidDatabase;
        for (data.names) |name| if (!valid(name)) return error.InvalidDatabase;
        self.marks = try a.dupe(u8, data.marks);
        errdefer self.deinit(a);
        for (&self.names, data.names) |*dest, name| dest.* = try a.dupe(u8, name);
        self.filter = data.filter;
    }

    pub fn at(self: *const State, idx: usize) u8 {
        return if (self.marks.len == 0) 0 else self.marks[idx] - '0';
    }

    pub fn label(self: *const State, id: u8) []const u8 {
        return if (self.names[id].len == 0) defaults[id] else self.names[id];
    }

    pub fn includes(self: *const State, idx: usize) bool {
        return self.filter == null or self.filter.? == self.at(idx);
    }

    pub fn open(self: *State, w: *W, idx: ?usize) void {
        self.totals = @splat(0);
        if (self.marks.len == 0) {
            self.totals[0] = w.functions().len;
        } else {
            for (self.marks) |mark| self.totals[mark - '0'] += 1;
        }
        self.select(w, idx);
    }

    pub fn select(self: *State, w: *W, idx: ?usize) void {
        self.target = idx;
        self.batch = idx == null;
        self.scope = .matches;
        const current = if (idx) |i| self.at(i) else 0;
        self.choose(w, if (current != 0) current else null);
    }

    fn choose(self: *State, w: *W, id: ?u8) void {
        self.choice = id;
        w.input.set(if (id) |i| self.names[i] else "");
        w.dialog_error = null;
    }
};

fn refresh(w: *W) void {
    w.filter();
    if (w.current.symbol) |idx| w.highlight = std.mem.findScalar(usize, w.matches.items, idx) orelse 0;
    w.saved = false;
}

fn filter(w: *W, c: *ui.Context, id: ?u8) void {
    if (w.colors.filter != id) {
        w.colors.filter = id;
        refresh(w);
    }
    w.show_notes = false;
    w.show_list = c.size.w < 740;
    w.dismiss(c);
}

fn apply(w: *W, c: *ui.Context) void {
    const s = &w.colors;
    const id = s.choice orelse return;
    const raw = std.mem.trim(u8, w.input.text(), " \t");
    const name = if (std.mem.eql(u8, raw, defaults[id])) "" else raw;
    if (!valid(name)) {
        w.dialog_error = "名称限 48 字节，不能包含换行或制表符。";
        return;
    }
    const a = w.engine.gpa;
    const rename = s.scope == .matches and id != 0 and !std.mem.eql(u8, s.names[id], name);
    if (rename) {
        for (1..defaults.len) |j| {
            if (j != id and (std.mem.eql(u8, name, defaults[j]) or std.mem.eql(u8, name, s.names[j])) and name.len > 0) {
                w.dialog_error = "其他颜色已使用这个名称。";
                return;
            }
        }
        const copy = a.dupe(u8, name) catch @panic("OOM");
        a.free(s.names[id]);
        s.names[id] = copy;
    }
    const rows: []const usize = if (s.batch) s.scope.rows(w) else &.{s.target.?};
    const changed = for (rows) |idx| {
        if (s.at(idx) != id) break true;
    } else false;
    if (changed) {
        if (s.marks.len == 0) {
            s.marks = a.alloc(u8, w.functions().len) catch @panic("OOM");
            @memset(s.marks, '0');
        }
        // 先按原筛选集合着色，再刷新可见行。
        for (rows) |idx| s.marks[idx] = '0' + id;
        if (id == 0 and std.mem.allEqual(u8, s.marks, '0')) {
            s.reserve.clear(a, &s.marks);
        }
        if (s.filter != null) refresh(w);
    }
    if (changed or rename) {
        w.book.dirty = true;
        w.saved = false;
        w.recovery.changed();
    }
    w.dismiss(c);
}

pub fn control(w: *W, c: *ui.Context) void {
    const current = w.colors.filter;
    const label = if (current) |id| w.colors.label(id) else "函数颜色标签";
    const button = ui.div(c).row().size(30, 30).center().gap(2).rounded(4).hover(v.hover).control().tooltip(w.keys.tip(c, label, .colors), .{});
    defer button.end();
    if (current) |id| {
        ui.div(c).size(12, 12).rounded(4).bg(palette()[id]).end();
    } else {
        for ([_]u8{ 1, 2, 4 }) |id| ui.div(c).size(4, 14).rounded(2).bg(palette()[id]).end();
    }
    c.addA11y(button.index, .button, label, "", current != null, true);
    if (button.clicked()) w.openDialog(.colors);
}

pub fn view(w: *W, c: *ui.Context) void {
    const s = &w.colors;
    const compact = c.size.w < 560;
    const count = if (s.batch) s.scope.rows(w).len else 1;
    if (s.scope == .selected) {
        Batch.heading(c, count);
    } else {
        const scope = ui.div(c).row().wFull().h(34).gap(6);
        defer scope.end();
        for ([_]bool{ false, true }) |batch| {
            if (!batch and s.target == null) continue;
            const text = if (batch) c.print("筛选结果 ({d})", .{w.matches.items.len}) else w.book.name(w.functions()[s.target.?]);
            const tab = ui.div(c).row().w(0).grow().hFull().px(10).center().rounded(7).clip().bg(if (s.batch == batch) v.selected else v.elevated).hover(v.hover).control();
            defer tab.end();
            v.text(c, text, 13, if (s.batch == batch) v.mint else v.muted);
            if (tab.clicked()) s.batch = batch;
        }
    }
    if (s.scope == .matches) {
        const header = ui.div(c).row().wFull().h(24).itemsCenter();
        defer header.end();
        v.text(c, "选择颜色", 12, v.muted);
        v.space(c);
        const all = ui.div(c).row().h(24).px(8).itemsCenter().rounded(5).hover(v.hover).control();
        defer all.end();
        v.text(c, if (s.filter == null) "全部颜色" else "清除颜色筛选", 12, v.mint);
        if (all.clicked()) return filter(w, c, null);
    }
    {
        const choices = ui.div(c).column().wFull().grow().gap(3).scrollY();
        defer choices.end();
        for (palette(), 0..) |color, index| {
            const id: u8 = @intCast(index);
            ui.keyInt(c, id);
            const line = ui.div(c).row().wFull().h(37).itemsCenter().gap(6);
            defer line.end();
            const pick = ui.div(c).row().grow().hFull().px(10).gap(9).itemsCenter().rounded(6).bg(if (s.choice == id) color.alpha(0.14) else v.panel).hover(v.hover).control();
            const dot = ui.div(c).size(13, 13).rounded(4);
            if (id == 0) dot.border(color).end() else dot.bg(color).end();
            const name = ui.div(c).row().grow().clip();
            v.text(c, if (id == 0) "移除颜色" else s.label(id), 13, if (s.choice == id) color else v.ink);
            name.end();
            v.mono(c, c.print("{d}", .{s.totals[id]}), 12, v.muted);
            if (pick.clicked()) {
                c.focusId(0);
                s.choose(w, id);
            }
            pick.end();
            if (s.scope == .selected) continue;
            const button = ui.div(c).row().w(if (compact) 92 else 114).h(28).center().rounded(5).bg(if (s.filter == id) v.selected else v.elevated).hover(v.hover).control();
            defer button.end();
            v.text(c, c.print("仅看{s}", .{defaults[id]}), 12, if (s.filter == id) v.mint else v.muted);
            if (button.clicked()) return filter(w, c, id);
        }
    }
    var submit = false;
    if (s.scope == .matches and s.choice != null and s.choice.? != 0) {
        const field = ui.textField(c, &w.input, .{ .width = .fill, .size = 13, .placeholder = "自定义标签名称，留空恢复默认" });
        if (field.changed) w.dialog_error = null;
        submit = field.submitted;
    } else {
        const tip = ui.div(c).row().wFull().h(36).itemsCenter();
        defer tip.end();
        v.text(c, "颜色与审阅进度相互独立", 13, v.muted);
    }
    const footer = ui.div(c).row().wFull().h(38).gap(8).itemsCenter();
    defer footer.end();
    const info = ui.div(c).row().grow().clip();
    v.text(c, w.dialog_error orelse c.print("目标 {d} 个函数", .{count}), 12, if (w.dialog_error == null) v.muted else v.red);
    info.end();
    if (s.choice != null and count != 0 and (v.button(c, "", "应用标签", if (compact) "" else "Enter", true) or submit or c.input.key == .enter or c.shortcut(.{ .key = ui.Shortcut.enter }))) {
        c.input.key = null;
        apply(w, c);
    }
}
