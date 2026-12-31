const ui = @import("nanoui").ui;
const v = @import("style.zig");
const flow = @import("graph_layout.zig");
const W = @import("workspace.zig").Workspace;
const history = @import("block_history.zig");
const C = ui.Context;

pub const detail = 0.72;
pub const Action = enum { none, smaller, larger, fit, restore, locate, fold_all, expand_all, overview };

pub fn color(kind: flow.Kind) ui.Color {
    return switch (kind) {
        .taken => v.mint,
        .fallthrough => v.red,
        .jump => v.blue,
    };
}

fn button(c: *C, label: []const u8, hint: []const u8, width: f32) bool {
    ui.key(c, hint);
    const box = ui.div(c).size(width, 27).center().rounded(4).hover(v.hover).control().tooltip(hint, .{});
    c.addA11y(box.index, .button, label, hint, false, true);
    defer box.end();
    v.text(c, label, if (width < 30) 16 else 12, v.ink);
    return box.clicked();
}

pub fn toolbar(c: *C, size: ui.Size, scale: f32, count: usize, overview: bool, w: *W, track: bool) Action {
    const keys = &w.keys;
    const width = if (track) size.w - 116 else size.w;
    const bar = ui.div(c).row().wFull().px(9).itemsCenter().gap(4).bg(v.panel);
    if (size.w > 0 and width < 316) {
        _ = bar.wrapRows(4).py(6);
    } else _ = bar.h(37);
    var action: Action = .none;
    const trail = if (track) history.current(w) else null;
    if (track) navigation(w, c, trail);
    const zoom = ui.div(c).row().itemsCenter().rounded(5).bg(v.elevated);
    if (button(c, "−", "缩小", 26)) action = .smaller;
    const percent = if (scale < 0.01) "<1%" else c.print("{d:.0}%", .{scale * 100});
    if (button(c, percent, "还原到 100% 并定位当前指令", 49)) action = .restore;
    if (button(c, "+", "放大", 26)) action = .larger;
    zoom.end();
    if (button(c, "全图", "适应窗口，点击概览中的基本块放大", 44)) action = .fit;
    if (button(c, "定位", "展开并居中显示当前指令", 44)) action = .locate;
    const small = width < 370 or (track and size.w >= 520 and size.w < 550);
    if (!small) ui.div(c).size(1, 14).bg(v.border).end();
    if (button(c, if (small) "折叠" else "全部折叠", "折叠全部基本块", if (small) 41 else 62)) action = .fold_all;
    if (button(c, if (small) "展开" else "全部展开", "展开全部基本块", if (small) 41 else 62)) action = .expand_all;
    if (size.w >= 520 and size.h >= 300 and count > 1) {
        if (button(c, if (overview) "隐藏小图" else "显示小图", "点击或拖动小图平移视口", 68)) action = .overview;
    }
    if (width > 550) {
        ui.div(c).w(5).end();
        v.text(c, c.print("{d} 个基本块", .{count}), 12, v.muted);
    }
    if (width > 700) {
        v.space(c);
        if (width > 990) {
            const shortcuts = c.print("{s}/{s} 移动   {s}/{s} 跟随分支", .{ keys.hint(.next), keys.hint(.prev), keys.hint(.taken), keys.hint(.fallthrough) });
            v.text(c, if (scale < detail) "点击基本块放大" else if (shortcuts.len > 42) "拖动平移   Ctrl + 滚轮缩放" else shortcuts, 12, v.faint);
            ui.div(c).w(12).end();
        }
        legend(c, .taken, "真");
        legend(c, .fallthrough, "假");
        legend(c, .jump, "无条件");
    }
    bar.end();
    if (trail) |t| {
        if (t.open) visits(w, c, t, size.w);
    }
    return action;
}

fn navigation(w: *W, c: *C, trail: ?*history.Trail) void {
    const group = ui.div(c).row().itemsCenter().rounded(5).bg(v.elevated);
    defer group.end();
    const back = v.tool(c, "chevron.left", w.keys.tip(c, "后退到上一个基本块", .block_back), history.available(w, false));
    const forward = v.tool(c, "chevron.right", w.keys.tip(c, "前进到下一个基本块", .block_forward), history.available(w, true));
    if (back or forward) {
        c.focusId(0);
        history.travel(w, forward);
        c.changed = true;
    }
    const open = trail != null and trail.?.open;
    if (button(c, if (open) "收起" else "块历史", "查看当前函数访问过的基本块", 52)) {
        const t = trail orelse return;
        t.open = !t.open;
        t.reveal = true;
        c.focusId(0);
        c.changed = true;
    }
}

fn visits(w: *W, c: *C, trail: *history.Trail, width: f32) void {
    const pitch = 28;
    const items = trail.entries.items;
    const visible = @min(items.len, if (c.size.h < 540) @as(usize, 2) else 4);
    const body = ui.div(c).column().wFull().h(@floatFromInt(visible * pitch)).bg(v.panel).clip();
    defer body.end();
    const top = @min(items.len - visible, trail.cursor -| (visible / 2));
    var rows = ui.list(c, .{ .count = items.len, .row_height = pitch, .scroll_to = if (trail.reveal) @floatFromInt(top * pitch) else null });
    defer rows.end();
    trail.reveal = false;
    while (rows.next()) |i| {
        const item = items[i];
        const active = i == trail.cursor;
        const label = c.print("{d} · {s}", .{ i + 1, @import("local_label.zig").name(w, item.start) orelse c.print("loc_{x}", .{item.start}) });
        const tip = c.print("定位到指令 0x{x}", .{item.address});
        ui.keyInt(c, i);
        const row = ui.div(c).row().wFull().h(pitch).pl(9).pr(16).itemsCenter().gap(10).clip().bg(if (active) v.selected else v.panel).hover(v.hover).control().tooltip(tip, .{});
        defer row.end();
        c.addA11y(row.index, .button, label, tip, active, true);
        ui.div(c).size(3, 14).rounded(1).bg(if (active) v.accent else ui.Color.transparent).end();
        v.mono(c, label, 12, if (active) v.accent else v.ink);
        if (item.address != item.start) v.mono(c, c.print("+0x{x}", .{item.address - item.start}), 12, v.muted);
        if (width >= 420) {
            v.space(c);
            v.mono(c, c.print("0x{x:0>8}", .{item.address}), 12, v.muted);
        }
        if (row.clicked()) {
            history.jump(w, trail, i);
            trail.open = false;
            c.focusId(0);
            c.changed = true;
            break;
        }
    }
}

fn legend(c: *C, kind: flow.Kind, label: []const u8) void {
    ui.div(c).w(5).end();
    ui.div(c).size(13, 3).rounded(2).bg(color(kind)).end();
    v.text(c, label, 12, v.muted);
}

pub fn header(c: *C, r: ui.Rect, z: f32, block: @import("kuna.zig").Block, entry: bool, folded: bool, selected: ?usize, hot: bool, w: *const W) void {
    const keys = &w.keys;
    const label = @import("local_label.zig").name(w, block.start) orelse c.print("loc_{x}", .{block.start});
    const tip = if (folded) "展开基本块" else "折叠基本块";
    ui.keyInt(c, block.start);
    const title = ui.div(c).absolute().offset(r.x, r.y).row().size(r.w, flow.title_h * z).pl(7 * z).pr(flow.pad_x * z).itemsCenter().clip().tooltip(if (selected != null) keys.tip(c, tip, .fold) else tip, .{});
    defer title.end();
    const tint = if (selected != null) v.accent else v.ink;
    const arrow = ui.div(c).size(19 * z, 19 * z).center().rounded(4 * z).bg(tint.alpha(if (hot) 0.24 else if (folded) 0.15 else 0));
    ui.icon(c, if (folded) "chevron.right" else "chevron.down", .{ .size = 11 * z, .color = if (hot or folded) tint else v.muted });
    arrow.end();
    ui.div(c).w(4 * z).end();
    const name = ui.div(c).row().maxW(@max(0, r.w - 112 * z)).clip();
    ui.text(c, label, .{ .size = 13 * z, .color = tint, .mono = true, .truncate = .ellipsis });
    name.end();
    const offset = if (folded and selected != null) block.instructions[selected.?].address - block.start else 0;
    if (offset != 0) v.mono(c, c.print(" +0x{x}", .{offset}), 12 * z, v.accent);
    v.space(c);
    if (entry and offset == 0) {
        v.text(c, "入口", 11 * z, v.muted);
        ui.div(c).w(10 * z).end();
    }
    v.text(c, c.print("{d} 条", .{block.instructions.len}), 11 * z, v.muted);
}
