const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const C = ui.Context;
const kuna = @import("kuna.zig");
const commands = @import("commands.zig");
const members = @import("class_members.zig");
const overrides = @import("overrides.zig");
const v = @import("style.zig");
const Table = kuna.VTable;
const Slot = kuna.VSlot;
const Position = kuna.VPosition;
const Key = std.meta.Child(@FieldType(@FieldType(C, "input"), "key"));

pub const State = struct {
    hits: std.ArrayList(Position) = .empty,
    cursor: usize = 0,
    slot: usize = 0,
    ready: bool = false,
    reveal_table: bool = true,
    reveal_slot: bool = true,
    table_height: f32 = 0,
    slot_height: f32 = 0,
    message: ?[]const u8 = null,
    pending: ?Position = null,
    graph: @import("class_graph.zig").State = .{},
    show_graph: bool = false,
    members: members.State = .{},
    show_members: bool = false,
    overrides: overrides.State = .{},
    show_overrides: bool = false,
    editing: bool = false,
    editing_class: bool = false,
    aliases: @import("class_aliases.zig").State = .{},
    name: ui.TextBuffer = .{},

    pub fn reset(s: *State) void {
        s.graph.invalidate();
        s.members.invalidate();
        s.overrides.invalidate();
        s.* = .{ .hits = s.hits, .graph = s.graph, .members = s.members, .overrides = s.overrides, .name = s.name, .aliases = s.aliases };
    }

    pub fn cancelEdit(s: *State, c: *C) bool {
        if (!s.editing) return false;
        s.editing = false;
        s.editing_class = false;
        c.focusId(0);
        c.changed = true;
        return true;
    }

    pub fn deinit(s: *State, a: std.mem.Allocator) void {
        s.hits.deinit(a);
        s.graph.deinit(a);
        s.members.deinit(a);
        s.overrides.deinit(a);
        s.aliases.deinit(a);
        s.name.deinit();
    }

    fn pick(s: *State, row: usize) void {
        s.cursor = row;
        s.slot = s.hits.items[row].slot;
        s.message = null;
        s.reveal_table = true;
        s.reveal_slot = true;
    }

    fn filter(s: *State, w: *W, tables: []const Table) void {
        s.hits.clearRetainingCapacity();
        const q = std.mem.trim(u8, w.input.text(), " \t");
        const address = std.fmt.parseInt(u64, if (std.ascii.startsWithIgnoreCase(q, "0x")) q[2..] else q, 16) catch null;
        for (tables, 0..) |table, i| {
            if (table.slots.len == 0) continue;
            var j: usize = 0;
            if (q.len != 0 and table.address != address and !(address != null and table.rtti == address) and !matches(table.name, q) and !matches(s.aliases.name(table), q) and !matches(table.abi, q)) {
                for (table.slots, 0..) |slot, k| {
                    if (slot.address == address or (address != null and slot.target == address) or matches(slot.name, q) or matches(label(w, slot), q)) {
                        j = k;
                        break;
                    }
                } else continue;
            }
            s.hits.append(w.engine.gpa, .{ .table = @intCast(i), .slot = @intCast(j) }) catch @panic("OOM");
        }
        s.ready = true;
        defer s.pending = null;
        if (s.hits.items.len == 0) return;
        s.pick(0);
        if (s.pending) |pos| for (s.hits.items, 0..) |hit, i| {
            if (pos.table != hit.table) continue;
            s.pick(i);
            s.slot = @min(pos.slot, tables[pos.table].slots.len - 1);
            break;
        };
    }
};

fn matches(value: []const u8, q: []const u8) bool {
    return std.ascii.findIgnoreCase(value, q) != null;
}

pub fn label(w: *const W, slot: Slot) []const u8 {
    if (slot.target) |target| {
        const alias = w.book.at(target).alias;
        if (alias.len != 0) return alias;
        if (slot.name.len == 0) if (w.map.function(w, target)) |f| if (f.address == target) return f.name;
    }
    if (w.vtables.aliases.slots.get(slot.address)) |renamed| return renamed;
    return if (slot.name.len > 0) slot.name else if (slot.target == null) "未解析" else "未命名函数";
}

// 地址点是第零个槽，负偏移的表头不算方法。
pub fn locate(page: *const kuna.Snapshot, addr: u64) ?Position {
    if (page.virtual_methods.get(addr)) |pos| return pos;
    const tables = page.object.?.vtables orelse return null;
    for (tables, 0..) |table, i| {
        if (table.slots.len == 0) continue;
        const pos = Position{ .table = @intCast(i), .slot = 0 };
        if (table.address == addr or table.rtti == addr) return pos;
        if (addr < table.address or addr > table.slots[table.slots.len - 1].address) continue;
        for (table.slots, 0..) |slot, j| if (slot.address == addr) return .{ .table = pos.table, .slot = @intCast(j) };
    }
    return null;
}

pub fn open(w: *W) void {
    const s = &w.vtables;
    s.reset();
    const page = w.cached(.object) orelse return;
    if (@import("assembly.zig").selected(w)) |operand| {
        if (!operand.negative) s.pending = locate(page, operand.value);
        if (s.pending != null) return;
    }
    const addr = if (w.current.kind == .object) blk: {
        const it = w.explorer.selected(w) orelse return;
        break :blk it.address orelse return;
    } else w.panels.byte orelse w.selected_address;
    s.pending = locate(page, addr) orelse page.virtual_methods.get(w.current.address);
}

pub fn methodBadge(w: *W, c: *C) void {
    const page = w.cached(.object) orelse return;
    const pos = page.virtual_methods.get(w.current.address) orelse return;
    const table = page.object.?.vtables.?[pos.table];
    const tip = c.print("{s}  ·  0x{x}  ·  {s}", .{ w.vtables.aliases.name(table), table.address, w.keys.hint(.vtables) });
    const title = if (pos.count > 1) c.print("共享 {d} 槽", .{pos.count}) else c.print("虚表 #{d}", .{pos.slot});
    if (button(c, title, tip, v.mint)) {
        w.openDialog(.vtables);
        if (pos.count > 1) w.input.set(c.print("0x{x}", .{w.current.address}));
        w.vtables.pending = pos;
    }
}

fn visit(w: *W, c: *C, kind: kuna.Kind, addr: ?u64) void {
    const a = addr orelse {
        w.vtables.message = "没有本地实现地址";
        c.changed = true;
        return;
    };
    var base = a;
    if (w.offline and !w.pages.contains(.{ .kind = kind, .address = a })) {
        if (kind != .hex) {
            w.vtables.message = "离线 · 目标未缓存";
            c.changed = true;
            return;
        }
        base = @import("memory_layout.zig").cached(w, kind, a) orelse {
            w.vtables.message = "离线 · 目标未缓存";
            c.changed = true;
            return;
        };
    }
    w.dismiss(c);
    if (kind == .hex) return w.navigate(.{ .address = base, .kind = .hex, .byte = a, .focus = a, .data_only = true });
    w.openAt(a, kind);
}

fn copyTable(w: *W, c: *C, table: Table) void {
    var out: std.Io.Writer.Allocating = .init(c.alloc());
    for (table.slots, 0..) |slot, i| {
        out.writer.print("{s}\t{d}\t0x{x}\t", .{ w.vtables.aliases.name(table), i, slot.address }) catch @panic("OOM");
        if (slot.target) |target| out.writer.print("0x{x}", .{target}) catch @panic("OOM");
        out.writer.print("\t{s}\n", .{label(w, slot)}) catch @panic("OOM");
    }
    c.clipboard.write(c.clipboard.ctx, out.written());
    w.vtables.message = "已复制整表";
    c.changed = true;
}

fn key(c: *C, comptime k: Key) bool {
    if (!c.shortcut(.{ .key = @field(ui.Shortcut, @tagName(k)) }) and c.input.key != k) return false;
    c.input.key = null;
    c.changed = true;
    return true;
}

fn keyboard(w: *W, c: *C, tables: []const Table, submitted: bool) void {
    const s = &w.vtables;
    const typing = c.focus != 0 and c.focus == w.input.last_id;
    if (!typing) {
        if (key(c, .left)) s.pick(s.cursor -| 1);
        if (key(c, .right)) s.pick(@min(s.cursor + 1, s.hits.items.len - 1));
        if (commands.pressed(c, w.keys.get(.filter))) w.input.focus();
        if (c.shortcut(.{ .key = 'n', .shift = true }) or (c.input.shift and !c.input.alt and !c.input.ctrl and std.ascii.eqlIgnoreCase(c.input.chars, "n"))) {
            c.input.chars = "";
            return beginClass(w, c, tables[s.hits.items[s.cursor].table]);
        }
    }
    if (s.show_members or s.show_overrides) return;
    const table = tables[s.hits.items[s.cursor].table];
    if (s.show_graph) {
        if (submitted or key(c, .enter)) s.show_graph = false;
        return;
    }
    const last = table.slots.len - 1;
    const start = s.slot;
    if (key(c, .up)) s.slot -|= 1;
    if (key(c, .down)) s.slot = @min(last, s.slot + 1);
    if (!typing) {
        if (key(c, .home)) s.slot = 0;
        if (key(c, .end)) s.slot = last;
    }
    if (s.slot != start) {
        s.reveal_slot = true;
        s.message = null;
    }
    const slot = table.slots[s.slot];
    if (submitted or key(c, .enter)) return visit(w, c, .assembly, slot.target);
    if (commands.pressed(c, w.keys.get(.pseudo))) return visit(w, c, .pseudocode, slot.target);
    if (typing) return;
    if (commands.pressed(c, w.keys.get(.rename))) return beginRename(w, c, slot);
    if (commands.pressed(c, w.keys.get(.retype))) return @import("virtual_signatures.zig").open(w, c, tables, s.hits.items[s.cursor].table, s.slot);
    if (commands.pressed(c, w.keys.get(.refs))) return visit(w, c, .references, slot.target);
    if (commands.pressed(c, w.keys.get(.hex))) return visit(w, c, .hex, slot.address);
    if (commands.pressed(c, w.keys.get(.copy))) copyTable(w, c, table);
}

fn moveRow(w: *W, c: *C, s: anytype) void {
    if (s.rows.items.len == 0) return;
    const start = s.cursor;
    const last = s.rows.items.len - 1;
    if (key(c, .up)) s.cursor -|= 1;
    if (key(c, .down)) s.cursor = @min(last, s.cursor + 1);
    if (c.focus == 0 or c.focus != w.input.last_id) {
        if (key(c, .home)) s.cursor = 0;
        if (key(c, .end)) s.cursor = last;
    }
    if (start != s.cursor) {
        w.vtables.message = null;
        s.reveal = true;
    }
}

fn follow(w: *W, c: *C, tables: []const Table, pos: Position) void {
    const s = &w.vtables;
    if (w.input.text().len == 0 and s.hits.items.len == tables.len) {
        s.pick(pos.table);
        s.slot = pos.slot;
    } else {
        w.input.clear();
        s.pending = pos;
        s.filter(w, tables);
    }
    c.focusId(0);
    c.changed = true;
}

fn text(c: *C, str: []const u8, color: ui.Color, size: f32) void {
    ui.text(c, str, .{ .mono = true, .size = size, .color = color, .truncate = .ellipsis });
}

fn button(c: *C, title: []const u8, tip: []const u8, color: ui.Color) bool {
    ui.key(c, title);
    const box = ui.div(c).row().h(28).px(8).center().rounded(6).bg(v.elevated).hover(v.hover).control().tooltip(tip, .{});
    defer box.end();
    v.text(c, title, 12, color);
    return box.clicked();
}

fn tableList(w: *W, c: *C, tables: []const Table, small: bool) void {
    const s = &w.vtables;
    const pane = ui.div(c).column().bg(v.bg).rounded(8).clip();
    const body = if (small) pane.wFull().h(if (c.size.h < 560) 52 else 104) else pane.w(245).hFull();
    defer body.end();
    const h = if (body.interaction().rect) |r| r.h else 0;
    if (s.table_height != h) s.reveal_table = true;
    s.table_height = h;
    var rows = ui.list(c, .{ .row_height = 52, .count = s.hits.items.len, .scroll_to = if (s.reveal_table) @max(0, @as(f32, @floatFromInt(s.cursor)) * 52 - (h - 52) / 2) else null });
    defer rows.end();
    s.reveal_table = h == 0;
    while (rows.next()) |i| {
        const table = tables[s.hits.items[i].table];
        const active = i == s.cursor;
        ui.keyInt(c, i);
        const row = ui.div(c).column().wFull().h(52).px(10).py(6).gap(3).bg(if (active) v.selected else v.bg).hover(v.hover).control().tooltip(table.name, .{});
        defer row.end();
        text(c, s.aliases.name(table), if (active) v.mint else v.ink, 14);
        const meta = ui.div(c).row().wFull().gap(7).itemsCenter();
        defer meta.end();
        v.mono(c, c.print("0x{x}", .{table.address}), 12, v.muted);
        if (table.offset) |offset| if (offset != 0) v.text(c, "次表", 11, v.gold);
        v.space(c);
        v.text(c, c.print("{d} 槽", .{table.slots.len}), 12, v.muted);
        if (row.clicked()) {
            c.focusId(0);
            s.pick(i);
            s.reveal_table = false;
            c.changed = true;
        }
    }
}

fn methods(w: *W, c: *C, table: Table, small: bool) void {
    const s = &w.vtables;
    const header = ui.div(c).row().wFull().h(32).gap(6).itemsCenter().clip();
    v.text(c, table.abi, 12, v.purple);
    if (table.offset) |off| v.mono(c, c.print("top {d}", .{off}), 12, v.muted);
    v.space(c);
    if (table.rtti) |addr| if (button(c, if (small) "RTTI" else c.print("RTTI  0x{x}", .{addr}), c.print("查看类型信息 · 0x{x}", .{addr}), v.blue)) visit(w, c, .hex, addr);
    if (button(c, "表引用", "查看虚表地址点的交叉引用", v.mint)) visit(w, c, .references, table.address);
    if (v.tool(c, "doc.on.doc", w.keys.tip(c, "复制整表 TSV", .copy), true)) copyTable(w, c, table);
    header.end();
    const body = ui.div(c).column().wFull().grow().h(48).clip().rounded(8).bg(v.bg);
    defer body.end();
    const h = if (body.interaction().rect) |r| r.h else 0;
    if (s.slot_height != h) s.reveal_slot = true;
    s.slot_height = h;
    var rows = ui.list(c, .{ .row_height = 48, .count = table.slots.len, .scroll_to = if (s.reveal_slot) @max(0, @as(f32, @floatFromInt(s.slot)) * 48 - (h - 48) / 2) else null });
    defer rows.end();
    s.reveal_slot = h == 0;
    while (rows.next()) |j| {
        const slot = table.slots[j];
        const active = j == s.slot;
        const name = label(w, slot);
        ui.keyInt(c, j);
        const row = ui.div(c).row().wFull().h(48).gap(8).px(8).itemsCenter().bg(if (active) v.selected else v.bg).hover(v.hover).control().tooltip(if (slot.name.len == 0) name else slot.name, .{});
        defer row.end();
        const id = ui.div(c).row().w(40).center().clip();
        text(c, c.print("#{d}", .{j}), if (active) v.mint else v.faint, 12);
        id.end();
        const col = ui.div(c).column().grow().w(0).gap(3).clip();
        text(c, name, if (slot.target == null) v.gold else if (active) v.mint else v.ink, 13);
        const addr = if (slot.target) |target| c.print("0x{x}", .{target}) else "—";
        text(c, c.print("0x{x}  →  {s}", .{ slot.address, addr }), v.muted, 12);
        col.end();
        if (!small) if (slot.target) |target| {
            const shared = w.cached(.object).?.virtual_methods.get(target).?.count;
            if (shared > 1) v.text(c, c.print("共享 {d} 槽", .{shared}), 11, v.gold);
        };
        if (!small and slot.address >= table.address) v.mono(c, c.print("+0x{x}", .{slot.address - table.address}), 12, v.blue);
        if (row.clicked()) {
            c.focusId(0);
            s.slot = j;
            s.message = null;
            c.changed = true;
            if (c.input.click_count == 2) return visit(w, c, .assembly, slot.target);
        }
    }
}

fn beginClass(w: *W, c: *C, table: Table) void {
    const s = &w.vtables;
    s.editing = true;
    s.editing_class = true;
    w.dialog_error = null;
    s.name.set(s.aliases.name(table));
    s.name.want_selection = .{ 0, s.name.text().len };
    s.name.focus();
    c.changed = true;
}

fn beginRename(w: *W, c: *C, slot: Slot) void {
    const s = &w.vtables;
    if (slot.target == null or w.map.imports.contains(slot.target.?)) {
        s.message = "没有本地实现地址";
        return;
    }
    if (w.database != null or w.busy()) {
        s.message = "请等待当前任务完成";
        return;
    }
    s.editing = true;
    w.dialog_error = null;
    s.name.set(label(w, slot));
    s.name.want_selection = .{ 0, s.name.text().len };
    s.name.focus();
    c.changed = true;
}

fn renameForm(w: *W, c: *C, tables: []const Table) void {
    const s = &w.vtables;
    const idx = s.hits.items[s.cursor].table;
    const table = tables[idx];
    const slot = table.slots[s.slot];
    const class = s.editing_class;
    const count = if (class) @import("class_aliases.zig").State.count(tables, table) else w.cached(.object).?.virtual_methods.get(slot.target.?).?.count;
    const box = ui.div(c).column().wFull().grow().gap(14).center();
    defer box.end();
    const form = ui.div(c).column().w(@min(502, @max(0, c.size.w - 72))).gap(12);
    defer form.end();
    v.text(c, if (class) "重命名类" else "重命名虚函数", 16, v.ink);
    if (class) {
        text(c, c.print("{s}  ·  0x{x}", .{ table.name, table.address }), v.accent, 13);
    } else {
        text(c, c.print("{s}  ·  #{d}  →  0x{x}", .{ s.aliases.name(table), s.slot, slot.target.? }), v.accent, 13);
        if (slot.name.len != 0) text(c, c.print("原名  {s}", .{slot.name}), v.muted, 13);
    }
    const field = ui.textField(c, &s.name, .{ .width = .fill, .mono = true, .placeholder = if (class) "类别名" else "函数别名" });
    if (field.changed) w.dialog_error = null;
    const hint = if (!class) c.print("同步更新此实现的 {d} 个槽位及函数名。其他地址保持原名。", .{count}) else if (table.type_id == null) "缺少类型标识，仅更新当前虚表。" else c.print("同步更新同一类型的 {d} 张虚表。保留原始符号和手动命名。", .{count});
    ui.text(c, w.dialog_error orelse hint, .{ .size = 13, .color = if (w.dialog_error != null) v.red else v.muted, .wrap = true });
    const row = ui.div(c).row().wFull().itemsCenter().gap(6);
    defer row.end();
    const restore = v.button(c, "", "恢复原名", "", false);
    v.space(c);
    if (v.button(c, "", "取消", "", false)) {
        _ = s.cancelEdit(c);
        return;
    }
    if (v.button(c, "", "应用", "Enter", true) or field.submitted or restore) {
        const value = std.mem.trim(u8, s.name.text(), " \r\n\t");
        if (class) {
            w.dialog_error = s.aliases.apply(w, table, if (restore) "" else value);
            if (w.dialog_error != null) return s.name.focus();
            _ = s.cancelEdit(c);
            follow(w, c, tables, .{ .table = idx, .slot = @intCast(s.slot) });
            s.message = if (std.mem.eql(u8, table.name, s.aliases.name(table))) "已恢复原名" else "已更新类名";
            return;
        }
        const target = slot.target.?;
        const original = if (w.map.function(w, target)) |f| (if (f.address == target) f.name else slot.name) else slot.name;
        const clear = restore or std.mem.eql(u8, slot.name, value) or std.mem.eql(u8, s.aliases.slots.get(slot.address) orelse "", value);
        if (!@import("alias.zig").applyAt(w, target, original, false, if (clear) "" else value)) return s.name.focus();
        _ = s.cancelEdit(c);
        s.pending = .{ .table = idx, .slot = @intCast(s.slot) };
        if (w.input.text().len > 0) w.input.set(c.print("0x{x}", .{target}));
        s.filter(w, tables);
        s.message = if (w.book.at(target).alias.len == 0) "已恢复原名" else "已更新实现名称";
    }
}

fn empty(c: *C, title: []const u8) void {
    const box = ui.div(c).column().wFull().grow().center().gap(10).rounded(8).bg(v.bg);
    defer box.end();
    ui.icon(c, "list.bullet", .{ .size = 22, .color = v.mint });
    v.text(c, title, 13, v.muted);
}

pub fn view(w: *W, c: *C) void {
    const s = &w.vtables;
    const found = if (w.cached(.object)) |page| page.object.?.vtables else null;
    const tables = found orelse {
        if (w.offline) return empty(c, "离线 · 此库未缓存虚表索引");
        if (w.loading != null) return empty(c, "正在读取 C++ 虚表…");
        return empty(c, "无法读取文件结构");
    };
    if (w.loading == .object) return empty(c, "正在更新 C++ 类索引…");
    if (s.editing) return renameForm(w, c, tables);
    if (tables.len == 0) return empty(c, "未识别到 C++ 虚函数表");
    const small = c.size.w < 720;
    const stacked = c.size.w < 480 and c.size.h >= 540;
    const bar = ui.div(c).wFull().gap(8).itemsCenter();
    const top = if (stacked) bar.column() else bar.row();
    const search = ui.div(c).row().gap(8).itemsCenter();
    const search_line = if (stacked) search.wFull() else search.grow().w(0);
    const field = ui.div(c).row().grow().w(0);
    const input = ui.textField(c, &w.input, .{ .width = .fill, .placeholder = "筛选类名、方法或地址", .size = 13 });
    field.end();
    if (!s.ready or input.changed) s.filter(w, tables);
    if (w.input.text().len != 0 and v.tool(c, "xmark", "清除筛选", true)) {
        w.input.clear();
        s.filter(w, tables);
        c.focusId(0);
    }
    if (!small or stacked) v.text(c, c.print("{d}/{d} 张", .{ s.hits.items.len, tables.len }), 12, v.muted);
    if (s.hits.items.len != 0 and button(c, "类名", "重命名类 · Shift+N", v.ink)) beginClass(w, c, tables[s.hits.items[s.cursor].table]);
    search_line.end();
    const tabs = ui.div(c).row().p(2).bg(v.elevated).rounded(6);
    const mode = if (stacked) tabs.wFull() else tabs.w(if (small) 176 else 236);
    const names = [_][]const u8{ "方法", "继承图", "成员", "重写" };
    const active_mode: usize = if (s.show_overrides) 3 else if (s.show_members) 2 else if (s.show_graph) 1 else 0;
    for (names, 0..) |name, i| {
        if (v.segment(c, name, active_mode == i)) {
            s.show_graph = i == 1;
            s.show_members = i == 2;
            s.show_overrides = i == 3;
            s.overrides.reveal = true;
            s.message = null;
            s.reveal_slot = true;
            s.members.reveal = true;
            s.members.map.reveal = true;
            c.focusId(0);
            c.changed = true;
        }
    }
    mode.end();
    top.end();
    if (s.hits.items.len == 0) return empty(c, "没有匹配的虚表");
    keyboard(w, c, tables, input.submitted);
    if (w.dialog != .vtables) return;
    const wrap = ui.div(c).wFull().grow().gap(10).clip();
    const panes = if (small) wrap.column() else wrap.row();
    tableList(w, c, tables, small);
    const idx = s.hits.items[s.cursor].table;
    const table = tables[idx];
    const right = ui.div(c).column().grow().gap(6).clip();
    const detail = if (small) right.wFull() else right.w(0).hFull();
    const graph = s.show_graph;
    const compare = s.show_overrides;
    if (compare) {
        s.overrides.select(w.engine.gpa, tables, idx) catch @panic("OOM");
        moveRow(w, c, &s.overrides);
        if (overrides.view(w, c, tables, input.submitted or key(c, .enter))) |pos| {
            s.show_overrides = false;
            follow(w, c, tables, pos);
        }
    } else if (s.show_members) {
        s.members.select(w, tables, idx) catch @panic("OOM");
        if (s.members.map.visible) {
            s.members.map.prepare(w.engine.gpa, s.members.rows.items, s.members.cursor) catch @panic("OOM");
            moveRow(w, c, &s.members.map);
        } else moveRow(w, c, &s.members);
        if (members.view(w, c, tables, input.submitted or key(c, .enter))) |addr| visit(w, c, .hex, addr);
    } else if (graph) {
        const old = w.cached(.object).?.object.?.vtable_revision < 2;
        if (@import("class_graph.zig").view(&s.graph, w, c, tables, idx, old)) |selected| {
            if (selected != idx) {
                follow(w, c, tables, .{ .table = @intCast(selected), .slot = 0 });
            } else {
                s.show_graph = false;
                c.focusId(0);
                c.changed = true;
            }
        }
    } else methods(w, c, table, small);
    detail.end();
    panes.end();
    if (w.dialog != .vtables) return;
    if (compare) return v.text(c, if (small) "重写? 仅表示入口不同 · 点击查看槽位" else "重写? 表示入口不同，可能是调整跳板    ↑ ↓ 选择    Enter 查看槽位", 12, v.muted);
    if (s.show_members) {
        if (s.members.map.visible) return v.text(c, s.message orelse if (small) "点击选区 · 再点切换证据 · Enter 打开" else "仅展示已知范围 · this? 为推测    点击色块切换同一位置的证据    ↑ ↓ 选择    Enter 打开", 12, v.muted);
        const hint: []const u8 = if (s.members.accesses == 0)
            if (w.offline) "离线 · 仅检查已缓存的本地方法" else "在「方法」打开实现后再查看成员"
        else if (small) "this? 为推测 · 点击查看证据" else "this? 按入口传参推测，宽度为访问范围    ↑ ↓ 选择    Enter 查看证据";
        return v.text(c, s.message orelse hint, 12, v.muted);
    }
    if (graph) return v.text(c, if (small) "点类名切换 · 点中央节点查看方法" else "RTTI 直接继承关系    点击基类或派生类继续浏览，点击中央节点查看方法", 12, v.muted);
    if (small) if (s.message) |msg| v.text(c, msg, 12, v.muted);
    const slot = table.slots[s.slot];
    const bottom = ui.div(c).row().wFull().itemsCenter().gap(6).clip();
    defer bottom.end();
    if (!small) {
        const info = ui.div(c).row().grow().w(0).clip();
        v.text(c, s.message orelse if (w.offline) "离线缓存" else "← → 切换虚表    ↑ ↓ 选择槽位", 12, v.muted);
        info.end();
    }
    if (button(c, if (small) "字节" else "槽字节", w.keys.tip(c, "查看槽位字节", .hex), v.blue)) return visit(w, c, .hex, slot.address);
    if (button(c, if (small) "传播" else "传播签名", w.keys.tip(c, "预览并传播虚函数签名", .retype), v.ink)) return @import("virtual_signatures.zig").open(w, c, tables, idx, s.slot);
    if (slot.target != null) {
        if (button(c, "改名", w.keys.tip(c, "重命名虚函数", .rename), v.ink)) return beginRename(w, c, slot);
        if (button(c, if (small) "引用" else "函数引用", w.keys.tip(c, "查看实现的交叉引用", .refs), v.purple)) return visit(w, c, .references, slot.target);
        if (button(c, "伪代码", w.keys.tip(c, "反编译实现", .pseudo), v.blue)) return visit(w, c, .pseudocode, slot.target);
        if (button(c, if (small) "跳转" else "反汇编  Enter", "打开实现", v.mint)) return visit(w, c, .assembly, slot.target);
    }
}
