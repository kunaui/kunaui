const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const C = ui.Context;
const v = @import("style.zig");

const min_width = 270;
const min_height = 132;
const center_width = 900;
const side_threshold = center_width + min_width;
const divider_size = 6;

const Edge = enum {
    left,
    right,
    top,
    bottom,

    fn side(e: Edge) bool {
        return e == .left or e == .right;
    }

    fn leading(e: Edge) bool {
        return e == .left or e == .top;
    }

    fn opposite(e: Edge) Edge {
        return switch (e) {
            .left => .right,
            .right => .left,
            .top => .bottom,
            .bottom => .top,
        };
    }

    fn chevron(e: Edge) []const u8 {
        return switch (e) {
            .left => "chevron.left",
            .right => "chevron.right",
            .top => "chevron.up",
            .bottom => "chevron.down",
        };
    }

    fn label(e: Edge) []const u8 {
        return switch (e) {
            .left => "左侧",
            .right => "右侧",
            .top => "顶部",
            .bottom => "底部",
        };
    }
};

pub const Dock = struct {
    visible: bool = false,
    // 旧库用 bottom 记录横向面板。缺少 leading 时仍停靠在右侧或底部。
    bottom: bool = false,
    leading: bool = false,
    width: f32 = 300,
    height: f32 = 200,

    pub fn valid(d: Dock) bool {
        return d.width >= min_width and d.width <= 620 and d.height >= min_height and d.height <= 540;
    }

    fn edge(d: Dock) Edge {
        if (d.bottom) return if (d.leading) .top else .bottom;
        return if (d.leading) .left else .right;
    }

    pub fn label(d: Dock) []const u8 {
        return d.edge().label();
    }
};

const Move = struct { vars: bool, start: ui.Point, dragged: bool = false };
const Resize = struct { vars: bool, edge: Edge, mouse: f32, size: f32, value: ?f32 = null };
const Drop = struct { vars: bool, edge: Edge };

pub const Handles = struct {
    resize: ?Resize = null,
    moving: ?Move = null,

    pub fn cancelMove(h: *Handles, c: *C) bool {
        if (h.moving == null and h.resize == null) return false;
        if (!c.shortcut(.{ .key = ui.Shortcut.escape }) and c.input.key != .escape) return false;
        h.* = .{};
        c.input.key = null;
        c.changed = true;
        return true;
    }
};

const Pane = struct {
    vars: bool,
    edge: Edge,
    size: f32,
    max: f32,
    shared: bool = false,
};

// 预览和绘制共用同一套尺寸。临时折叠和窗口缩放不改动已保存的位置。
const Layout = struct {
    panes: [4]?Pane = @splat(null),

    fn init(w: *const W, width: f32, height: f32, drop: ?Drop) Layout {
        const l = &w.layouts;
        const front = if (drop) |dest| dest.vars else l.variables_front;
        var result: Layout = .{};
        for ([_]bool{ front, !front }) |vars| {
            const d = if (vars) l.variables else l.xrefs;
            if (!d.visible) continue;
            var edge = if (drop != null and vars == front) drop.?.edge else d.edge();
            if (edge.side() and width < side_threshold) edge = .bottom;
            if (result.get(edge.opposite()) != null) {
                if (edge.side()) {
                    if (width < center_width + 2 * min_width) edge = .bottom;
                } else if (height < 300 + 2 * min_height) edge = edge.opposite();
            }
            const slot = &result.panes[@backingInt(edge)];
            if (slot.*) |*active| {
                active.shared = true;
                continue;
            }
            var requested = if (edge.side()) d.width else d.height;
            if (l.aux.resize) |drag| {
                if (drag.edge == edge and drag.vars == vars) requested = drag.value orelse requested;
            }
            const max = if (edge.side()) @min(620, width - center_width) else @min(height * 0.55, std.math.clamp(height * 0.42, min_height, 540));
            slot.* = .{ .vars = vars, .edge = edge, .size = @min(requested, max), .max = max };
        }
        result.fit(.left, width - center_width);
        result.fit(.top, height - 300);
        return result;
    }

    fn fit(l: *Layout, edge: Edge, budget: f32) void {
        const first = if (l.panes[@backingInt(edge)]) |*p| p else return;
        const last = if (l.panes[@backingInt(edge.opposite())]) |*p| p else return;
        first.size = @min(first.size, budget - @min(last.size, budget / 2));
        last.size = @min(last.size, budget - first.size);
        first.max = @min(first.max, budget - last.size);
        last.max = @min(last.max, budget - first.size);
    }

    fn get(l: *const Layout, edge: Edge) ?Pane {
        return l.panes[@backingInt(edge)];
    }

    fn size(l: *const Layout, edge: Edge) f32 {
        return if (l.get(edge)) |p| p.size else 0;
    }

    fn centerWidth(l: *const Layout, width: f32) f32 {
        return width - l.size(.left) - l.size(.right);
    }

    fn zone(l: *const Layout, area: ui.Rect, edge: Edge) ui.Rect {
        const extent = l.size(edge);
        if (edge.side()) return .{ .x = area.x + if (edge.leading()) 0 else area.w - extent, .y = area.y, .w = extent, .h = area.h };
        return .{ .x = area.x + l.size(.left), .y = area.y + if (edge.leading()) 0 else area.h - extent, .w = l.centerWidth(area.w), .h = extent };
    }
};

pub fn available(w: *const W, c: *C) f32 {
    const width = w.chat.codeWidth(c.size.w);
    if (!w.layouts.variables.visible and !w.layouts.xrefs.visible) return width;
    const layout = Layout.init(w, width, c.size.h, null);
    return layout.centerWidth(width);
}

fn dock(w: *W, c: *C, drop: Drop) void {
    const l = &w.layouts;
    const d = if (drop.vars) &l.variables else &l.xrefs;
    if (d.edge() == drop.edge and l.variables_front == drop.vars) return;
    c.focusId(0);
    l.variables_front = drop.vars;
    d.leading = drop.edge.leading();
    d.bottom = !drop.edge.side();
    w.saved = false;
    c.changed = true;
}

fn target(area: ui.Rect, mouse: ui.Point) ?Edge {
    if (!area.contains(mouse)) return null;
    const x = (mouse.x - area.x) / area.w;
    const y = (mouse.y - area.y) / area.h;
    const dx = @min(x, 1 - x);
    const dy = @min(y, 1 - y);
    if (area.w >= side_threshold and dx <= 0.28 and dx < dy) return if (x < 0.5) .left else .right;
    if (dy <= 0.28) return if (y < 0.5) .top else .bottom;
    return null;
}

fn preview(w: *W, c: *C, area: ui.Rect) void {
    const move = if (w.layouts.aux.moving) |*m| m else return;
    const mouse = c.input.mouse;
    if (@abs(mouse.x - move.start.x) > 6 or @abs(mouse.y - move.start.y) > 6) move.dragged = true;
    if (!move.dragged) return;
    const over = target(area, mouse);
    c.cursor = if (over != null) .closed_hand else .not_allowed;
    if (over) |edge| {
        const drop: Drop = .{ .vars = move.vars, .edge = edge };
        if (c.input.released) return dock(w, c, drop);
        const layout = Layout.init(w, area.w, area.h, drop);
        const r = layout.zone(area, edge);
        ui.div(c).fixed().offset(r.x, r.y).size(r.w, r.h).layer(8).border(v.mint).bg(v.mint.alpha(0.13)).end();
    }
    if (!c.input.down) return;
    for ([_]Edge{ .left, .right, .top, .bottom }) |edge| {
        if (edge.side() and area.w < side_threshold) continue;
        const x = area.x + (if (edge.side()) (if (edge.leading()) 80 else area.w - 80) else area.w / 2);
        const y = area.y + (if (!edge.side()) (if (edge.leading()) 36 else area.h - 36) else area.h / 2);
        const tint = if (over == edge) v.mint else v.muted;
        const hint = ui.div(c).fixed().offset(x - 60, y - 16).size(120, 32).layer(8).rounded(8).bg(v.elevated).border(tint).center();
        defer hint.end();
        v.text(c, c.print("{s}停靠{s}", .{ if (over == edge) "松开" else "", edge.label() }), 13, tint);
    }
}

fn divider(w: *W, c: *C, p: Pane) void {
    const side = p.edge.side();
    const bar = (if (side) ui.div(c).w(divider_size).hFull() else ui.div(c).wFull().h(divider_size)).center().bg(v.panel).hover(v.selected).control().tooltip("拖动调整面板大小 · 双击复位", .{});
    defer bar.end();
    const hit = bar.interaction();
    const h = &w.layouts.aux;
    const mouse = if (side) c.input.mouse.x else c.input.mouse.y;
    if (hit.pressed and c.input.pressed) h.resize = .{ .vars = p.vars, .edge = p.edge, .mouse = mouse, .size = p.size };
    const active = h.resize != null and h.resize.?.vars == p.vars and h.resize.?.edge == p.edge;
    const hot = hit.hovered or active;
    if (hot) c.cursor = if (side) .resize_left_right else .resize_up_down;
    const thickness: f32 = if (hot) 3 else 1;
    (if (side) ui.div(c).w(thickness).hFull() else ui.div(c).wFull().h(thickness)).bg(if (hot) v.mint else v.border).end();
    if (!active) return;
    const drag = &h.resize.?;
    const delta = if (p.edge.leading()) mouse - drag.mouse else drag.mouse - mouse;
    const min: f32 = if (side) min_width else min_height;
    if (hit.double_clicked) {
        drag.value = if (side) 300 else 200;
    } else if (p.max >= min and (@abs(delta) > 0.5 or drag.value != null)) {
        drag.value = std.math.clamp(drag.size + delta, min, p.max);
    }
    const value = drag.value orelse return;
    if (p.size != value) c.changed = true;
    if (!c.input.released or (value == drag.size and !hit.double_clicked)) return;
    const d = if (p.vars) &w.layouts.variables else &w.layouts.xrefs;
    const saved = if (side) &d.width else &d.height;
    if (saved.* == value) return;
    saved.* = value;
    w.saved = false;
}

fn header(w: *W, c: *C, p: Pane, count: ?usize) void {
    const l = &w.layouts;
    const bar = ui.div(c).row().h(37).px(9).gap(4).wFull().itemsCenter().bg(v.elevated);
    defer bar.end();
    const handle = ui.div(c).row().w(0).grow().hFull().gap(7).itemsCenter().rounded(5).clip().hover(v.hover).control();
    if (l.aux.moving == null) _ = handle.tooltip("拖动到工作区边缘停靠 · 双击换边", .{});
    const title = if (p.vars) "函数变量" else "引用来源";
    const opposite = p.edge.opposite();
    c.addA11y(handle.index, .button, c.print("{s}移到{s}", .{ title, opposite.label() }), "", false, true);
    ui.icon(c, if (p.vars) "list.bullet" else "arrow.triangle.branch", .{ .size = 15, .color = v.mint });
    v.text(c, title, 13, v.ink);
    if (count) |n| v.mono(c, c.print("{d}", .{n}), 12, v.mint);
    const hit = handle.interaction();
    if (hit.hovered) c.cursor = .open_hand;
    if (hit.pressed and c.input.pressed) l.aux.moving = .{ .vars = p.vars, .start = c.input.mouse };
    if ((hit.double_clicked and l.aux.moving != null and !l.aux.moving.?.dragged) or (hit.clicked and !c.input.released)) {
        l.aux.moving = null;
        dock(w, c, .{ .vars = p.vars, .edge = opposite });
    }
    handle.end();
    if (p.shared) {
        const tab = ui.div(c).row().h(25).px(7).itemsCenter().bg(v.panel).rounded(5).hover(v.hover).control();
        v.text(c, if (p.vars) "引用" else "变量", 12, v.blue);
        if (tab.clicked()) {
            c.focusId(0);
            l.variables_front = !p.vars;
            w.saved = false;
            c.changed = true;
        }
        tab.end();
    }
    if (!p.vars) w.xrefs.lock(w, c, p.shared);
    if (c.size.w >= side_threshold) {
        const dest: Edge = switch (p.edge) {
            .left => .top,
            .right => .bottom,
            .top => .left,
            .bottom => .right,
        };
        if (v.tool(c, dest.chevron(), c.print("停靠到{s}", .{dest.label()}), true)) dock(w, c, .{ .vars = p.vars, .edge = dest });
    }
    const tip = if (p.vars) w.keys.tip(c, "关闭变量面板", .variables) else w.keys.tip(c, "关闭引用面板", .xref_dock);
    if (v.tool(c, "xmark", tip, true)) {
        c.focusId(0);
        if (p.vars) w.variables.toggle(w) else w.xrefs.toggle(w);
    }
}

fn pane(w: *W, c: *C, layout: *const Layout, edge: Edge) void {
    const p = layout.get(edge) orelse return;
    const side = edge.side();
    if (!edge.leading()) divider(w, c, p);
    ui.key(c, if (p.vars) "variables" else "xrefs");
    const size = @max(0, p.size - divider_size);
    const body = (if (side) ui.div(c).w(size).hFull() else ui.div(c).wFull().h(size)).column().bg(v.panel).clip();
    if (p.vars) {
        const page = w.variables.page(w);
        header(w, c, p, if (page) |snap| snap.index.locals.len else null);
        w.variables.view(w, c, page);
    } else {
        const page = w.xrefs.sync(w, c);
        header(w, c, p, if (page) |snap| snap.references.len else null);
        w.xrefs.results(w, c, page, if (side) size else layout.centerWidth(w.chat.codeWidth(c.size.w)));
    }
    body.end();
    if (edge.leading()) divider(w, c, p);
}

pub fn view(w: *W, c: *C) void {
    const l = &w.layouts;
    const blocked = c.input.pointer_cancelled or !c.input.window_active or w.dialog != null or w.menu != null or w.database != null;
    if (blocked) l.aux = .{};
    defer if (!c.input.down or blocked) {
        l.aux = .{};
    };
    const had_variables = w.panels.variables_shown;
    w.panels.variables_shown = false;
    if (!l.variables.visible and !l.xrefs.visible) return @import("analysis.zig").view(w, c);
    ui.key(c, "auxiliary-docks");
    const wrap = ui.div(c).row().wFull().grow().clip();
    defer wrap.end();
    const area = wrap.interaction().rect;
    const width = w.chat.codeWidth(c.size.w);
    const layout = Layout.init(w, width, if (area) |r| r.h else @max(0, c.size.h - 140), null);
    for (layout.panes) |slot| {
        const p = slot orelse continue;
        if (!p.vars) continue;
        w.panels.variables_shown = true;
        if (!had_variables and !w.offline and @import("variables.zig").eligible(w) and w.cached(.pseudocode) == null) w.load();
        break;
    }
    pane(w, c, &layout, .left);
    ui.key(c, "auxiliary-center");
    const center = ui.div(c).column().w(layout.centerWidth(width)).hFull().clip();
    pane(w, c, &layout, .top);
    @import("analysis.zig").view(w, c);
    pane(w, c, &layout, .bottom);
    center.end();
    pane(w, c, &layout, .right);
    if (!blocked) if (area) |r| preview(w, c, r);
}
