const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const v = @import("style.zig");
const rewrite = @import("local_rewrite.zig");
const source = @import("source.zig");

pub fn available(w: *const W) bool {
    if (w.show_list or w.offline or w.current.kind != .pseudocode or !w.canAnnotate()) return false;
    const page = w.page().?;
    const t = w.source.selected(page) orelse return false;
    return t.is("variable") and page.index.localId(t) != null;
}

pub fn open(w: *W) void {
    if (w.dialog == .split_local) {
        const t = w.source.selected(w.page().?).?;
        var buf: [135]u8 = undefined;
        const name = std.fmt.bufPrint(&buf, "{s}_2", .{t.text}) catch "part_2";
        w.input.set(name);
        w.input.want_selection = .{ 0, name.len };
    }
    w.input.focus();
}

pub fn view(w: *W, c: *ui.Context) void {
    const page = w.page() orelse return w.dismiss(c);
    const t = w.source.selected(page) orelse return w.dismiss(c);
    const local = page.index.localFor(t) orelse return w.dismiss(c);
    const split = w.dialog == .split_local;
    const line = w.panels.code_line orelse local.line;
    v.mono(c, c.print("{s} {s}    ·    {d} 处使用", .{ local.type_name, t.text, local.uses }), 14, v.ink);
    v.rule(c);
    if (split) {
        v.text(c, "从当前赋值开始使用新变量", 13, v.muted);
        const preview = ui.div(c).row().wFull().h(34).px(8).itemsCenter().bg(v.elevated).clip();
        v.mono(c, c.print("L{d}   {s}", .{ line + 1, page.lines[line] }), 13, v.ink);
        preview.end();
    } else {
        v.text(c, "合并到已有局部变量", 13, v.muted);
        const choices = ui.div(c).column().wFull().h(90).scrollY();
        var found = false;
        for (page.index.locals) |other| {
            const decl = page.index.tokens[other.token];
            if (!decl.is("variable") or other.token == local.token or !std.mem.eql(u8, other.type_name, local.type_name)) continue;
            found = true;
            ui.keyInt(c, other.token);
            const row = ui.div(c).row().wFull().h(28).px(8).gap(10).itemsCenter().bg(if (std.mem.eql(u8, decl.text, w.input.text())) v.selected else v.panel).hover(v.hover).control();
            v.mono(c, decl.text, 13, v.ink);
            v.space(c);
            v.mono(c, c.print("L{d}   {d} 处", .{ other.line + 1, other.uses }), 12, v.muted);
            row.end();
            if (row.interaction().clicked) w.input.set(decl.text);
        }
        if (!found) v.text(c, "没有同类型的局部变量。", 13, v.muted);
        choices.end();
    }
    const input = ui.textField(c, &w.input, .{ .width = .fill, .mono = true, .placeholder = if (split) "新变量名" else "选择或输入变量名" });
    const edit: source.Edit = .{ .kind = if (split) .split else .merge, .target = t.text, .value = std.mem.trim(u8, w.input.text(), " \t"), .line = if (split) line else null, .site = if (split) t.address else null };
    var problem: ?[]const u8 = null;
    const plan = rewrite.plan(page, edit) catch |err| blk: {
        problem = rewrite.message(err);
        break :blk null;
    };
    if (page.request.edits.len >= source.limit) problem = "修改已达上限，请先撤销。";
    if (problem) |msg| {
        if (split or edit.value.len != 0) ui.text(c, msg, .{ .size = 13, .color = v.gold, .wrap = true });
    } else v.mono(c, c.print("{s} → {s}    ·    {d} 处", .{ t.text, edit.value, plan.?.uses }), 13, v.accent);
    v.space(c);
    ui.text(c, "仅调整伪代码中的变量声明与引用，保留指令、存储位置和行映射。", .{ .size = 12, .color = v.muted, .wrap = true });
    const row = ui.div(c).row().wFull().itemsCenter().gap(10);
    defer row.end();
    v.space(c);
    if (v.button(c, "", "取消", "", false)) return w.dismiss(c);
    if (problem == null and (v.button(c, "", if (split) "应用拆分" else "应用合并", "Enter", true) or input.submitted)) {
        const edits = std.mem.concat(c.alloc(), source.Edit, &.{ page.request.edits, &.{edit} }) catch @panic("OOM");
        w.recompile(edits);
        w.dismiss(c);
    }
}
