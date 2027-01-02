const ui = @import("nanoui").ui;
const C = ui.Context;
const W = @import("workspace.zig").Workspace;
const v = @import("style.zig");
const alias = @import("alias.zig");

pub fn heading(w: *W, c: *C, width: f32, compact: bool) void {
    const bar = ui.div(c).row().h(40).wFull().px(8).itemsCenter().gap(4);
    defer bar.end();
    if (!compact) w.layouts.grip(w, c);
    for ([_]bool{ false, true }) |notes| {
        const active = w.show_notes == notes;
        const color = if (active) v.ink else v.muted;
        const count = if (notes) w.book.rows.items.len else w.matches.items.len;
        const tab = ui.div(c).row().w(0).grow().h(28).center().gap(5).rounded(5).bg(if (active) v.bg else v.panel).hover(v.hover).control().clip();
        c.addA11y(tab.index, .tab, if (notes) "标注" else "函数", c.print("{d}", .{count}), active, true);
        defer tab.end();
        if (width >= 316) ui.icon(c, if (notes) "bookmark" else "list.bullet", .{ .size = 14, .color = color });
        ui.text(c, if (notes) "标注" else "函数", .{ .size = 13, .weight = if (active) .semibold else .medium, .color = color });
        v.mono(c, c.print("{d}", .{count}), 11, v.faint);
        if (tab.clicked()) {
            c.focusId(0);
            w.show_notes = notes;
            w.reveal = true;
        }
    }
    if (v.tool(c, "folder", w.keys.tip(c, "函数分组", .groups), !w.busy())) w.openDialog(.groups);
    if (v.tool(c, if (w.layouts.sidebar_right) "chevron.right" else "chevron.left", "收起函数列表", true)) w.layouts.toggle(w, c);
}

pub fn list(w: *W, c: *C) void {
    v.rule(c);
    if (w.book.rows.items.len == 0) {
        const empty = ui.div(c).column().grow().wFull().center().gap(12);
        defer empty.end();
        ui.icon(c, "bookmark", .{ .color = v.gold, .size = 22 });
        v.text(c, "尚无标注", 15, v.ink);
        v.text(c, c.print("{s} 改名  ·  {s} 注释  ·  {s} 书签", .{ w.keys.hint(.rename), w.keys.hint(.comment), w.keys.hint(.mark) }), 12, v.muted);
        return;
    }
    ui.key(c, "annotations");
    var rows = ui.list(c, .{ .count = w.book.rows.items.len, .row_height = 66 });
    defer rows.end();
    while (rows.next()) |i| {
        const n = w.book.rows.items[i];
        const active = n.address == w.note().address;
        ui.keyInt(c, n.address);
        const row = ui.div(c).row().h(66).wFull().px(14).gap(10).itemsCenter().bg(if (active) v.selected else v.panel).hover(v.hover).control();
        defer row.end();
        ui.icon(c, if (n.marked) "star.fill" else if (n.alias.len > 0) "pencil" else "square.and.pencil", .{ .color = if (n.marked) v.gold else v.blue, .size = 16 });
        const col = ui.div(c).column().grow().gap(5).clip();
        v.mono(c, c.print("0x{x:0>8}", .{n.address}), 12, if (active) v.mint else v.muted);
        const label = if (n.label.len > 0) n.label else if (n.comment.len > 0) n.comment else if (n.alias.len > 0) n.alias else c.print("书签 · +0x{x}", .{n.address -| n.owner});
        ui.text(c, label, .{ .color = v.ink, .size = 13, .truncate = .ellipsis });
        col.end();
        if (row.clicked()) {
            c.focusId(0);
            w.seekNote(n);
            return;
        }
    }
}

pub fn seek(w: *W, n: @import("notes.zig").Note) void {
    if (n.data) {
        if (!@import("globals.zig").locate(w, n.address, "")) w.navigate(.{ .address = n.address, .kind = .hex, .data_only = true });
        return;
    }
    var loc: @import("workspace.zig").Location = .{ .address = n.owner, .focus = n.address };
    for (w.functions(), 0..) |f, i| {
        if (f.address == n.owner) {
            loc.symbol = i;
            break;
        }
    }
    const assembly = w.pages.contains(.{ .kind = .assembly, .address = n.owner });
    if (!assembly or w.current.kind == .pseudocode) {
        if (w.pages.get(.{ .kind = .pseudocode, .address = n.owner })) |page| {
            if (page.sourceLine(n.address)) |line| {
                loc.kind = .pseudocode;
                w.navigate(loc);
                w.panels.code_line = line;
                w.source = .{ .reveal = line };
                return;
            }
        }
    }
    if (!assembly and n.address == n.owner and w.pages.contains(.{ .kind = .pseudocode, .address = n.owner })) loc.kind = .pseudocode;
    if (!assembly or w.current.kind == .graph) {
        if (w.pages.get(.{ .kind = .graph, .address = n.owner })) |page_graph| {
            outer: for (page_graph.blocks) |block| {
                for (block.instructions) |ins| {
                    if (ins.address != n.address) continue;
                    loc.kind = .graph;
                    break :outer;
                }
            }
        }
    }
    w.navigate(loc);
}

pub fn actions(w: *W, c: *C) void {
    if (!w.canAnnotate()) return;
    if (alias.available(w) and v.tool(c, "pencil", w.keys.tip(c, alias.title(w), .rename), true)) w.openDialog(.rename);
    if (v.tool(c, "square.and.pencil", w.keys.tip(c, "编辑注释", .comment), true)) w.openDialog(.comment);
    const marked = w.note().marked;
    const star = ui.div(c).size(30, 30).center().rounded(6).hover(v.hover).control().tooltip(w.keys.tip(c, if (marked) "移除书签" else "添加书签", .mark), .{});
    defer star.end();
    c.addA11y(star.index, .button, if (marked) "移除书签" else "添加书签", "", marked, true);
    ui.icon(c, if (marked) "star.fill" else "star", .{ .size = 16, .color = if (marked) v.gold else v.muted });
    if (star.clicked()) w.bookmark();
}

pub fn caption(w: *W, c: *C) void {
    if (!w.canAnnotate()) return;
    const n = w.note();
    if (n.comment.len == 0) return;
    const row = ui.div(c).row().h(34).wFull().px(16).itemsCenter().gap(10).bg(v.gold.alpha(0.075)).hover(v.hover).control().tooltip(n.comment, .{});
    defer row.end();
    v.mono(c, c.print("; 0x{x}", .{n.address}), 12, v.gold);
    ui.text(c, n.comment, .{ .size = 13, .color = v.gold, .truncate = .ellipsis });
    if (row.clicked()) {
        w.openDialog(.comment);
        w.comment_target = null;
        w.input.set(n.comment);
    }
}

pub fn applyNote(w: *W) bool {
    const text = @import("std").mem.trim(u8, w.input.text(), " \t\r\n");
    if (w.dialog == .local_label) return @import("local_label.zig").apply(w, text);
    if (w.dialog == .rename) return alias.apply(w, text);
    _ = @import("notes.zig").setComment(w, @import("inline_notes.zig").current(w), text) catch {
        w.dialog_error = "注释最多 4096 字节，不能含空字符。";
        return false;
    };
    return true;
}

pub fn edit(w: *W, c: *C) void {
    const local = w.dialog == .local_label;
    const rename = w.dialog == .rename;
    const field = ui.textField(c, &w.input, .{ .width = .fill, .mono = rename or local, .placeholder = if (local) "局部标签" else if (rename) "别名" else "输入注释" });
    if (field.changed) w.dialog_error = null;
    const hint = if (local) c.print("0x{x}  ·  {s}  ·  函数内唯一", .{ w.rename_target.?, w.book.name(w.symbol().?) }) else if (rename) alias.hint(w, c) else @import("inline_notes.zig").hint(w, c);
    ui.text(c, w.dialog_error orelse hint, .{ .size = 13, .color = if (w.dialog_error != null) v.red else v.muted, .truncate = .ellipsis });
    const buttons = ui.div(c).row().wFull().gap(10).itemsCenter().pt(8);
    defer buttons.end();
    if (v.button(c, "", if (local) "移除标签" else if (rename) "恢复原名" else "删除注释", "", false)) {
        w.input.clear();
        if (applyNote(w)) w.dismiss(c);
        return;
    }
    v.space(c);
    if (v.button(c, "", "应用", "Enter", true) or field.submitted) {
        if (applyNote(w)) w.dismiss(c) else w.input.focus();
    }
}
