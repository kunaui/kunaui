const std = @import("std");
const ui = @import("nanoui").ui;
const C = ui.Context;
const W = @import("workspace.zig").Workspace;
const types = @import("il2cpp_types.zig");
const Method = @import("il2cpp_symbols.zig").Method;
const v = @import("style.zig");

pub fn offsetText(c: *C, f: types.Field) []const u8 {
    if (f.offset) |offset| return c.print("{s}  +0x{x}", .{ f.label(), offset });
    return f.label();
}

pub fn signature(c: *C, text: []const u8) void {
    const bar = ui.div(c).row().wFull().rounded(6).px(9).py(5).gap(8).itemsCenter().bg(v.mint.alpha(0.08));
    defer bar.end();
    const content = ui.div(c).column().w(0).grow().clip().tooltip(text, .{});
    ui.text(c, text, .{ .size = 13, .mono = true, .color = v.mint, .wrap = true, .max_lines = 3 });
    content.end();
    if (v.tool(c, "doc.on.doc", "复制托管签名", true)) c.clipboard.write(c.clipboard.ctx, text);
}

// 不把托管参数强套到包含隐藏参数的原生调用约定上。
pub fn source(w: *W, c: *C, address: u64) void {
    const methods = w.book.managed.at(address);
    if (methods.len == 0 or (methods.len == 1 and methods[0].signature.len == 0)) return;
    const unique = methods.len == 1;
    const title = if (unique) methods[0].signature else c.print("{d} 个方法共享此入口 · 查看各自签名", .{methods.len});
    const row = ui.div(c).row().wFull().h(34).px(10).itemsCenter().gap(8).bg(v.mint.alpha(0.06));
    defer row.end();
    const button = ui.div(c).row().w(0).grow().h(28).gap(9).itemsCenter().rounded(5).control().hover(v.hover).tooltip(title, .{});
    v.text(c, "IL2CPP", 11, v.mint);
    ui.text(c, title, .{ .mono = unique, .color = v.ink, .size = 13, .truncate = .ellipsis });
    if (button.clicked()) {
        w.openDialog(.il2cpp);
        if (w.dialog == .il2cpp) w.il2cpp.symbols.show(w, address);
    }
    button.end();
    if (unique and v.tool(c, "doc.on.doc", "复制托管签名", true)) c.clipboard.write(c.clipboard.ctx, title);
}

pub fn fields(c: *C, method: Method) void {
    const panel = ui.div(c).column().wFull().grow().rounded(8).bg(v.bg).clip();
    defer panel.end();
    var items = ui.list(c, .{ .count = method.fields.len, .row_height = 42 });
    defer items.end();
    while (items.next()) |j| {
        const field = method.fields[j];
        const decl = if (field.declaration.len != 0) field.declaration else c.print("字段 #{d}", .{j});
        const offset = offsetText(c, field);
        ui.keyInt(c, j);
        const row = ui.div(c).row().wFull().h(42).px(10).gap(10).itemsCenter().control().hover(v.hover).tooltip(decl, .{});
        defer row.end();
        const storage = ui.div(c).row().w(116).clip();
        v.mono(c, offset, 12, if (field.storage == .instance or field.storage == .value) v.mint else v.gold);
        storage.end();
        ui.text(c, decl, .{ .size = 13, .mono = true, .color = v.ink, .truncate = .ellipsis });
        if (row.clicked()) c.clipboard.write(c.clipboard.ctx, c.print("{s}\t{s}", .{ offset, decl }));
    }
}
