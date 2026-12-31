const std = @import("std");
const ui = @import("nanoui").ui;
const v = @import("style.zig");
const W = @import("workspace.zig").Workspace;
const C = ui.Context;
const clean = @import("chat_answer.zig").safeText;

fn paragraph(c: *C, text: []const u8, color: ui.Color) void {
    ui.text(c, text, .{ .size = 13, .color = color, .line_height = 19, .wrap = true });
}

fn status(w: *W) []const u8 {
    if (w.database) |job| if (job.mode == .save) return "正在保存…";
    if (w.chat.persist) return "等待保存";
    if (w.edits.agent.failed) return "保存失败";
    if (w.edits.agent.dirty or w.recovered or w.database_path.text().len == 0) return "尚未保存";
    return "已保存到数据库";
}

pub fn access(w: *W, c: *C) void {
    const a = &w.edits.agent;
    const b = &w.chat.archive;
    if (a.len == 0 and !a.dirty and !b.visible) return;
    const bar = ui.div(c).row().wFull().h(39).px(10).gap(6).itemsCenter();
    if (v.button(c, "", if (b.visible) "返回对话" else "修改记录", "", false)) {
        if (b.visible) {
            b.visible = false;
            b.confirm = false;
            if (!w.chat.settings) w.chat.draft.focus();
        } else {
            b.open(w);
            c.focusId(0);
        }
    }
    v.space(c);
    const tint = if (a.failed) v.red else if (a.dirty) v.gold else v.mint;
    ui.div(c).size(6, 6).roundedFull().bg(tint).end();
    v.text(c, status(w), 12, tint);
    if (a.dirty and !w.chat.persist and !@import("chat_review.zig").busy(w)) {
        if (v.button(c, "", if (a.failed) "重试" else "保存", "", false)) @import("commands.zig").execute(w, c, .save);
    }
    bar.end();
    v.rule(c);
}

fn value(c: *C, label: []const u8, text: []const u8, color: ui.Color) void {
    const row = ui.div(c).row().wFull().gap(9);
    defer row.end();
    v.text(c, label, 12, v.muted);
    const content = ui.div(c).column().w(0).grow();
    defer content.end();
    paragraph(c, if (text.len == 0) "（空）" else clean(c, text) catch "无法显示", color);
}

fn change(w: *W, c: *C, entry: anytype, locked: bool) void {
    const code = entry.functions.len > 0;
    const addr = if (code) entry.functions[0].address else entry.annotations[0].after.address;
    const panel = ui.div(c).column().wFull().rounded(10).p(11).bg(v.elevated).gap(7);
    defer panel.end();
    const top = ui.div(c).row().wFull().itemsCenter().gap(7);
    const after = if (code) entry.functions[0].edits.after else &.{};
    const edit = if (code) after[after.len - 1] else null;
    const rename = !code and !std.mem.eql(u8, entry.annotations[0].before.alias, entry.annotations[0].after.alias);
    const label = if (edit) |e| c.print("{s} · {s}", .{ if (e.kind == .type) "变量类型" else "变量名称", e.target }) else if (rename) "函数名称" else "地址注释";
    const title = ui.div(c).row().w(0).grow().clip();
    ui.text(c, label, .{ .size = 13, .weight = .semibold, .color = v.ink, .truncate = .ellipsis });
    title.end();
    if (entry.undone) v.text(c, "已撤销", 12, v.muted);
    const link = ui.div(c).row().itemsCenter().h(27).px(6).gap(4).rounded(6).bg(v.bg).hover(v.hover).control();
    v.mono(c, c.print("0x{x}", .{addr}), 12, v.accent);
    ui.icon(c, "chevron.right", .{ .size = 10, .color = v.accent });
    if (link.clicked() and !locked) {
        const pseudo = w.pages.contains(.{ .kind = .pseudocode, .address = if (code) addr else entry.annotations[0].after.owner });
        w.openAt(addr, if (code or (pseudo and (w.offline or w.current.kind == .pseudocode))) .pseudocode else .assembly);
        if (w.chat.codeWidth(c.size.w) == c.size.w) w.chat.toggle(c);
    }
    link.end();
    top.end();
    const old = if (edit) |e| (if (e.kind == .type) entry.prior_type else e.target) else if (rename) blk: {
        const alias = entry.annotations[0].before.alias;
        if (alias.len != 0) break :blk alias;
        break :blk if (w.map.function(w, addr)) |f| f.name else "原名";
    } else entry.annotations[0].before.comment;
    const new = if (edit) |e| e.value else if (rename) entry.annotations[0].after.alias else entry.annotations[0].after.comment;
    value(c, "之前", old, v.muted);
    value(c, "之后", new, if (entry.undone) v.muted else v.mint);
}

pub fn view(w: *W, c: *C) void {
    const b = &w.chat.archive;
    const a = &w.edits.agent;
    const body = ui.div(c).column().wFull().grow().px(12).py(12).gap(10).clip();
    defer body.end();
    if (b.notice) |message| paragraph(c, message, v.gold);
    if (a.failed and w.error_message.text().len > 0) paragraph(c, w.error_message.text(), v.red);
    if (a.len == 0) {
        paragraph(c, "没有可回退的 AI 修改。", v.muted);
        return;
    }
    const i = a.index(b.selected) orelse a.len - 1;
    const round = &a.rounds[i];
    b.selected = round.id;
    const j = &round.journal;
    const active = j.count();
    const busy = @import("chat_review.zig").busy(w) or b.pending != null;
    const bar = ui.div(c).row().wFull().itemsCenter().gap(6);
    if (v.tool(c, "chevron.left", "更早的修改", i > 0 and !b.confirm and !busy)) b.selected = a.rounds[i - 1].id;
    v.space(c);
    v.text(c, c.print("第 {d} / {d} 轮    ·    {d} 项未撤销", .{ i + 1, a.len, active }), 13, v.ink);
    v.space(c);
    if (v.tool(c, "chevron.right", "更新的修改", i + 1 < a.len and !b.confirm and !busy)) b.selected = a.rounds[i + 1].id;
    bar.end();
    if (b.selected != round.id) {
        b.notice = null;
        c.changed = true;
        return;
    }
    ui.keyInt(c, i);
    const list = ui.div(c).column().grow().wFull().scrollY().gap(9);
    var offline = false;
    for (j.entries.items, 0..) |entry, k| {
        ui.keyInt(c, k);
        change(w, c, entry, busy or b.confirm);
        if (w.offline and !entry.undone and entry.functions.len > 0) offline = true;
    }
    list.end();
    if (b.pending != null) return paragraph(c, "正在重新反编译并验证…", v.muted);
    if (active == 0) return paragraph(c, "这一轮的修改均已撤销。", v.muted);
    if (offline) return paragraph(c, "变量回滚需要原文件，请先重新关联。", v.gold);
    if (busy) return;
    if (b.confirm) {
        paragraph(c, if (w.database_path.text().len > 0) "回滚这轮修改并保存当前工作区？其他编辑会一起保存。" else "回滚这轮修改？其他编辑和对话会保留。", v.gold);
        const actions = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer actions.end();
        if (v.button(c, "", "取消", "", false)) b.confirm = false;
        v.space(c);
        if (v.button(c, "", "确认回滚", "", true)) b.rollback(w);
    } else {
        paragraph(c, "保留最近 8 轮修改。数据库中不保存对话和附件。", v.muted);
        if (v.button(c, "", "回滚这一轮", "", false)) b.confirm = true;
    }
}
