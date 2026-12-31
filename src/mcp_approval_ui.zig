const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const Row = @import("mcp_changes.zig").Row;
const review = @import("mcp_review.zig");
const v = @import("style.zig");

fn button(c: *ui.Context, label: []const u8, primary: bool, enabled: bool) bool {
    ui.key(c, label);
    const box = ui.div(c).row().h(30).px(if (c.size.w < 380) 6 else 10).itemsCenter().rounded(6).bg(if (primary and enabled) v.accent else v.elevated);
    defer box.end();
    if (enabled) _ = box.hover(if (primary) c.theme.accent_hover else v.hover).control();
    ui.text(c, label, .{ .size = 13, .weight = .semibold, .color = if (!enabled) v.faint else if (primary) v.bg else v.ink });
    c.addA11y(box.index, .button, label, "", false, enabled);
    return enabled and box.clicked();
}

fn controls(w: *W, c: *ui.Context) void {
    const p = &w.mcp.approval.?;
    const enabled = p.decision == .waiting and w.menu == null and w.dialog == null and !w.recent.block_keys and !w.busy() and w.database == null;
    const compact = c.size.w < 380;
    const bar = ui.div(c).row().wFull().h(40).itemsCenter().px(if (compact) 6 else 10).gap(if (compact) 4 else 6).clip();
    defer bar.end();
    v.text(c, if (p.undo) "AI 请求撤销" else "AI 请求编辑", 13, v.gold);
    if (!compact) v.text(c, c.print("共 {d} 项", .{p.rows.len}), 12, v.ink);
    if (c.size.w >= 620) v.text(c, "整批确认后生效", 12, v.muted);
    v.space(c);
    const s = &w.mcp.review;
    if (button(c, if (s.copied_proposal == p.serial) "已复制" else "复制差异", false, enabled) and review.copy(c, p.rows)) {
        s.copied_proposal = p.serial;
        c.changed = true;
    }
    const reject = button(c, "拒绝", false, enabled);
    const accept = button(c, if (p.undo) "允许撤销" else "允许编辑", true, enabled);
    if (reject or accept) {
        p.decision = if (reject) .reject else .accept;
        c.changed = true;
    }
}

fn value(c: *ui.Context, label: []const u8, text: []const u8, color: ui.Color) void {
    const band = ui.div(c).row().wFull().px(8).py(3).gap(8).rounded(5).bg(color.alpha(0.07));
    defer band.end();
    ui.text(c, label, .{ .size = 12, .line_height = 19, .color = color });
    const body = ui.div(c).column().w(0).grow();
    defer body.end();
    ui.text(c, if (text.len == 0) "（空）" else text, .{ .size = 12, .line_height = 19, .mono = true, .wrap = true, .color = if (text.len == 0) v.faint else v.ink });
}

fn change(c: *ui.Context, row: Row, i: usize, count: usize, undo: bool) void {
    const item = ui.div(c).column().wFull().gap(3);
    defer item.end();
    const heading = ui.div(c).row().wFull().itemsCenter().gap(8).px(6);
    v.mono(c, c.print("{d}/{d}", .{ i + 1, count }), 11, v.faint);
    v.text(c, row.title(), 12, v.muted);
    if (row.address) |addr| v.mono(c, c.print("0x{x}", .{addr}), 12, v.purple);
    if (row.kind == .variable_type) {
        const name = ui.div(c).column().w(0).grow();
        ui.text(c, row.variable, .{ .size = 12, .wrap = true, .mono = true, .color = v.blue });
        name.end();
    }
    heading.end();
    // 撤销预览已按本次请求的方向排列。
    value(c, "− 当前值", row.before, v.red);
    value(c, if (undo) "+ 撤销后" else "+ 编辑后", row.after, v.mint);
}

pub fn view(w: *W, c: *ui.Context) void {
    const p = &w.mcp.approval.?;
    v.rule(c);
    // 请求切换时隔离滚动位置和未释放的按键。
    ui.keyInt(c, p.serial);
    const tray = ui.div(c).column().wFull().bg(v.panel);
    defer tray.end();
    controls(w, c);
    const dock = w.layouts.output;
    const output = if (dock.visible) @min(dock.height, std.math.clamp(c.size.h * 0.46, 100, 600)) else 0;
    const height = std.math.clamp((c.size.h - output - 220) * 0.4, 48, 230);
    const body = ui.div(c).column().wFull().maxH(height).scrollY().px(10).py(6).gap(10).bg(v.bg);
    defer body.end();
    for (p.rows, 0..) |row, i| change(c, row, i, p.rows.len, p.undo);
}
