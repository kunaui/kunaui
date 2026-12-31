const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const Note = @import("notes.zig").Note;
const Snapshot = @import("kuna.zig").Snapshot;
const v = @import("style.zig");

pub const Target = struct { address: u64, line: usize };
pub const width = 640;

// 开始编辑时固定地址，无映射行不会继承上次选中的指令。
pub fn target(w: *const W) ?Target {
    if (w.current.kind != .pseudocode) return null;
    const p = w.page() orelse return null;
    const line = w.panels.code_line orelse return null;
    const addr = @import("pseudocode.zig").mapping(p, line, w.selected_address) orelse return null;
    return .{ .address = addr, .line = line };
}

pub fn current(w: *const W) Note {
    const selected = w.comment_target orelse return w.note();
    return at(w, selected.address);
}

pub fn at(w: *const W, address: u64) Note {
    var n = w.book.at(address);
    if (n.alias.len == 0) n.owner = w.current.address;
    return n;
}

pub fn hint(w: *const W, c: *ui.Context) []const u8 {
    if (w.current.kind != .pseudocode) return c.print("0x{x} · 留空删除注释", .{w.note().address});
    if (w.comment_target) |sel| return c.print("第 {d} 行 · 指令 0x{x} · 与反汇编共享", .{ sel.line + 1, sel.address });
    if (target(w) != null) return c.print("函数注释 0x{x} · 留空删除注释", .{w.current.address});
    return c.print("无指令映射 · 函数注释 0x{x}", .{w.current.address});
}

fn append(out: *std.Io.Writer, n: Note) !void {
    try out.print("0x{x}  ", .{n.address});
    var lines = std.mem.tokenizeAny(u8, n.comment, "\r\n");
    var first = true;
    while (lines.next()) |part| {
        if (!first) try out.writeAll(" · ");
        first = false;
        try out.writeAll(part);
    }
}

// 同一行可对应多条指令。选中地址优先，保留其余注释。
fn suffix(w: *const W, c: *ui.Context, page: *const Snapshot, line: usize) []const u8 {
    if (w.book.rows.items.len == 0) return "";
    const addresses = page.sourceAddresses(line);
    var out = std.Io.Writer.Allocating.init(c.alloc());
    const selected = w.panels.code_line == line and page.sourceSlot(line, w.selected_address) != null;
    if (selected) {
        const n = w.book.at(w.selected_address);
        if (n.comment.len != 0) append(&out.writer, n) catch @panic("OOM");
    }
    for (addresses) |address| {
        if (selected and address == w.selected_address) continue;
        const n = w.book.at(address);
        if (n.comment.len == 0) continue;
        if (out.written().len > 0) out.writer.writeAll("    ·    ") catch @panic("OOM");
        append(&out.writer, n) catch @panic("OOM");
    }
    return out.written();
}

pub fn draw(w: *const W, c: *ui.Context, page: *const Snapshot, line: usize) void {
    const text = suffix(w, c, page, line);
    if (text.len == 0) return;
    if (page.folds.hidden(line) != 0) ui.div(c).w(158).end();
    const box = ui.div(c).row().pl(18).maxW(width).clip().tooltip(text, .{});
    defer box.end();
    var style = w.fonts.active.source.style();
    style.color = v.gold;
    style.truncate = .ellipsis;
    ui.text(c, c.print("// {s}", .{text}), style);
}

pub fn copyLine(w: *const W, c: *ui.Context, page: *const Snapshot, i: usize) []const u8 {
    const line = @import("pseudocode.zig").lineText(w, c, page, i, null);
    const text = suffix(w, c, page, i);
    if (text.len == 0) return line;
    return c.print("{s}  // {s}{s}", .{ line, text, if (std.mem.endsWith(u8, text, "\\")) " " else "" });
}
