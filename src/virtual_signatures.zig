const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const Table = @import("kuna.zig").VTable;
const source = @import("source.zig");
const signatures = @import("signatures.zig");
const v = @import("style.zig");
const C = ui.Context;
const Allocator = std.mem.Allocator;

const Target = struct { table: usize, selected: bool = true };

pub const Draft = struct {
    index: usize,
    slot: usize,
    targets: std.array_hash_map.Auto(u64, Target) = .empty,
    selected: usize = 0,
    skipped: usize = 0,
    shared: usize = 0,
    generic_receiver: bool = false,

    // 只接受批量签名可以定位的确切入口，不把函数中间的地址折回起点。
    fn add(d: *Draft, w: *const W, a: Allocator, tables: []const Table, index: usize) bool {
        const addr = tables[index].slots[d.slot].target orelse return false;
        if (w.map.imports.contains(addr)) return false;
        if (!w.pages.contains(.{ .kind = .pseudocode, .address = addr })) {
            const f = w.map.function(w, addr) orelse return false;
            if (f.address != addr) return false;
        }
        const entry = d.targets.getOrPut(a, addr) catch @panic("OOM");
        if (entry.found_existing) {
            d.shared += 1;
        } else {
            entry.value_ptr.* = .{ .table = index };
            d.selected += 1;
        }
        return true;
    }

    fn selectAll(d: *Draft, w: *W, c: *C, selected: bool) void {
        for (d.targets.values()) |*target| target.selected = selected;
        d.selected = if (selected) d.targets.count() else 0;
        w.types.message.clear();
        c.changed = true;
    }

    fn list(d: *Draft, w: *W, c: *C, tables: []const Table) void {
        const box = ui.div(c).column().wFull().grow().h(54).clip().rounded(8).bg(v.bg);
        defer box.end();
        const pitch = 34;
        var rows = ui.list(c, .{ .count = d.targets.count(), .row_height = pitch });
        defer rows.end();
        while (rows.next()) |i| {
            const addr = d.targets.keys()[i];
            const target = &d.targets.values()[i];
            const table = tables[target.table];
            const name = w.vtables.aliases.name(table);
            const method = @import("vtables.zig").label(w, table.slots[d.slot]);
            const tip = c.print("{s} · #{d}\n{s} · 0x{x}", .{ name, d.slot, method, addr });
            ui.keyInt(c, i);
            const row = ui.div(c).row().wFull().h(pitch).px(8).itemsCenter().gap(8).hover(v.hover).control().tooltip(tip, .{});
            defer row.end();
            const check = ui.div(c).size(17, 17).center().rounded(4).border(if (target.selected) v.mint else v.muted);
            if (target.selected) ui.icon(c, "checkmark", .{ .size = 13, .color = v.mint });
            check.end();
            v.mono(c, c.print("0x{x}", .{addr}), 12, v.blue);
            const title = ui.div(c).row().grow().w(0).clip();
            v.text(c, name, 13, if (target.selected) v.ink else v.muted);
            title.end();
            if (target.table == d.index) v.text(c, "当前槽", 12, v.mint);
            c.addA11y(row.index, .button, tip, if (target.selected) "已选择" else "未选择", false, true);
            if (row.clicked()) {
                target.selected = !target.selected;
                if (target.selected) d.selected += 1 else d.selected -= 1;
                w.types.message.clear();
                c.changed = true;
            }
        }
    }

    // 只展开成可编辑的地址声明，提交和撤销交给原有批量签名流程。
    fn expand(d: *const Draft, w: *W, c: *C) void {
        const msg = &w.types.message;
        if (d.selected == 0) return msg.set("请至少选择一个实现。");
        if (d.selected > signatures.max_count) return msg.set(signatures.too_many);
        const raw = std.mem.trim(u8, w.input.text(), " \t\r\n");
        const decl = if (std.mem.endsWith(u8, raw, ";")) raw[0 .. raw.len - 1] else raw;
        const sig = switch (signatures.Declaration.parse(c.alloc(), .current(w), decl)) {
            .signature => |sig| sig,
            .problem => |problem| return msg.set(problem),
        };
        if (sig.address != null) return msg.set("请只填写 C 声明，入口地址由所选实现确定。");
        var text: std.ArrayList(u8) = .empty;
        for (d.targets.keys(), d.targets.values()) |addr, target| {
            if (!target.selected) continue;
            if (text.items.len != 0) text.append(c.alloc(), '\n') catch @panic("OOM");
            text.print(c.alloc(), "0x{x}: {s};", .{ addr, sig.value }) catch @panic("OOM");
            if (text.items.len > signatures.max_bytes) return msg.set(signatures.too_many);
        }
        w.input.set(text.items);
        signatures.open(w);
        w.input.focus();
        c.changed = true;
    }

    pub fn view(d: *Draft, w: *W, c: *C, submit: bool) void {
        const tables = w.cached(.object).?.object.?.vtables.?;
        const name = w.vtables.aliases.name(tables[d.index]);
        v.text(c, c.print("传播签名 · #{d} · {s}", .{ d.slot, name }), 15, v.ink);
        ui.text(c, if (d.generic_receiver) "已将推断的 this 参数预填为 void *self。请逐项核对直接基类、派生类的同槽实现和调整跳板。" else "输入一条 C 声明。仅列出当前槽和 RTTI 直接基类、派生类的同槽实现。请核对调整跳板和 this 参数。", .{ .size = 12, .wrap = true, .color = v.muted });
        {
            const edit = ui.div(c).column().wFull().h(if (c.size.h < 550) 56 else 86).bg(v.bg).rounded(8).border(v.border).p(8).clip().scrollY();
            defer edit.end();
            @import("types.zig").declarationsField(w, c, submit, "int method(void *self, int value);");
            if (edit.clicked()) w.input.focus();
        }
        const bar = ui.div(c).row().wFull().itemsCenter().gap(6);
        v.text(c, c.print("合并同址 {d} · 跳过 {d}", .{ d.shared, d.skipped }), 12, if (d.skipped == 0) v.muted else v.gold);
        v.space(c);
        if (v.button(c, "", "全选", "", false)) d.selectAll(w, c, true);
        if (v.button(c, "", "全不选", "", false)) d.selectAll(w, c, false);
        bar.end();
        d.list(w, c, tables);
        const message = w.types.message.text();
        if (message.len != 0) ui.text(c, message, .{ .size = 12, .wrap = true, .color = v.red });
        const footer = ui.div(c).row().wFull().itemsCenter().gap(6);
        defer footer.end();
        v.text(c, c.print("已选 {d}/{d} 个实现", .{ d.selected, d.targets.count() }), 12, v.muted);
        v.space(c);
        if (v.button(c, "", "生成预览", if (c.size.w < 600) "" else "Ctrl+Enter", true) or submit) d.expand(w, c);
    }
};

pub fn open(w: *W, c: *C, tables: []const Table, index: usize, slot: usize) void {
    c.changed = true;
    const state = &w.vtables;
    const overrides = &state.overrides;
    overrides.select(w.engine.gpa, tables, index) catch @panic("OOM");
    if (overrides.rows.items.len == 0) {
        state.message = "没有可匹配的直接 RTTI 继承关系";
        return;
    }
    w.map.prepare(w);
    var arena = std.heap.ArenaAllocator.init(w.engine.gpa);
    const a = arena.allocator();
    var draft = Draft{ .index = index, .slot = slot };
    if (!draft.add(w, a, tables, index)) draft.skipped += 1;
    var matched = false;
    for (overrides.rows.items) |edge| {
        switch (overrides.resolve(tables, edge, slot)) {
            .slot => |idx| if (draft.add(w, a, tables, idx)) {
                matched = true;
                continue;
            },
            .unavailable => {},
        }
        draft.skipped += 1;
    }
    if (!matched) {
        arena.deinit();
        state.message = "没有可传播的同槽实现，请查看重写关系";
        return;
    }
    w.openDialog(.signatures);
    if (w.dialog != .signatures) return arena.deinit();
    w.types.preview = .{ .storage = arena, .virtual = draft };
    const addr = tables[index].slots[slot].target orelse return;
    const page = w.pages.get(.{ .kind = .pseudocode, .address = addr }) orelse return;
    const decl = source.Header.from(page) orelse return;
    const suffix = decl.line[decl.position..];
    const paren = std.mem.findScalar(u8, suffix, '(') orelse return;
    const qualified = std.mem.trimEnd(u8, suffix[0..paren], " \t");
    const method = if (std.mem.findLast(u8, qualified, "::")) |at| qualified[at + 2 ..] else qualified;
    const name = if (source.identifier(method)) method else c.print("vfunc_{d}", .{slot});
    const params = suffix[paren + 1 ..];
    const end = std.mem.findAny(u8, params, ",)") orelse return;
    const first = std.mem.trim(u8, params[0..end], " \t");
    // C 解析器不认识命名空间，也不能把基类的 this 类型套到派生类上。
    const receiver = std.mem.endsWith(u8, first, "this") and first.len > 4 and
        std.mem.endsWith(u8, std.mem.trimEnd(u8, first[0 .. first.len - 4], " \t"), "*");
    const args = if (receiver) c.print("void *self{s}", .{params[end..]}) else params;
    w.types.preview.virtual.?.generic_receiver = receiver;
    w.input.set(c.print("{s}{s}{s}({s};", .{ decl.line[0..decl.position], decl.insert, name, args }));
    w.input.want_selection = .{ 0, w.input.text().len };
}
