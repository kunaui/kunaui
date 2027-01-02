const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const v = @import("style.zig");
const Log = @import("mcp_activity.zig").Log;

const Panel = struct {
    frame: u64 = 0,
    activity: bool = false,
    failed_only: bool = false,
};

pub fn badge(w: *W, c: *ui.Context) void {
    if (w.mcp.listener < 0) return;
    const connected = w.mcp.client >= 0;
    const edit = w.mcp.allow_edits;
    const short = if (w.mcp.allow_source) "MCP 可编辑" else if (edit) "MCP 可标注" else "MCP";
    const label = if (connected) c.print("{s} · 已连接", .{short}) else if (edit) short else "MCP 已开启";
    const row = ui.div(c).row().itemsCenter().h(28).px(6).rounded(5).hover(v.hover).control().tooltip(c.print("{s} · {s} · 管理连接", .{ label, w.mcp.name() }), .{});
    defer row.end();
    v.text(c, if (c.size.w >= 660) label else short, 12, if (edit) v.gold else if (connected) v.mint else v.accent);
    if (row.clicked()) w.openDialog(.mcp);
}

pub fn view(w: *W, c: *ui.Context) void {
    if (!@import("mcp.zig").supported) return v.text(c, "当前系统不支持本地连接。", 13, v.muted);
    const panel = c.state(Panel, "mcp-panel");
    if (panel.frame + 1 < c.frame) panel.* = .{};
    panel.frame = c.frame;
    const previous = panel.activity;
    const tabs = ui.div(c).row().wFull().p(3).rounded(6).bg(v.elevated);
    if (v.segment(c, "连接设置", !previous)) panel.activity = false;
    if (v.segment(c, "操作记录", previous)) panel.activity = true;
    tabs.end();
    if (panel.activity != previous) {
        c.focusId(0);
        c.changed = true;
    }
    if (panel.activity) return activity(w, c, panel, !previous);
    connection(w, c);
}

fn activity(w: *W, c: *ui.Context, panel: *Panel, opened: bool) void {
    const log = &w.mcp.activity;
    const filtered = panel.failed_only;
    const toolbar = ui.div(c).row().wFull().itemsCenter().gap(8);
    const filters = ui.div(c).row().w(0).grow().p(3).rounded(6).bg(v.elevated);
    if (v.segment(c, "全部调用", !filtered)) panel.failed_only = false;
    if (v.segment(c, "仅失败", filtered)) panel.failed_only = true;
    filters.end();
    if (log.len > 0 and v.discardButton(c, "清空记录")) {
        log.* = .{};
        panel.failed_only = false;
        c.changed = true;
    }
    toolbar.end();
    if (filtered != panel.failed_only) c.changed = true;

    var failures: [Log.capacity]u8 = undefined;
    var count: usize = 0;
    for (0..log.len) |i| {
        if (!log.at(i).failed) continue;
        failures[count] = @intCast(i);
        count += 1;
    }
    const summary = ui.div(c).row().wFull().itemsCenter().gap(8);
    v.text(c, c.print("最近 {d} 条 · 失败 {d}", .{ log.len, count }), 12, v.muted);
    v.space(c);
    if (w.mcp.editing()) {
        v.text(c, if (w.mcp.approval != null) "等待确认" else "正在编辑…", 12, v.gold);
    } else if (w.mcp.history.len != 0) {
        v.text(c, c.print("可撤销 {d} 次", .{w.mcp.history.len}), 12, v.muted);
    }
    summary.end();

    const body = ui.div(c).column().wFull().h(110).grow().bg(v.bg).rounded(7).clip();
    defer body.end();
    const visible = if (panel.failed_only) count else log.len;
    if (visible == 0) {
        const empty = ui.div(c).column().wFull().grow().center().gap(8);
        defer empty.end();
        v.text(c, if (log.len == 0) "暂无操作记录" else "没有失败的调用", 14, v.ink);
        if (log.len == 0) v.text(c, c.print("仅保留本次服务最近 {d} 次调用", .{Log.capacity}), 12, v.muted);
        return;
    }
    const compact = c.size.w < 500;
    const height: f32 = if (compact) 50 else 36;
    var list = ui.list(c, .{ .count = visible, .row_height = height, .scroll_to = if (opened or filtered != panel.failed_only) 0 else null });
    defer list.end();
    while (list.next()) |i| {
        const offset = if (panel.failed_only) failures[i] else i;
        const entry = log.at(offset);
        const number = log.total - offset;
        ui.keyInt(c, number);
        const row = ui.div(c).row().wFull().h(height).itemsCenter().px(10).gap(9).hover(v.hover).control();
        defer row.end();
        v.mono(c, c.print("#{d}", .{number}), 11, v.faint);
        v.text(c, if (entry.failed) "失败" else "成功", 12, if (entry.failed) v.red else v.mint);
        const tool = ui.div(c).column().w(0).grow().gap(3).clip().tooltip(entry.name(), .{});
        ui.text(c, entry.name(), .{ .size = 13, .color = v.ink, .mono = true, .truncate = .ellipsis });
        if (!compact) tool.end();
        if (entry.address) |address| v.mono(c, c.print("0x{x}", .{address}), 12, v.muted);
        if (compact) tool.end();
        if (row.clicked() and @import("mcp_live.zig").canVisit(w, entry)) {
            w.dismiss(c);
            @import("mcp_live.zig").visit(w, c, number);
            return;
        }
    }
}

fn connection(w: *W, c: *ui.Context) void {
    const server = &w.mcp;
    const live = server.listener >= 0;
    const row = ui.div(c).row().wFull().itemsCenter().gap(12);
    v.text(c, "连接名称", 13, v.muted);
    if (live) {
        const name = ui.div(c).row().w(0).grow().clip().tooltip(server.name(), .{});
        v.mono(c, server.name(), 14, v.ink);
        name.end();
        v.text(c, if (server.client >= 0) "已连接" else "等待客户端", 13, v.mint);
    } else {
        _ = ui.textField(c, &w.input, .{ .width = .fill, .size = 14, .mono = true, .placeholder = "main", .select_all_on_focus = true });
    }
    row.end();
    v.rule(c);
    if (!live) {
        const modes = ui.div(c).row().wFull().p(3).rounded(6).bg(v.elevated);
        if (v.segment(c, "只读与跳转", !server.allow_edits)) {
            server.allow_edits = false;
            server.allow_source = false;
        }
        if (v.segment(c, "允许标注", server.allow_edits and !server.allow_source)) {
            server.allow_edits = true;
            server.allow_source = false;
        }
        if (v.segment(c, "源码编辑", server.allow_source)) {
            server.allow_edits = true;
            server.allow_source = true;
        }
        modes.end();
    } else {
        v.text(c, if (server.allow_source) "源码编辑" else if (server.allow_edits) "允许标注" else "只读与跳转", 14, if (server.allow_edits) v.gold else v.ink);
    }
    ui.text(c, "同一用户可连接，能只读对比本窗口的其他数据库标签和已开启 MCP 的窗口。", .{ .size = 13, .color = v.muted, .wrap = true });
    if (server.allow_edits) {
        ui.text(c, if (server.allow_source) "可批量标注、编辑变量和原型、创建或修改结构体。" else "可批量重命名函数、全局变量和修改注释。", .{ .size = 13, .color = v.ink, .wrap = true });
        if (!live) {
            const approval = ui.div(c).row().wFull().p(3).rounded(6).bg(v.elevated);
            if (v.segment(c, "直接应用", !server.require_review)) server.require_review = false;
            if (v.segment(c, "逐次确认", server.require_review)) server.require_review = true;
            approval.end();
        }
        if (server.require_review) {
            ui.text(c, "逐次确认已开启。请在工作区核对 AI 的修改和撤销请求。", .{ .size = 13, .color = v.muted, .wrap = true });
        } else v.text(c, c.print("更改立即显示，按 {s} 保存到数据库。", .{w.keys.hint(.save)}), 13, v.muted);
    } else v.text(c, "客户端可查询分析结果、标注和跳转地址。", 13, v.muted);
    ui.text(c, "工作区底部显示 AI 操作，点击地址可回到对应位置。", .{ .size = 13, .color = v.muted, .wrap = true });
    v.text(c, "切换项目或关闭窗口会断开连接。", 13, v.muted);
    if (w.dialog_error) |msg| v.text(c, msg, 13, v.red);
    v.space(c);
    const actions = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer actions.end();
    if (live) {
        if (v.button(c, "doc.on.doc", "复制客户端配置", "", false)) {
            const path: []const u8 = std.process.executablePathAlloc(w.engine.io, c.alloc()) catch {
                w.dialog_error = "无法获取程序路径。";
                return;
            };
            const args: []const []const u8 = if (std.mem.eql(u8, server.name(), "main")) &.{"--mcp"} else &.{ "--mcp-connect", server.name() };
            const config = std.json.Stringify.valueAlloc(c.alloc(), .{ .mcpServers = .{ .kunaui = .{ .command = path, .args = args } } }, .{ .whitespace = .indent_2 }) catch {
                w.dialog_error = "无法生成客户端配置。";
                return;
            };
            c.clipboard.write(c.clipboard.ctx, config);
        }
        v.space(c);
        if (v.discardButton(c, "停止服务")) {
            if (server.approval == null and server.editing() and w.types.batch != null) w.cancel();
            server.deinit(w.engine.gpa);
            w.dismiss(c);
        }
    } else {
        v.space(c);
        if (v.button(c, "", "开启服务", "", true)) {
            server.start(w.input.text()) catch |err| {
                w.dialog_error = switch (err) {
                    error.InvalidName => "限 1–40 个英文字母、数字、- 或 _。",
                    error.ChannelInUse => "名称已占用，请换一个名称。",
                    else => "无法创建本地连接。",
                };
                return;
            };
            w.dialog_error = null;
            c.focusId(0);
            c.changed = true;
        }
    }
}

test {
    _ = @import("mcp_activity_tests.zig");
}
