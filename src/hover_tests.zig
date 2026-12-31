const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const a = std.testing.allocator;
const fixtures = @import("config").root ++ "/tests/fixtures/";
const sample = fixtures ++ "got-slot-noreturn/status_x86_64.so";

fn point(t: *ui.Tester, line: []const u8, word: []const u8) !ui.Point {
    const r = t.findText(line) orelse return error.MissingSourceLine;
    const offset = std.mem.find(u8, line, word) orelse return error.MissingWord;
    const style: ui.TextStyle = .{ .size = 14, .mono = true };
    const before = ui.measureText(&t.ctx, line[0..offset], style, null).w;
    const width = ui.measureText(&t.ctx, word, style, null).w;
    return .{ .x = r.x + before + width / 2, .y = r.y + r.h / 2 };
}

test "悬停同一行的变量与参数分别延时，点击仍定位指令和声明" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(sample);
    try finish(&state, &t);
    w.openAt(0x1000, .pseudocode);
    try finish(&state, &t);
    const line = "  status = (a0) ? 1 : 0;";
    const local = try point(&t, line, "status");
    const param = try point(&t, line, "a0");
    const start = w.selected_address;
    const history = w.cursor;
    t.moveTo(local.x, local.y);
    t.advance(0.15);
    try expect(t.tooltipRect() == null);
    t.advance(0.3);
    const tip = t.tooltipRect() orelse return error.MissingLocalPreview;
    try expect(tip.x >= 0 and tip.x + tip.w <= 390 and tip.y + tip.h <= 680);
    try expect(t.hasText("声明 L3    使用 2 次") and t.hasText("映射 0x100c"));
    const declaration = std.mem.trim(u8, w.page().?.lines[2], " \t");
    try expect(t.hasText(declaration) and t.hasText("int"));
    t.moveTo(param.x, param.y);
    t.advance(0.15);
    try expect(t.tooltipRect() == null);
    t.advance(0.3);
    try expect(t.hasText("声明 L1    使用 1 次") and t.hasText("映射 0x1008"));
    try expect(w.selected_address == start and w.source.token == null and w.cursor == history);
    t.click(param.x, param.y);
    t.advance(0.5);
    try expect(t.tooltipRect() == null and w.selected_address == 0x1008);
    try expect(w.source.selected(w.page().?).?.is("parameter"));
    t.typeText("]");
    try expect(w.selected_address == 0x100c);
    try std.testing.expectEqualStrings("status", w.source.selected(w.page().?).?.text);
    t.typeText("[");
    try expect(w.selected_address == 0x1008 and w.source.selected(w.page().?).?.is("parameter"));
    t.key(.enter);
    t.settle(0.1);
    try expect(w.panels.code_line == 0 and w.source.selected(w.page().?).?.decl != null);
    const op = try point(&t, line, "?");
    t.moveTo(op.x, op.y);
    t.advance(0.6);
    try expect(t.tooltipRect() == null and !t.ctx.animating and t.ctx.frame_in == null);
}

test "悬停字段按结构体显示声明和读写次数，双击定位结构体字段" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(fixtures ++ "field-offset-pointers/fields_x86_64.so");
    try finish(&state, &t);
    w.openDialog(.types);
    t.settle(0.1);
    w.input.set("struct Pair { int x; int y; };");
    t.settle(0.1);
    try t.clickText("应用类型");
    try finish(&state, &t);
    t.key(.escape);
    w.openAt(0x1000, .pseudocode);
    try finish(&state, &t);
    w.recompile(&.{
        .{ .kind = .type, .target = "a0", .value = "Pair *", .parameter = true },
        .{ .kind = .name, .target = "a1", .value = "y", .parameter = true },
    });
    try finish(&state, &t);
    const field = try point(&t, "  a0[0x1ff].y = a0[0x1ff].y + y;", "y");
    t.moveTo(field.x, field.y);
    t.advance(0.5);
    try expect(t.hasText("Pair.y") and t.hasText("int y;") and t.hasText("本函数使用 2 次"));
    t.doubleClick(field.x, field.y);
    t.settle(0.1);
    try expect(w.dialog == .structures and w.structures.field == 1 and t.tooltipRect() == null);
}

test "悬停汇编和伪代码调用目标共享缓存签名与引用，长别名仍可跟随" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(fixtures ++ "android-binder/x86_64-linux-android.so");
    try finish(&state, &t);
    w.openAt(0x4b20, .pseudocode);
    try finish(&state, &t);
    const signature = w.page().?.lines[0];
    w.openAt(0x4b20, .references);
    try finish(&state, &t);
    const refs = try std.fmt.allocPrint(a, "交叉引用 {d} 处", .{w.page().?.references.len});
    defer a.free(refs);
    w.openAt(0x4a30, .assembly);
    try finish(&state, &t);
    const asm_page = w.page().?;
    const call = asm_page.instructions[asm_page.instructionAt(0x4a63).?];
    try t.hoverText(call.operands);
    t.advance(0.5);
    try expect(t.hasText("目标预览") and t.hasText(signature) and t.hasText(refs));
    t.moveTo(1, 1);
    w.book.put(a, .{ .address = 0x4b20, .owner = 0x4b20, .alias = "allocate_service_record" });
    w.openAt(0x4a30, .pseudocode);
    try finish(&state, &t);
    const site = try point(&t, "  v1 = allocate_service_record(0x24,0,0);", "record");
    const count = w.pages.count();
    t.moveTo(site.x, site.y);
    t.advance(0.5);
    try expect(t.hasText("allocate_service_record") and t.containsText("原名  ") and t.hasText(refs));
    try expect(t.hasText("映射 0x4a63") and w.pages.count() == count and w.loading == null);
    t.doubleClick(site.x, site.y);
    try finish(&state, &t);
    try expect(w.current.kind == .pseudocode and w.current.address == 0x4b20);
}

test "悬停数据符号同时保留原名和别名，双击仍打开目标字节" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(sample);
    try finish(&state, &t);
    w.book.put(a, .{ .address = 0x2000, .owner = 0x2000, .data = true, .alias = "status_message" });
    w.openAt(0x1000, .assembly);
    try finish(&state, &t);
    const r = t.findText("RDX,[0x2000]") orelse return error.MissingDataOperand;
    t.moveTo(r.x + 10, r.y + 7);
    t.advance(0.5);
    try expect(t.hasText("数据预览") and t.hasText("status_message") and t.hasText("原名  message"));
    t.doubleClick(r.x + 10, r.y + 7);
    try finish(&state, &t);
    try expect(w.current.kind == .hex and w.page().?.start == 0x2000);
}
