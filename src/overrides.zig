const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const v = @import("style.zig");
const W = @import("workspace.zig").Workspace;
const C = ui.Context;
const Table = kuna.VTable;
const Base = kuna.VBase;
const Allocator = std.mem.Allocator;

const Point = struct { id: u64, offset: u64 };
const Class = struct {
    owner: u32,
    start: u32 = 0,
    child: ?u32 = null,
    virtual: bool = false,
};

const Edge = struct {
    owner: u32,
    base: u32,
    next: ?u32 = null,

    fn less(bases: []const Base, a: Edge, b: Edge) bool {
        const left = displacement(bases[a.base]);
        const right = displacement(bases[b.base]);
        if (left == right) return a.base < b.base;
        return right == null or (left != null and left.? < right.?);
    }
};

fn displacement(base: Base) ?u64 {
    const off = base.offset orelse return null;
    return if (base.virtual or off < 0) null else @intCast(off);
}

// 两种 ABI 都将从地址点回到对象起点的调整量记为 top。
fn point(table: Table) ?Point {
    const top = table.offset orelse return null;
    if (top > 0) return null;
    return .{ .id = table.type_id orelse return null, .offset = @abs(top) };
}

const Match = union(enum) {
    slot: u32,
    unavailable: []const u8,

    fn missing(reason: []const u8) Match {
        return .{ .unavailable = reason };
    }
};

pub const State = struct {
    classes: std.AutoHashMapUnmanaged(u64, Class) = .empty,
    points: std.AutoHashMapUnmanaged(Point, ?u32) = .empty,
    edges: std.ArrayList(Edge) = .empty,
    rows: std.ArrayList(u32) = .empty,
    current: ?usize = null,
    cursor: usize = 0,
    reveal: bool = true,
    height: f32 = 0,

    pub fn deinit(s: *State, a: Allocator) void {
        s.classes.deinit(a);
        s.points.deinit(a);
        s.edges.deinit(a);
        s.rows.deinit(a);
    }

    pub fn invalidate(s: *State) void {
        s.classes.clearRetainingCapacity();
        s.points.clearRetainingCapacity();
        s.edges.clearRetainingCapacity();
        s.rows.clearRetainingCapacity();
        s.current = null;
    }

    // 同一类型的主次表通常重复记录基类。只为一份 RTTI 建双向索引。
    fn build(s: *State, a: Allocator, tables: []const Table) !void {
        for (tables, 0..) |table, i| {
            const id = table.type_id orelse continue;
            const entry = try s.classes.getOrPut(a, id);
            if (!entry.found_existing) {
                entry.value_ptr.* = .{ .owner = @intCast(i) };
            } else {
                const old = tables[entry.value_ptr.owner];
                if (table.bases.len != 0 and (old.bases.len == 0 or (old.offset != 0 and table.offset == 0))) entry.value_ptr.owner = @intCast(i);
            }
            const p = point(table) orelse continue;
            const at = try s.points.getOrPut(a, p);
            at.value_ptr.* = if (at.found_existing) null else @intCast(i);
        }
        // 逆序头插，让派生类沿用左侧虚表的顺序。
        var i = tables.len;
        while (i > 0) {
            i -= 1;
            const t = tables[i];
            const id = t.type_id orelse continue;
            const class = s.classes.getPtr(id).?;
            if (i != class.owner or t.bases.len == 0) continue;
            class.start = @intCast(s.edges.items.len);
            for (t.bases, 0..) |base, j| {
                class.virtual = class.virtual or base.virtual;
                try s.edges.append(a, .{ .owner = @intCast(i), .base = @intCast(j) });
            }
            std.mem.sortUnstable(Edge, s.edges.items[class.start..], t.bases, Edge.less);
            var j = s.edges.items.len;
            while (j > class.start) {
                j -= 1;
                const e = &s.edges.items[j];
                const parent = t.bases[e.base].rtti orelse continue;
                if (id == parent) continue;
                const other = s.classes.getPtr(parent) orelse continue;
                e.next = other.child;
                other.child = @intCast(j);
            }
        }
    }

    pub fn select(s: *State, a: Allocator, tables: []const Table, index: usize) !void {
        if (s.current == index) return;
        if (s.current == null) try s.build(a, tables);
        s.current = index;
        s.cursor = 0;
        s.reveal = true;
        s.rows.clearRetainingCapacity();
        const id = tables[index].type_id orelse return;
        const class = s.classes.get(id).?;
        const bases = tables[class.owner].bases;
        for (0..bases.len) |j| {
            const edge = class.start + @as(u32, @intCast(j));
            if (bases[s.edges.items[edge].base].rtti != id) try s.rows.append(a, edge);
        }
        var next = class.child;
        while (next) |child| {
            try s.rows.append(a, child);
            next = s.edges.items[child].next;
        }
    }

    // 先定位同一子对象，再比较槽号。表名、方法名和目标地址都不能证明继承。
    pub fn resolve(s: *const State, tables: []const Table, edge: usize, slot: usize) Match {
        const source = tables[s.current.?];
        const e = s.edges.items[edge];
        const owner = tables[e.owner];
        const base = owner.bases[e.base];
        if (base.virtual) return Match.missing("虚继承 · 偏移不定");
        const parent = base.rtti orelse return Match.missing("缺少基类 RTTI");
        const child = owner.type_id.?;
        const down = source.type_id == parent;
        const delta = displacement(base) orelse return Match.missing("基类偏移未知");
        const here = point(source) orelse return Match.missing("当前表偏移未知");
        if (s.points.get(here).? == null) return Match.missing("当前表偏移重复");
        const location = if (down) here.offset + delta else here.offset;
        if (location < delta) return Match.missing("其他子对象");
        const class = s.classes.get(child).?;
        if (edge > class.start and displacement(owner.bases[s.edges.items[edge - 1].base]) == delta) return Match.missing("基类偏移重复");
        if (edge + 1 < class.start + owner.bases.len) {
            const next = s.edges.items[edge + 1];
            if (displacement(owner.bases[next.base])) |bound| {
                if (bound == delta) return Match.missing("基类偏移重复");
                if (location >= bound) return Match.missing("其他子对象");
            }
        }
        const ancestor = s.classes.get(parent) orelse return Match.missing("无本地虚表");
        if (location != delta and ancestor.virtual) return Match.missing("虚基布局不定");
        const dest = Point{ .id = if (down) child else parent, .offset = if (down) location else location - delta };
        const candidate = s.points.get(dest) orelse return Match.missing("无对应偏移的表");
        const idx = candidate orelse return Match.missing("目标表偏移重复");
        const table = tables[idx];
        if (slot >= table.slots.len) return Match.missing("无对应槽位");
        const from = source.slots[slot].address;
        const to = table.slots[slot].address;
        if (!std.mem.eql(u8, source.abi, table.abi) or from < source.address or to < table.address or from - source.address != to - table.address) return Match.missing("槽布局不符");
        return .{ .slot = idx };
    }
};

fn clipped(c: *C, name: []const u8, color: ui.Color, size: f32) void {
    const cell = ui.div(c).row().grow().w(0).clip();
    defer cell.end();
    ui.text(c, name, .{ .mono = true, .color = color, .size = size, .truncate = .ellipsis });
}

fn implementation(w: *W, c: *C, table: Table, slot: usize) void {
    const method = table.slots[slot];
    const line = ui.div(c).row().wFull().itemsCenter().gap(6).clip();
    defer line.end();
    v.mono(c, c.print("#{d}", .{slot}), 12, v.blue);
    clipped(c, @import("vtables.zig").label(w, method), v.ink, 13);
    if (method.target) |addr| {
        const count = w.cached(.object).?.virtual_methods.get(addr).?.count;
        if (count > 1) v.text(c, c.print("共享 {d} 槽", .{count}), 11, v.gold);
        v.mono(c, c.print("0x{x}", .{addr}), 12, v.muted);
    } else v.text(c, "地址未知", 12, v.gold);
}

fn note(c: *C, message: []const u8) void {
    const box = ui.div(c).column().wFull().grow().p(12).center().rounded(8).bg(v.bg);
    defer box.end();
    ui.text(c, message, .{ .size = 13, .color = v.muted, .wrap = true });
}

pub fn view(w: *W, c: *C, tables: []const Table, enter: bool) ?kuna.VPosition {
    const state = &w.vtables;
    const s = &state.overrides;
    const table = tables[s.current.?];
    const head = ui.div(c).column().wFull().gap(6).px(10).py(7).bg(v.elevated).rounded(7).clip();
    const title = ui.div(c).row().wFull().itemsCenter().gap(6);
    clipped(c, w.vtables.aliases.name(table), v.mint, 14);
    v.mono(c, c.print("0x{x}", .{table.address}), 12, v.muted);
    if (v.tool(c, "chevron.left", "上一槽", state.slot > 0)) {
        state.slot -= 1;
        c.changed = true;
    }
    if (v.tool(c, "chevron.right", "下一槽", state.slot + 1 < table.slots.len)) {
        state.slot += 1;
        c.changed = true;
    }
    title.end();
    const slot = state.slot;
    implementation(w, c, table, slot);
    head.end();
    if (s.rows.items.len == 0) {
        if (w.cached(.object).?.object.?.vtable_revision < 2) {
            note(c, "旧索引缺少继承信息，请关联原文件后重新打开虚表。");
        } else if (table.type_id == null) {
            note(c, "缺少类型标识，无法按 RTTI 匹配槽位");
        } else note(c, "未识别到直接基类或派生类");
        return null;
    }
    const body = ui.div(c).column().wFull().grow().h(64).clip().rounded(8).bg(v.bg);
    defer body.end();
    const h = if (body.interaction().rect) |rect| rect.h else 0;
    if (s.height != h) s.reveal = true;
    s.height = h;
    const pitch = 64;
    var rows = ui.list(c, .{ .count = s.rows.items.len, .row_height = pitch, .scroll_to = if (s.reveal) @max(0, @as(f32, @floatFromInt(s.cursor)) * pitch - (h - pitch) / 2) else null });
    defer rows.end();
    s.reveal = h == 0;
    var selected: ?u32 = null;
    if (enter) switch (s.resolve(tables, s.rows.items[s.cursor], slot)) {
        .slot => |target| selected = target,
        .unavailable => {},
    };
    while (rows.next()) |i| {
        const edge = s.rows.items[i];
        const e = s.edges.items[edge];
        const owner = tables[e.owner];
        const base = owner.bases[e.base];
        const down = table.type_id == base.rtti;
        const direction = if (down) "派生类" else "基类";
        const name = if (down) w.vtables.aliases.name(owner) else w.vtables.aliases.baseName(base);
        const result = s.resolve(tables, edge, slot);
        const active = i == s.cursor;
        ui.keyInt(c, edge);
        const row = ui.div(c).column().wFull().h(pitch).px(10).gap(6).justifyCenter().bg(if (active) v.selected else v.bg).clip();
        defer row.end();
        const line = ui.div(c).row().wFull().itemsCenter().gap(6).clip();
        v.text(c, direction, 12, if (down) v.purple else v.blue);
        clipped(c, name, v.ink, 13);
        if (displacement(base)) |offset| v.mono(c, c.print("+{d} B", .{offset}), 11, v.muted);
        switch (result) {
            .unavailable => |reason| {
                line.end();
                v.text(c, reason, 12, v.muted);
                _ = row.tooltip(name, .{});
            },
            .slot => |idx| {
                const other = tables[idx];
                const from = table.slots[slot].target;
                const to = other.slots[slot].target;
                const status = if (from == null or to == null) "待确认" else if (from == to) "未变" else "重写?";
                v.text(c, status, 12, if (from == null or to == null) v.gold else if (from == to) v.muted else v.mint);
                line.end();
                implementation(w, c, other, slot);
                const tip = c.print("{s}  ·  虚表 0x{x}  ·  #{d}\n{s}", .{ name, other.address, slot, @import("vtables.zig").label(w, other.slots[slot]) });
                c.addA11y(row.index, .button, name, tip, false, true);
                if (row.hover(v.hover).control().tooltip(tip, .{}).clicked()) selected = idx;
            },
        }
    }
    return .{ .table = selected orelse return null, .slot = @intCast(slot) };
}
