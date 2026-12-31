const std = @import("std");
const ui = @import("nanoui").ui;
const C = ui.Context;
const W = @import("workspace.zig").Workspace;
const History = @import("mcp_history.zig").History;
const Row = @import("mcp_changes.zig").Row;
const v = @import("style.zig");

pub const State = struct {
    id: u64 = 0,
    selected: ?usize = null,
    reveal: bool = false,
    copied: bool = false,
    copied_proposal: ?u64 = null,

    pub fn open(s: *State, w: *W, id: u64) void {
        s.* = .{ .id = id, .reveal = true };
        w.mcp.activity.expanded = true;
    }

    pub fn index(s: *State, history: *const History) ?usize {
        if (history.indexOf(s.id)) |i| return i;
        s.* = .{};
        return null;
    }
};

fn jump(w: *W, c: *C, row: Row) void {
    c.focusId(0);
    c.changed = true;
    w.mcp.activity.marker = null;
    const addr = row.address orelse return w.openDialog(.types);
    if (row.data) {
        if (!@import("globals.zig").locate(w, addr, "")) @import("globals.zig").bytes(w, addr);
        return;
    }
    if (row.kind == .comment or row.kind == .alias) {
        const note = w.book.at(addr);
        if (note.owner != 0) w.seekNote(note) else w.openAt(addr, .assembly);
        return;
    }
    w.openAt(addr, .pseudocode);
    const page = w.cached(.pseudocode) orelse return;
    if (row.variable.len == 0) return;
    // 后续修改可能令变量消失或重名，此时仅跳到函数。
    var found: ?@import("source.zig").Local = null;
    for (page.index.locals, 0..) |local, i| {
        const token = page.index.tokens[local.token];
        if (!std.mem.eql(u8, token.text, row.variable)) continue;
        if (found != null or page.index.localId(token) != i) return;
        found = local;
    }
    if (found) |local| @import("variables.zig").State.jumpToken(w, c, page, local.line, local.token);
}

pub fn copy(c: *C, rows: []const Row) bool {
    var buf = std.Io.Writer.Allocating.init(c.alloc());
    for (rows, 0..) |row, i| {
        if (i != 0) buf.writer.writeByte('\n') catch return false;
        buf.writer.writeAll(row.title()) catch return false;
        if (row.address) |addr| buf.writer.print(" 0x{x}", .{addr}) catch return false;
        if (row.variable.len > 0) buf.writer.print(" {s}", .{row.variable}) catch return false;
        buf.writer.print("\n- {s}\n+ {s}\n", .{ row.before, row.after }) catch return false;
    }
    c.clipboard.write(c.clipboard.ctx, buf.written());
    return true;
}

fn cell(c: *C, value: []const u8, added: bool) void {
    const color = if (added) v.mint else v.red;
    const box = ui.div(c).row().w(0).grow().itemsCenter().px(8).gap(7).h(26).rounded(5).bg(color.alpha(0.07)).clip();
    defer box.end();
    v.mono(c, if (added) "+" else "−", 13, color);
    const text = if (value.len == 0) "（空）" else value;
    const shown = if (std.mem.findScalar(u8, text, '\n') != null) std.mem.replaceOwned(u8, c.alloc(), text, "\n", " ↵ ") catch text else text;
    ui.text(c, shown, .{ .size = 12, .mono = true, .color = if (value.len == 0) v.faint else v.ink, .truncate = .ellipsis });
}

fn change(w: *W, c: *C, item: Row, i: usize, small: bool, height: f32) void {
    const s = &w.mcp.review;
    const enabled = w.dialog == null and w.menu == null and !w.busy() and !w.mcp.editing() and w.database == null;
    ui.keyInt(c, i);
    const row = ui.div(c).column().wFull().h(height).px(9).py(4).gap(3).rounded(6).bg(if (s.selected == i) v.purple.alpha(0.12) else v.bg.alpha(0)).clip();
    defer row.end();
    if (enabled) _ = row.hover(v.hover).control();
    const line = ui.div(c).row().wFull().itemsCenter().gap(8);
    const title = ui.div(c).row().itemsCenter().gap(7).h(if (small) 19 else 26).clip();
    if (!small) _ = title.w(182);
    v.text(c, item.title(), 12, v.muted);
    if (item.address) |addr| v.mono(c, c.print("0x{x}", .{addr}), 12, if (enabled) v.purple else v.faint);
    if (item.kind == .variable_type) v.text(c, item.variable, 12, v.blue);
    title.end();
    if (small) {
        v.space(c);
        ui.icon(c, "chevron.right", .{ .size = 11, .color = v.faint });
        line.end();
    }
    inline for (.{ false, true }) |added| {
        const band = if (small) ui.div(c).row().wFull() else null;
        cell(c, if (added) item.after else item.before, added);
        if (band) |b| b.end();
    }
    if (!small) {
        ui.icon(c, "chevron.right", .{ .size = 12, .color = v.faint });
        line.end();
    }
    if (enabled and row.clicked()) {
        s.selected = i;
        jump(w, c, item);
    }
}

pub fn view(w: *W, c: *C, index: usize, small: bool) void {
    const s = &w.mcp.review;
    const history = &w.mcp.history;
    const batch = history.batch(index);
    ui.keyInt(c, batch.id);
    const header = ui.div(c).row().wFull().h(36).itemsCenter().px(10).gap(6).clip();
    if (v.tool(c, "chevron.left", "上一批", index + 1 < history.len)) s.open(w, history.batch(index + 1).id);
    v.text(c, c.print("第 {d} 批 · {d} 项", .{ batch.id, batch.rows.len }), 13, v.ink);
    if (v.tool(c, "chevron.right", "下一批", index > 0)) s.open(w, history.batch(index - 1).id);
    if (!small) v.text(c, if (index == 0) "最新修改" else "历史修改", 12, v.muted);
    v.space(c);
    if (index != 0 and v.button(c, "", "最新", "", false)) s.open(w, history.batch(0).id);
    if (v.button(c, "", if (s.copied) "已复制" else "复制差异", "", false)) {
        s.copied = copy(c, batch.rows);
        c.changed = true;
    }
    header.end();
    if (s.id != batch.id) {
        c.changed = true;
        return;
    }
    const h: f32 = if (small) 86 else 36;
    const count = @min(batch.rows.len, @as(usize, if (small) (if (c.size.h < 600) 1 else 2) else if (c.size.h < 600) 3 else 5));
    const body = ui.div(c).column().wFull().h(h * @as(f32, @floatFromInt(count))).px(7).bg(v.bg).clip();
    defer body.end();
    var list = ui.list(c, .{ .count = batch.rows.len, .row_height = h, .scroll_to = if (s.reveal) 0 else null });
    defer list.end();
    s.reveal = false;
    while (list.next()) |i| change(w, c, batch.rows[i], i, small, h);
}
