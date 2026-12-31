const ui = @import("nanoui").ui;
const C = ui.Context;
const W = @import("workspace.zig").Workspace;
const v = @import("style.zig");
const inspector = @import("inspector.zig");
const menu = @import("context_menu.zig");
const review = @import("review.zig");
const tree = @import("function_tree.zig");
const nav = @import("function_nav.zig");

fn filter(w: *W, c: *C) void {
    const area = ui.div(c).row().wFull().px(10).pb(8).gap(6).itemsCenter();
    defer area.end();
    const query = ui.div(c).row().w(0).grow();
    const field = ui.textField(c, &w.query, .{ .placeholder = "筛选名称或地址", .width = .fill, .size = 13, .select_all_on_focus = true });
    query.end();
    const toggle = ui.div(c).size(28, 28).center().rounded(6).bg(if (tree.enabled(w)) v.selected else v.panel).hover(v.hover).control().tooltip(w.keys.tip(c, "切换函数树", .function_tree), .{});
    ui.icon(c, "folder", .{ .size = 16, .color = if (tree.enabled(w)) v.accent else v.muted });
    c.addA11y(toggle.index, .button, "函数树", "", tree.enabled(w), true);
    if (toggle.clicked()) {
        c.focusId(0);
        tree.toggle(w);
    }
    toggle.end();
    @import("colors.zig").control(w, c);
    if (field.changed) @import("functions.zig").refine(w);
    if (field.submitted) nav.open(w, c);
}

fn scrollTo(w: *W, c: *C, rect: ?ui.Rect) ?f32 {
    const s = &w.listing.functions;
    const viewport = rect orelse {
        if (w.reveal) c.frameIn(0);
        return null;
    };
    const h = viewport.h;
    const previous = s.height;
    s.height = h;
    if (!w.reveal and h >= previous) return null;
    const target = @as(f32, @floatFromInt(w.groups.rowOf(w.highlight))) * nav.row_height;
    const top = ui.scrollOffset(c, c.peekId(null), .y);
    const bottom = target + nav.row_height;
    const reveal = w.reveal or (target >= top and bottom <= top + previous);
    w.reveal = false;
    if (!reveal or (target >= top and bottom <= top + h)) return null;
    return @max(0, target - @max(0, h - nav.row_height) * 0.4);
}

pub fn sidebar(w: *W, c: *C, width: f32, compact: bool) void {
    ui.key(c, "sidebar");
    const side = ui.div(c).column().w(width).hFull().bg(v.panel).clip();
    defer side.end();
    inspector.heading(w, c, width, compact);
    if (w.show_notes) {
        w.listing.sidebar = false;
        return inspector.list(w, c);
    }
    filter(w, c);
    @import("functions.zig").controls(w, c);
    w.multi.controls(w, c);
    v.rule(c);
    if (w.matches.items.len == 0) {
        const box = ui.div(c).grow().wFull().center();
        defer box.end();
        v.text(c, "没有匹配的函数", 14, v.muted);
        return;
    }
    ui.key(c, "function-rows");
    const body = ui.div(c).column().wFull().grow().clip();
    defer body.end();
    const hit = c.interact(body.index, .{ .focusable = true });
    w.listing.functions.list_id = hit.id;
    if (!c.input.pressed) w.listing.sidebar = hit.id == c.focus;
    const cursor = hit.id == c.focus or (c.focus != 0 and w.query.last_id == c.focus);
    const count = w.groups.height;
    var rows = ui.list(c, .{ .count = count, .row_height = nav.row_height, .scroll_to = scrollTo(w, c, hit.rect) });
    defer rows.end();
    while (rows.next()) |row| {
        const j = w.groups.row(w, c, row) orelse {
            // 展开或折叠后，下一帧再用新的行号。
            if (count != w.groups.height) break;
            continue;
        };
        const idx = w.matches.items[j];
        const f = w.functions()[idx];
        const active = if (w.menu != null and w.menu.?.kind == .functions) idx == w.menu.?.index else if (cursor) j == w.highlight else idx == w.current.symbol;
        ui.keyInt(c, idx);
        const tag = w.colors.at(idx);
        const tooltip = @import("il2cpp_names.zig").tooltip(w, c, f.address, if (tag == 0) f.name else c.print("{s}  ·  {s}", .{ f.name, w.colors.label(tag) }));
        const chosen = w.multi.contains(idx);
        const slot = ui.div(c).row().wFull().h(nav.row_height).px(6).itemsCenter();
        defer slot.end();
        const line = ui.div(c).row().wFull().h(49).gap(8).itemsCenter().pr(9).rounded(5).bg(if (chosen or active) v.selected else v.panel).hover(if (active) v.selected else v.hover).control().tooltip(tooltip, .{});
        defer line.end();
        c.addA11y(line.index, .button, w.book.name(f), w.review.at(idx).label(), chosen or active, true);
        ui.div(c).size(3, 25).rounded(2).bg(if (active) v.accent else ui.Color.transparent).end();
        const col = ui.div(c).column().w(0).grow().clip().gap(4).pl(tree.indent(w, idx));
        const title = w.book.name(f);
        const alt = if (w.query.text().len != 0 and w.book.at(f.address).alias.len == 0) w.book.managed.matching(f.address, w.query.text()) else null;
        ui.text(c, alt orelse title, .{ .size = 13, .weight = if (active) .semibold else .medium, .mono = true, .color = if (tag != 0) @import("colors.zig").palette()[tag] else v.ink, .truncate = .ellipsis });
        const detail = ui.div(c).row().itemsCenter().gap(8);
        v.mono(c, c.print("0x{x:0>8}", .{f.address}), 12, v.faint);
        const shared = w.book.managed.at(f.address).len;
        if (shared > 1) v.text(c, c.print("共享 ×{d}", .{shared}), 11, v.mint);
        if (w.review.at(idx) != .unreviewed) review.indicator(c, w.review.at(idx));
        detail.end();
        col.end();
        if (w.order.key == .size) v.mono(c, c.print("{d} B", .{f.size}), 11, v.muted);
        if (w.book.at(f.address).marked) ui.icon(c, "star.fill", .{ .size = 13, .color = v.gold });
        if (chosen) ui.icon(c, "checkmark", .{ .size = 15, .color = v.accent });
        _ = menu.open(w, c, line, .functions, idx);
        if (line.clicked()) {
            c.focusId(0);
            if (w.multi.click(w, c, idx)) nav.focus(w, c, j) else w.select(idx);
            break;
        }
    }
}
