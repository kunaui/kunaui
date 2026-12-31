const std = @import("std");
const ui = @import("nanoui").ui;
const C = ui.Context;
const W = @import("workspace.zig").Workspace;
const Note = @import("notes.zig").Note;
const v = @import("style.zig");
const Allocator = std.mem.Allocator;

// null 移除书签，空标签沿用符号名。
pub fn set(w: *W, note: Note, label: ?[]const u8) void {
    var n = note;
    n.marked = label != null;
    n.label = label orelse "";
    if (n.marked == note.marked and std.mem.eql(u8, n.label, note.label)) return;
    @import("edit_history.zig").note(w, n);
    w.book.put(w.engine.gpa, n);
    @import("function_filters.zig").notesChanged(w);
    w.recovery.changed();
    w.saved = false;
}

fn position(w: *const W) u64 {
    if (!w.canAnnotate()) return w.selected_address;
    if (w.current.kind != .pseudocode) return w.note().address;
    // 伪代码的普通书签属于函数，逐条跳转则从当前映射指令开始。
    const line = w.panels.code_line orelse return w.current.address;
    return if (w.page().?.sourceSlot(line, w.selected_address) != null) w.selected_address else w.current.address;
}

pub fn cycle(w: *W, forward: bool) void {
    if (w.inventory == null or w.database != null or w.loading == .functions) return;
    const n = w.book.adjacent(position(w), forward) orelse return w.openDialog(.bookmarks);
    w.seekNote(n);
}

const Symbol = struct { data: bool, index: ?usize = null };

pub const State = struct {
    symbols: std.AutoHashMapUnmanaged(u64, Symbol) = .empty,
    hits: std.ArrayList(usize) = .empty,
    total: usize = 0,
    cursor: usize = 0,
    reveal: bool = false,
    editing: bool = false,
    label: ui.TextBuffer = .{},

    pub fn deinit(self: *State, a: Allocator) void {
        self.symbols.deinit(a);
        self.hits.deinit(a);
        self.label.deinit();
        self.* = .{};
    }

    // 只索引书签所在的符号，键入时无需反复遍历函数表。
    fn index(s: *State, w: *W) void {
        s.symbols.clearRetainingCapacity();
        var code = false;
        var data = false;
        for (w.book.rows.items) |n| {
            if (!n.marked) continue;
            if (n.data) data = true else code = true;
            s.symbols.put(w.engine.gpa, n.owner, .{ .data = n.data }) catch @panic("OOM");
        }
        if (code) for (w.functions(), 0..) |f, i| {
            const sym = s.symbols.getPtr(f.address) orelse continue;
            if (!sym.data and sym.index == null) sym.index = i;
        };
        if (data) {
            const page = w.cached(.object) orelse return;
            for (w.explorer.globals.items) |i| {
                const g = page.object.?.symbols[i];
                const sym = s.symbols.getPtr(g.address.?) orelse continue;
                if (sym.data and sym.index == null) sym.index = i;
            }
        }
    }

    fn original(s: *const State, w: *const W, n: Note) []const u8 {
        const sym = s.symbols.get(n.owner).?;
        const i = sym.index orelse return "";
        return if (sym.data) w.cached(.object).?.object.?.symbols[i].name else w.functions()[i].name;
    }

    fn matches(s: *const State, w: *const W, n: Note, q: []const u8, address: ?u64) bool {
        if (q.len == 0 or address == n.address) return true;
        for ([_][]const u8{ n.label, n.comment, w.book.at(n.owner).alias, s.original(w, n) }) |text| {
            if (std.ascii.findIgnoreCase(text, q) != null) return true;
        }
        var buf: [18]u8 = undefined;
        const hex = std.fmt.bufPrint(&buf, "0x{x}", .{n.address}) catch unreachable;
        if (std.ascii.findIgnoreCase(hex, q) != null) return true;
        if (hex.len >= 10 or std.mem.findScalar(u8, q, '0') == null) return false;
        const padded = std.fmt.bufPrint(&buf, "0x{x:0>8}", .{n.address}) catch unreachable;
        return std.ascii.findIgnoreCase(padded, q) != null;
    }

    fn filter(s: *State, w: *W, select: ?u64) void {
        const q = std.mem.trim(u8, w.input.text(), " \t\r\n");
        const digits = if (std.ascii.startsWithIgnoreCase(q, "0x")) q[2..] else q;
        const address = std.fmt.parseInt(u64, digits, 16) catch null;
        s.hits.clearRetainingCapacity();
        s.total = 0;
        s.cursor = 0;
        s.reveal = true;
        for (w.book.rows.items, 0..) |n, i| {
            if (!n.marked) continue;
            s.total += 1;
            if (!s.matches(w, n, q, address)) continue;
            if (select == n.address) s.cursor = s.hits.items.len;
            s.hits.append(w.engine.gpa, i) catch @panic("OOM");
        }
    }

    fn selected(s: *const State, w: *const W) Note {
        return w.book.rows.items[s.hits.items[s.cursor]];
    }
};

pub fn open(w: *W) void {
    const s = &w.bookmarks;
    s.editing = false;
    s.index(w);
    s.filter(w, position(w));
}

fn jump(w: *W, c: *C) void {
    const n = w.bookmarks.selected(w);
    w.dismiss(c);
    w.seekNote(n);
}

fn location(w: *W, c: *C, n: Note) []const u8 {
    const alias = w.book.at(n.owner).alias;
    const name = if (alias.len > 0) alias else w.bookmarks.original(w, n);
    if (name.len == 0) return c.print("0x{x}", .{n.address});
    if (n.address <= n.owner) return name;
    return c.print("{s} + 0x{x}", .{ name, n.address - n.owner });
}

fn toolbar(w: *W, c: *C, small: bool) void {
    const s = &w.bookmarks;
    const bar = ui.div(c).row().wFull().h(34).itemsCenter().gap(7);
    defer bar.end();
    ui.icon(c, "star.fill", .{ .size = 15, .color = v.gold });
    const count = if (s.total == s.hits.items.len) c.print("{d} 个书签", .{s.total}) else c.print("{d} / {d} 个书签", .{ s.hits.items.len, s.total });
    v.text(c, count, 13, v.ink);
    if (!small) v.text(c, "·  地址升序", 12, v.muted);
    v.space(c);
    if (!w.canAnnotate()) return;
    const n = w.note();
    if (!small) v.mono(c, c.print("0x{x}", .{n.address}), 12, v.muted);
    if (v.button(c, if (n.marked) "bookmark" else "plus", if (n.marked) "定位当前" else "添加当前", "", false)) {
        if (!n.marked) {
            set(w, n, "");
            s.index(w);
        }
        w.input.clear();
        w.input.focus();
        s.filter(w, n.address);
        c.changed = true;
    }
}

fn empty(w: *W, c: *C) void {
    const box = ui.div(c).column().grow().wFull().center().gap(12);
    defer box.end();
    const none = w.bookmarks.total == 0;
    ui.icon(c, if (none) "bookmark" else "magnifyingglass", .{ .size = 24, .color = if (none) v.gold else v.mint });
    v.text(c, if (none) "尚无书签" else "没有匹配的书签", 15, v.ink);
    if (!none) {
        if (v.button(c, "", "清空搜索", "", false)) {
            w.input.clear();
            w.input.focus();
            w.bookmarks.filter(w, position(w));
            c.changed = true;
        }
    } else if (w.canAnnotate()) {
        v.text(c, c.print("点击「添加当前」或在工作区按 {s}", .{w.keys.hint(.mark)}), 12, v.muted);
    } else v.text(c, "在代码或全局变量中选择一个位置", 12, v.muted);
}

const row_height = 64;

fn result(w: *W, c: *C, n: Note, active: bool, small: bool) bool {
    const name = location(w, c, n);
    const title = if (n.label.len > 0) n.label else name;
    const kind = if (n.data) "全局变量" else "代码";
    const accent = if (n.data) v.purple else v.blue;
    const meta = if (n.label.len > 0) name else if (small) kind else "";
    const info = if (meta.len == 0) n.comment else if (n.comment.len > 0) c.print("{s}  ·  {s}", .{ meta, n.comment }) else meta;
    const tip = if (info.len == 0) title else c.print("{s}\n{s}", .{ title, info });
    ui.keyInt(c, n.address);
    const row = ui.div(c).row().wFull().h(row_height).itemsCenter().px(10).gap(10).bg(if (active) v.selected else v.bg).hover(if (active) v.selected else v.hover).control().tooltip(tip, .{});
    defer row.end();
    if (!small) {
        const badge = ui.div(c).row().w(66).h(24).center().rounded(5).bg(accent.alpha(0.1));
        v.text(c, kind, 12, accent);
        badge.end();
    }
    const col = ui.div(c).column().w(0).grow().gap(5).clip();
    const line = ui.div(c).row().wFull().itemsCenter().gap(8);
    if (small) ui.icon(c, "star.fill", .{ .size = 12, .color = accent });
    const label = ui.div(c).row().w(0).grow().clip();
    v.text(c, title, 14, if (active) v.mint else v.ink);
    label.end();
    if (!small) v.mono(c, c.print("0x{x:0>8}", .{n.address}), 12, if (active) v.mint else v.muted);
    line.end();
    if (info.len > 0) {
        const details = ui.div(c).row().wFull().itemsCenter().gap(8).clip();
        if (small) v.mono(c, c.print("0x{x}", .{n.address}), 11, accent);
        v.text(c, info, 12, v.muted);
        details.end();
    }
    col.end();
    if (active) ui.icon(c, "checkmark", .{ .size = 15, .color = v.mint });
    return row.clicked();
}

fn list(w: *W, c: *C, small: bool) bool {
    const s = &w.bookmarks;
    const body = ui.div(c).column().wFull().h(96).grow().bg(v.bg).rounded(8).clip();
    defer body.end();
    if (s.hits.items.len == 0) {
        empty(w, c);
        return false;
    }
    var scroll: ?f32 = null;
    if (s.reveal) {
        if (body.interaction().rect) |rect| {
            const y = @as(f32, @floatFromInt(s.cursor)) * row_height;
            const top = ui.scrollOffset(c, c.peekId(null), .y);
            if (y < top or y + row_height > top + rect.h) scroll = @max(0, y - @max(0, rect.h - row_height) * 0.4);
            s.reveal = false;
        } else c.frameIn(0);
    }
    var rows = ui.list(c, .{ .count = s.hits.items.len, .row_height = row_height, .scroll_to = scroll });
    defer rows.end();
    while (rows.next()) |i| {
        if (result(w, c, w.book.rows.items[s.hits.items[i]], i == s.cursor, small)) {
            s.cursor = i;
            if (c.input.click_count == 2) return true;
            w.input.focus();
            c.changed = true;
        }
    }
    return false;
}

fn actions(w: *W, c: *C, small: bool) void {
    const s = &w.bookmarks;
    const n = s.selected(w);
    const bar = ui.div(c).row().h(38).wFull().itemsCenter().gap(8);
    defer bar.end();
    if (v.button(c, if (small) "" else "pencil", "重命名", "", false)) {
        s.editing = true;
        s.label.set(n.label);
        s.label.want_selection = .{ 0, n.label.len };
        s.label.focus();
        c.changed = true;
    }
    if (v.button(c, if (small) "" else "trash", "移除", "", false)) {
        const cursor = s.cursor;
        set(w, n, null);
        s.filter(w, null);
        s.cursor = @min(cursor, s.hits.items.len -| 1);
        w.input.focus();
        c.changed = true;
        return;
    }
    v.space(c);
    if (!small) v.text(c, "上下键选择  ·  双击跳转", 12, v.faint);
    if (v.button(c, "", "跳转", if (small) "" else "Enter", true)) jump(w, c);
}

fn edit(w: *W, c: *C, small: bool) void {
    const s = &w.bookmarks;
    const n = s.selected(w);
    const info = ui.div(c).column().wFull().p(14).gap(8).rounded(8).bg(v.bg).clip();
    const row = ui.div(c).row().wFull().itemsCenter().gap(8);
    ui.icon(c, "star.fill", .{ .size = 15, .color = v.gold });
    v.text(c, if (n.data) "全局变量" else "代码", 13, v.muted);
    v.mono(c, c.print("0x{x:0>8}", .{n.address}), 13, v.mint);
    row.end();
    v.text(c, location(w, c, n), 14, v.ink);
    if (n.comment.len > 0) v.text(c, n.comment, 13, v.muted);
    info.end();
    v.text(c, "书签标签", 14, v.ink);
    ui.key(c, "bookmark-label");
    const field = ui.textField(c, &s.label, .{ .width = .fill, .placeholder = "留空使用符号名" });
    const value = std.mem.trim(u8, s.label.text(), " \t\r\n");
    const valid = Note.validLabel(value);
    v.text(c, if (valid) "标签独立保存，不会修改别名和注释。" else "请输入单行标签，最多 128 字节。", 13, if (valid) v.muted else v.red);
    v.space(c);
    const buttons = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer buttons.end();
    const cancel = v.button(c, "", "取消", "", false);
    v.space(c);
    const save = v.button(c, "", "保存标签", if (small) "" else "Enter", true) or field.submitted;
    if (save and !valid) return s.label.focus();
    if (save) {
        set(w, n, value);
        s.filter(w, n.address);
        if (s.hits.items.len == 0 or s.selected(w).address != n.address) {
            w.input.clear();
            s.filter(w, n.address);
        }
    }
    if (cancel or save) {
        s.editing = false;
        s.reveal = true;
        w.input.focus();
        c.changed = true;
    }
}

pub fn view(w: *W, c: *C) void {
    const small = c.size.w < 560;
    const s = &w.bookmarks;
    if (s.editing) return edit(w, c, small);
    const up = c.shortcut(.{ .key = ui.Shortcut.up }) or c.input.key == .up;
    const down = c.shortcut(.{ .key = ui.Shortcut.down }) or c.input.key == .down;
    if (up or down) c.input.key = null;
    ui.key(c, "bookmark-search");
    const field = ui.textField(c, &w.input, .{ .width = .fill, .placeholder = "搜索标签、函数、全局变量、地址或注释" });
    if (field.changed) s.filter(w, null);
    toolbar(w, c, small);
    if (up or down) {
        s.cursor = if (up) s.cursor -| 1 else @min(s.cursor + 1, s.hits.items.len -| 1);
        s.reveal = true;
        c.changed = true;
    }
    if (field.submitted and s.hits.items.len > 0) return jump(w, c);
    if (list(w, c, small)) return jump(w, c);
    if (s.hits.items.len > 0) actions(w, c, small);
}
