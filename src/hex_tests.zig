const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const kuna = @import("kuna.zig");
const a = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const sample = "4142434445464748494a4b4c4d4e4f50" ++ "5152535455565758595a00ff80";

fn setup(s: *State, t: *ui.Tester, data: []const u8) !void {
    try t.init(a, .init(s, State.view), .{ .width = 1280, .height = 800, .scale = 1 });
    errdefer t.deinit();
    const w = &s.workspace;
    w.inventory = try kuna.Snapshot.restore(a, .{ .path = "bytes.bin", .kind = .functions },
        \\{"functions":[{"name":"hex_range","address":4096,"size":4096}]}
    );
    const payload = try std.json.Stringify.valueAlloc(a, .{ .start = 4096, .hex = data }, .{});
    defer a.free(payload);
    const page = try kuna.Snapshot.restore(a, .{ .path = "bytes.bin", .kind = .hex, .address = 4096 }, payload);
    w.pages.put(a, .{ .kind = .hex, .address = 4096 }, page) catch |err| {
        page.destroy();
        return err;
    };
    w.offline = true;
    w.filter();
    w.navigate(.{ .kind = .hex, .symbol = 0, .address = 4096 });
    t.settle(0.2);
}

fn point(t: *ui.Tester, label: []const u8) !ui.Point {
    const rect = t.findText(label) orelse return error.MissingByte;
    return .{ .x = rect.x + rect.w / 2, .y = rect.y + rect.h / 2 };
}

fn drag(t: *ui.Tester, start: []const u8, end: []const u8) !void {
    const from = try point(t, start);
    const to = try point(t, end);
    t.drag(from.x, from.y, to.x, to.y);
    t.settle(0.1);
}

fn copy(t: *ui.Tester, bytes: []const u8) !void {
    try expect(t.shortcut(.{ .key = 'c', .ctrl = true }));
    try equal(bytes, t.clipboard.items);
}

test "十六进制 · 跨行拖选、ASCII 反选与右键复制保留原锚点" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t, sample);
    defer t.deinit();
    const w = &state.workspace;
    try drag(&t, "4f", "53");
    try expect(w.panels.byte == 0x1012 and t.hasText("已选 5 B") and t.hasText("0x100e"));
    try copy(&t, "4f50515253");
    try drag(&t, "X", "M");
    try expect(w.panels.byte == 0x100c and t.hasText("已选 12 B"));
    try copy(&t, "4d4e4f505152535455565758");
    const middle = try point(&t, "51");
    t.rightClick(middle.x, middle.y);
    try expect(t.hasText("复制选区字节") and t.hasText("复制地址"));
    try t.clickText("复制选区 ASCII");
    try equal("MNOPQRSTUVWX", t.clipboard.items);
    t.secondaryClick(middle.x, middle.y);
    try copy(&t, "4d4e4f505152535455565758");
    try expect(w.menu == null and w.panels.byte == 0x100c);
    try expect(t.shortcut(.{ .key = ui.Shortcut.right, .shift = true }));
    try copy(&t, "4e4f505152535455565758");
    const outside = try point(&t, "ff");
    t.rightClick(outside.x, outside.y);
    try expect(!t.hasText("复制选区字节"));
    try t.clickText("复制字节");
    try equal("ff", t.clipboard.items);
    try copy(&t, sample);
}

test "十六进制 · 方向键扩选随窄屏换行，Esc 保留光标，全选止于末字节" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t, sample);
    defer t.deinit();
    const w = &state.workspace;
    try t.clickText("44");
    t.setMods(.{ .shift = true });
    try t.clickText("47");
    t.key(.left);
    t.setMods(.{});
    try copy(&t, "444546");
    t.resize(390, 720);
    t.settle(0.2);
    try expect(t.shortcut(.{ .key = ui.Shortcut.down, .shift = true }));
    try expect(w.panels.byte == 0x100d);
    try copy(&t, "4445464748494a4b4c4d4e");
    try expect(t.shortcut(.{ .key = ui.Shortcut.up, .shift = true }));
    try copy(&t, "444546");
    t.key(.escape);
    try expect(w.panels.byte == 0x1005 and !t.containsText("已选 "));
    try copy(&t, sample);
    try expect(t.shortcut(.{ .key = 'a', .ctrl = true }));
    try expect(t.hasText("已选 29 B") and w.panels.byte == 0x101c);
    try copy(&t, sample);
    try expect(t.shortcut(.{ .key = ui.Shortcut.left, .shift = true }));
    try copy(&t, sample[0 .. sample.len - 2]);
    t.key(.right);
    try expect(w.panels.byte == 0x101c and !t.hasText("已选 28 B"));
    try drag(&t, "ff", "57");
    try copy(&t, "5758595a00ff");
    w.navigate(.{ .kind = .hex, .symbol = 0, .address = 4096, .byte = 4097, .focus = 4097 });
    t.frame();
    try copy(&t, sample);
}

test "十六进制 · 检查器按选区起点解读大小端整数、浮点、字符和页尾" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    const data = "ff800000c03f000000000000f83f4b554e417e";
    try setup(&state, &t, data);
    defer t.deinit();
    try expect(t.shortcut(.{ .key = 'j', .ctrl = true, .alt = true }));
    t.settle(0.2);
    try expect(t.hasText("255") and t.hasText("-1") and t.hasText("33023") and t.hasText("-32513"));
    try t.clickText("大端");
    try expect(t.hasText("65408") and t.hasText("-128"));
    try t.clickText("65408");
    try equal("65408", t.clipboard.items);
    try drag(&t, "80", "ff");
    try expect(t.hasText("选区不足") and t.hasText("-128") and t.hasText("已选 2 B"));
    try copy(&t, "ff80");
    try t.clickText("小端");
    try t.clickText("80");
    t.key(.right);
    var buf: [32]u8 = undefined;
    const real = try std.fmt.bufPrint(&buf, "{e}", .{@as(f32, 1.5)});
    try expect(t.hasText(real));
    try t.clickText("c0");
    t.key(.right);
    t.key(.right);
    try t.clickText(real);
    try equal(real, t.clipboard.items);
    try t.clickText("4b");
    try expect(t.hasText("KUNA~") and t.hasText("页尾不足"));
    try t.clickText("KUNA~");
    try equal("KUNA~", t.clipboard.items);
    t.resize(390, 720);
    t.settle(0.2);
    try t.clickText("7e");
    try expect(t.hasText("页尾不足") and t.hasText("126") and t.hasText("~"));
    try t.clickText("大端");
    try t.clickText("数据解释器");
    try expect(!t.hasText("字节序"));
    try copy(&t, data);
}

test "十六进制 · 拖出视口自动滚动，释放后停稳且保留可复制的跨屏范围" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    var data: [4096]u8 = @splat('0');
    @memcpy(data[0..sample.len], sample);
    try setup(&state, &t, &data);
    defer t.deinit();
    const w = &state.workspace;
    const start = try point(&t, "43");
    t.down(start.x, start.y);
    t.move(start.x, t.size.h - 1);
    const first = w.panels.byte.?;
    t.advance(0.55);
    t.up();
    const last = w.panels.byte.?;
    try expect(last > first and !t.hasText("00001000"));
    t.moveTo(1, 1);
    t.advance(1.5);
    try expect(w.panels.byte == last and !t.ctx.animating and t.ctx.frame_in == null);
    try copy(&t, data[4 .. (last - 4096 + 1) * 2]);
    t.scroll(start.x, start.y + 60, 3000);
    t.settle(0.2);
    try expect(t.hasText("00001000"));
    try copy(&t, data[4 .. (last - 4096 + 1) * 2]);
}
