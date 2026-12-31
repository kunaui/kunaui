const std = @import("std");
const ui = @import("nanoui").ui;
const panels = @import("panels.zig");
const W = @import("workspace.zig").Workspace;
const v = @import("style.zig");
const Allocator = std.mem.Allocator;
const limit = 16;
const Dock = @import("output.zig").Dock;
const side_panel = @import("side_panel.zig");
const Auxiliary = side_panel.Dock;
const default_adrl = true;

const Record = struct { name: []const u8, layout: panels.Saved, sidebar: f32, sidebar_right: bool = false, hidden: bool = false, notes: bool, output: Dock = .{}, xrefs: Auxiliary = .{}, variables: Auxiliary = .{}, variables_front: bool = false };
pub const Saved = struct { entries: []const Record = &.{}, sidebar: f32 = 0, sidebar_right: bool = false, hidden: bool = false, adrl: bool = default_adrl, notes: bool = false, output: Dock = .{}, xrefs: Auxiliary = .{}, variables: Auxiliary = .{}, variables_front: bool = false };
const Preset = struct { name: []const u8, tree: ui.dock.Tree, enabled: bool, linked: bool, sidebar: f32, sidebar_right: bool, hidden: bool, notes: bool, output: Dock, xrefs: Auxiliary, variables: Auxiliary, variables_front: bool };
const Move = struct { start: ui.Point, dragged: bool = false };
const Confirm = struct { index: usize, remove: bool };

fn validWidth(px: f32) bool {
    return px == 0 or (px >= 254 and px <= 480);
}

fn valid(name: []const u8) bool {
    return name.len > 0 and name.len <= 96 and std.mem.findAny(u8, name, "\x00\r\n\t") == null;
}

pub const State = struct {
    entries: std.ArrayList(Preset) = .empty,
    sidebar: f32 = 0,
    sidebar_right: bool = false,
    hidden: bool = false,
    adrl: bool = default_adrl,
    moving: ?Move = null,
    output: Dock = .{},
    xrefs: Auxiliary = .{},
    variables: Auxiliary = .{},
    variables_front: bool = false,
    aux: side_panel.Handles = .{},
    drag: ?f32 = null,
    confirm: ?Confirm = null,

    pub fn deinit(self: *State, a: Allocator) void {
        for (self.entries.items) |item| a.free(item.name);
        self.entries.deinit(a);
    }

    pub fn save(self: *const State, a: Allocator, notes: bool) !Saved {
        const out = try a.alloc(Record, self.entries.items.len);
        for (self.entries.items, out) |*item, *r| {
            const p: panels.Panels = .{ .tree = item.tree, .enabled = item.enabled, .linked = item.linked };
            r.* = .{ .name = try a.dupe(u8, item.name), .layout = try p.save(a), .sidebar = item.sidebar, .sidebar_right = item.sidebar_right, .hidden = item.hidden, .notes = item.notes, .output = item.output, .xrefs = item.xrefs, .variables = item.variables, .variables_front = item.variables_front };
        }
        return .{ .entries = out, .sidebar = self.sidebar, .sidebar_right = self.sidebar_right, .hidden = self.hidden, .adrl = self.adrl, .notes = notes, .output = self.output, .xrefs = self.xrefs, .variables = self.variables, .variables_front = self.variables_front };
    }

    pub fn restore(self: *State, a: Allocator, saved: Saved) !void {
        if (saved.entries.len > limit or !validWidth(saved.sidebar) or !saved.output.valid() or !saved.xrefs.valid() or !saved.variables.valid()) return error.InvalidDatabase;
        self.aux = .{};
        self.xrefs = saved.xrefs;
        self.variables = saved.variables;
        self.variables_front = saved.variables_front;
        self.output = saved.output;
        self.sidebar = saved.sidebar;
        self.sidebar_right = saved.sidebar_right;
        self.hidden = saved.hidden;
        self.adrl = saved.adrl;
        try self.entries.ensureTotalCapacity(a, saved.entries.len);
        for (saved.entries) |r| {
            if (!valid(r.name) or self.lookup(r.name) != null or !validWidth(r.sidebar) or !r.output.valid() or !r.xrefs.valid() or !r.variables.valid()) return error.InvalidDatabase;
            const p = try r.layout.restore();
            self.entries.appendAssumeCapacity(.{ .name = try a.dupe(u8, r.name), .tree = p.tree, .enabled = p.enabled, .linked = p.linked, .sidebar = r.sidebar, .sidebar_right = r.sidebar_right, .hidden = r.hidden, .notes = r.notes, .output = r.output, .xrefs = r.xrefs, .variables = r.variables, .variables_front = r.variables_front });
        }
    }

    fn lookup(self: *const State, name: []const u8) ?usize {
        for (self.entries.items, 0..) |item, i| if (std.mem.eql(u8, item.name, name)) return i;
        return null;
    }

    pub fn width(self: *const State, window: f32) f32 {
        if (self.sidebar == 0) return std.math.clamp(window * 0.245, 254, 320);
        const reserve: f32 = if (window >= 900) 622 else 480;
        return @min(self.sidebar, @max(254, window - reserve));
    }

    pub fn toggle(self: *State, w: *W, c: *ui.Context) void {
        c.focusId(0);
        self.drag = null;
        self.moving = null;
        if (side_panel.available(w, c) < 740) {
            w.show_list = !w.show_list;
        } else {
            self.hidden = !self.hidden;
            w.saved = false;
        }
        w.reveal = true;
        c.changed = true;
    }

    fn blocked(w: *const W, c: *ui.Context) bool {
        return c.input.pointer_cancelled or !c.input.window_active or w.dialog != null or w.menu != null or w.database != null;
    }

    pub fn cancelMove(self: *State, c: *ui.Context) bool {
        if (self.moving == null) return false;
        if (!c.shortcut(.{ .key = ui.Shortcut.escape }) and c.input.key != .escape) return false;
        self.moving = null;
        c.input.key = null;
        c.changed = true;
        return true;
    }

    fn dock(self: *State, w: *W, c: *ui.Context, right: bool) void {
        if (self.sidebar_right == right) return;
        self.sidebar_right = right;
        w.saved = false;
        c.changed = true;
    }

    pub fn grip(self: *State, w: *W, c: *ui.Context) void {
        const handle = ui.div(c).size(26, 30).center().rounded(6).hover(v.hover).control();
        defer handle.end();
        const hit = handle.interaction();
        if (self.moving == null) _ = handle.tooltip("拖动侧栏到左侧或右侧 · 双击换边", .{});
        c.addA11y(handle.index, .button, if (self.sidebar_right) "侧栏移到左侧" else "侧栏移到右侧", "", false, !blocked(w, c));
        const cv = ui.canvas(c, .{ .width = .{ .px = 9 }, .height = .{ .px = 15 } });
        const color = if (hit.hovered or self.moving != null) v.mint else v.muted;
        for ([_]f32{ 0, 6 }) |x| {
            for ([_]f32{ 0, 6, 12 }) |y| cv.rect(.{ .x = x, .y = y, .w = 3, .h = 3 }, color, 1.5);
        }
        if (blocked(w, c)) {
            self.moving = null;
            return;
        }
        if (hit.hovered) c.cursor = .open_hand;
        if (hit.pressed and c.input.pressed) self.moving = .{ .start = c.input.mouse };
        if ((hit.double_clicked and self.moving != null and !self.moving.?.dragged) or (hit.clicked and !c.input.released)) {
            self.moving = null;
            self.dock(w, c, !self.sidebar_right);
        }
    }

    // 拖动时只绘制预览，分析区之外和中间的空隙不接受投放。
    pub fn preview(self: *State, w: *W, c: *ui.Context, body: u64, side: f32) void {
        const move = if (self.moving) |*m| m else return;
        defer if (!c.input.down) {
            self.moving = null;
        };
        const area = c.rects.get(body) orelse return;
        const mouse = c.input.mouse;
        if (@abs(mouse.x - move.start.x) > 5 or @abs(mouse.y - move.start.y) > 5) move.dragged = true;
        if (!move.dragged) return;
        c.cursor = .not_allowed;
        for ([_]bool{ false, true }) |right| {
            const zone: ui.Rect = .{ .x = area.x + if (right) area.w - side else 0, .y = area.y, .w = side, .h = area.h };
            const over = zone.contains(mouse);
            if (over) {
                c.cursor = .closed_hand;
                if (c.input.released) self.dock(w, c, right);
            }
            if (!c.input.down) continue;
            const tint = if (over) v.mint else v.muted;
            const pane = ui.div(c).fixed().offset(zone.x, zone.y).size(zone.w, zone.h).layer(8).center().bg(tint.alpha(if (over) 0.16 else 0.06)).border(tint).clip();
            defer pane.end();
            const label = ui.div(c).row().px(14).h(36).itemsCenter().gap(8).rounded(8).bg(v.elevated).border(tint);
            defer label.end();
            ui.icon(c, if (right) "chevron.right" else "chevron.left", .{ .size = 14, .color = tint });
            v.text(c, if (right) (if (over) "松开停靠右侧" else "停靠右侧") else (if (over) "松开停靠左侧" else "停靠左侧"), 13, tint);
        }
    }

    pub fn divider(self: *State, w: *W, c: *ui.Context, side: f32) void {
        const bar = ui.div(c).w(5).hFull().center().bg(v.panel).hover(v.selected).control().tooltip("拖动调整侧栏 · 双击复位", .{});
        defer bar.end();
        const hit = bar.interaction();
        const active = hit.hovered or self.drag != null;
        if (active) c.cursor = .resize_left_right;
        ui.div(c).w(if (active) 3 else 1).hFull().bg(if (active) v.mint else v.border).end();
        const from_edge = if (self.sidebar_right) c.size.w - c.input.mouse.x else c.input.mouse.x;
        if (hit.pressed and c.input.pressed) self.drag = from_edge - side;
        if (blocked(w, c)) self.drag = null;
        if (self.drag) |dx| {
            const x = from_edge - dx;
            if (hit.clicked and c.input.click_count == 2) {
                self.sidebar = 0;
            } else if (@abs(x - side) > 0.5) {
                self.sidebar = std.math.clamp(x, 254, 480);
                self.sidebar = self.width(side_panel.available(w, c));
            }
            if (side != self.width(side_panel.available(w, c))) {
                c.changed = true;
                w.saved = false;
            }
            if (!c.input.down) self.drag = null;
        }
    }
};

fn changed(w: *W) void {
    w.layouts.confirm = null;
    w.input.clear();
    w.dialog_error = null;
    w.book.dirty = true;
    w.recovery.changed();
    w.saved = false;
}

fn capture(w: *W, replace: ?usize) void {
    const s = &w.layouts;
    const a = w.engine.gpa;
    const name = std.mem.trim(u8, w.input.text(), " \t\r\n");
    const dest: *Preset = if (replace) |i| &s.entries.items[i] else blk: {
        if (!valid(name)) {
            w.dialog_error = "请输入 1–96 字节的布局名称。";
            return;
        }
        if (s.lookup(name)) |i| {
            s.confirm = .{ .index = i, .remove = false };
            w.dialog_error = "名称已存在，请在列表中确认覆盖。";
            return;
        }
        if (s.entries.items.len >= limit) {
            w.dialog_error = "最多可保存 16 个布局。";
            return;
        }
        const p = s.entries.addOne(a) catch @panic("OOM");
        p.name = a.dupe(u8, name) catch @panic("OOM");
        break :blk p;
    };
    dest.* = .{ .name = dest.name, .tree = w.panels.tree, .enabled = w.panels.enabled, .linked = w.panels.linked, .sidebar = s.sidebar, .sidebar_right = s.sidebar_right, .hidden = s.hidden, .notes = w.show_notes, .output = s.output, .xrefs = s.xrefs, .variables = s.variables, .variables_front = s.variables_front };
    changed(w);
}

// 布局不携带地址，保留当前函数、字节和源码行。
fn apply(w: *W, c: *ui.Context, item: *const Preset) void {
    w.dismiss(c);
    w.layouts.sidebar = item.sidebar;
    w.layouts.sidebar_right = item.sidebar_right;
    w.layouts.hidden = item.hidden;
    w.layouts.output = item.output;
    w.layouts.aux = .{};
    w.layouts.xrefs = item.xrefs;
    w.layouts.variables = item.variables;
    w.layouts.variables_front = item.variables_front;
    if (!item.xrefs.visible) w.xrefs.stop();
    w.show_notes = item.notes;
    w.reveal = true;
    w.panels.tree = item.tree;
    w.panels.state = .{};
    w.panels.enabled = item.enabled;
    w.panels.linked = item.linked;
    w.panels.scroll = .{};
    w.panels.last_code = null;
    w.panels.last_hex = null;
    w.panels.failed = .initFill(false);
    w.reveal_instruction = true;
    w.saved = false;
    if (item.enabled) {
        if (w.current.data_only) {
            w.current.data_only = false;
            w.history[w.cursor].data_only = false;
        }
        if (panels.id(w.current.kind) == null) return w.switchTo(.assembly);
        if (!item.tree.isShown(panels.id(w.current.kind).?)) {
            const group = item.tree.groupOf(panels.id(w.current.kind).?).?;
            w.current.kind = panels.kinds[item.tree.nodes[group].activePanel().?];
            w.history[w.cursor].kind = w.current.kind;
        }
    }
    w.load();
}

fn drawNode(cv: anytype, tree: *const ui.dock.Tree, id: u8, area: ui.Rect) void {
    const n = &tree.nodes[id];
    if (n.kind == .group) {
        const color = ([_]ui.Color{ v.blue, v.mint, v.purple })[n.activePanel().?];
        cv.rect(.{ .x = area.x, .y = area.y, .w = @max(1, area.w - 2), .h = @max(1, area.h - 2) }, color.alpha(0.7), 2);
        return;
    }
    var rect = area;
    for (n.children[0..n.child_count], n.weights[0..n.child_count]) |child, weight| {
        if (n.axis == .row) rect.w = area.w * weight else rect.h = area.h * weight;
        drawNode(cv, tree, child, rect);
        if (n.axis == .row) rect.x += rect.w else rect.y += rect.h;
    }
}

fn miniature(c: *ui.Context, tree: *const ui.dock.Tree, enabled: bool, width: f32, right: bool) void {
    const cv = ui.canvas(c, .{ .width = .{ .px = 72 }, .height = .{ .px = 40 } });
    const side = if (width == 0) 16 else width / 18;
    cv.rect(.{ .x = if (right) 74 - side else 0, .y = 1, .w = side - 2, .h = 38 }, v.muted.alpha(0.45), 2);
    const area: ui.Rect = .{ .x = if (right) 0 else side, .y = 1, .w = 74 - side, .h = 40 };
    if (enabled) drawNode(cv, tree, tree.root, area) else cv.rect(.{ .x = area.x, .y = 1, .w = 72 - side, .h = 38 }, v.blue.alpha(0.7), 2);
}

pub fn view(w: *W, c: *ui.Context) void {
    const s = &w.layouts;
    const narrow = c.size.w < 540;
    {
        const bar = ui.div(c).row().wFull().itemsCenter().gap(10);
        defer bar.end();
        miniature(c, &w.panels.tree, w.panels.enabled, s.sidebar, s.sidebar_right);
        const desc = ui.div(c).column().w(0).grow().gap(4);
        defer desc.end();
        v.text(c, if (w.panels.enabled) "当前 · 联动分屏" else "当前 · 单屏", 14, v.ink);
        v.text(c, if (!w.panels.wide) "窄屏暂时只显示一个窗格" else "保存窗格排列、分隔比例与侧栏", 12, v.muted);
    }
    {
        const bar = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer bar.end();
        const input = ui.div(c).row().w(0).grow();
        const field = ui.textField(c, &w.input, .{ .placeholder = "布局名称", .width = .fill });
        input.end();
        if (field.changed) {
            s.confirm = null;
            w.dialog_error = null;
        }
        if (v.button(c, "", "保存布局", if (narrow) "" else "Enter", true) or field.submitted) capture(w, null);
    }
    if (w.dialog_error) |msg| v.text(c, msg, 12, v.red);
    v.rule(c);
    const list = ui.div(c).column().grow().wFull().scrollY().gap(7);
    defer list.end();
    if (s.entries.items.len == 0) {
        const empty = ui.div(c).column().grow().wFull().center().gap(9);
        defer empty.end();
        ui.icon(c, "rectangle.split.2x1", .{ .size = 32, .color = v.muted });
        v.text(c, "尚未保存布局", 15, v.ink);
        v.text(c, "拖动侧栏或分屏标题调整布局，再保存到当前数据库。", 12, v.muted);
    }
    for (s.entries.items, 0..) |*item, i| {
        ui.key(c, item.name);
        const row = ui.div(c).row().wFull().h(68).px(10).gap(if (narrow) 5 else 11).rounded(8).bg(v.elevated).itemsCenter();
        defer row.end();
        if (!narrow) miniature(c, &item.tree, item.enabled, item.sidebar, item.sidebar_right);
        const desc = ui.div(c).column().grow().w(0).gap(5).clip();
        ui.text(c, item.name, .{ .size = 14, .color = v.ink, .weight = .semibold, .truncate = .ellipsis });
        const mode: []const u8 = if (item.enabled) "分屏" else "单屏";
        const title: []const u8 = if (item.notes) "标注" else "函数";
        const edge: []const u8 = if (item.hidden) "侧栏隐藏" else if (item.sidebar_right) "右侧" else "左侧";
        const refs = if (item.xrefs.visible) c.print(" · 引用{s}", .{item.xrefs.label()}) else "";
        const vars = if (item.variables.visible) c.print(" · 变量{s}", .{item.variables.label()}) else "";
        const summary = c.print("{s} · {s} · {s}{s}{s}", .{ mode, title, edge, refs, vars });
        ui.text(c, summary, .{ .size = 12, .color = v.muted, .truncate = .ellipsis });
        desc.end();
        if (s.confirm != null and s.confirm.?.index == i) {
            const remove = s.confirm.?.remove;
            if (v.button(c, "", if (remove) "确认删除" else "确认覆盖", "", false)) {
                if (remove) {
                    w.engine.gpa.free(s.entries.orderedRemove(i).name);
                    changed(w);
                } else capture(w, i);
                return;
            }
            if (v.tool(c, "xmark", "取消", true)) {
                s.confirm = null;
                w.dialog_error = null;
            }
        } else {
            if (v.button(c, "", "应用", "", false)) return apply(w, c, item);
            if (v.tool(c, "arrow.clockwise", "用当前布局覆盖", true)) s.confirm = .{ .index = i, .remove = false };
            if (v.tool(c, "trash", "删除布局", true)) s.confirm = .{ .index = i, .remove = true };
        }
    }
}
