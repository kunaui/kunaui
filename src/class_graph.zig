const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const v = @import("style.zig");
const C = ui.Context;
const Allocator = std.mem.Allocator;
const Table = kuna.VTable;
const Edge = struct { table: ?usize, base: kuna.VBase };

pub const State = struct {
    primary: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    parents: std.ArrayList(Edge) = .empty,
    children: std.ArrayList(Edge) = .empty,
    current: ?usize = null,
    above: usize = 0,
    below: usize = 0,

    pub fn deinit(s: *State, a: Allocator) void {
        s.primary.deinit(a);
        s.parents.deinit(a);
        s.children.deinit(a);
    }

    pub fn invalidate(s: *State) void {
        s.primary.clearRetainingCapacity();
        s.current = null;
        s.parents.clearRetainingCapacity();
        s.children.clearRetainingCapacity();
    }

    // 只按类型描述符合并主次表，类名可能重复。
    pub fn select(s: *State, a: Allocator, tables: []const Table, index: usize) !void {
        if (s.current == index) return;
        if (s.current == null) for (tables, 0..) |table, i| {
            if (table.slots.len == 0) continue;
            const pos = try s.primary.getOrPut(a, table.type_id orelse continue);
            if (!pos.found_existing or (tables[pos.value_ptr.*].offset != 0 and table.offset == 0)) pos.value_ptr.* = i;
        };
        s.parents.clearRetainingCapacity();
        s.children.clearRetainingCapacity();
        s.above = 0;
        s.below = 0;
        const id = tables[index].type_id;
        const root = if (id) |addr| s.primary.get(addr) orelse index else index;
        for (tables[root].bases) |base| {
            if (id != null and id == base.rtti) continue;
            try s.parents.append(a, .{ .table = if (base.rtti) |rtti| s.primary.get(rtti) else null, .base = base });
        }
        if (id != null) for (tables, 0..) |child, i| {
            if (child.type_id == id or child.bases.len == 0) continue;
            if (child.type_id) |addr| {
                if (s.primary.get(addr) != i) continue;
            } else if (child.offset != 0 or child.slots.len == 0) continue;
            for (child.bases) |base| {
                if (base.rtti != id) continue;
                try s.children.append(a, .{ .table = i, .base = base });
                break;
            }
        };
        s.current = index;
    }
};

fn pager(c: *C, title: []const u8, count: usize, start: *usize, step: usize) void {
    ui.key(c, title);
    const row = ui.div(c).row().wFull().h(32).itemsCenter().gap(6);
    defer row.end();
    start.* = @min(start.*, count -| 1) / step * step;
    v.text(c, title, 12, v.muted);
    v.mono(c, c.print("{d}", .{count}), 12, v.faint);
    if (count <= step) return;
    v.space(c);
    v.mono(c, c.print("{d}–{d}", .{ start.* + 1, @min(start.* + step, count) }), 12, v.muted);
    if (v.tool(c, "chevron.left", "上一页", start.* != 0)) start.* -|= step;
    if (v.tool(c, "chevron.right", "下一页", start.* + step < count)) start.* += step;
}

fn branches(c: *C, count: usize, above: bool) void {
    const part = ui.div(c).row().wFull().h(32).clip();
    defer part.end();
    if (count == 0) return;
    const rect = part.interaction().rect orelse return;
    const cv = ui.canvas(c, .{ .width = .fill, .height = .fill });
    const middle = rect.w / 2;
    const pitch = (rect.w + 8) / @as(f32, @floatFromInt(count));
    const top: f32 = if (above) 0 else 32;
    const color = v.faint;
    const stroke: ui.Stroke = .{ .width = 1.4, .color = color };
    const first = pitch / 2 - 4;
    if (count > 1) cv.line(.{ .x = first, .y = 16 }, .{ .x = rect.w - first, .y = 16 }, stroke);
    cv.line(.{ .x = middle, .y = 16 }, .{ .x = middle, .y = 32 - top }, stroke);
    for (0..count) |i| {
        const x = first + pitch * @as(f32, @floatFromInt(i));
        cv.line(.{ .x = x, .y = 16 }, .{ .x = x, .y = top }, stroke);
        if (above or i == 0) {
            const tip = if (above) x else middle;
            cv.triangle(.{ .x = tip, .y = 0 }, .{ .x = tip - 4, .y = 7 }, .{ .x = tip + 4, .y = 7 }, color, 0);
        }
    }
}

fn relatives(c: *C, tables: []const Table, edges: []const Edge, above: bool, names: *const @import("class_aliases.zig").State) ?usize {
    ui.key(c, if (above) "base" else "derived");
    const row = ui.div(c).row().wFull().h(66).gap(8).center().clip();
    defer row.end();
    if (edges.len == 0) v.text(c, if (above) "未识别到直接基类" else "未识别到直接派生类", 13, v.faint);
    var selected: ?usize = null;
    for (edges, 0..) |edge, i| {
        ui.keyInt(c, i);
        const name = if (edge.table) |idx| names.name(tables[idx]) else names.baseName(edge.base);
        const meta = if (edge.base.virtual) "虚继承" else if (edge.base.offset) |offset| c.print("偏移 {d} B", .{offset}) else "偏移未知";
        const hint = if (edge.table) |idx| c.print("{s}  ·  0x{x}", .{ name, tables[idx].address }) else c.print("{s}  ·  无本地虚表", .{name});
        const cell = ui.div(c).column().w(0).grow().h(66).gap(5).px(8).center().rounded(6).border(v.border).bg(v.panel).clip().tooltip(hint, .{});
        defer cell.end();
        ui.text(c, name, .{ .mono = true, .size = 13, .weight = .semibold, .color = if (edge.table != null) v.accent else v.ink, .truncate = .ellipsis });
        v.text(c, if (edge.table == null) c.print("{s} · 无本地表", .{meta}) else meta, 12, v.muted);
        if (edge.table != null) {
            c.addA11y(cell.index, .button, name, hint, false, true);
            if (cell.hover(v.hover).control().clicked()) selected = edge.table;
        }
    }
    return selected;
}

pub fn view(s: *State, w: *const @import("workspace.zig").Workspace, c: *C, tables: []const Table, index: usize, legacy: bool) ?usize {
    const names = &w.vtables.aliases;
    const root = ui.div(c).column().wFull().grow().bg(v.bg).rounded(6).p(12).scrollY();
    defer root.end();
    if (legacy) {
        v.text(c, "旧索引缺少继承信息，请关联原文件后重新打开虚表。", 13, v.muted);
        return null;
    }
    s.select(w.engine.gpa, tables, index) catch @panic("OOM");
    const width = if (root.interaction().rect) |r| r.w else 0;
    const step: usize = if (width >= 530) 3 else if (width >= 300) 2 else 1;
    const up = s.parents.items;
    const down = s.children.items;
    const table = tables[index];
    pager(c, "直接基类", up.len, &s.above, step);
    const parents = up[s.above..@min(up.len, s.above + step)];
    const first = relatives(c, tables, parents, true, names);
    branches(c, parents.len, true);
    const line = ui.div(c).row().wFull().h(68).center();
    const center = ui.div(c).column().w(@min(288, @max(0, width - 24))).h(68).center().px(9).gap(6).bg(v.selected).border(v.accent).rounded(6).clip().control().tooltip("查看当前类的方法", .{});
    ui.text(c, names.name(table), .{ .size = 15, .mono = true, .weight = .semibold, .color = v.ink, .truncate = .ellipsis });
    v.mono(c, c.print("0x{x}   ·   {d} 槽", .{ table.address, table.slots.len }), 12, v.blue);
    const methods = center.clicked();
    center.end();
    line.end();
    s.below = @min(s.below, down.len -| 1) / step * step;
    const children = down[s.below..@min(down.len, s.below + step)];
    branches(c, children.len, false);
    const last = relatives(c, tables, children, false, names);
    pager(c, "直接派生类", down.len, &s.below, step);
    return if (methods) index else first orelse last;
}
