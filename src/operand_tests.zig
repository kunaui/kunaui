const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const Instruction = @import("kuna.zig").Instruction;
const assembly = @import("assembly.zig");
const finish = @import("test_support.zig").finish;
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const fixtures = @import("config").root ++ "/tests/fixtures/";
const status = fixtures ++ "got-slot-noreturn/status_x86_64.so";

fn click(t: *ui.Tester, line: []const u8, offset: usize, right: bool) !void {
    const r = t.findText(line) orelse return error.MissingOperand;
    const x = r.x + r.w * (@as(f32, @floatFromInt(offset)) + 0.5) / @as(f32, @floatFromInt(line.len));
    if (right) t.rightClick(x, r.y + r.h / 2) else t.click(x, r.y + r.h / 2);
    t.settle(0.1);
}

test "操作数 · 反汇编精确选中、复制字符和进制、移动清除" {
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    w.open(status);
    try finish(&state, &t);
    try expect(w.jump("joined"));
    try finish(&state, &t);
    const line = "EAX,0x29";
    try click(&t, line, 2, false);
    try equal("EAX", w.register_name);
    try click(&t, line, 7, false);
    try expect(w.selected_address == 0x1022 and w.register_name.len == 0);
    try expect(t.hasText("0x29") and t.hasText("41") and t.hasText(")"));
    try expect(t.shortcut(.{ .ctrl = true, .key = 'c' }));
    try equal("0x29", t.clipboard.items);
    try click(&t, line, 5, true);
    try expect(!t.hasText("打开目标数据") and !t.hasText("跟随跳转目标"));
    try t.clickText("复制十进制");
    try equal("41", t.clipboard.items);
    try click(&t, line, 6, true);
    try t.clickText("复制 ASCII");
    try equal(")", t.clipboard.items);
    try click(&t, line, 3, true);
    try expect(w.operand == null and !t.hasText("复制十进制"));
    t.key(.escape);
    try click(&t, line, 4, false);
    t.typeText("j");
    t.settle(0.1);
    try expect(w.selected_address == 0x1027 and w.operand == null and !t.hasText("41"));
    try click(&t, "RDX,[0x2000]", 7, true);
    try expect(t.hasText("打开目标数据"));
    try t.clickText("打开目标数据");
    try finish(&state, &t);
    try expect(w.current.kind == .hex and w.current.address == 0x2000 and w.operand == null);
}

test "操作数 · 图中按缩放命中和复制，分支保持可跟随" {
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    w.open(status);
    try finish(&state, &t);
    try expect(w.jump("joined"));
    try finish(&state, &t);
    t.typeText(" ");
    try finish(&state, &t);
    try t.clickText("+");
    t.settle(0.2);
    try click(&t, "0x1011", 4, true);
    try expect(w.selected_address == 0x100a and t.hasText("跟随跳转目标"));
    try t.clickText("复制十六进制");
    try equal("0x1011", t.clipboard.items);
    t.key(.enter);
    try finish(&state, &t);
    try expect(w.current.kind == .graph and w.selected_address == 0x1011 and w.operand == null);
}

test "操作数 · 窄屏中已映射的相对位移不会跳转" {
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 390, .height = 720, .scale = 1 });
    defer t.deinit();
    w.open(fixtures ++ "field-offset-pointers/fields_x86_64.so");
    try finish(&state, &t);
    try expect(w.jump("page_leaf"));
    try finish(&state, &t);
    const line = "dword ptr [RDI + 0x1000],ESI";
    try click(&t, line, 19, false);
    const decimal = t.findText("4096") orelse return error.MissingDecimal;
    try expect(decimal.x >= 0 and decimal.x + decimal.w <= 390 and decimal.y + decimal.h <= 720);
    t.key(.enter);
    t.settle(0.1);
    try expect(w.current.kind == .assembly and w.selected_address == 0x102c and w.loading == null);
    try t.clickText("4096");
    try equal("4096", t.clipboard.items);
    t.moveTo(1, 1);
    t.settle(0.4);
    try expect(!t.ctx.animating and t.ctx.frame_in == null);
}

fn pick(state: *State, c: *ui.Context, text: []const u8, index: usize) ?assembly.Operand {
    const ins: Instruction = .{ .address = 0x100, .mnemonic = "MOV", .operands = text, .bytes = "" };
    const style: ui.TextStyle = .{ .mono = true, .size = 13 };
    const left = ui.measureText(c, text[0..index], style, null).w;
    const right = ui.measureText(c, text[0 .. index + 1], style, null).w;
    assembly.pick(&state.workspace, c, ins, style, (left + right) / 2);
    return state.workspace.operand;
}

test "操作数 · 多个数字、负数、补码、溢出、寄存器及注释边界" {
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 640, .height = 480, .scale = 1 });
    defer t.deinit();
    t.settle(0.1);
    const c = &t.ctx;
    const line = "x12,#0x41,#0x41";
    const first = pick(&state, c, line, 4).?;
    const second = pick(&state, c, line, 13).?;
    try expect(first.ascii() == 'A' and first.end <= second.start and second.value == 65);
    const branch: Instruction = .{ .address = 0x100, .mnemonic = "TBZ", .operands = line, .bytes = "" };
    const dest = assembly.resolve(&state.workspace, branch).?;
    try expect(!dest.matches(first) and dest.matches(second));
    try expect(assembly.resolve(&state.workspace, .{ .address = 0, .bytes = "", .mnemonic = "JALR", .operands = "ra,t1,0x1000" }) == null);
    try expect(pick(&state, c, "ST(2)", 3) == null);
    try equal("ST(2)", state.workspace.register_name);
    try expect(pick(&state, c, line, 2) == null);
    try equal("x12", state.workspace.register_name);
    const neg = pick(&state, c, "x0,#-0X20", 4).?;
    try equal("-32", neg.formatValue(c, false));
    try equal("-0x20", neg.formatValue(c, true));
    try expect(neg.ascii() == null);
    try expect(pick(&state, c, "[RBP - 0x40]", 9).?.negative);
    try expect(pick(&state, c, "$010", 0).?.value == 10);
    try expect(pick(&state, c, "0xff", 1).?.signed() == -1);
    try expect(pick(&state, c, "0x80000000", 5).?.signed() == -2147483648);
    try expect(pick(&state, c, "0xffffffffffffffff", 9).?.signed() == -1);
    try expect(pick(&state, c, "18446744073709551615", 1).?.value == std.math.maxInt(u64));
    try equal("-9223372036854775808", pick(&state, c, "-9223372036854775808", 0).?.formatValue(c, false));
    for ([_][]const u8{ "r9d", "zmm31", "ST(2)", "loc_40", "'2'", "1.2", "0x", "0xFG", "13bad", "0x10000000000000000", "-9223372036854775809", "x0 ; 42", "x0 // 42" }) |bad| {
        try expect(pick(&state, c, bad, bad.len - 1) == null);
    }
}
