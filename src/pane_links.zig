const ui = @import("nanoui").ui;
const C = ui.Context;
const W = @import("workspace.zig").Workspace;
const layout = @import("tab_layout.zig");
const strip = @import("tab_strip.zig");
const v = @import("style.zig");

pub const Selection = struct {
    source: usize = 0,
    selected: u32 = 0,
    resume_sync: bool = false,
};

pub fn controlWidth(width: f32, count: usize) f32 {
    return if (count > 1 and width < 304) 33 else 66;
}

fn number(tree: *const layout.Layout, id: usize) usize {
    var index: usize = 0;
    for (tree.nodes[0..tree.count]) |n| {
        if (n.mask == 0) continue;
        index += 1;
        if (n.contains(id)) return index;
    }
    unreachable;
}

fn groupName(c: *C, link: u8) []const u8 {
    return if (link == 0) "独立" else c.print("同步{c}", .{'A' + link - 1});
}

fn tint(link: u8) ui.Color {
    if (link == 0) return v.muted;
    const colors = [_]ui.Color{ v.blue, v.mint, v.gold, v.purple, v.red };
    return colors[(link - 1) % colors.len];
}

pub fn control(w: *W, c: *C, id: usize, width: f32) bool {
    const tree = &w.tabs.tree;
    const link = tree.nodes[tree.group(id)].link;
    const ordinal = number(tree, id);
    const paused = link != 0 and !w.panels.linked;
    const status = groupName(c, link);
    const label = c.print("窗格 {d} · {s}{s} · 设置窗格同步", .{ ordinal, status, if (paused) "（已暂停）" else "" });
    const color = if (paused) v.faint else tint(link);
    ui.key(c, "pane-links");
    const box = ui.div(c).row().size(width, 28).center().rounded(5).bg(color.alpha(0.09)).hover(v.hover).control().tooltip(label, .{});
    defer box.end();
    const text = if (width < 66)
        c.print("{d}{c}", .{ ordinal, if (paused) '=' else if (link == 0) '-' else 'A' + link - 1 })
    else
        c.print("{d} {s}", .{ ordinal, if (paused) "暂停" else status });
    v.text(c, text, 12, color);
    c.addA11y(box.index, .button, label, "", false, !strip.disabled(w, c));
    return box.clicked();
}

fn members(tree: *const layout.Layout, source: usize) u32 {
    const link = tree.nodes[tree.group(source)].link;
    return if (link == 0) layout.bit(source) else tree.fronts(link);
}

pub fn open(w: *W, id: usize) void {
    w.tabs.links = .{ .source = id, .selected = members(&w.tabs.tree, id) };
    w.openDialog(.pane_links);
}

fn apply(w: *W, c: *C) void {
    const choice = w.tabs.links;
    const tree = &w.tabs.tree;
    w.dismiss(c);
    if (choice.resume_sync and !w.panels.linked) w.panels.toggleLink(w);
    if (choice.selected != members(tree, choice.source)) {
        tree.setLinks(choice.selected);
    } else if (!choice.resume_sync) return;
    w.tabs.clearViewports();
    w.saved = false;
    // 由所选窗格给新组定位，其他组保留视口。
    if (w.panels.linked and @popCount(choice.selected) > 1) w.tabs.activate(w, choice.source);
}

fn details(w: *W, c: *C, id: usize) void {
    const loc = w.tabs.location(w, id);
    v.text(c, strip.titleFor(w, id, loc.kind), 13, v.ink);
    const name = ui.div(c).row().w(0).grow().clip();
    if (loc.symbol) |i| v.text(c, w.book.name(w.functions()[i]), 13, v.muted);
    name.end();
    v.mono(c, c.print("0x{x}", .{loc.address}), 12, v.faint);
}

pub fn view(w: *W, c: *C) void {
    const tree = &w.tabs.tree;
    const choice = &w.tabs.links;
    const source = choice.source;
    const own = layout.bit(source);
    const all = tree.fronts(null);
    {
        const header = ui.div(c).row().wFull().h(32).itemsCenter().gap(10);
        defer header.end();
        v.text(c, c.print("窗格 {d}", .{number(tree, source)}), 14, v.accent);
        details(w, c, source);
    }
    if (w.panels.linked) {
        v.text(c, "勾选要跟随当前地址和滚动位置的窗格。", 13, v.muted);
    } else {
        const paused = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer paused.end();
        v.text(c, if (choice.resume_sync) "应用后恢复全局同步" else "同步暂停，可保存分组", 13, v.gold);
        v.space(c);
        if (v.button(c, "", if (choice.resume_sync) "保持暂停" else "同时恢复同步", "", false)) {
            choice.resume_sync = !choice.resume_sync;
            c.changed = true;
        }
    }
    {
        const list = ui.div(c).column().wFull().grow().scrollY().gap(4);
        defer list.end();
        var ordinal: usize = 0;
        for (tree.nodes[0..tree.count]) |n| {
            if (n.mask == 0) continue;
            ordinal += 1;
            if (n.front == source) continue;
            const bit = layout.bit(n.front);
            const checked = choice.selected & bit != 0;
            const label = c.print("窗格 {d}", .{ordinal});
            const status = groupName(c, n.link);
            ui.keyInt(c, n.front);
            const row = ui.div(c).row().wFull().h(45).px(10).gap(10).itemsCenter().rounded(6).bg(if (checked) v.selected else v.elevated).hover(v.hover).control();
            defer row.end();
            c.addA11y(row.index, .button, label, status, checked, true);
            const box = ui.div(c).size(17, 17).center().rounded(4).bg(if (checked) v.accent else v.bg).border(if (checked) v.accent else v.faint);
            if (checked) ui.icon(c, "checkmark", .{ .size = 12, .color = v.bg });
            box.end();
            v.text(c, label, 13, v.ink);
            details(w, c, n.front);
            v.text(c, status, 12, tint(n.link));
            if (row.clicked()) {
                choice.selected ^= bit;
                c.changed = true;
            }
        }
    }
    const footer = ui.div(c).row().wFull().h(38).itemsCenter().gap(8);
    defer footer.end();
    if (v.button(c, "", "独立显示", "", false)) {
        choice.selected = own;
        c.changed = true;
    }
    if (v.button(c, "", "全部同步", "", false)) {
        choice.selected = all;
        c.changed = true;
    }
    v.space(c);
    const count = @popCount(choice.selected);
    if (c.size.w >= 480) v.text(c, if (count == 1) "独立" else c.print("{d} 个窗格", .{count}), 12, v.muted);
    if (v.button(c, "", "应用分组", "", true) or c.input.key == .enter or c.shortcut(.{ .key = ui.Shortcut.enter })) apply(w, c);
}
