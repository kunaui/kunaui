const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const v = @import("style.zig");
const recent = @import("recent.zig");
const commands = @import("commands.zig");
const C = ui.Context;

pub fn open(w: *W) void {
    w.recent.reset();
    w.recent.refresh(w.engine.io);
    w.recovery.scan(w);
    if (w.recent.len != 0) w.recent.query.focus();
}

pub fn view(w: *W, c: *C) void {
    const modal = w.dialog == .home;
    if (modal and pressed(c, .escape)) return w.dismiss(c);
    const inset: f32 = if (c.size.w < 680) 12 else 28;
    const width = @min(if (w.recent.len == 0) @as(f32, 914) else 984, c.size.w - 2 * inset);
    const height = @min(740, c.size.h - 2 * inset);
    const container = if (modal)
        ui.div(c).fixed().offset((c.size.w - width) / 2, (c.size.h - height) / 2).size(width, height).layer(11).column().bg(v.bg).rounded(16).border(v.border).occlude().clip()
    else
        ui.div(c).column().wFull().grow().itemsCenter().clip();
    defer container.end();
    const pad: f32 = if (modal) inset else if (width < 680) 8 else 22;
    const inside = width - 2 * pad;
    const compact = inside < 680;
    const fresh = w.recent.len == 0;
    const short = c.size.h < 530;
    const outer = ui.div(c).column().w(width).grow().px(pad).pb(if (compact) 12 else 20).gap(if (compact) 10 else 16);
    const pane = if (fresh or short) outer.scrollY() else outer.clip();
    defer pane.end();
    if (modal) {
        const title = ui.div(c).row().wFull().pt(if (compact) 10 else 18).itemsCenter();
        ui.text(c, "项目首页", .{ .size = 18, .weight = .bold, .color = v.ink });
        v.space(c);
        const back = v.button(c, "xmark", "返回工作区", if (compact) "" else "Esc", false);
        title.end();
        if (back) return w.dismiss(c);
    } else {
        _ = pane.pt(if (fresh and !compact) @max(24, (c.size.h - 604) / 2) else if (compact) 16 else 30);
    }
    if (intro(w, c, inside, fresh)) return;
    if (@import("resume.zig").banner(w, c, compact)) return;
    if (w.recovery.entries.items.len > 0) {
        const restore = ui.div(c).row().wFull().itemsCenter().px(12).h(48).gap(9).rounded(9).bg(v.gold.alpha(0.08));
        defer restore.end();
        ui.icon(c, "arrow.clockwise", .{ .color = v.gold, .size = 15 });
        v.text(c, c.print("{d} 个待恢复的工作区", .{w.recovery.entries.items.len}), 13, v.gold);
        v.space(c);
        if (v.button(c, "", "恢复工作区", if (compact) "" else w.keys.hint(.recovery), false)) {
            w.dismiss(c);
            return w.openDialog(.recovery);
        }
    }
    if (w.recent.warning) v.text(c, "无法读写本地记录", 13, v.gold);
    if (fresh) return empty(w, c, inside);
    const content = ui.div(c).column().wFull().gap(9);
    const projects = if (short) content.h(330) else content.grow();
    defer projects.end();
    dashboard(w, c, compact);
}

fn intro(w: *W, c: *C, width: f32, fresh: bool) bool {
    const compact = width < 680;
    const hero = ui.div(c).row().wFull().itemsCenter().px(if (compact) 4 else 12).py(if (fresh) 20 else 12).gap(18);
    defer hero.end();
    {
        const body = if (fresh or compact) ui.div(c).column().w(0).grow().gap(if (fresh) 16 else 12) else ui.div(c).row().w(0).grow().itemsCenter().gap(16);
        defer body.end();
        {
            const copy = ui.div(c).column().gap(if (fresh) 11 else 6);
            _ = if (!fresh and !compact) copy.w(0).grow() else copy.wFull();
            defer copy.end();
            ui.text(c, if (fresh) "打开二进制文件" else "继续分析", .{ .color = v.ink, .size = if (compact) 25 else if (fresh) 34 else 26, .weight = .bold });
            ui.text(c, if (w.dialog == .home) "打开二进制文件，或从 .kdb 恢复分析。" else "拖入二进制文件，或打开 .kdb 继续分析。", .{ .color = v.muted, .size = if (compact) 14 else 15, .wrap = true });
        }
        {
            const actions = ui.div(c).row().gap(9).itemsCenter().wrapRows(8);
            defer actions.end();
            if (v.action(c, "folder", "打开文件", if (compact) "" else w.keys.hint(.open), true, w.dialog == null or w.dialog == .home)) {
                w.dismiss(c);
                w.openDialog(.open);
                return true;
            }
            if (v.action(c, "play.fill", "载入示例", "", false, w.dialog == null or w.dialog == .home)) {
                w.dismiss(c);
                const path = @import("kuna.zig").examplePath(c.alloc(), w.engine.io) catch |err| {
                    w.error_message.set(@errorName(err));
                    return true;
                };
                w.open(path);
                return true;
            }
        }
    }
    if (fresh and width >= 730) sample(c);
    return false;
}

// 展示随程序分发的样本，不读取用户文件。
fn sample(c: *C) void {
    const bytes = @embedFile("example");
    const frame = ui.div(c).column().w(344).p(18).gap(9).bg(v.panel).rounded(7);
    defer frame.end();
    const head = ui.div(c).row().wFull().itemsCenter().gap(8);
    ui.icon(c, "doc", .{ .size = 16, .color = v.accent });
    ui.text(c, "fields_x86_64.so", .{ .mono = true, .size = 13, .weight = .semibold, .color = v.ink });
    v.space(c);
    v.mono(c, c.print("{Bi:.1}", .{bytes.len}), 12, v.muted);
    head.end();
    v.rule(c);
    for (0..4) |i| {
        const row = ui.div(c).row().wFull().itemsCenter().gap(7);
        defer row.end();
        v.mono(c, c.print("{x:0>4}", .{i * 8}), 12, v.faint);
        v.space(c);
        for (bytes[i * 8 ..][0..8], 0..) |byte, j| {
            const magic = i == 0 and j < 4;
            const cell = ui.div(c).size(25, 22).rounded(5).center().bg(if (magic) v.selected else v.panel);
            v.mono(c, c.print("{X:0>2}", .{byte}), 13, if (magic) v.accent else if (byte == 0) v.faint else v.ink);
            cell.end();
        }
    }
    const foot = ui.div(c).row().wFull().itemsCenter();
    v.text(c, "示例文件头", 12, v.muted);
    v.space(c);
    v.mono(c, "ELF64 · x86_64", 12, v.accent);
    foot.end();
}

fn empty(w: *W, c: *C, width: f32) void {
    const compact = width < 680;
    v.rule(c);
    const meta = ui.div(c).row().wFull().itemsCenter().gap(8).px(4).py(4);
    ui.icon(c, "internaldrive", .{ .size = 16, .color = v.muted });
    v.text(c, "暂无最近打开的文件", 13, v.muted);
    if (!compact) {
        v.space(c);
        v.text(c, "最近项目仅保存在本机", 13, v.faint);
    }
    meta.end();
    v.rule(c);
    ui.text(c, "常用快捷键", .{ .size = 15, .color = v.ink, .weight = .semibold });
    const keys = [_]commands.Action{ .graph, .pseudo, .jump, .strings, .refs, .save };
    const labels = [_][]const u8{ "控制流图", "反编译", "跳转", "字符串", "交叉引用", "保存数据库" };
    const cols: usize = if (width < 330) 1 else if (compact) 2 else 3;
    const gap: f32 = if (compact) 6 else 28;
    const cell_width = (width + gap) / @as(f32, @floatFromInt(cols)) - gap;
    const shortcuts = ui.div(c).column().wFull().gap(3);
    defer shortcuts.end();
    for (0..keys.len / cols) |r| {
        const strip = ui.div(c).row().wFull().gap(gap);
        defer strip.end();
        for (r * cols..(r + 1) * cols) |idx| {
            const b = w.keys.get(keys[idx]);
            const cell = ui.div(c).row().w(cell_width).h(35).px(4).itemsCenter().gap(5).tooltip(b.title, .{});
            defer cell.end();
            const name = ui.div(c).row().w(0).grow().clip();
            v.text(c, labels[idx], 13, v.muted);
            name.end();
            v.keycap(c, b.hint);
        }
    }
}

fn pressed(c: *C, comptime key: anytype) bool {
    if (c.shortcut(.{ .key = @field(ui.Shortcut, @tagName(key)) })) return true;
    if (c.input.key != key) return false;
    c.input.key = null;
    c.changed = true;
    return true;
}

fn dashboard(w: *W, c: *C, compact: bool) void {
    const list = &w.recent;
    const active = !list.block_keys and w.menu == null and w.database == null and (w.dialog == null or w.dialog == .home);
    if (active and w.dialog == .home and commands.pressed(c, w.keys.get(.filter))) list.query.focus();
    const down = active and pressed(c, .down);
    const up = active and pressed(c, .up);
    {
        const title = ui.div(c).row().wFull().h(32).itemsCenter().gap(10);
        defer title.end();
        ui.text(c, "最近打开", .{ .size = 16, .weight = .semibold, .color = v.ink });
        v.mono(c, c.print("{d} / {d}", .{ list.count, list.len }), 12, v.accent);
        v.space(c);
        if (!compact) v.text(c, "↑ ↓ 选择    Enter 打开", 12, v.muted);
        if (v.tool(c, "arrow.clockwise", "刷新文件状态", true)) {
            list.refresh(w.engine.io);
            w.recovery.scan(w);
        }
    }
    const tools = if (compact) ui.div(c).column().wFull().gap(8) else ui.div(c).row().wFull().itemsCenter().gap(14);
    const search = ui.div(c).row().gap(8).itemsCenter();
    _ = if (compact) search.wFull() else search.w(0).grow();
    ui.icon(c, "magnifyingglass", .{ .size = 16, .color = v.muted });
    const input = ui.div(c).row().w(0).grow();
    const field = ui.textField(c, &list.query, .{ .width = .fill, .placeholder = "搜索文件名或路径", .select_all_on_focus = true });
    input.end();
    if (field.changed) list.rebuild();
    if (list.query.text().len != 0) {
        if (v.tool(c, "xmark", "清除搜索", true)) {
            list.query.clear();
            list.rebuild();
            list.query.focus();
        }
    } else if (!compact) v.keycap(c, w.keys.hint(.filter));
    search.end();
    const filters = ui.div(c).row().gap(5).itemsCenter();
    if (compact) _ = filters.wFull();
    for ([_]recent.Filter{ .all, .pinned, .database, .binary }, [_][]const u8{ "全部", "仅固定", "数据库", "二进制" }) |kind, label| {
        ui.key(c, label);
        const on = list.filter == kind;
        const tab = ui.div(c).row().h(30).rounded(7).center().gap(4).bg(if (on) v.selected else v.bg).hover(v.hover).control();
        c.addA11y(tab.index, .tab, label, "", on, true);
        if (on) ui.icon(c, "checkmark", .{ .size = 12, .color = v.accent });
        _ = if (compact) tab.w(0).grow() else tab.px(12);
        v.text(c, label, 13, if (on) v.accent else v.muted);
        if (tab.clicked()) {
            list.filter = kind;
            list.rebuild();
        }
        tab.end();
    }
    filters.end();
    tools.end();
    if (list.count == 0) {
        const nothing = ui.div(c).column().wFull().grow().center().gap(12);
        defer nothing.end();
        v.text(c, if (list.filter == .pinned and list.pinned == 0) "还没有固定项目" else "没有匹配的项目", 14, v.muted);
        if (v.button(c, "", "重置筛选", "", false)) list.reset();
        return;
    }
    if (down or up) {
        list.cursor = (list.cursor + if (down) @as(usize, 1) else list.count - 1) % list.count;
        list.reveal = true;
    }
    if (active and (field.submitted or (c.focus == 0 and pressed(c, .enter)))) return list.activate(w, c, list.indices[list.cursor]);
    recent.view(w, c, true);
}
