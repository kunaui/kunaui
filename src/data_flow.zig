const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const C = ui.Context;
const scan = @import("data_flow_scan.zig");
const pseudo = @import("pseudocode.zig");
const source = @import("source.zig");
const v = @import("style.zig");

pub const State = struct {
    root: ?scan.Point = null,
    upstream: scan.Trace = .{},
    downstream: scan.Trace = .{},
    reverse: bool = false,
    cursor: usize = 0,
    reveal: bool = true,
    failed: bool = false,

    pub fn deinit(self: *State, a: std.mem.Allocator) void {
        self.upstream.deinit(a);
        self.downstream.deinit(a);
        self.* = .{};
    }

    fn select(self: *State, c: *C, i: usize) void {
        self.cursor = i;
        self.reveal = true;
        c.changed = true;
    }
};

pub fn available(w: *const W) bool {
    return w.inventory != null and w.database == null and !w.busy() and scan.selected(w) != null;
}

pub fn open(w: *W) void {
    const s = &w.data_flow;
    s.deinit(w.engine.gpa);
    const root = scan.selected(w) orelse return;
    s.root = root;
    scan.build(w, root, &s.upstream, &s.downstream) catch {
        s.deinit(w.engine.gpa);
        s.failed = true;
        return;
    };
    s.reverse = s.downstream.rows.items.len == 0 and s.upstream.rows.items.len > 0;
}

fn label(w: *const W, c: *C, point: scan.Point) []const u8 {
    const page = point.page(w).?;
    const token = page.index.tokens[point.token];
    const alias = w.book.at(point.address).alias;
    const name = if (alias.len != 0) alias else blk: {
        const h = source.Header.from(page) orelse break :blk c.print("sub_{x}", .{point.address});
        const tail = h.line[h.position..];
        const end = std.mem.findScalar(u8, tail, '(') orelse break :blk c.print("sub_{x}", .{point.address});
        break :blk std.mem.trimEnd(u8, tail[0..end], " \t");
    };
    return c.print("{s} · {s}", .{ name, token.text });
}

fn jump(w: *W, c: *C, point: scan.Point) void {
    const p = point.page(w) orelse return;
    const symbol = for (w.functions(), 0..) |f, i| {
        if (f.address == point.address) break i;
    } else null;
    const focus = pseudo.mapping(p, point.line, p.index.tokens[point.token].address);
    w.dismiss(c);
    w.navigate(.{ .address = point.address, .symbol = symbol, .kind = .pseudocode, .focus = focus });
    if (w.panels.split(w.current)) w.panels.tree.focus(1);
    pseudo.jumpToken(w, p, point.line, point.token);
}

fn controls(w: *W, c: *C, s: *State) bool {
    const bar = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer bar.end();
    const tabs = ui.div(c).row().w(0).grow().maxW(290).gap(3).p(3).rounded(7).bg(v.elevated);
    const up = v.segment(c, c.print("上游 {d}", .{s.upstream.rows.items.len}), s.reverse);
    const down = v.segment(c, c.print("下游 {d}", .{s.downstream.rows.items.len}), !s.reverse);
    tabs.end();
    if (up or down) {
        s.reverse = up;
        s.select(c, 0);
    }
    if (c.size.w >= 600) {
        v.space(c);
        v.text(c, "↑ ↓ 选择    Enter 跳转", 12, v.faint);
    }
    if (v.button(c, "", "刷新追踪", "", false)) {
        const reverse = s.reverse;
        open(w);
        s.reverse = reverse;
        c.changed = true;
        return true;
    }
    return false;
}

fn current(w: *const W, edge: scan.Edge) bool {
    return edge.from.page(w) != null and edge.to.page(w) != null;
}

fn list(w: *W, c: *C, s: *State, rows: []const scan.Row) void {
    const pitch = 56;
    const box = ui.div(c).column().wFull().h(pitch).grow().clip().rounded(8).bg(v.bg);
    defer box.end();
    var scroll_to: ?f32 = null;
    if (s.reveal) {
        if (box.interaction().rect) |r| {
            scroll_to = @max(0, @as(f32, @floatFromInt(s.cursor)) * pitch - @max(0, r.h - pitch) * 0.4);
            s.reveal = false;
        } else c.frameIn(0);
    }
    var visible = ui.list(c, .{ .count = rows.len, .row_height = pitch, .scroll_to = scroll_to });
    defer visible.end();
    while (visible.next()) |i| {
        const row = rows[i];
        const edge = row.edge;
        const ok = current(w, edge);
        const title = if (ok) c.print("{s} → {s}", .{ label(w, c, edge.from), label(w, c, edge.to) }) else "伪代码已变化，请刷新追踪。";
        const how = if (edge.argument) |pos| c.print("第 {d} 参", .{pos + 1}) else "返回值";
        const detail = c.print("{s} · 调用点 0x{x}", .{ how, edge.site });
        const tip = c.print("{s}\n{s}", .{ title, detail });
        ui.keyInt(c, i);
        const line = ui.div(c).row().wFull().h(pitch).px(10).itemsCenter().gap(10).bg(if (i == s.cursor) v.selected else v.bg).hover(v.hover).control().tooltip(tip, .{});
        defer line.end();
        v.text(c, c.print("{d} 跳", .{row.depth}), 12, if (s.reverse) v.purple else v.mint);
        const content = ui.div(c).column().grow().w(0).clip().gap(4);
        v.mono(c, title, 14, v.ink);
        v.mono(c, detail, 12, v.muted);
        content.end();
        if (c.size.w >= 650) v.mono(c, c.print("0x{x} → 0x{x}", .{ edge.from.address, edge.to.address }), 12, v.blue);
        c.addA11y(line.index, .button, tip, if (i == s.cursor) "已选择" else "", false, true);
        if (line.clicked()) {
            s.cursor = i;
            c.changed = true;
        }
    }
}

fn evidence(w: *W, c: *C, point: scan.Point, caption: []const u8) bool {
    const page = point.page(w).?;
    const code = std.mem.trim(u8, pseudo.lineText(w, c, page, point.line, null), " \t");
    const name = label(w, c, point);
    const tip = c.print("{s} · {s} · 0x{x} · L{d}\n{s}", .{ caption, name, point.address, point.line + 1, code });
    ui.key(c, caption);
    const line = ui.div(c).row().wFull().h(34).gap(8).px(8).itemsCenter().rounded(6).bg(v.elevated).hover(v.hover).control().tooltip(tip, .{});
    defer line.end();
    v.text(c, caption, 12, v.mint);
    v.mono(c, c.print("L{d}", .{point.line + 1}), 12, v.blue);
    const text = ui.div(c).row().w(0).grow().clip();
    v.mono(c, code, 13, v.ink);
    text.end();
    ui.icon(c, "chevron.right", .{ .size = 12, .color = v.muted });
    c.addA11y(line.index, .button, tip, "跳转到伪代码", false, true);
    return line.clicked();
}

pub fn view(w: *W, c: *C) void {
    const s = &w.data_flow;
    if (s.failed) return v.text(c, "内存不足，无法追踪数据流。", 13, v.red);
    const root = s.root orelse return v.text(c, "请在伪代码中选中参数或局部变量。", 13, v.muted);
    if (root.page(w) == null) return v.text(c, "起点已变化，请重新选择变量。", 13, v.gold);
    const head = ui.div(c).row().wFull().itemsCenter().gap(8).clip();
    v.text(c, "起点", 13, v.muted);
    v.mono(c, label(w, c, root), 14, v.gold);
    v.mono(c, c.print("0x{x}", .{root.address}), 12, v.muted);
    head.end();
    ui.text(c, std.fmt.comptimePrint("仅追踪缓存中的直接调用，最多 {d} 跳。按变量关联，跳过复杂表达式和歧义，不区分同一变量的多次赋值。", .{scan.max_depth}), .{ .size = 12, .color = v.muted, .wrap = true });
    if (controls(w, c, s)) return;
    const trace = if (s.reverse) &s.upstream else &s.downstream;
    if (trace.limited) v.text(c, "已达追踪上限，仅显示部分结果。", 12, v.gold);
    const rows = trace.rows.items;
    if (rows.len == 0) {
        const empty = ui.div(c).column().grow().wFull().rounded(8).bg(v.bg).center().gap(8).px(10);
        defer empty.end();
        v.text(c, if (s.reverse) "没有可确认的上游来源" else "没有可确认的下游去向", 14, v.ink);
        ui.text(c, if (w.offline) "离线项目仅包含已保存的伪代码。" else "可先打开相关函数的伪代码，再回到这里追踪。", .{ .size = 13, .color = v.muted, .wrap = true });
        return;
    }
    const up = c.shortcut(.{ .key = ui.Shortcut.up }) or c.input.key == .up;
    const down = c.shortcut(.{ .key = ui.Shortcut.down }) or c.input.key == .down;
    if (up or down) {
        c.input.key = null;
        s.select(c, if (up) s.cursor -| 1 else @min(s.cursor + 1, rows.len - 1));
    }
    list(w, c, s, rows);
    const row = rows[s.cursor];
    var next: ?usize = s.cursor;
    while (next) |i| {
        if (!current(w, rows[i].edge)) return v.text(c, "伪代码已变化，请刷新追踪。", 13, v.gold);
        next = rows[i].parent;
    }
    const edge = row.edge;
    if (evidence(w, c, edge.from, "来源")) return jump(w, c, edge.from);
    if (evidence(w, c, edge.to, "去向")) return jump(w, c, edge.to);
    const footer = ui.div(c).row().wFull().itemsCenter().gap(6);
    defer footer.end();
    v.text(c, c.print("{d}/{d}", .{ s.cursor + 1, rows.len }), 12, v.muted);
    v.space(c);
    if (row.parent) |i| {
        if (v.button(c, "", "上一跳", "", false)) s.select(c, i);
    }
    if (v.button(c, "", if (s.reverse) "跳到来源" else "跳到去向", "", true) or c.shortcut(.{ .key = ui.Shortcut.enter }) or c.input.key == .enter) {
        c.input.key = null;
        jump(w, c, edge.next(s.reverse));
    }
}
