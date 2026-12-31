const std = @import("std");
const ui = @import("nanoui").ui;
const v = @import("style.zig");
const Endian = std.builtin.Endian;

pub const width = 242;
const preview = 16;
pub const numeric_types = .{ u8, i8, u16, i16, u32, i32, u64, i64, f32, f64 };
const Field = struct { label: []const u8, value: ?[]const u8 };

pub fn number(c: *ui.Context, comptime T: type, bytes: []const u8, endian: Endian) Field {
    const label = @typeName(T);
    if (bytes.len < @sizeOf(T)) return .{ .label = label, .value = null };
    const Raw = if (T == f32) u32 else if (T == f64) u64 else T;
    const bits = std.mem.readInt(Raw, bytes[0..@sizeOf(T)], endian);
    const value: T = @bitCast(bits);
    return .{ .label = label, .value = if (@typeInfo(T) == .float) c.print("{e}", .{value}) else c.print("{d}", .{value}) };
}

pub fn character(c: *ui.Context, ch: u8) []const u8 {
    return switch (ch) {
        0 => "\\0",
        '\n' => "\\n",
        '\r' => "\\r",
        '\t' => "\\t",
        ' ' => "\\x20",
        else => if (std.ascii.isPrint(ch)) c.print("{c}", .{ch}) else c.print("\\x{X:0>2}", .{ch}),
    };
}

fn order(c: *ui.Context, current: *Endian, choice: Endian, label: []const u8) void {
    const active = current.* == choice;
    const btn = ui.div(c).row().h(22).px(8).itemsCenter().rounded(4).bg(if (active) v.selected else v.elevated).hover(v.hover).control();
    defer btn.end();
    v.text(c, label, 12, if (active) v.mint else v.muted);
    if (btn.clicked()) {
        c.focusId(0);
        current.* = choice;
    }
}

fn entry(c: *ui.Context, field: Field, missing: []const u8) void {
    ui.key(c, field.label);
    const row = ui.div(c).row().w(0).grow().h(24).itemsCenter().px(5).gap(4).rounded(4).clip();
    defer row.end();
    v.mono(c, field.label, 11, v.blue);
    v.space(c);
    if (field.value) |value| {
        _ = row.hover(v.hover).control().tooltip(c.print("点击复制 · {s}", .{value}), .{});
        ui.text(c, value, .{ .mono = true, .size = 12, .color = v.ink, .truncate = .ellipsis });
        if (row.clicked()) c.clipboard.write(c.clipboard.ctx, value);
    } else v.text(c, missing, 11, v.faint);
}

/// 有选区时只解读选区内的字节，无选区时从光标读到页尾。
pub fn view(c: *ui.Context, endian: *Endian, data: []const u8, selection: bool, side: bool, available: f32, height: f32) void {
    const paired = !side and available >= 350;
    // 给完整的 64 位数值和浮点指数留出一整行。
    const wide_values = paired and available < 460;
    const desired: f32 = if (!paired) 328 else if (wide_values) 228 else 184;
    const size = @min(desired, @max(36, height * 0.5), @max(0, height - 80));
    ui.key(c, "hex-inspector");
    const box = if (side) ui.div(c).column().w(width).hFull() else ui.div(c).column().wFull().h(size);
    defer box.end();
    _ = box.bg(v.panel).clip().scrollY().px(7).py(3);
    {
        const line = ui.div(c).row().itemsCenter().h(29).wFull().gap(4);
        defer line.end();
        v.text(c, "字节序", 12, v.muted);
        order(c, endian, .little, "小端");
        order(c, endian, .big, "大端");
        v.space(c);
        v.text(c, "点击复制", 11, v.faint);
    }
    v.rule(c);
    if (data.len == 0) {
        v.text(c, "光标不在本页", 12, v.muted);
        return;
    }
    var buf: [preview]u8 = undefined;
    const bytes = std.fmt.hexToBytes(&buf, data[0..@min(data.len, preview * 2)]) catch unreachable;
    var fields: [12]Field = undefined;
    inline for (numeric_types, 0..) |T, i| {
        fields[i] = number(c, T, bytes, endian.*);
    }
    fields[10] = .{ .label = "char", .value = character(c, bytes[0]) };
    for (bytes) |*ch| {
        if (!std.ascii.isPrint(ch.*)) ch.* = '.';
    }
    fields[11] = .{ .label = if (data.len > preview * 2) "ASCII…" else "ASCII", .value = c.print("{s}", .{bytes}) };
    var i: usize = 0;
    while (i < fields.len) {
        const columns: usize = if (paired and !(wide_values and i >= 6 and i < 10)) 2 else 1;
        const line = ui.div(c).row().h(24).wFull().gap(8);
        defer line.end();
        for (fields[i..][0..columns]) |field| entry(c, field, if (selection) "选区不足" else "页尾不足");
        i += columns;
    }
}
