const std = @import("std");
const mem = std.mem;
const ui = @import("nanoui").ui;
const v = @import("style.zig");
const kuna = @import("kuna.zig");
const W = @import("workspace.zig").Workspace;
const ws = " \t\r\n";

pub fn original(page: *const kuna.Snapshot, line: usize) []const u8 {
    return mem.trim(u8, page.lines[line], ws);
}

pub fn constantReturn(page: *const kuna.Snapshot, line: usize, text: []const u8) bool {
    const Statement = @import("arm_site.zig").Statement;
    const old = Statement.parse(page.lines[line]) catch return false;
    const new = Statement.parse(text) catch return false;
    if (!mem.eql(u8, old.lhs, "return") or !mem.eql(u8, new.lhs, "return")) return false;
    _ = std.fmt.parseInt(i128, new.rhs, 0) catch return false;
    return true;
}

pub fn editCaret(w: *const W, page: *const kuna.Snapshot, line: usize) ?usize {
    const column = blk: {
        if (w.source.caret) |hit| {
            if (hit.generation == page.generation and hit.line == line) break :blk hit.column;
        }
        const token = w.source.token orelse return null;
        const row = page.index.row(line);
        if (row.len == 0) return null;
        const start = page.index.starts[line];
        if (token < start or token - start >= row.len) return null;
        var offset: usize = 0;
        for (row[0 .. token - start]) |t| offset += t.text.len;
        break :blk offset;
    };
    const raw = page.lines[line];
    const indent = raw.len - mem.trimStart(u8, raw, ws).len;
    return @min(column -| indent, original(page, line).len);
}

// Preserve the exact F5 text outside the statement, including indentation and CRLF.
pub fn replace(a: mem.Allocator, page: *const kuna.Snapshot, line: usize, text: []const u8) ![]u8 {
    if (line >= page.lines.len or mem.findAny(u8, text, "\r\n") != null) return error.UnsupportedStatement;
    var rows = mem.splitScalar(u8, page.code, '\n');
    for (0..line) |_| _ = rows.next() orelse return error.SourceChanged;
    const row = rows.next() orelse return error.SourceChanged;
    const old = mem.trim(u8, row, ws);
    if (old.len == 0 or !mem.eql(u8, old, original(page, line))) return error.UnprovenMapping;
    const start = @intFromPtr(old.ptr) - @intFromPtr(page.code.ptr);
    if (page.code.len - old.len + text.len > @import("method_compile.zig").max_code) return error.MethodTooLong;
    return mem.concat(a, u8, &.{ page.code[0..start], text, page.code[start + old.len ..] });
}

pub fn beginPreview(w: *W, line: usize, text: []const u8, caret: usize) void {
    w.openDialog(.pseudo_patch);
    if (w.dialog != .pseudo_patch) return;
    const s = &w.arm_edit.expression;
    // A freshly lifted line no longer indexes the original CFG or the stored draft.
    const visible = w.page().?;
    if (visible.patch_origin != null) {
        const updated = replace(w.engine.gpa, visible, line, mem.trim(u8, text, ws)) catch {
            w.dialog_error = "此行无法应用，请在编辑稿中修改。";
            return;
        };
        defer w.engine.gpa.free(updated);
        if (mem.eql(u8, updated, visible.code)) return;
        w.input.set(updated);
        s.pending_line = true;
        return;
    }
    s.line_number = line;
    s.pending_line = true;
    w.input.set(text);
    w.input.want_selection = null;
    w.input.want_caret = @min(caret, text.len);
    w.input.focus();
}

pub fn field(w: *W, c: *ui.Context, page: *const kuna.Snapshot, line: usize) bool {
    const box = ui.div(c).column().wFull().gap(8).rounded(6).bg(v.bg).p(10);
    defer box.end();
    v.text(c, c.print("第 {d} 行 · 原文", .{line + 1}), 13, v.muted);
    ui.text(c, original(page, line), .{ .size = 14, .mono = true, .color = v.ink, .truncate = .ellipsis });
    const result = ui.textField(c, &w.input, .{ .width = .fill, .mono = true, .label = "修改当前行", .size = 14 });
    w.arm_edit.expression.caret = result.caret;
    if (result.submitted) w.arm_edit.expression.pending_line = true;
    return result.changed;
}

fn instruction(c: *ui.Context, ins: kuna.Instruction) void {
    v.mono(c, c.print("0x{x}    {s}    {s} {s}", .{ ins.address, ins.bytes, ins.mnemonic, ins.operands }), 13, v.ink);
}

pub fn originalPreview(w: *W, c: *ui.Context, page: *const kuna.Snapshot, line: ?usize) void {
    const assembly = w.originalPage(.assembly);
    const graph = w.cached(.graph);
    const box = ui.div(c).column().wFull().h(146).bg(v.bg).rounded(6).p(8).gap(4).clip();
    defer box.end();
    v.text(c, "原始汇编 · 只读", 13, v.mint);
    if (line) |i| {
        const addresses = page.sourceAddresses(i);
        const list = ui.div(c).column().wFull().grow().scrollY();
        defer list.end();
        var found = false;
        for (addresses) |address| {
            if (assembly) |p| if (p.instructionAt(address)) |idx| {
                if (p.instructions[idx].address == address) {
                    instruction(c, p.instructions[idx]);
                    found = true;
                    continue;
                }
            };
            if (graph) |g| outer: for (g.blocks) |block| {
                for (block.instructions) |ins| if (ins.address == address) {
                    instruction(c, ins);
                    found = true;
                    break :outer;
                };
            };
        }
        if (!found) v.text(c, "该行没有可显示的指令映射。", 13, v.muted);
        return;
    }
    const instructions = if (assembly) |p| p.instructions else if (graph) |g| blk: {
        for (g.blocks) |b| if (b.start == page.request.address) break :blk b.instructions;
        break :blk &.{};
    } else &.{};
    if (instructions.len == 0) return v.text(c, "暂无可显示的原始指令。", 13, v.muted);
    if (assembly == null or assembly.?.truncated) v.text(c, if (assembly == null) "仅显示入口块" else "仅显示已加载的指令", 12, v.muted);
    var rows = ui.list(c, .{ .count = instructions.len, .row_height = 20, .height = .{ .px = 88 } });
    defer rows.end();
    while (rows.next()) |i| {
        ui.keyInt(c, i);
        instruction(c, instructions[i]);
    }
}
