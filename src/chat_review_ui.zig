const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const review = @import("chat_review.zig");
const safeText = @import("chat_answer.zig").safeText;
const v = @import("style.zig");
const C = ui.Context;

fn message(c: *C, text: []const u8, color: ui.Color) void {
    ui.text(c, text, .{ .size = 13, .line_height = 20, .wrap = true, .color = color });
}

fn value(c: *C, label: []const u8, text: []const u8, color: ui.Color) void {
    const band = ui.div(c).row().wFull().px(7).py(4).gap(8).rounded(5).bg(color.alpha(0.07));
    defer band.end();
    ui.text(c, label, .{ .size = 12, .line_height = 20, .color = color });
    const body = ui.div(c).column().w(0).grow();
    defer body.end();
    ui.text(c, if (text.len == 0) "（空）" else text, .{
        .mono = true,
        .size = 13,
        .line_height = 20,
        .wrap = true,
        .color = if (text.len == 0) v.faint else v.ink,
    });
}

fn controls(w: *W, c: *C, item: *review.Item) void {
    ui.keyInt(c, @backingInt(item.status));
    const bar = ui.div(c).row().wFull().h(36).itemsCenter().gap(6);
    defer bar.end();
    if (item.working) return v.text(c, "正在验证…", 13, v.accent);
    switch (item.status) {
        .pending => v.text(c, "待确认", 12, v.blue),
        .applied => v.text(c, "已应用", 12, v.mint),
        .dismissed => {
            v.text(c, "已跳过", 12, v.faint);
            v.space(c);
            if (!review.busy(w) and v.action(c, "", "重新审查", "", false, true)) item.restore(w);
            return;
        },
        .invalid => v.text(c, "无效建议", 12, v.red),
        .conflict => v.text(c, "存在冲突", 12, v.gold),
        .undone => v.text(c, "已撤销", 12, v.muted),
    }
    v.space(c);
    if (review.busy(w)) return v.text(c, "请稍候…", 12, v.muted);
    if (item.status == .applied) {
        if (item.canUndo(w) and v.action(c, "", "撤销", "", false, true)) {
            item.undo(w);
            c.changed = true;
        }
        return;
    }
    const ready = item.canApply(w);
    const edit = ready and v.action(c, "", "编辑值", "", false, true);
    const skip = v.action(c, "", "跳过", "", false, true);
    const apply = ready and v.action(c, "", "应用", "", true, true);
    if (edit or skip or apply) {
        if (edit) item.beginEdit(w) else if (skip) item.dismiss() else item.apply(w);
        c.changed = true;
    }
}

const Preview = struct {
    line: usize,
    token: usize,
    before: []const u8,
    after: ?[]const u8 = null,
};

// 只替换声明中已定位的标记，不对整行做字符串替换。
fn preview(c: *C, p: *const @import("kuna.zig").Snapshot, item: *const review.Item) ?Preview {
    if (item.kind == .set_comment or p.lines.len == 0) return null;
    var line: usize = 0;
    const pos = if (item.kind == .rename) blk: {
        for (p.index.row(0), 0..) |t, i| if (t.function == item.owner or t.is("function")) break :blk i;
        return null;
    } else blk: {
        const t = @import("mcp_source.zig").local(p, item.variable) catch return null;
        const local = p.index.localFor(t) orelse return null;
        line = local.line;
        break :blk local.token;
    };
    const tokens = p.index.row(line);
    const idx = pos - p.index.starts[line];
    const text = p.lines[line];
    if (idx >= tokens.len or text.len > 2048) return null;
    var start: usize = 0;
    for (tokens[0..idx]) |token| start += token.text.len;
    var end = start + tokens[idx].text.len;
    if (item.kind == .set_variable_type) {
        const prefix = std.mem.trimEnd(u8, text[0..start], " \t");
        if (item.before.len == 0 or !std.mem.endsWith(u8, prefix, item.before)) return .{ .line = line, .token = pos, .before = text };
        end = prefix.len;
        start = end - item.before.len;
    }
    const before = c.print("{s}{s}{s}", .{ text[0..start], item.before, text[end..] });
    const replacement = if (item.draft) |*draft| draft.text() else item.after;
    if (replacement.len > 1024) return null;
    const after = c.print("{s}{s}{s}", .{ text[0..start], replacement, text[end..] });
    return .{ .line = line, .token = pos, .before = before, .after = after };
}

fn location(w: *W, c: *C, item: *review.Item) void {
    if (item.status == .invalid or item.status == .dismissed) return;
    const page = w.pages.get(.{ .kind = .pseudocode, .address = item.owner });
    const diff = if (page != null and (item.status == .pending or item.status == .undone)) preview(c, page.?, item) else null;
    const row = ui.div(c).row().wFull().itemsCenter().gap(5);
    if (diff) |d| {
        if (v.action(c, "", if (item.expanded) "收起预览" else c.print("预览 L{d}", .{d.line + 1}), "", item.expanded, true)) item.expanded = !item.expanded;
    }
    v.space(c);
    if (!review.busy(w) and v.action(c, "", "定位", "", false, true)) {
        const use_source = page != null and (item.kind != .set_comment or page.?.sourceLine(item.address) != null);
        w.openAt(item.address, if (use_source) .pseudocode else .assembly);
        if (diff) |d| @import("pseudocode.zig").jumpToken(w, page.?, d.line, d.token);
        if (w.chat.codeWidth(c.size.w) == c.size.w) w.chat.toggle(c);
    }
    row.end();
    if (diff) |d| if (item.expanded) {
        value(c, "−", safeText(c, d.before) catch return, v.red);
        if (d.after) |after| value(c, "+", safeText(c, after) catch return, v.mint) else message(c, "仅显示原声明，类型以重新反编译的结果为准。", v.muted);
    };
}

fn editor(w: *W, c: *C, item: *review.Item) void {
    const comment = item.kind == .set_comment;
    ui.key(c, "proposal-value");
    const input = ui.textField(c, &item.draft.?, .{
        .width = .fill,
        .size = 14,
        .mono = !comment,
        .multiline = comment,
        .max_lines = 4,
        .label = item.title,
        .placeholder = "填写建议值",
    });
    if (input.changed) item.issue = "";
    if (item.issue.len > 0) message(c, item.issue, v.red);
    const ready = item.ready(w);
    if (!ready and item.message.len > 0) message(c, item.message, v.gold);
    location(w, c, item);
    const bar = ui.div(c).row().wFull().h(36).itemsCenter().gap(6);
    defer bar.end();
    if (review.busy(w)) return v.text(c, "请稍候…", 12, v.muted);
    v.text(c, "未应用", 12, v.muted);
    v.space(c);
    const cancel = v.action(c, "", "取消", "", false, true);
    const confirm = ready and (v.action(c, "", "确认编辑", "", true, true) or input.submitted);
    if (cancel or confirm) {
        if (cancel) item.cancelEdit() else item.confirmEdit(w);
        if (item.draft == null) c.focusId(0);
        c.changed = true;
    }
}

fn card(w: *W, c: *C, item: *review.Item) void {
    const box = ui.div(c).column().wFull().px(9).py(8).gap(5).bg(v.bg).rounded(9).border(v.border);
    defer box.end();
    // 无法显示完整差异时不提供操作。
    const title = safeText(c, item.title) catch return message(c, "无法显示建议", v.red);
    const before = safeText(c, item.before) catch return message(c, "无法显示原值", v.red);
    const after = safeText(c, item.after) catch return message(c, "无法显示建议值", v.red);
    ui.text(c, title, .{ .size = 13, .line_height = 20, .wrap = true, .weight = .semibold, .color = v.ink });
    if (before.len != 0 or after.len != 0) {
        value(c, "− 原值", before, v.red);
        if (item.draft != null) return editor(w, c, item);
        value(c, if (item.revised) "+ 已编辑" else "+ 建议", after, v.mint);
    }
    if (item.message.len != 0 and item.status != .dismissed) message(c, item.message, v.gold);
    location(w, c, item);
    controls(w, c, item);
}

pub fn view(w: *W, c: *C, batch: *review.Review) void {
    if (batch.items.len == 0 and batch.message.len == 0) return;
    // 会话换轮或重新解析时，旧按压不能落到新建议上。
    ui.keyInt(c, batch.serial);
    const section = ui.div(c).column().wFull().gap(8);
    defer section.end();
    const heading = ui.div(c).row().wFull().itemsCenter().gap(6);
    ui.text(c, "修改建议", .{ .size = 14, .weight = .semibold, .color = v.ink });
    v.space(c);
    var waiting: usize = 0;
    var accepted: usize = 0;
    for (batch.items) |item| switch (item.status) {
        .pending, .undone => waiting += 1,
        .applied => accepted += 1,
        else => {},
    };
    if (batch.items.len > 0) v.text(c, c.print("待审 {d} · 已应用 {d}", .{ waiting, accepted }), 12, v.muted);
    heading.end();
    if (batch.message.len != 0) message(c, batch.message, v.gold);
    for (batch.items, 0..) |*item, i| {
        ui.keyInt(c, i);
        card(w, c, item);
    }
}
