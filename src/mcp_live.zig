const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const kuna = @import("kuna.zig");
const Entry = @import("mcp_activity.zig").Entry;
const v = @import("style.zig");
const C = ui.Context;

pub fn canVisit(w: *const W, e: *const Entry) bool {
    return e.address != null and e.detail.view != null and !e.failed and !w.busy() and w.database == null and !w.mcp.editing();
}

// 只定位，不重放工具或再次写入。
pub fn visit(w: *W, c: *C, number: u64) void {
    const log = &w.mcp.activity;
    if (number > log.total or log.total - number >= log.len) return;
    const e = log.at(@intCast(log.total - number));
    if (!canVisit(w, e) or w.dialog != null or w.menu != null) return;
    const addr = e.address.?;
    c.focusId(0);
    log.marker = number;
    switch (e.detail.view.?) {
        .object => if (!@import("globals.zig").locate(w, addr, "")) @import("globals.zig").bytes(w, addr),
        .assembly => {
            const note = w.book.at(addr);
            if (e.detail.changed == true and note.owner != 0) @import("inspector.zig").seek(w, note) else w.openAt(addr, .assembly);
        },
        else => |kind| w.openAt(addr, kind),
    }
    c.changed = true;
}

fn matches(page: *const kuna.Snapshot, i: usize, paired: bool, addr: u64) bool {
    return switch (page.request.kind) {
        .assembly => page.instructions[i].address == addr or (paired and page.instructions[i + 1].address == addr),
        .pseudocode => page.sourceSlot(i, addr) != null or (i == 0 and addr == page.request.address and page.sourceLine(addr) == null),
        else => false,
    };
}

pub fn gutter(w: *W, c: *C, page: *const kuna.Snapshot, i: usize, paired: bool, height: f32, debug: ?ui.Color, normal: ui.Color) void {
    const marked = if (w.mcp.listener >= 0) w.mcp.activity.marked() else null;
    const ai = if (marked) |e| matches(page, i, paired, e.address.?) else false;
    const bar = ui.div(c).size(3, height).bg(debug orelse if (ai) v.purple else normal);
    defer bar.end();
    const focus = if (ai) c.print("AI · {s}", .{marked.?.title()}) else "";
    if (@import("agent_marks.zig").find(w, page, i, paired)) |mark| {
        mark.draw(w, c, bar, height, debug != null, focus);
    } else if (ai) _ = bar.tooltip(focus, .{});
}

fn viewName(kind: kuna.Kind) []const u8 {
    return switch (kind) {
        .assembly => "反汇编",
        .pseudocode => "伪代码",
        .graph => "控制流图",
        .hex => "十六进制",
        .references => "交叉引用",
        .strings => "字符串",
        else => @tagName(kind),
    };
}

fn label(c: *C, e: *const Entry) []const u8 {
    if (e.failed) return e.reason();
    if (e.detail.changed == false) return "无变化";
    if (e.detail.count) |n| return if (e.detail.changed == true) c.print("{d} 项编辑", .{n}) else c.print("{d} 条", .{n});
    if (e.detail.changed == true) return "已应用";
    if (e.detail.view) |kind| return viewName(kind);
    return "已完成";
}

fn info(w: *const W, e: *const Entry) []const u8 {
    if (e.detail.size != 0) return e.detail.text();
    if (e.failed) return "";
    if (e.address) |addr| {
        if (w.map.function(w, addr)) |f| return w.book.name(f);
        if (@import("globals.zig").original(w, addr)) |name| return w.book.label(addr, name);
    }
    return "";
}

fn summary(w: *W, c: *C, e: *const Entry, number: u64, small: bool, history: bool) void {
    const linked = canVisit(w, e);
    const detail = info(w, e);
    const active = history and w.mcp.activity.marker == number;
    ui.keyInt(c, number);
    const group = ui.div(c).row().w(0).grow().itemsCenter().gap(4);
    defer group.end();
    const line = ui.div(c).row().w(0).grow().h(if (small) 48 else 32).itemsCenter().gap(9).px(7).rounded(5).bg(if (active) v.purple.alpha(0.10) else v.bg.alpha(0)).clip();
    if (linked) _ = line.hover(v.hover).control();
    _ = line.tooltip(if (detail.len == 0) e.name() else c.print("{s} · {s}", .{ e.name(), detail }), .{});
    const color = if (e.failed) v.red else if (e.detail.changed == true) v.mint else v.blue;
    if (history and !small) v.mono(c, c.print("#{d}", .{number}), 11, v.faint);
    const left = if (small) ui.div(c).column().w(0).grow().gap(3).clip() else null;
    const headline = ui.div(c).row().gap(8).itemsCenter();
    v.text(c, e.title(), 13, v.ink);
    v.text(c, label(c, e), 12, color);
    headline.end();
    const description = if (!small) ui.div(c).row().w(0).grow().clip() else null;
    if (detail.len != 0) v.text(c, detail, 12, v.muted);
    if (description) |box| box.end();
    if (left) |box| box.end();
    if (e.address) |addr| {
        v.mono(c, c.print("0x{x}", .{addr}), 12, if (linked) v.purple else v.faint);
        if (linked and !small) ui.icon(c, "chevron.right", .{ .size = 12, .color = v.purple });
    }
    if (linked and line.clicked()) visit(w, c, number);
    line.end();
    if (w.mcp.history.indexOf(e.detail.batch_id) != null and c.size.h >= 460 and v.button(c, "", "明细", "", false)) {
        w.mcp.review.open(w, e.detail.batch_id);
        c.changed = true;
    }
}

fn controls(w: *W, c: *C) void {
    const server = &w.mcp;
    const review = server.review.index(&server.history);
    if (server.history.len > 0 and (review == null or review == 0) and !server.editing() and !w.busy() and w.database == null) {
        ui.keyInt(c, server.history.batch(0).id);
        if (v.button(c, "", "撤销上次编辑", "", false)) {
            server.undo(w);
            c.changed = true;
        }
    }
    const label_text = if (server.paused) "恢复跳转" else "暂停跳转";
    const button = ui.div(c).row().h(30).itemsCenter().px(9).rounded(6).hover(v.hover).control().tooltip("只控制 AI 发起的跳转，不改变读写权限", .{});
    defer button.end();
    v.text(c, label_text, 12, if (server.paused) v.gold else v.muted);
    if (button.clicked()) {
        server.paused = !server.paused;
        c.changed = true;
    }
}

pub fn view(w: *W, c: *C) void {
    const server = &w.mcp;
    if (server.listener < 0) return;
    if (server.approval != null) return @import("mcp_approval_ui.zig").view(w, c);
    const log = &server.activity;
    const small = c.size.w < 760;
    const expanded = log.expanded and c.size.h >= 460;
    v.rule(c);
    const tray = ui.div(c).column().wFull().bg(v.panel);
    defer tray.end();
    const bar = ui.div(c).row().wFull().h(40).px(10).gap(6).itemsCenter().clip();
    const caption = ui.div(c).row().h(30).gap(6).px(7).itemsCenter().rounded(6).bg(v.purple.alpha(0.09)).hover(v.hover).control();
    ui.div(c).size(7, 7).roundedFull().bg(if (server.editing()) v.gold else if (server.client >= 0) v.mint else v.faint).end();
    v.text(c, "AI 动态", 13, v.purple);
    if (log.len > 0) v.mono(c, c.print("{d}", .{log.len}), 11, v.muted);
    if (c.size.h >= 460) {
        ui.icon(c, if (expanded) "chevron.down" else "chevron.up", .{ .size = 12, .color = v.muted });
        if (caption.clicked()) {
            log.expanded = !log.expanded;
            server.review = .{};
            log.reveal = true;
            c.changed = true;
        }
    }
    caption.end();
    if (small) {
        v.space(c);
        controls(w, c);
        bar.end();
    }
    const status = if (small) ui.div(c).row().wFull().px(10).h(if (log.len == 0 or expanded or server.editing()) 30 else 50).itemsCenter().clip() else null;
    if (server.pending()) |name| {
        v.text(c, c.print("正在验证编辑 · {s}", .{name}), 12, v.gold);
        v.space(c);
    } else if (log.len == 0 or expanded) {
        const reviewing = server.review.index(&server.history) != null;
        if (reviewing and log.len != 0 and log.at(0).failed) {
            v.text(c, log.at(0).reason(), 12, v.red);
        } else v.text(c, if (server.client < 0) "等待客户端" else if (log.len == 0) "已连接，等待操作" else "已连接", 12, v.muted);
        v.space(c);
        if (log.marker != null and !reviewing and v.button(c, "", "清除定位", "", false)) log.marker = null;
        if (server.history.len != 0 and c.size.h >= 460 and v.button(c, "", if (reviewing) "返回动态" else "查看变更", "", false)) {
            if (reviewing) server.review = .{} else server.review.open(w, server.history.batch(0).id);
            c.changed = true;
        }
    } else summary(w, c, log.at(0), log.total, small, false);
    const sharing = @import("mcp_selection.zig");
    if (status) |box| {
        box.end();
        if (sharing.visible(w)) {
            const extra = ui.div(c).row().wFull().px(10).h(36).gap(6).itemsCenter().clip();
            sharing.controls(w, c, true);
            extra.end();
        }
    } else {
        if (sharing.visible(w)) sharing.controls(w, c, false);
        controls(w, c);
        bar.end();
    }
    if (!expanded) return;
    if (server.review.index(&server.history)) |i| return @import("mcp_review.zig").view(w, c, i, small);
    if (log.len == 0) return;
    const h: f32 = if (small) 49 else 34;
    const block = ui.div(c).column().wFull().h(h * @as(f32, @floatFromInt(@min(log.len, if (small or c.size.h < 600) @as(usize, 3) else 5)))).bg(v.bg).px(9).clip();
    defer block.end();
    var list = ui.list(c, .{ .count = log.len, .row_height = h, .scroll_to = if (log.reveal) 0 else null });
    defer list.end();
    log.reveal = false;
    while (list.next()) |i| {
        const row = ui.div(c).row().wFull().h(h).itemsCenter();
        defer row.end();
        summary(w, c, log.at(i), log.total - i, small, true);
    }
}
