const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const C = ui.Context;
const v = @import("style.zig");
const history = @import("edit_history.zig");
const Saved = @import("mcp_history.zig").Saved;
const Edit = @import("source.zig").Edit;

pub const State = struct {
    redo: bool = false,
    cursor: usize = 0,
    reveal: bool = true,
};

const Summary = struct { kind: []const u8, text: []const u8, address: ?u64 = null };

fn summarize(c: *C, step: Saved) Summary {
    if (step.patch) |p| {
        const entry = p.after orelse p.before.?;
        const action = if (p.after == null) "移除" else if (p.before != null) "替换" else "应用";
        return .{ .kind = if (entry.region != null) "伪代码补丁" else "汇编补丁", .text = c.print("{s} · {s}", .{ action, entry.text }), .address = entry.address };
    }
    if (step.globals.len > 0) {
        const item = step.globals[0];
        return .{ .kind = "全局类型", .text = item.name, .address = item.address };
    }
    if (step.library) |lib| return .{ .kind = "本地类型", .text = c.print("{d} → {d} 字节", .{ lib.before.len, lib.after.len }) };
    if (step.annotations.len != 0) {
        const n = step.annotations[0];
        const prev = n.before;
        const next = n.after;
        if (!std.mem.eql(u8, prev.comment, next.comment)) return .{ .kind = "注释", .text = if (next.comment.len != 0) next.comment else "移除注释", .address = next.address };
        if (!std.mem.eql(u8, prev.alias, next.alias)) return .{ .kind = "重命名", .text = if (next.alias.len != 0) next.alias else "恢复原名", .address = next.address };
        return .{ .kind = "书签", .text = if (!next.marked) "移除书签" else if (next.label.len == 0) "添加书签" else next.label, .address = next.address };
    }
    if (step.functions.len > 1) return .{ .kind = "批量修改", .text = c.print("{d} 个函数", .{step.functions.len}) };
    const change = step.functions[0];
    const list = change.edits.after;
    if (list.len == 0) return .{ .kind = "伪代码", .text = "恢复原始声明", .address = change.address };
    if (list.len > change.edits.before.len + 1) return .{ .kind = "批量修改", .text = c.print("{d} 个变量", .{list.len - change.edits.before.len}), .address = change.address };
    const last = list[list.len - 1];
    return .{ .kind = switch (last.kind) {
        .name, .local_name => "变量名",
        .split => "拆分变量",
        .merge => "合并变量",
        .type => "变量类型",
        .prototype => "函数签名",
    }, .text = describe(c, last), .address = change.address };
}

fn describe(c: *C, e: Edit) []const u8 {
    if (e.line) |line| return c.print("L{d}    {s} → {s}", .{ line +| 1, e.target, e.value });
    return if (e.kind == .prototype) e.value else c.print("{s} → {s}", .{ e.target, e.value });
}

fn details(c: *C, step: Saved) void {
    const body = ui.div(c).column().wFull().h(108).bg(v.elevated).rounded(5).p(10).gap(6).scrollY();
    defer body.end();
    if (step.patch) |p| {
        for ([_]?@import("arm_patch.zig").Entry{ p.before, p.after }, 0..) |value, i| {
            const label = if (i == 0) "修改前" else "修改后";
            const entry = value orelse {
                v.text(c, c.print("{s}    原文件", .{label}), 13, v.muted);
                continue;
            };
            v.mono(c, c.print("{s}    0x{x}    {x} → {x}    {d} B", .{ label, entry.address, &entry.before, &entry.after, entry.size() }), 13, v.muted);
            if (entry.region) |r| if (r.method) |m| {
                var lines = std.mem.splitScalar(u8, m.code, '\n');
                while (lines.next()) |line| v.mono(c, line, 13, v.ink);
                continue;
            };
            v.mono(c, entry.text, 13, v.ink);
        }
    } else if (step.globals.len > 0) {
        const item = step.globals[0];
        for ([_][]const u8{ item.before, item.after }, 0..) |kind, i| {
            v.text(c, if (i == 0) "修改前" else "修改后", 12, v.muted);
            v.mono(c, if (kind.len == 0) "自动推断" else c.print("{s} {s};", .{ kind, item.name }), 13, v.ink);
        }
    } else if (step.library) |lib| {
        for ([_][]const u8{ lib.before, lib.after }, 0..) |decls, i| {
            v.text(c, if (i == 0) "修改前" else "修改后", 12, v.muted);
            var lines = std.mem.splitScalar(u8, decls, '\n');
            while (lines.next()) |line| v.text(c, if (line.len == 0) "—" else line, 13, v.ink);
        }
    } else if (step.annotations.len > 0) {
        const change = step.annotations[0];
        const comment = !std.mem.eql(u8, change.before.comment, change.after.comment);
        const rename = !std.mem.eql(u8, change.before.alias, change.after.alias);
        for ([_]@import("notes.zig").Note{ change.before, change.after }, 0..) |n, i| {
            const text = if (comment) n.comment else if (rename) n.alias else if (!n.marked) "无书签" else if (n.label.len == 0) "未命名书签" else n.label;
            v.text(c, if (i == 0) "修改前" else "修改后", 12, v.muted);
            v.text(c, if (text.len == 0) "—" else text, 13, v.ink);
        }
    } else {
        for (step.functions) |item| {
            v.mono(c, c.print("0x{x}", .{item.address}), 12, v.blue);
            const edits = item.edits.after;
            if (edits.len <= item.edits.before.len) {
                v.text(c, "恢复之前的声明", 13, v.ink);
            } else for (edits[item.edits.before.len..]) |e| v.text(c, describe(c, e), 13, v.ink);
        }
    }
}

pub fn view(w: *W, c: *C) void {
    const s = &w.edits.browser;
    const bar = ui.div(c).row().wFull().itemsCenter().gap(2).p(3).bg(v.elevated).rounded(6);
    const undo = v.segment(c, c.print("已应用  {d}", .{w.edits.past.len}), !s.redo);
    const redo = v.segment(c, c.print("已撤销  {d}", .{w.edits.future.len}), s.redo);
    bar.end();
    if (undo or redo) s.* = .{ .redo = redo };
    const stack = if (s.redo) &w.edits.future else &w.edits.past;
    if (stack.len == 0) {
        const empty = ui.div(c).column().wFull().grow().center();
        defer empty.end();
        v.text(c, if (s.redo) "没有可以重做的修改" else "没有已应用的修改", 14, v.muted);
        return;
    }
    const old = s.cursor;
    if (c.shortcut(.{ .key = ui.Shortcut.up }) or c.input.key == .up) s.cursor -|= 1;
    if (c.shortcut(.{ .key = ui.Shortcut.down }) or c.input.key == .down) s.cursor += 1;
    s.cursor = @min(s.cursor, stack.len - 1);
    const area = ui.div(c).column().wFull().grow().h(80).bg(v.bg).rounded(6).clip();
    const rect = area.interaction().rect;
    const top = @as(f32, @floatFromInt(s.cursor)) * 44 - if (rect) |r| r.h / 2 - 22 else 0;
    var rows = ui.list(c, .{ .count = stack.len, .row_height = 44, .scroll_to = if (s.reveal or old != s.cursor) @max(0, top) else null });
    s.reveal = rect == null;
    while (rows.next()) |i| {
        ui.keyInt(c, i);
        const summary = summarize(c, stack.at(i));
        const active = i == s.cursor;
        const row = ui.div(c).row().wFull().h(44).itemsCenter().gap(9).px(10).bg(if (active) v.selected else v.bg).hover(v.hover).control().clip();
        defer row.end();
        v.text(c, summary.kind, 13, if (active) v.accent else v.ink);
        const span = ui.div(c).row().w(0).grow().clip();
        v.text(c, summary.text, 13, v.muted);
        span.end();
        if (summary.address) |addr| v.mono(c, c.print("0x{x}", .{addr}), 12, v.faint);
        if (row.clicked()) s.cursor = i;
    }
    rows.end();
    area.end();
    details(c, stack.at(s.cursor));
    const footer = ui.div(c).row().wFull().itemsCenter().gap(10);
    defer footer.end();
    if (s.cursor != 0) return v.text(c, "仅预览 · 请从列表第一项依次操作", 12, v.muted);
    if (w.offline and stack.replay(s.redo).needsSource()) return v.text(c, "需要重新反编译，请先关联原文件。", 13, v.gold);
    v.text(c, "每次操作一步", 12, v.muted);
    v.space(c);
    if (v.button(c, "", if (s.redo) "重做此步" else "撤销此步", "Enter", true) or c.input.key == .enter) {
        c.input.key = null;
        w.dismiss(c);
        history.run(w, s.redo);
    }
}
