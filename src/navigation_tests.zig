const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";

test {
    _ = @import("interaction_tests.zig");
    _ = @import("menu_tests.zig");
    _ = @import("tree_tests.zig");
    _ = @import("function_nav_tests.zig");
    _ = @import("virtual_call_tests.zig");
    _ = @import("asm_comment_tests.zig");
    _ = @import("type_picker_tests.zig");
    _ = @import("block_history_tests.zig");
}

test "循环边绕过基本块，间接跳转单列目标" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const layout = try @import("graph_layout.zig").build(a, a, &.{
        .{ .start = 0x1000, .instructions = &.{.{ .address = 0x1000, .mnemonic = "JNZ", .bytes = "75fe", .operands = "0x1000" }}, .successors = &.{
            .{ .kind = "branch", .target = 0x1000 }, .{ .kind = "fallthrough", .target = 0x1002 },
        } },
        .{ .start = 0x1002, .instructions = &.{.{ .address = 0x1002, .mnemonic = "JMP", .bytes = "ffe0", .operands = "RAX" }}, .successors = &.{.{ .kind = "indirect" }} },
    }, 8);
    const first = layout.nodes[0].rect;
    const loop = layout.links[0];
    try expect(loop.from == loop.to and loop.kind == .taken);
    try expect(loop.points[2].x < first.x or loop.points[2].x > first.x + first.w);
    try expect(loop.points[1].y > first.y + first.h and loop.points[4].y < first.y);
    try expect(layout.links[1].kind == .fallthrough and layout.nodes[1].rect.y > first.y + first.h);
    try expect(layout.links[2].to == 2 and layout.nodes[2].target == null);
}

test "汇编和图形跟随分支、常量与间接调用槽" {
    var state = State.init(std.testing.allocator, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    w.open(sample);
    try finish(&state, &t);
    try expect(w.jump("joined"));
    try finish(&state, &t);
    try t.clickText("0000100a");
    t.key(.enter);
    try finish(&state, &t);
    try expect(w.selected_address == 0x1011 and w.current.kind == .assembly);
    t.key(.escape);
    try expect(w.selected_address == 0x100a);
    try t.clickText("loc_1011");
    t.settle(0.1);
    try expect(w.selected_address == 0x1011);
    t.key(.escape);
    t.typeText(" ");
    try finish(&state, &t);
    t.key(.enter);
    try expect(w.current.kind == .graph and w.selected_address == 0x1011);
    t.key(.escape);
    try expect(w.current.kind == .graph and w.selected_address == 0x100a);
    t.settle(0.1);
    try t.clickText("真分支");
    t.settle(0.1);
    try expect(w.selected_address == 0x1011);
    t.key(.escape);
    t.settle(0.1);
    try expect(w.selected_address == 0x100a);
    try t.clickText("假分支");
    t.settle(0.1);
    try expect(w.selected_address == 0x100c);
    t.key(.escape);
    try expect(w.selected_address == 0x100a);
    t.typeText(" ");
    try finish(&state, &t);
    try t.clickText("0000100c");
    const count = w.length;
    t.key(.enter);
    try expect(w.selected_address == 0x100c and w.length == count);
    const data = t.findText("RDX,[0x2000]") orelse return error.MissingDataOperand;
    t.doubleClick(data.x + 12, data.y + 7);
    try finish(&state, &t);
    try expect(w.current.data_only and w.current.kind == .hex and std.mem.startsWith(u8, w.page().?.hex, "737461747573"));
    t.key(.escape);
    try expect(w.selected_address == 0x1013);
    t.resize(390, 680);
    t.settle(0.2);
    const slot = t.findText("error") orelse return error.MissingImport;
    try expect(slot.x + slot.w <= 390);
    try t.clickText("error");
    try finish(&state, &t);
    try expect(w.current.kind == .hex and w.page().?.start == 0x3fe0);
    t.key(.escape);
    try expect(w.selected_address == 0x101c);
}

test "节区地址栏拖动后保留单条历史并定位字节" {
    var state = State.init(std.testing.allocator, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    w.open(sample);
    try finish(&state, &t);
    try expect(w.jump("joined"));
    try finish(&state, &t);
    try t.clickText("00001013");
    const old = w.cursor;
    const y = w.map.bounds.?.y + 12;
    const code = w.map.pixel(0x1013).?;
    const data = (w.map.pixel(0x2001).? + w.map.pixel(0x2002).?) / 2;
    t.drag(code, y, data, y);
    try finish(&state, &t);
    try expect(w.cursor == old + 1 and w.current.kind == .hex and w.page().?.start == 0x2001);
    t.key(.escape);
    try expect(w.selected_address == 0x1013 and w.current.kind == .assembly);
    try expect(t.shortcut(.{ .ctrl = true, .key = ui.Shortcut.enter }));
    try expect(w.current.kind == .hex and w.current.address == 0x2001);
    t.resize(390, 680);
    t.settle(0.2);
    const x = (w.map.pixel(0x1055).? + w.map.pixel(0x1059).?) / 2;
    t.click(x, w.map.bounds.?.y + 12);
    try finish(&state, &t);
    try expect(w.current.address == 0x1055 and w.current.kind == .assembly and w.panels.byte != null);
    try expect(w.map.pixel(0x1900) == null);
}
