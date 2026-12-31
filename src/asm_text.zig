const std = @import("std");
const ui = @import("nanoui").ui;
const v = @import("style.zig");
const Instruction = @import("kuna.zig").Instruction;
const C = ui.Context;

pub const Column = enum(u2) { address, bytes, mnemonic, operands };
const Point = struct { field: Column, offset: usize };

fn fields(c: *C, ins: Instruction, bytes: bool) [4][]const u8 {
    return .{ c.print("{x:0>8}", .{ins.address}), if (bytes) ins.bytes else "", ins.mnemonic, ins.operands };
}

// 用实际字体量前缀，避免按字节截断 UTF-8。
fn caret(c: *C, text: []const u8, style: ui.TextStyle, x: f32) usize {
    if (x <= 0) return 0;
    var lo: usize = 0;
    var hi = text.len;
    while (lo < hi) {
        var mid = lo + (hi - lo) / 2;
        while (mid > lo and text[mid] & 0xc0 == 0x80) mid -= 1;
        var next = mid + 1;
        while (next < hi and text[next] & 0xc0 == 0x80) next += 1;
        const left = ui.measureText(c, text[0..mid], style, null).w;
        const right = ui.measureText(c, text[0..next], style, null).w;
        if (x < (left + right) / 2) hi = mid else lo = next;
    }
    return lo;
}

pub const Drag = struct {
    start: f32,
    origins: [4]?f32 = @splat(null),
    bytes: bool,

    pub fn record(d: *Drag, c: *C, col: Column, id: u64) void {
        const r = c.rects.get(id) orelse return;
        d.origins[@backingInt(col)] = r.x + (if (col == .operands) @as(f32, 0) else 12);
    }

    fn point(d: Drag, c: *C, cells: [4][]const u8, style: ui.TextStyle, x: f32) ?Point {
        var result: ?Point = null;
        for (cells, d.origins, 0..) |text, origin, i| {
            if (text.len == 0) continue;
            const left = origin orelse return null;
            const font: ui.TextStyle = if (i < 2) .{ .size = 12, .mono = true } else style;
            const col: Column = @fromBackingInt(@intCast(i));
            if (x <= left) return result orelse .{ .field = col, .offset = 0 };
            const width = ui.measureText(c, text, font, null).w;
            if (x < left + width) return .{ .field = col, .offset = caret(c, text, font, x - left) };
            result = .{ .field = col, .offset = text.len };
        }
        return result;
    }

    pub fn select(d: Drag, c: *C, ins: Instruction, style: ui.TextStyle) ?Slice {
        const x = c.input.mouse.x;
        if (@abs(x - d.start) < 3) return null;
        const cells = fields(c, ins, d.bytes);
        var first = d.point(c, cells, style, @min(x, d.start)) orelse return null;
        const last = d.point(c, cells, style, @max(x, d.start)) orelse return null;
        // 空白处起选时从下一列首字符开始。
        while (first.field != last.field and first.offset == cells[@backingInt(first.field)].len) {
            first = .{ .field = @fromBackingInt(@intCast(@backingInt(first.field) + 1)), .offset = 0 };
        }
        if (std.meta.eql(first, last)) return null;
        return .{ .first = first, .last = last, .bytes = d.bytes };
    }
};

pub const Slice = struct {
    first: Point,
    last: Point,
    bytes: bool,

    pub fn span(s: Slice, col: Column, n: usize) ?ui.Span {
        const i = @backingInt(col);
        if (i < @backingInt(s.first.field) or i > @backingInt(s.last.field) or (!s.bytes and col == .bytes)) return null;
        const start = if (col == s.first.field) s.first.offset else 0;
        const end = if (col == s.last.field) s.last.offset else n;
        if (end <= start or end > n) return null;
        return .{ .start = @intCast(start), .end = @intCast(end), .background = v.accent.alpha(0.36) };
    }

    pub fn text(s: Slice, c: *C, ins: Instruction) []const u8 {
        if (s.first.field == s.last.field) {
            const str = switch (s.first.field) {
                .address => c.print("{x:0>8}", .{ins.address}),
                .bytes => ins.bytes,
                .mnemonic => ins.mnemonic,
                .operands => ins.operands,
            };
            return str[s.first.offset..s.last.offset];
        }
        var result: std.Io.Writer.Allocating = .init(c.alloc());
        for (fields(c, ins, s.bytes), 0..) |str, i| {
            const mark = s.span(@fromBackingInt(@intCast(i)), str.len) orelse continue;
            if (result.written().len != 0) result.writer.writeByte(if (i == 3) ' ' else '\t') catch @panic("OOM");
            result.writer.writeAll(str[mark.start..mark.end]) catch @panic("OOM");
        }
        return result.written();
    }
};

pub fn label(c: *C, text: []const u8, style: ui.TextStyle, mark: ?ui.Span) void {
    if (mark) |span| ui.richText(c, text, &.{span}, style) else ui.text(c, text, style);
}
