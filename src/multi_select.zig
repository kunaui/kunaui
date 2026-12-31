const std = @import("std");
const ui = @import("nanoui").ui;
const v = @import("style.zig");
const W = @import("workspace.zig").Workspace;

// 对话框打开时确定范围，空选区也不会退回全部匹配项。
pub const Batch = enum {
    matches,
    selected,

    pub fn rows(self: Batch, w: *const W) []const usize {
        return switch (self) {
            .matches => w.matches.items,
            .selected => w.multi.indices.keys(),
        };
    }

    pub fn heading(c: *ui.Context, n: usize) void {
        const strip = ui.div(c).row().wFull().h(34).px(12).gap(8).itemsCenter().rounded(7).bg(v.selected);
        defer strip.end();
        ui.icon(c, "checkmark", .{ .size = 14, .color = v.mint });
        v.text(c, c.print("仅应用于选中的 {d} 个函数", .{n}), 13, v.mint);
    }
};

pub const State = struct {
    indices: std.array_hash_map.Auto(usize, void) = .empty,
    anchor: ?usize = null,

    pub fn deinit(self: *State, a: std.mem.Allocator) void {
        self.indices.deinit(a);
        self.* = .{};
    }

    pub fn contains(self: *const State, idx: usize) bool {
        return self.indices.contains(idx);
    }

    pub fn count(self: *const State) usize {
        return self.indices.count();
    }

    pub fn exclude(self: *State, idx: usize) void {
        if (self.anchor == idx) self.anchor = null;
        if (self.count() != 0) _ = self.indices.swapRemove(idx);
    }

    pub fn escape(self: *State) bool {
        if (self.count() == 0) return false;
        self.indices.clearRetainingCapacity();
        self.anchor = null;
        return true;
    }

    // 只在点击时查找行号，排序不会改变锚点或已选函数。
    fn addRows(self: *State, w: *W, rows: []const usize) void {
        for (rows) |idx| {
            if (w.groups.hidden(w, idx)) continue;
            self.indices.put(w.engine.gpa, idx, {}) catch @panic("OOM");
            if (self.anchor == null) self.anchor = idx;
        }
    }

    pub fn extend(self: *State, w: *W, idx: usize, add: bool) void {
        const rows = w.matches.items;
        const end = std.mem.findScalar(usize, rows, idx).?;
        const anchor = self.anchor orelse w.current.symbol orelse idx;
        const start = if (w.groups.hidden(w, anchor)) end else std.mem.findScalar(usize, rows, anchor) orelse end;
        self.anchor = rows[start];
        if (!add) self.indices.clearRetainingCapacity();
        self.addRows(w, rows[@min(start, end) .. @max(start, end) + 1]);
    }

    pub fn click(self: *State, w: *W, c: *ui.Context, idx: usize) bool {
        const add = c.input.adding() or c.input.ctrl;
        if (!add and !c.input.shift) {
            if (self.escape()) c.changed = true;
            self.anchor = idx;
            return false;
        }
        w.listing.clear();
        w.listing.sidebar = true;
        if (c.input.shift) {
            self.extend(w, idx, add);
        } else {
            if (!self.indices.swapRemove(idx)) self.indices.put(w.engine.gpa, idx, {}) catch @panic("OOM");
            self.anchor = idx;
        }
        c.changed = true;
        return true;
    }

    pub fn selectAll(self: *State, w: *W, c: *ui.Context) void {
        w.listing.clear();
        w.listing.sidebar = true;
        c.focusId(0);
        self.addRows(w, w.matches.items);
        c.changed = true;
    }

    pub fn controls(self: *State, w: *W, c: *ui.Context) void {
        if (self.count() == 0) return;
        if (w.dialog == null and w.menu == null and c.focus == 0 and c.shortcut(.{ .key = 'a', .ctrl = true })) self.selectAll(w, c);
        const bar = ui.div(c).row().wFull().h(36).px(9).itemsCenter().gap(3).bg(v.selected);
        defer bar.end();
        const label = ui.div(c).row().grow().w(0).clip();
        v.text(c, c.print("已选 {d}", .{self.count()}), 12, v.mint);
        label.end();
        if (action(c, "AI", "用 Agent 分析所选函数")) w.chat.target_editor.open(w, c, true);
        if (action(c, "着色", "修改所选函数的颜色")) {
            w.openDialog(.colors);
            if (w.dialog == .colors) {
                w.colors.select(w, null);
                w.colors.scope = .selected;
            }
        }
        if (action(c, "分组", "移动所选函数")) {
            w.openDialog(.groups);
            if (w.dialog == .groups) {
                w.groups.batch = true;
                w.groups.scope = .selected;
            }
        }
        if (action(c, "设进度", "修改所选函数的审阅进度")) {
            w.openDialog(.review);
            if (w.dialog == .review) {
                w.review.batch = true;
                w.review.scope = .selected;
            }
        }
        if (action(c, "清空", "取消选择  Esc")) {
            _ = self.escape();
            c.changed = true;
        }
    }
};

fn action(c: *ui.Context, label: []const u8, tip: []const u8) bool {
    ui.key(c, label);
    const button = ui.div(c).row().h(25).px(4).center().rounded(5).bg(v.panel).hover(v.hover).control().tooltip(tip, .{});
    defer button.end();
    v.text(c, label, 12, v.ink);
    return button.clicked();
}
