const std = @import("std");
const ui = @import("nanoui").ui;
const v = @import("style.zig");
const W = @import("workspace.zig").Workspace;
const Allocator = std.mem.Allocator;
const Batch = @import("multi_select.zig").Batch;
const tree_view = @import("function_tree.zig");

const limit = 64;
const Group = struct { name: []const u8, folded: bool = false };
pub const Saved = struct {
    groups: []const Group = &.{},
    members: []const u8 = "",
    folded: bool = false,
    tree: bool = false,
    branches: []const tree_view.Fold = &.{},
};
const Span = struct { id: u8, start: usize, end: usize, row: usize, folded: bool, depth: u8 };

// 成员按原函数索引保存，排序只影响显示顺序。
pub const State = struct {
    groups: std.ArrayList(Group) = .empty,
    members: []u8 = &.{},
    reserve: @import("function_append.zig").Reserve = .{},
    folded: bool = false,
    tree: tree_view.State = .{},
    spans: std.ArrayList(Span) = .empty,
    height: usize = 0,
    counts: [limit + 1]usize = @splat(0),
    target: ?usize = null,
    batch: bool = false,
    scope: Batch = .matches,
    renaming: ?usize = null,
    removing: ?usize = null,

    pub fn deinit(s: *State, a: Allocator) void {
        for (s.groups.items) |g| a.free(g.name);
        s.groups.deinit(a);
        s.reserve.clear(a, &s.members);
        s.spans.deinit(a);
        s.tree.deinit(a);
    }

    pub fn save(s: *const State, a: Allocator) !Saved {
        const groups = try a.dupe(Group, s.groups.items);
        for (groups) |*g| g.name = try a.dupe(u8, g.name);
        return .{
            .groups = groups,
            .members = try a.dupe(u8, s.members),
            .folded = s.folded,
            .tree = s.tree.active,
            .branches = try s.tree.save(a),
        };
    }

    pub fn restore(s: *State, a: Allocator, data: Saved, n: usize) !void {
        if (data.groups.len > limit or data.members.len != (if (data.groups.len == 0) 0 else n)) return error.InvalidDatabase;
        for (data.members) |member| if (member > data.groups.len) return error.InvalidDatabase;
        try s.groups.ensureTotalCapacity(a, data.groups.len);
        for (data.groups) |g| {
            if (!valid(g.name) or s.lookup(g.name) != null) return error.InvalidDatabase;
            s.groups.appendAssumeCapacity(.{ .name = try a.dupe(u8, g.name), .folded = g.folded });
        }
        s.members = try a.dupe(u8, data.members);
        s.folded = data.folded;
        // 切回列表仍保留手动折叠的分支。
        s.tree.active = data.tree;
        try s.tree.restore(a, data.branches, data.groups.len, n);
    }

    pub fn open(s: *State, index: ?usize) void {
        s.counts = @splat(0);
        for (s.members) |id| s.counts[id] += 1;
        s.target = index;
        s.batch = index == null;
        s.scope = .matches;
        s.renaming = null;
        s.removing = null;
    }

    fn lookup(s: *const State, name: []const u8) ?usize {
        for (s.groups.items, 0..) |g, i| if (std.mem.eql(u8, name, g.name)) return i;
        return null;
    }

    pub fn rank(s: *const State, idx: usize) u8 {
        const id = s.members[idx];
        return if (id == 0) limit + 1 else id;
    }

    fn flag(s: *State, id: u8) *bool {
        return if (id == 0) &s.folded else &s.groups.items[id - 1].folded;
    }

    fn groupOf(s: *const State, idx: usize) u8 {
        return if (s.members.len == 0) 0 else s.members[idx];
    }

    pub fn hidden(s: *State, w: *const W, idx: usize) bool {
        if (w.query.text().len != 0) return false;
        const id = s.groupOf(idx);
        return (s.members.len != 0 and s.flag(id).*) or s.tree.hidden(id, idx);
    }

    pub fn arrange(s: *State, w: *W) void {
        s.spans.clearRetainingCapacity();
        const matches = w.matches.items;
        s.height = 0;
        if (s.members.len == 0) {
            s.section(w, 0, 0, matches.len, 0);
            return;
        }
        var start: usize = 0;
        while (start < matches.len) {
            const id = s.members[matches[start]];
            var end = start + 1;
            while (end < matches.len and s.members[matches[end]] == id) end += 1;
            s.section(w, id, start, end, 0);
            start = end;
        }
    }

    // 同一节点的直属函数排在子目录之前。折叠时只保留当前标题。
    fn section(s: *State, w: *W, id: u8, start: usize, end: usize, depth: u8) void {
        const rows = w.matches.items;
        if (depth != 0 or s.members.len != 0) {
            const folded = w.query.text().len == 0 and (if (depth == 0) s.flag(id).* else s.tree.folded(id, rows[start], depth));
            s.spans.append(w.engine.gpa, .{ .id = id, .start = start, .end = end, .row = s.height, .folded = folded, .depth = depth }) catch @panic("OOM");
            s.height += 1;
            if (folded) {
                if (w.multi.count() != 0 or w.multi.anchor != null) {
                    for (rows[start..end]) |idx| w.multi.exclude(idx);
                }
                return;
            }
        }
        if (!s.tree.active) {
            s.height += end - start;
            return;
        }
        var i = start;
        while (i < end and s.tree.paths.items[rows[i]].depth == depth) i += 1;
        s.height += i - start;
        while (i < end) {
            const next = s.tree.endOf(rows, i, end, depth + 1);
            s.section(w, id, i, next, depth + 1);
            i = next;
        }
    }

    // 同一起点取最深的可见节点，标题行号与匹配索引都单调递增。
    fn preceding(s: *const State, comptime field: []const u8, value: usize) ?Span {
        var lo: usize = 0;
        var hi = s.spans.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (@field(s.spans.items[mid], field) <= value) lo = mid + 1 else hi = mid;
        }
        return if (lo == 0) null else s.spans.items[lo - 1];
    }

    pub fn rowOf(s: *const State, index: usize) usize {
        const span = s.preceding("start", index) orelse return index;
        return if (span.folded) span.row else span.row + 1 + index - span.start;
    }

    pub fn expand(s: *State, w: *W, idx: usize) void {
        const id = s.groupOf(idx);
        const changed = s.tree.expand(w.engine.gpa, id, idx);
        if (changed or (s.members.len != 0 and s.flag(id).*)) {
            if (s.members.len != 0) s.flag(id).* = false;
            s.arrange(w);
            w.saved = false;
        }
    }

    // 返回匹配列表中的行号，分组标题单独绘制。
    pub fn row(s: *State, w: *W, c: *ui.Context, y: usize) ?usize {
        const span = s.preceding("row", y) orelse return y;
        if (y > span.row) return span.start + y - span.row - 1;
        const idx = w.matches.items[span.start];
        const manual = span.depth == 0;
        const name = if (!manual) s.tree.label(idx, span.depth) else if (span.id == 0) "未分组" else s.groups.items[span.id - 1].name;
        const inset = if (manual) 0 else tree_view.padding(w, span.depth - 1);
        ui.keyInt(c, w.functions().len + if (manual) @as(usize, span.id) else limit + 1 + span.row);
        const bar = ui.div(c).row().wFull().h(51).pl(14 + inset).pr(14).gap(9).itemsCenter().bg(v.elevated).hover(v.hover).control();
        defer bar.end();
        ui.icon(c, if (span.folded) "chevron.right" else "chevron.down", .{ .size = 12, .color = v.muted });
        ui.icon(c, "folder", .{ .size = 15, .color = if (manual) v.gold else v.blue });
        const label = ui.div(c).row().grow().clip();
        ui.text(c, name, .{ .size = 13, .weight = .semibold, .color = v.ink, .truncate = .ellipsis });
        label.end();
        v.mono(c, c.print("{d}", .{span.end - span.start}), 12, v.muted);
        if (bar.clicked() and w.query.text().len == 0) {
            c.focusId(0);
            if (manual) s.flag(span.id).* = !span.folded else s.tree.flip(w.engine.gpa, span.id, idx, span.depth);
            s.arrange(w);
            w.reveal = false;
            w.saved = false;
            c.changed = true;
        }
        return null;
    }
};

fn valid(name: []const u8) bool {
    return name.len > 0 and name.len <= 96 and !std.mem.eql(u8, name, "未分组") and std.mem.findAny(u8, name, "\x00\n\r\t") == null;
}

fn finish(w: *W, c: *ui.Context) void {
    w.filter();
    if (w.current.symbol) |i| w.highlight = std.mem.findScalar(usize, w.matches.items, i) orelse 0;
    w.saved = false;
    w.book.dirty = true;
    w.recovery.changed();
    w.show_notes = false;
    w.dismiss(c);
}

fn assign(w: *W, c: *ui.Context, id: u8) void {
    const s = &w.groups;
    const rows = if (s.batch) s.scope.rows(w) else @as([]const usize, &.{s.target.?});
    for (rows) |i| {
        s.members[i] = id;
        _ = s.tree.expand(w.engine.gpa, id, i);
    }
    s.flag(id).* = false;
    finish(w, c);
}

fn submit(w: *W, c: *ui.Context) void {
    const name = std.mem.trim(u8, w.input.text(), " \t\r\n");
    const s = &w.groups;
    if (!valid(name)) {
        w.dialog_error = "请输入 1–96 字节的分组名，保留名称为「未分组」。";
        return;
    }
    const a = w.engine.gpa;
    if (s.renaming) |i| {
        if (s.lookup(name)) |other| if (other != i) {
            w.dialog_error = "已有同名分组。";
            return;
        };
        const g = &s.groups.items[i];
        a.free(g.name);
        g.name = a.dupe(u8, name) catch @panic("OOM");
        return finish(w, c);
    }
    if (s.lookup(name)) |i| return assign(w, c, @intCast(i + 1));
    if (s.groups.items.len == limit) {
        w.dialog_error = "最多创建 64 个分组。";
        return;
    }
    if (s.members.len == 0) {
        s.members = a.alloc(u8, w.functions().len) catch @panic("OOM");
        @memset(s.members, 0);
    }
    s.groups.append(a, .{ .name = a.dupe(u8, name) catch @panic("OOM") }) catch @panic("OOM");
    assign(w, c, @intCast(s.groups.items.len));
}

fn remove(w: *W, c: *ui.Context, i: usize) void {
    const s = &w.groups;
    const a = w.engine.gpa;
    a.free(s.groups.orderedRemove(i).name);
    s.tree.compact(a, @intCast(i + 1));
    for (s.members) |*id| {
        if (id.* == i + 1) id.* = 0 else if (id.* > i + 1) id.* -= 1;
    }
    if (s.groups.items.len == 0) {
        s.reserve.clear(a, &s.members);
    }
    finish(w, c);
}

pub fn view(w: *W, c: *ui.Context) void {
    const s = &w.groups;
    const narrow = c.size.w < 540;
    const n = s.scope.rows(w).len;
    if (s.scope == .selected) {
        Batch.heading(c, n);
    } else {
        const bar = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer bar.end();
        if (s.target != null and v.button(c, "", "单个函数", "", !s.batch)) {
            s.batch = false;
            w.input.focus();
        }
        if (v.button(c, "", c.print("筛选结果 ({d})", .{n}), "", s.batch)) {
            s.batch = true;
            w.input.focus();
        }
    }
    if (s.scope == .matches) {
        const description = if (s.batch) c.print("移动列表中的 {d} 个函数，包括已折叠的分组。", .{n}) else c.print("移动 {s}", .{w.book.name(w.functions()[s.target.?])});
        ui.text(c, description, .{ .color = v.muted, .size = 13, .truncate = .ellipsis });
    }
    const can_move = !s.batch or n != 0;
    {
        const bar = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer bar.end();
        const input = ui.div(c).row().grow().w(0);
        const event = ui.textField(c, &w.input, .{ .width = .fill, .placeholder = "分组名称", .select_all_on_focus = true });
        input.end();
        if (event.changed) w.dialog_error = null;
        if (can_move or s.renaming != null) {
            if (v.button(c, "", if (s.renaming != null) "保存名称" else "新建并移入", "", true) or event.submitted) return submit(w, c);
        }
    }
    if (w.dialog_error) |err| v.text(c, err, 12, v.red);
    v.rule(c);
    const list = ui.div(c).column().wFull().grow().scrollY().gap(6);
    defer list.end();
    if (s.groups.items.len == 0) {
        const empty = ui.div(c).column().wFull().grow().center().gap(10);
        defer empty.end();
        ui.icon(c, "folder", .{ .size = 30, .color = v.muted });
        v.text(c, "尚未创建分组", 15, v.ink);
        v.text(c, if (s.scope == .selected) "输入组名，将所选函数移入新分组。" else "先在侧栏筛选函数，可一次归类所有匹配项。", 12, v.muted);
        return;
    }
    for (0..s.groups.items.len + 1) |j| {
        const id: u8 = @intCast(if (j == s.groups.items.len) 0 else j + 1);
        const name = if (id == 0) "未分组" else s.groups.items[j].name;
        ui.keyInt(c, id);
        const row_box = ui.div(c).row().wFull().h(48).px(9).itemsCenter().gap(if (narrow) 4 else 8).rounded(7).bg(v.elevated);
        defer row_box.end();
        const current = !s.batch and s.members[s.target.?] == id;
        if (!narrow) ui.icon(c, "folder", .{ .size = 15, .color = v.gold });
        const label = ui.div(c).row().w(0).grow().clip();
        ui.text(c, name, .{ .size = 13, .color = if (current) v.mint else v.ink, .truncate = .ellipsis });
        label.end();
        v.mono(c, c.print("{d}", .{s.counts[id]}), 12, v.muted);
        if (s.removing == j) {
            if (v.button(c, "", "确认解散", "", false)) return remove(w, c, j);
            if (v.tool(c, "xmark", "取消解散", true)) s.removing = null;
            continue;
        }
        if (current) v.text(c, "当前", 12, v.mint) else if (can_move and v.button(c, "", "移入", "", false)) return assign(w, c, id);
        if (id == 0 or s.scope == .selected) continue;
        if (v.tool(c, "pencil", "修改组名", true)) {
            s.renaming = j;
            s.removing = null;
            w.input.set(name);
            w.input.focus();
        }
        if (v.tool(c, "trash", "解散分组，保留函数", true)) s.removing = j;
    }
}
