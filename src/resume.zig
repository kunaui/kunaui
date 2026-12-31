const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const v = @import("style.zig");
const project = @import("project.zig");
const C = ui.Context;

pub fn count(w: *const W) usize {
    var n: usize = 0;
    for (w.recent.track[0..w.recent.len]) |track| n += @intFromBool(track.previous);
    return n;
}

pub fn banner(w: *W, c: *C, compact: bool) bool {
    const n = count(w);
    if (n == 0) return false;
    const bar = ui.div(c).row().wFull().h(52).itemsCenter().px(12).gap(9).rounded(10).bg(v.mint.alpha(0.07));
    defer bar.end();
    ui.icon(c, "square.grid.2x2", .{ .size = 16, .color = v.mint });
    const caption = ui.div(c).row().w(0).grow().clip().itemsCenter().gap(10);
    v.text(c, c.print("上次会话 · {d} 个项目", .{n}), 13, v.mint);
    if (!compact) v.text(c, "选择要重新打开的工作窗口", 13, v.muted);
    caption.end();
    if (!v.button(c, "", "恢复会话", if (compact) "" else w.keys.hint(.resume_session), false)) return false;
    w.dismiss(c);
    w.openDialog(.resume_session);
    return true;
}

fn inUse(w: *const W, path: []const u8) bool {
    if (w.startup_path) |pending| {
        if (project.sameTarget(w.engine.io, pending, path)) return true;
    }
    if (w.database) |job| {
        if (job.mode == .load or job.mode == .save) {
            if (project.sameTarget(w.engine.io, job.path, path)) return true;
        }
    }
    const inventory = w.inventory orelse return false;
    const db = w.database_path.text();
    return if (db.len != 0) project.sameTarget(w.engine.io, db, path) else std.mem.eql(u8, inventory.request.path, path);
}

fn available(w: *const W, i: usize) bool {
    const path = w.recent.paths[i];
    if (w.recent.info[i].status != .available) return false;
    if (w.windows) |group| {
        for (group.items.items) |state| {
            if (inUse(&state.workspace, path)) return false;
        }
    } else if (inUse(w, path)) return false;
    return true;
}

pub fn open(w: *W) void {
    const list = &w.recent;
    list.refresh(w.engine.io);
    list.resume_cursor = 0;
    var first = true;
    for (list.track[0..list.len], 0..) |*t, i| {
        if (!t.previous) continue;
        t.blocked = !available(w, i);
        t.selected = !t.blocked;
        if (first and t.selected) {
            list.resume_cursor = i;
            first = false;
        }
    }
    list.reveal = true;
}

// 只复用空窗口，不中断已有分析，也不替用户确认覆盖。
fn restore(w: *W, c: *C) void {
    const list = &w.recent;
    list.refresh(w.engine.io);
    var reuse = w.inventory == null and w.database == null and w.loading == null;
    var skipped: usize = 0;
    var opened: usize = 0;
    for (list.track[0..list.len], 0..) |*t, i| {
        if (!t.previous or !t.selected) continue;
        if (!available(w, i)) {
            t.selected = false;
            t.blocked = true;
            skipped += 1;
            continue;
        }
        const dest = if (reuse) w else blk: {
            const group = w.windows orelse {
                skipped += 1;
                continue;
            };
            const state = group.open(null) catch {
                skipped += 1;
                continue;
            };
            break :blk &state.workspace;
        };
        if (opened == 0) w.dismiss(c);
        reuse = false;
        dest.open(list.paths[i]);
        opened += 1;
    }
    if (opened == 0) {
        w.dialog_error = "所选项目状态已变化，请刷新后重试。";
    } else if (skipped > 0) {
        w.error_message.set(c.print("{d} 个项目当前不可用或无法创建窗口，已跳过。", .{skipped}));
    }
}

fn step(w: *W, forward: bool) void {
    const list = &w.recent;
    var idx = list.resume_cursor;
    for (0..list.len) |_| {
        idx = (idx + if (forward) @as(usize, 1) else list.len - 1) % list.len;
        if (list.track[idx].previous and !list.track[idx].blocked) {
            list.resume_cursor = idx;
            list.reveal = true;
            return;
        }
    }
}

pub fn view(w: *W, c: *C) void {
    const list = &w.recent;
    const compact = c.size.w < 600;
    if (count(w) == 0) {
        ui.text(c, "暂无上次会话。打开项目后，下次启动可在这里选择要恢复的窗口。", .{ .size = 14, .color = v.muted, .wrap = true });
        return;
    }
    if (c.shortcut(.{ .key = ui.Shortcut.down }) or c.input.key == .down) {
        step(w, true);
        c.input.key = null;
    } else if (c.shortcut(.{ .key = ui.Shortcut.up }) or c.input.key == .up) {
        step(w, false);
        c.input.key = null;
    } else if (c.shortcut(.{ .key = ' ' }) or std.mem.eql(u8, c.input.chars, " ")) {
        const t = &list.track[list.resume_cursor];
        if (t.previous and !t.blocked and !c.input.repeat) t.selected = !t.selected;
        c.input.chars = "";
        c.changed = true;
    }
    var chosen: usize = 0;
    var ready: usize = 0;
    var rows: [list.paths.len]usize = undefined;
    var len: usize = 0;
    var cursor: usize = 0;
    for (list.track[0..list.len], 0..) |t, i| {
        if (!t.previous) continue;
        if (i == list.resume_cursor) cursor = len;
        rows[len] = i;
        len += 1;
        ready += @intFromBool(!t.blocked);
        chosen += @intFromBool(t.selected);
    }
    ui.text(c, "数据库恢复已保存的标签和布局，二进制文件重新分析。未保存的编辑请从恢复草稿打开。", .{ .color = v.muted, .size = 13, .wrap = true });
    {
        const bar = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer bar.end();
        v.text(c, c.print("已选 {d} / {d}", .{ chosen, len }), 13, v.mint);
        v.space(c);
        if (ready > 0 and v.button(c, "", if (chosen == ready) "取消全选" else "全选可用", "", false)) {
            for (list.track[0..list.len]) |*t| t.selected = t.previous and !t.blocked and chosen != ready;
        }
        if (v.tool(c, "arrow.clockwise", "刷新项目状态", true)) {
            w.dialog_error = null;
            open(w);
        }
    }
    {
        const body = ui.div(c).column().wFull().grow().clip();
        defer body.end();
        const h = if (body.interaction().rect) |r| r.h else 0;
        const y = @as(f32, @floatFromInt(cursor)) * 66;
        var visible = ui.list(c, .{ .count = len, .row_height = 66, .scroll_to = if (list.reveal) @max(0, y - @max(0, h - 66) * 0.5) else null });
        defer visible.end();
        list.reveal = false;
        while (visible.next()) |j| {
            const i = rows[j];
            const path = list.paths[i];
            const t = &list.track[i];
            const db = project.isDatabase(path);
            const label: []const u8 = if (list.info[i].status != .available) "不可用" else if (t.blocked) "已打开" else if (db) "数据库" else "重新分析";
            ui.key(c, path);
            const card = ui.div(c).row().wFull().h(60).itemsCenter().gap(10).px(11).rounded(9).bg(if (t.selected) v.selected else v.bg).border(if (i == list.resume_cursor and !t.blocked) v.mint.alpha(0.6) else v.border).hover(if (t.blocked) v.bg else v.hover).control().tooltip(path, .{});
            defer card.end();
            const mark = ui.div(c).size(17, 17).center().rounded(5).bg(if (t.selected) v.mint else v.bg).border(if (t.selected) v.mint else v.faint);
            if (t.selected) ui.icon(c, "checkmark", .{ .size = 12, .color = v.bg });
            mark.end();
            const name = ui.div(c).column().w(0).grow().gap(5).clip();
            v.text(c, std.fs.path.basename(path), 14, if (t.blocked) v.muted else v.ink);
            v.text(c, std.fs.path.dirname(path) orelse "", 12, v.faint);
            name.end();
            v.text(c, label, 12, if (t.blocked) v.gold else if (db) v.mint else v.blue);
            if (!t.blocked and card.clicked()) {
                list.resume_cursor = i;
                t.selected = !t.selected;
            }
        }
    }
    if (w.dialog_error) |message| v.text(c, message, 12, v.gold);
    const actions = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer actions.end();
    if (!compact) v.text(c, "↑ ↓ 选择    空格勾选", 12, v.faint);
    v.space(c);
    if (v.button(c, "", "取消", "", false)) return w.dismiss(c);
    if (chosen == 0) {
        v.text(c, if (ready == 0) "没有可恢复项目" else "请选择项目", 13, v.muted);
    } else if (v.button(c, "", "恢复所选", "Enter", true) or c.shortcut(.{ .key = ui.Shortcut.enter }) or c.input.key == .enter) {
        c.input.key = null;
        restore(w, c);
    }
}
