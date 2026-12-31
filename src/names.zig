const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const C = ui.Context;
const Key = std.meta.Child(@FieldType(@FieldType(C, "input"), "key"));
const kuna = @import("kuna.zig");
const commands = @import("commands.zig");
const v = @import("style.zig");
const Allocator = std.mem.Allocator;
const Scope = enum { all, functions, globals, symbols, renamed };
const scopes = [_]Scope{ .all, .functions, .globals, .symbols, .renamed };
const labels = [_][]const u8{ "全部", "函数", "全局", "符号", "已改名" };

// 同址优先使用可编辑的函数和全局变量，其他拼写仍可搜索。
const Kind = enum { function, global, local, imported, symbol, exported, alias };
const Row = struct {
    address: u64,
    index: u32,
    kind: Kind,

    fn before(_: void, a: Row, b: Row) bool {
        if (a.address != b.address) return a.address < b.address;
        if (a.kind != b.kind) return @backingInt(a.kind) < @backingInt(b.kind);
        return a.index < b.index;
    }

    fn item(r: Row, w: *const W) kuna.Item {
        const obj = w.cached(.object).?.object.?;
        return switch (r.kind) {
            .global, .symbol => obj.symbols[r.index],
            .imported => obj.imports[r.index],
            .exported => obj.exports[r.index],
            else => unreachable,
        };
    }

    fn original(r: Row, w: *const W) []const u8 {
        return switch (r.kind) {
            .function => w.functions()[r.index].name,
            .alias, .local => "",
            else => r.item(w).name,
        };
    }

    fn name(r: Row, w: *const W) []const u8 {
        if (r.kind == .function) return w.book.name(w.functions()[r.index]);
        return w.book.label(r.address, r.original(w));
    }

    fn title(r: Row) []const u8 {
        return switch (r.kind) {
            .function => "函数",
            .global => "全局",
            .imported => "导入",
            .exported => "导出",
            .symbol => "符号",
            .alias => "别名",
            .local => "标签",
        };
    }

    fn code(r: Row, w: *const W) bool {
        return switch (r.kind) {
            .function, .local => true,
            .alias => !w.book.at(r.address).data,
            .global, .imported => false,
            else => r.item(w).code,
        };
    }

    fn editable(r: Row) bool {
        return r.kind == .function or r.kind == .global or r.kind == .alias or r.kind == .local;
    }
};

const Hit = struct { primary: u32, matched: u32 };

// 不持有快照、标注或函数表中的字符串。标注可在原位置被改写。
const Stamp = struct {
    functions: usize,
    count: usize,
    object: usize,
    aliases: u64,

    fn get(w: *const W) Stamp {
        const functions = w.functions();
        var hash = std.hash.Wyhash.init(0);
        for (w.book.rows.items) |n| {
            if (n.alias.len == 0) continue;
            hash.update(std.mem.asBytes(&n.address));
            hash.update(std.mem.asBytes(&n.data));
            hash.update(std.mem.asBytes(&n.owner));
            hash.update(n.alias);
        }
        return .{ .functions = @intFromPtr(functions.ptr), .count = functions.len, .object = @intFromPtr(w.cached(.object)), .aliases = hash.final() };
    }
};

pub const State = struct {
    rows: std.ArrayList(Row) = .empty,
    hits: std.ArrayList(Hit) = .empty,
    stamp: ?Stamp = null,
    scope: Scope = .all,
    cursor: usize = 0,
    current: ?u64 = null,
    reveal: bool = true,
    message: ?[]const u8 = null,
    editing: bool = false,
    name: ui.TextBuffer = .{},

    pub fn deinit(s: *State, a: Allocator) void {
        s.rows.deinit(a);
        s.hits.deinit(a);
        s.name.deinit();
        s.* = .{};
    }

    pub fn cancelEdit(s: *State, c: *C) bool {
        if (!s.editing) return false;
        s.editing = false;
        s.reveal = true;
        c.focusId(0);
        c.changed = true;
        return true;
    }

    fn selected(s: *const State) ?Row {
        if (s.hits.items.len == 0) return null;
        return s.rows.items[s.hits.items[s.cursor].primary];
    }

    fn add(s: *State, a: Allocator, address: u64, i: usize, kind: Kind) void {
        s.rows.append(a, .{ .address = address, .index = @intCast(i), .kind = kind }) catch @panic("OOM");
    }

    fn index(s: *State, w: *W, stamp: Stamp) void {
        const a = w.engine.gpa;
        s.rows.clearRetainingCapacity();
        for (w.functions(), 0..) |f, i| {
            if (f.name.len != 0) s.add(a, f.address, i, .function);
        }
        if (w.cached(.object)) |page| {
            const obj = page.object.?;
            const globals = w.explorer.globals.items;
            var pos: usize = 0;
            for (obj.symbols, 0..) |item, i| {
                const global = pos < globals.len and globals[pos] == i;
                if (global) pos += 1;
                if (item.name.len != 0) s.add(a, item.address orelse continue, i, if (global) .global else .symbol);
            }
            for (obj.imports, 0..) |item, i| {
                if (item.name.len != 0) s.add(a, item.address orelse continue, i, .imported);
            }
            for (obj.exports, 0..) |item, i| {
                if (item.name.len != 0) s.add(a, item.address orelse continue, i, .exported);
            }
        }
        for (w.book.rows.items) |n| {
            if (n.alias.len != 0) s.add(a, n.address, 0, if (n.local()) .local else .alias);
        }
        std.mem.sortUnstable(Row, s.rows.items, {}, Row.before);
        s.stamp = stamp;
    }

    fn pick(s: *State, i: usize) void {
        s.cursor = i;
        s.reveal = true;
        s.message = null;
    }

    fn filter(s: *State, w: *W, preferred: ?u64) void {
        s.hits.clearRetainingCapacity();
        s.pick(0);
        const q = std.mem.trim(u8, w.input.text(), " \r\n\t");
        const digits = if (std.ascii.startsWithIgnoreCase(q, "0x")) q[2..] else q;
        const addr = std.fmt.parseInt(u64, digits, 16) catch null;
        const rows = s.rows.items;
        var owner: ?usize = null;
        var end: usize = 0;
        while (end < rows.len) {
            const start = end;
            const r = rows[start];
            while (end < rows.len and rows[end].address == r.address) end += 1;
            switch (s.scope) {
                .all => {},
                .functions => if (r.kind != .function) continue,
                .globals => if (r.kind != .global) continue,
                .symbols => if (r.editable()) continue,
                .renamed => if (r.kind != .local and rows[end - 1].kind != .alias) continue,
            }
            var matched = start;
            if (q.len > 0 and addr != r.address and std.ascii.findIgnoreCase(r.name(w), q) == null and w.book.managed.matching(r.address, q) == null) {
                matched = for (rows[start..end], start..) |alt, i| {
                    if (std.ascii.findIgnoreCase(alt.original(w), q) != null) break i;
                } else continue;
            }
            if (r.kind == .function and r.address == w.current.address) owner = s.hits.items.len;
            if (preferred == r.address or (preferred == null and addr == r.address)) s.cursor = s.hits.items.len;
            s.hits.append(w.engine.gpa, .{ .primary = @intCast(start), .matched = @intCast(matched) }) catch @panic("OOM");
        }
        // 位于函数内部且当前位置没有标签时，定位到入口。
        if (owner != null and w.current.symbol != null and s.scope == .all and q.len == 0 and preferred == s.current and s.selected().?.address != s.current) {
            s.current = w.current.address;
            s.cursor = owner.?;
        }
    }
};

pub fn open(w: *W) void {
    const s = &w.names;
    s.* = .{ .rows = s.rows, .hits = s.hits, .name = s.name };
    s.hits.clearRetainingCapacity();
    if ((w.show_list or w.listing.sidebar) and w.highlight < w.matches.items.len) {
        s.current = w.functions()[w.matches.items[w.highlight]].address;
    } else if (w.current.kind == .object) {
        if (w.page() != null) {
            if (w.explorer.selected(w)) |item| s.current = item.address;
        }
    } else if (w.current.kind == .strings and w.string_cursor < w.results.items.len) {
        s.current = w.page().?.strings[w.results.items[w.string_cursor]].address;
    } else {
        s.current = w.panels.byte orelse w.selected_address;
    }
}

fn visit(w: *W, c: *C, r: Row, requested: ?kuna.Kind) void {
    const address = r.address;
    if (requested == null and r.kind == .local) {
        w.dismiss(c);
        return w.seekNote(w.book.at(address));
    }
    if (requested == null and r.kind == .global) {
        w.dismiss(c);
        _ = @import("globals.zig").locate(w, address, "");
        return;
    }
    const kind = requested orelse if (r.code(w)) kuna.Kind.assembly else kuna.Kind.hex;
    var base = address;
    if (w.offline and !w.pages.contains(.{ .kind = kind, .address = address }) and
        !(kind == .references and @import("strings.zig").indexed(w, address, .foreground) != null))
    {
        base = @import("memory_layout.zig").cached(w, kind, address) orelse {
            w.names.message = "离线 · 目标未缓存";
            c.changed = true;
            return;
        };
    }
    w.dismiss(c);
    if (kind == .references) return w.openAt(address, .references);
    if (base == address and r.kind == .function) return w.navigate(.{ .address = address, .symbol = r.index, .kind = kind });
    if (kind == .hex) return w.navigate(.{ .address = base, .kind = .hex, .byte = address, .focus = address, .data_only = !r.code(w) });
    if (!w.offline) return w.openAt(address, .assembly);
    const symbol = for (w.functions(), 0..) |f, i| {
        if (f.address == base) break i;
    } else null;
    w.navigate(.{ .address = base, .symbol = symbol, .focus = address, .byte = address });
}

fn copy(w: *W, c: *C, r: Row) void {
    c.clipboard.write(c.clipboard.ctx, r.name(w));
    w.names.message = "已复制名称";
    c.changed = true;
}

fn rename(w: *W, c: *C, r: Row) void {
    const s = &w.names;
    c.changed = true;
    if (!r.editable()) {
        s.message = "此符号只读";
        return;
    }
    s.message = null;
    w.dialog_error = null;
    s.editing = true;
    s.name.set(w.book.label(r.address, r.original(w)));
    s.name.want_selection = .{ 0, s.name.text().len };
    s.name.focus();
}

fn editor(w: *W, c: *C, r: Row) void {
    const s = &w.names;
    const box = ui.div(c).column().wFull().grow().center();
    defer box.end();
    const form = ui.div(c).column().w(@min(490, @max(0, c.size.w - 72))).gap(12);
    defer form.end();
    v.text(c, switch (r.kind) {
        .function => "重命名函数",
        .global => "重命名全局变量",
        .local => "编辑局部标签",
        else => "编辑别名",
    }, 16, v.ink);
    const original = r.original(w);
    const info = if (original.len > 0) c.print("0x{x}  ·  原名 {s}", .{ r.address, original }) else c.print("0x{x}  ·  无原始符号", .{r.address});
    v.text(c, info, 13, v.mint);
    const field = ui.textField(c, &s.name, .{ .width = .fill, .mono = true, .placeholder = "输入新名称" });
    if (field.changed) w.dialog_error = null;
    ui.text(c, w.dialog_error orelse "留空可移除别名，保留书签和注释。", .{ .size = 13, .color = if (w.dialog_error != null) v.red else v.muted, .wrap = true });
    const buttons = ui.div(c).row().wFull().itemsCenter().gap(6);
    defer buttons.end();
    const restore = v.button(c, "", if (original.len == 0) "移除别名" else "恢复原名", "", false);
    v.space(c);
    if (v.button(c, "", "取消", "", false)) {
        _ = s.cancelEdit(c);
        return;
    }
    if (v.button(c, "", "应用", if (c.size.w < 410) "" else "Enter", true) or field.submitted or restore) {
        const text = if (restore) "" else std.mem.trim(u8, s.name.text(), " \r\n\t");
        const applied = if (r.kind == .local)
            @import("local_label.zig").set(w, r.address, w.book.at(r.address).owner, text)
        else
            @import("alias.zig").applyAt(w, r.address, original, !r.code(w), text);
        if (!applied) return s.name.focus();
        _ = s.cancelEdit(c);
        s.index(w, Stamp.get(w));
        s.filter(w, r.address);
        if (s.selected() == null or s.selected().?.address != r.address) {
            s.scope = .all;
            w.input.clear();
            s.filter(w, r.address);
        }
        s.message = if (w.book.at(r.address).alias.len == 0) "已移除别名" else "已更新名称";
    }
}

fn key(c: *C, comptime k: Key) bool {
    if (!c.shortcut(.{ .key = @field(ui.Shortcut, @tagName(k)) }) and c.input.key != k) return false;
    c.input.key = null;
    c.changed = true;
    return true;
}

fn keyboard(w: *W, c: *C, submitted: bool) void {
    const s = &w.names;
    const typing = c.focus != 0 and c.focus == w.input.last_id;
    const filter = w.keys.get(.filter);
    if ((!typing or commands.whileEditing(filter)) and commands.pressed(c, filter)) {
        w.input.want_selection = .{ 0, w.input.text().len };
        return w.input.focus();
    }
    if (s.hits.items.len == 0) return;
    const last = s.hits.items.len - 1;
    if (key(c, .up)) {
        s.pick(s.cursor -| 1);
    } else if (key(c, .down)) {
        s.pick(@min(last, s.cursor + 1));
    } else if (key(c, .page_up)) {
        s.pick(s.cursor -| 8);
    } else if (key(c, .page_down)) {
        s.pick(@min(last, s.cursor + 8));
    } else if (!typing and key(c, .home)) {
        s.pick(0);
    } else if (!typing and key(c, .end)) {
        s.pick(last);
    } else {
        const r = s.selected().?;
        if (submitted or key(c, .enter)) return visit(w, c, r, null);
        if (typing) return;
        if (commands.pressed(c, w.keys.get(.refs))) return visit(w, c, r, .references);
        if (commands.pressed(c, w.keys.get(.hex))) return visit(w, c, r, .hex);
        if (commands.pressed(c, w.keys.get(.copy))) return copy(w, c, r);
        if (commands.pressed(c, w.keys.get(.rename))) return rename(w, c, r);
        return;
    }
    c.focusId(0);
}

fn cell(c: *C, value: []const u8, color: ui.Color) void {
    const box = ui.div(c).row().w(0).grow().clip().tooltip(value, .{});
    defer box.end();
    ui.text(c, value, .{ .size = 13, .color = color, .mono = true, .truncate = .ellipsis });
}

fn table(w: *W, c: *C, small: bool) void {
    const s = &w.names;
    const body = ui.div(c).column().wFull().h(80).grow().bg(v.bg).rounded(8).clip();
    defer body.end();
    if (s.hits.items.len == 0) {
        const box = ui.div(c).column().wFull().grow().center();
        defer box.end();
        v.text(c, if (w.loading == .object) "正在读取符号…" else "没有匹配的名称", 14, v.muted);
        return;
    }
    const height: f32 = if (small) 56 else 36;
    var scroll: ?f32 = null;
    if (s.reveal) {
        if (body.interaction().rect) |rect| {
            scroll = @max(0, @as(f32, @floatFromInt(s.cursor)) * height - @max(0, rect.h - height) * 0.4);
            s.reveal = false;
        } else c.frameIn(0);
    }
    var list = ui.list(c, .{ .count = s.hits.items.len, .row_height = height, .scroll_to = scroll });
    defer list.end();
    while (list.next()) |i| {
        const hit = s.hits.items[i];
        const r = s.rows.items[hit.primary];
        const name = r.name(w);
        const original = if (r.kind == .local) blk: {
            const base = w.book.at(r.address).owner;
            break :blk if (w.map.function(w, base)) |f| w.book.name(f) else c.print("0x{x}", .{base});
        } else s.rows.items[hit.matched].original(w);
        const changed = original.len > 0 and !std.mem.eql(u8, name, original);
        const current = s.current == r.address;
        ui.keyInt(c, hit.primary);
        const row = ui.div(c).column().wFull().h(height).px(9).bg(if (i == s.cursor) v.selected else if (current) v.mint.alpha(0.09) else v.bg).hover(v.hover).control();
        defer row.end();
        const line = ui.div(c).row().wFull().h(if (small) 27 else height).itemsCenter().gap(8);
        const address = ui.div(c).row().w(if (small) 145 else 152).clip();
        v.mono(c, c.print("0x{x}", .{r.address}), 12, if (current) v.mint else v.muted);
        address.end();
        v.text(c, r.title(), 12, if (r.code(w)) v.blue else v.purple);
        const marker = ui.div(c).row().w(30);
        if (current) v.text(c, "当前", 12, v.mint);
        marker.end();
        if (!small) {
            cell(c, name, if (changed) v.gold else v.ink);
            cell(c, if (changed) original else "", v.muted);
        }
        line.end();
        if (small) {
            const second = ui.div(c).row().wFull().itemsCenter().gap(8).h(24);
            cell(c, name, if (changed) v.gold else v.ink);
            if (changed) cell(c, original, v.muted);
            second.end();
        }
        if (row.clicked()) {
            c.focusId(0);
            s.cursor = i;
            s.message = null;
            if (c.input.click_count == 2) return visit(w, c, r, null);
        }
    }
}

pub fn view(w: *W, c: *C) void {
    const s = &w.names;
    const stamp = Stamp.get(w);
    if (s.stamp == null or !std.meta.eql(s.stamp.?, stamp)) {
        const old = if (s.selected()) |r| r.address else s.current;
        s.index(w, stamp);
        s.filter(w, old);
        if (s.cancelEdit(c)) s.message = "名称已变更，请重新选择";
    }
    if (s.editing) return editor(w, c, s.selected().?);
    const small = c.size.w < 680;
    const head = ui.div(c).row().wFull().itemsCenter().gap(8);
    const field = ui.div(c).row().w(0).grow();
    const input = ui.textField(c, &w.input, .{ .width = .fill, .size = 13, .placeholder = "筛选名称、原名或地址" });
    field.end();
    var changed = input.changed;
    if (w.input.text().len > 0 and v.tool(c, "xmark", "清除筛选", true)) {
        w.input.clear();
        c.focusId(0);
        changed = true;
    }
    if (!small) v.keycap(c, w.keys.hint(.filter));
    head.end();
    const tabs = ui.div(c).row().wFull().gap(3).rounded(6).bg(v.elevated).p(3);
    for (scopes, labels) |scope, label| {
        if (v.segment(c, label, s.scope == scope)) {
            s.scope = scope;
            c.focusId(0);
            changed = true;
        }
    }
    tabs.end();
    if (changed) s.filter(w, if (w.input.text().len == 0) s.current else null);
    keyboard(w, c, input.submitted);
    if (w.dialog != .names) return;
    const hint = ui.div(c).row().wFull().px(9).gap(8).itemsCenter().clip();
    const status = if (w.loading == .object) "正在读取符号…" else if (w.cached(.object) == null) "符号表不可用" else if (w.offline) "离线" else if (small) "↑ ↓ 选择" else "↑ ↓ 选择    Enter 跳转";
    if (!small) {
        const column = ui.div(c).row().w(152);
        v.text(c, c.print("地址  ·  {d} 项", .{s.hits.items.len}), 12, v.mint);
        column.end();
        const kind = ui.div(c).row().w(62);
        v.text(c, "类型", 12, v.muted);
        kind.end();
        const name = ui.div(c).row().w(0).grow();
        v.text(c, "名称", 12, v.muted);
        name.end();
        const original = ui.div(c).row().w(0).grow().itemsCenter().gap(8);
        v.text(c, "原名", 12, v.muted);
        v.space(c);
        v.text(c, s.message orelse status, 12, if (s.message != null) v.gold else v.muted);
        original.end();
    } else {
        v.text(c, c.print("{d} 项", .{s.hits.items.len}), 12, v.mint);
        v.text(c, s.message orelse status, 12, if (s.message != null) v.gold else v.muted);
    }
    hint.end();
    table(w, c, small);
    if (w.dialog != .names) return;
    const r = s.selected() orelse return;
    const buttons = ui.div(c).row().wFull().itemsCenter().gap(if (small) 4 else 8).clip();
    defer buttons.end();
    if (v.tool(c, "doc.on.doc", w.keys.tip(c, "复制名称", .copy), true)) copy(w, c, r);
    if (r.editable() and v.button(c, "", "重命名", if (small) "" else w.keys.hint(.rename), false)) rename(w, c, r);
    v.space(c);
    if (v.button(c, "", "引用", if (small) "" else w.keys.hint(.refs), false)) return visit(w, c, r, .references);
    if (v.button(c, "", "字节", if (small) "" else w.keys.hint(.hex), false)) return visit(w, c, r, .hex);
    if (v.button(c, "", "跳转", if (small) "" else "Enter", true)) visit(w, c, r, null);
}
