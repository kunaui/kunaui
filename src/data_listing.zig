const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const Ins = @import("kuna.zig").Instruction;
const Saved = @import("data_defs.zig").Saved;
const text = @import("asm_text.zig");
const v = @import("style.zig");

// 只替换显示文本，地址、原字节与光标行号始终沿用反汇编快照。
pub const Row = struct {
    ins: Ins,
    data: bool = false,
    note: []const u8 = "",

    pub fn operands(r: Row, c: *ui.Context, style: ui.TextStyle, mark: ?ui.Span) void {
        var font = style;
        font.color = v.gold;
        text.label(c, r.ins.operands, font, mark);
    }

    pub fn caption(r: Row, c: *ui.Context) void {
        if (r.note.len > 0) v.mono(c, c.print("  ; {s}", .{r.note}), 12, v.purple);
    }
};

fn directive(d: Saved) []const u8 {
    return switch (d.kind.size()) {
        1 => "db",
        2 => "dw",
        4 => "dd",
        8 => "dq",
        else => unreachable,
    };
}

fn element(c: *ui.Context, d: Saved, raw: []const u8) []const u8 {
    const val = d.value(c, raw);
    if (d.kind != .char) return val;
    if (std.mem.eql(u8, val, "'")) return "'\\''";
    if (std.mem.eql(u8, val, "\\")) return "'\\\\'";
    return c.print("'{s}'", .{val});
}

// d.page 是保存时的缓存键，不能用当前函数起点代替。
fn values(w: *const W, c: *ui.Context, d: Saved, first: usize, end: usize) []const u8 {
    const page = w.pages.get(.{ .kind = .hex, .address = d.page }).?;
    const stride = d.kind.size() * 2;
    const raw = page.hex[(d.address - page.start) * 2 + first * stride ..];
    if (first + 1 == end) return element(c, d, raw[0..stride]);
    var buf: std.Io.Writer.Allocating = .init(c.alloc());
    for (0..end - first) |i| {
        if (i != 0) buf.writer.writeAll(", ") catch @panic("OOM");
        buf.writer.writeAll(element(c, d, raw[i * stride ..][0..stride])) catch @panic("OOM");
    }
    return buf.written();
}

fn covered(d: Saved, ins: Ins) bool {
    return d.address <= ins.address and d.last() >= ins.address and d.last() - ins.address >= ins.bytes.len / 2 - 1;
}

pub fn isData(w: *const W, ins: Ins) bool {
    if (ins.bytes.len < 2) return false;
    return covered((w.data_defs.at(ins.address) orelse return false).*, ins);
}

fn describe(w: *const W, c: *ui.Context, entries: []const Saved, start: u64, last: u64, preview: bool) []const u8 {
    var output: std.Io.Writer.Allocating = .init(c.alloc());
    for (entries, 0..) |d, i| {
        if (d.address > last) break;
        if (preview and i == 2) {
            output.writer.writeAll(" …") catch @panic("OOM");
            break;
        }
        const size = d.kind.size();
        const first = (start -| d.address) / size;
        const end = (@min(last, d.last()) - d.address) / size + 1;
        const limit = if (preview) @min(first + 3, end) else end;
        const addr = d.address + first * size;
        const vals = values(w, c, d, first, limit);
        output.writer.print("{s}0x{x} · {s} {s}{s} · {s}", .{ if (i == 0) "" else "  ; ", addr, directive(d), vals, if (limit < end) ", …" else "", d.label(c) }) catch @panic("OOM");
        if (addr > start or (preview and addr == start)) {
            const comment = w.book.at(addr).comment;
            if (comment.len > 0) output.writer.print(" · {s}", .{comment}) catch @panic("OOM");
        }
    }
    return output.written();
}

pub fn gap(w: *const W, c: *ui.Context, start: u64, size: u64) []const u8 {
    return describe(w, c, w.data_defs.from(start), start, start + (size - 1), true);
}

pub fn row(w: *const W, c: *ui.Context, ins: Ins) Row {
    const original: Row = .{ .ins = ins };
    const entries = w.data_defs.from(ins.address);
    if (entries.len == 0 or ins.bytes.len < 2) return original;
    const last = ins.address +| (ins.bytes.len / 2 - 1);
    const d = entries[0];
    if (d.address > last) return original;
    // 部分覆盖仍显示原指令，并标明每项数据的真实起点。
    if (!covered(d, ins)) return .{ .ins = ins, .note = describe(w, c, entries, ins.address, last, false) };
    const size = d.kind.size();
    const offset = ins.address - d.address;
    const first = offset / size;
    const end = (last - d.address) / size + 1;
    var shown = ins;
    if (offset % size != 0) {
        // 跨行元素只声明一次，续行保留可选的原地址和数值。
        shown.mnemonic = ";";
        shown.operands = c.print("0x{x}+{d} · {s} {s}", .{ d.address + first * size, offset % size, directive(d), values(w, c, d, first, end) });
    } else {
        shown.mnemonic = directive(d);
        shown.operands = values(w, c, d, first, end);
    }
    return .{ .ins = shown, .data = true, .note = d.label(c) };
}
