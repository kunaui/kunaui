const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const Kind = @import("kuna.zig").Kind;
const v = @import("style.zig");
const layout = @import("tab_layout.zig");
const C = ui.Context;
const links = @import("pane_links.zig");

pub const Drag = struct {
    tab: usize,
    origin: ui.Point,
    kind: ?Kind = null,
    moved: bool = false,
};

pub const Action = union(enum) {
    none,
    activate: usize,
    jump: struct { id: usize, address: u64 },
    add: usize,
    close: usize,
    toggle,
    links: usize,
    drop: struct { target: usize, zone: layout.Zone, reorder: bool = false },
};

pub fn disabled(w: *const W, c: *C) bool {
    return w.dialog != null or w.menu != null or w.database != null or w.loading == .functions or c.input.pointer_cancelled or !c.input.window_active;
}

pub fn update(w: *W, c: *C) void {
    if (disabled(w, c)) {
        w.tabs.drag = null;
        w.tabs.resize = null;
    }
    const drag = if (w.tabs.drag) |*d| d else return;
    const at = c.input.mouse;
    if (@abs(at.x - drag.origin.x) > 6 or @abs(at.y - drag.origin.y) > 6) drag.moved = true;
    if (drag.moved) c.cursor = .closed_hand;
}

pub fn moving(w: *const W) bool {
    return if (w.tabs.drag) |d| d.moved else false;
}

pub fn press(w: *W, c: *C, id: usize, kind: ?Kind) void {
    if (c.input.pressed and c.input.button == .left and !disabled(w, c)) {
        w.tabs.drag = .{ .tab = id, .origin = c.input.mouse, .kind = kind };
    }
}

pub fn titleFor(w: *const W, i: usize, kind: Kind) []const u8 {
    return switch (kind) {
        .assembly => "汇编",
        .pseudocode => "伪代码",
        .references => "引用",
        .graph => "流程图",
        .strings => "字符串",
        .hex => "字节",
        .object => "文件",
        .calls => if (if (i == w.tabs.active) w.calls.show_tree else w.tabs.entries[i].tree) "引用树" else "调用图",
        .functions => unreachable,
    };
}

fn item(w: *W, c: *C, i: usize, width: f32, shown: bool) Action {
    const active = i == w.tabs.active;
    const loc = w.tabs.location(w, i);
    const name = if (loc.symbol) |idx| w.book.name(w.functions()[idx]) else c.print("0x{x}", .{loc.address});
    const title = titleFor(w, i, loc.kind);
    ui.keyInt(c, i);
    const row = ui.div(c).row().w(width).h(30).itemsCenter().rounded(4).bg(if (active) v.bg else v.panel).clip();
    defer row.end();
    const target = moving(w) and if (row.interaction().rect) |r| r.contains(c.input.mouse) else false;
    const tab = ui.div(c).row().w(0).grow().hFull().itemsCenter().px(6).gap(6).hover(v.hover).control().tooltip(c.print("{s} · {s} · 0x{x}\n拖到边缘分屏，中间合组，标签栏排序", .{ name, title, loc.address }), .{});
    const hit = tab.interaction();
    if (hit.pressed) press(w, c, i, null);
    if (hit.hovered and !moving(w)) c.cursor = .open_hand;
    const accent = if (target) v.gold else if (active) v.accent else if (shown) v.faint else ui.Color.transparent;
    ui.div(c).w(3).h(14).rounded(1).bg(accent).end();
    c.addA11y(tab.index, .tab, name, title, active, true);
    v.text(c, title, 12, if (active) v.ink else v.muted);
    if (width >= 116) {
        const label = ui.div(c).row().w(0).grow().clip();
        const tag = if (loc.symbol) |idx| w.colors.at(idx) else 0;
        v.text(c, name, 13, if (tag != 0) @import("colors.zig").palette()[tag] else if (active) v.ink else v.muted);
        label.end();
    }
    tab.end();
    const x = ui.div(c).row().size(24, 26).center().rounded(5).hover(v.hover).control().tooltip(w.keys.tip(c, "关闭标签", .close_tab), .{});
    ui.icon(c, "xmark", .{ .size = 12, .color = v.muted });
    c.addA11y(x.index, .button, "关闭标签", name, false, true);
    const close = x.clicked();
    x.end();
    if (target and c.input.released) return .{ .drop = .{ .target = i, .zone = .center, .reorder = true } };
    if (close) return .{ .close = i };
    if (hit.clicked and !moving(w)) return .{ .activate = i };
    return .none;
}

pub fn view(w: *W, c: *C, group: layout.Node, width: f32) Action {
    const t = &w.tabs;
    const bar = ui.div(c).row().wFull().h(36).px(5).gap(3).itemsCenter().bg(v.panel).clip();
    defer bar.end();
    const over = moving(w) and if (bar.interaction().rect) |r| r.contains(c.input.mouse) else false;
    const split = t.tree.count > 1;
    const total: usize = @popCount(group.mask);
    const link_width = links.controlWidth(width, total);
    const available = @max(90, width - 76 - (if (split) link_width + 3 else 0));
    const paging = available < @as(f32, @floatFromInt(total)) * 112 and total > 1;
    const space = available - (if (paging) @as(f32, 66) else 0);
    const count: usize = if (paging) @max(1, @as(usize, @intFromFloat(space / 112))) else total;
    const state = &t.previews[group.front];
    if (state.visible != count) {
        const selected: usize = @popCount(group.mask & (layout.bit(group.front) - 1));
        state.first = (selected + 1) -| count;
        state.visible = count;
    }
    state.first = @min(state.first, total - count);
    const size = @min(236, space / @as(f32, @floatFromInt(count)) - 3);
    if (paging and v.tool(c, "chevron.left", "向左浏览标签", state.first > 0)) state.first -|= 1;
    var action: Action = .none;
    var mask = group.mask;
    for (0..state.first) |_| mask &= mask - 1;
    for (0..count) |_| {
        const id: usize = @ctz(mask);
        mask &= mask - 1;
        const a = item(w, c, id, size, id == group.front);
        if (a != .none) action = a;
    }
    if (paging and v.tool(c, "chevron.right", "向右浏览标签", state.first + count < total)) state.first += 1;
    if (split and links.control(w, c, group.front, link_width)) return .{ .links = group.front };
    if (v.tool(c, "square.grid.2x2", w.keys.tip(c, if (t.tree.count > 1) "合并全部窗格" else "与相邻标签分屏", .tab_split), !disabled(w, c))) return .toggle;
    if (v.tool(c, "plus", w.keys.tip(c, "复制到新标签", .new_tab), t.len < layout.limit)) return .{ .add = group.front };
    if (action == .none and over and c.input.released) return .{ .drop = .{ .target = group.front, .zone = .center } };
    return action;
}
