const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const C = ui.Context;
const commands = @import("commands.zig");
const Key = std.meta.Child(@FieldType(@FieldType(C, "input"), "key"));

pub const row_height: f32 = 51;

pub const State = struct {
    list_id: u64 = 0,
    height: f32 = 0,

    pub fn focused(s: State, c: *const C) bool {
        return c.focus != 0 and c.focus == s.list_id;
    }
};

// 按屏幕行号找函数，越过连续的分组标题，不逐个扫描折叠成员。
fn seek(w: *const W, row: usize, forward: bool) ?usize {
    const spans = w.groups.spans.items;
    const Span = @TypeOf(spans[0]);
    const compare = struct {
        fn byRow(y: usize, span: Span) std.math.Order {
            return std.math.order(y, span.row);
        }
    };
    var y = row;
    var i = std.sort.upperBound(Span, spans, y, compare.byRow);
    if (forward) {
        if (i > 0 and spans[i - 1].row == y) {
            y += 1;
            while (i < spans.len and spans[i].row == y) : (i += 1) y += 1;
        }
        if (y >= w.groups.height) return null;
    } else {
        while (i > 0 and spans[i - 1].row == y) : (i -= 1) {
            if (y == 0) return null;
            y -= 1;
        }
    }
    if (i == 0) return y;
    const prev = spans[i - 1];
    return prev.start + y - prev.row - 1;
}

fn destination(w: *const W, key: Key, from_query: bool) ?usize {
    if (w.groups.height == w.groups.spans.items.len) return null;
    const last = w.groups.height - 1;
    const current = w.groups.rowOf(w.highlight);
    const page: usize = @intFromFloat(@max(1, @floor(w.listing.functions.height / row_height) - 1));
    const target = switch (key) {
        .up => if (from_query) last else current -| 1,
        .down => if (from_query) current else @min(last, current + 1),
        .home => 0,
        .end => last,
        .page_up => current -| page,
        .page_down => @min(last, current + page),
        else => unreachable,
    };
    const forward = key == .down or key == .page_down or key == .home;
    return seek(w, target, forward) orelse seek(w, target, !forward);
}

pub fn focus(w: *W, c: *C, pos: usize) void {
    w.listing.clear();
    w.listing.sidebar = true;
    w.highlight = pos;
    c.focusId(w.listing.functions.list_id);
    c.changed = true;
}

pub fn selectAll(w: *W, c: *C) void {
    const pos = destination(w, .down, true) orelse return;
    w.multi.selectAll(w, c);
    focus(w, c, pos);
}

fn currentIndex(w: *W) ?usize {
    if (w.matches.items.len == 0) return null;
    const idx = w.matches.items[w.highlight];
    return if (w.groups.hidden(w, idx)) null else idx;
}

pub fn open(w: *W, c: *C) void {
    const idx = currentIndex(w) orelse return;
    w.listing.sidebar = false;
    c.focusId(0);
    w.select(idx);
}

fn copy(w: *W, c: *C) void {
    const count = w.multi.count();
    if (count == 0) {
        const f = w.functions()[currentIndex(w) orelse return];
        return c.clipboard.write(c.clipboard.ctx, c.print("0x{x}\t{s}", .{ f.address, w.book.name(f) }));
    }
    var out: std.Io.Writer.Allocating = .init(c.alloc());
    var n: usize = 0;
    for (w.matches.items) |idx| {
        if (!w.multi.contains(idx)) continue;
        const f = w.functions()[idx];
        if (n != 0) out.writer.writeByte('\n') catch @panic("OOM");
        out.writer.print("0x{x}\t{s}", .{ f.address, w.book.name(f) }) catch @panic("OOM");
        n += 1;
        if (n == count) break;
    }
    c.clipboard.write(c.clipboard.ctx, out.written());
}

fn moveKey(c: *C, active: bool, shift: bool) ?Key {
    inline for ([_]Key{ .up, .down, .home, .end, .page_up, .page_down }) |key| {
        if (active or key == .up or key == .down) {
            if (c.shortcut(.{ .key = @field(ui.Shortcut, @tagName(key)), .shift = shift }) or c.input.key == key) {
                c.input.key = null;
                c.changed = true;
                return key;
            }
        }
    }
    return null;
}

pub fn handle(w: *W, c: *C) bool {
    if (w.inventory == null or w.dialog != null or w.menu != null or w.show_notes) return false;
    const compact = @import("side_panel.zig").available(w, c) < 740;
    if (if (compact) !w.show_list else w.layouts.hidden) return false;
    const editing = c.focus != 0 and c.focus == w.query.last_id;
    const active = w.listing.functions.focused(c) or (compact and c.focus == 0);
    if (!active and !editing) {
        if (c.focus != 0 or w.current.kind == .strings or w.current.kind == .object or w.current.kind == .hex) return false;
    }
    if ((active or editing) and commands.pressed(c, w.keys.get(.back))) {
        if (active) _ = w.multi.escape();
        w.listing.sidebar = false;
        w.show_list = false;
        c.focusId(0);
        return true;
    }
    if (active) {
        if (commands.pressed(c, w.keys.get(.filter))) {
            w.query.focus();
            return true;
        }
        if (commands.pressed(c, w.keys.get(.copy))) {
            copy(w, c);
            return true;
        }
        if (commands.pressed(c, w.keys.get(.follow))) {
            open(w, c);
            return true;
        }
        const all = c.input.ctrl and !c.input.alt and !c.input.shift and std.ascii.eqlIgnoreCase(c.input.chars, "a");
        if (c.shortcut(.{ .key = 'a', .ctrl = true }) or all) {
            c.input.chars = "";
            selectAll(w, c);
            return true;
        }
    }
    if (c.input.ctrl or c.input.cmd or c.input.alt) return false;
    const shift = if (c.input.shortcut) |s| s.shift else c.input.shift;
    if (shift and !active) return false;
    const key = moveKey(c, active, shift) orelse return false;
    const pos = destination(w, key, editing) orelse return true;
    if (shift) {
        if (w.multi.count() == 0) w.multi.anchor = currentIndex(w);
        w.multi.extend(w, w.matches.items[pos], false);
    } else if (w.multi.count() == 0) w.multi.anchor = w.matches.items[pos];
    focus(w, c, pos);
    w.reveal = true;
    return true;
}
