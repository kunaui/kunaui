const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const a = std.testing.allocator;
const fixtures = @import("config").root ++ "/tests/fixtures/";
const status = fixtures ++ "got-slot-noreturn/status_x86_64.so";
const expr = "  status = (a0) ? 1 : 0;";

fn target(t: *ui.Tester, text: []const u8, column: usize, right: bool) !void {
    const r = t.findText(text) orelse return error.MissingTarget;
    const x = r.x + r.w * (@as(f32, @floatFromInt(column)) + 0.5) / @as(f32, @floatFromInt(text.len));
    if (right) t.rightClick(x, r.y + r.h / 2) else t.click(x, r.y + r.h / 2);
    t.settle(0.1);
}

fn click(t: *ui.Tester, label: []const u8) !void {
    try t.clickText(label);
    t.settle(0.1);
}

fn show(t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .key = 'u', .ctrl = true, .shift = true }));
    t.settle(0.1);
    try expect(t.hasText("变量使用位置"));
}

test "变量使用位置保留同一行重复参数，排除同名字段" {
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
    const text = "  a0[0x1ff].y = a0[0x1ff].y + y;";
    try target(&t, text, 2, false);
    const first = w.source.token.?;
    try target(&t, text, std.mem.findLast(u8, text, "a0").?, false);
    const second = w.source.token.?;
    try expect(first != second);
    try click(&t, "使用位置");
    try expect(w.dialog == .usages and w.usages.hits.items.len == 4);
    t.key(.up);
    t.key(.enter);
    t.settle(0.1);
    try expect(w.source.token == first and w.panels.code_line == 2);
    try show(&t);
    t.key(.down);
    t.key(.enter);
    t.settle(0.1);
    try expect(w.source.token == second and w.panels.code_line == 2);
    try target(&t, text, text.len - 2, false);
    t.typeText("x");
    t.settle(0.1);
    try expect(w.dialog == .usages and w.usages.hits.items.len == 3);
    for (w.usages.hits.items) |h| try expect(w.page().?.index.tokens[h.token].is("parameter"));
    t.key(.escape);
    try target(&t, text, 12, true);
    try expect(t.hasText("字段引用") and !t.hasText("变量使用位置"));
}

test "右键按当前指令复制字节和整行，映射跳转保留函数范围" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(status);
    try finish(&state, &t);
    try expect(w.jump("joined"));
    try finish(&state, &t);
    const base = w.current.symbol.?;
    try target(&t, "00001004", 4, true);
    try expect(t.hasText("比较函数"));
    try click(&t, "复制字节");
    const ins = w.page().?.instructions[w.selected_line];
    try expect(ins.address == 0x1004 and ins.bytes.len != 0);
    try equal(ins.bytes, t.clipboard.items);
    try target(&t, "00001004", 4, true);
    try click(&t, "复制整行");
    var buf: [100]u8 = undefined;
    try equal(try std.fmt.bufPrint(&buf, "0x1004\t{s}\t{s} ECX,EDI", .{ ins.bytes, ins.mnemonic }), t.clipboard.items);
    t.key(.f5);
    try finish(&state, &t);
    try target(&t, expr, 12, true);
    try expect(t.hasText("比较函数"));
    try click(&t, "下一条映射指令");
    try expect(w.selected_address == 0x100c and w.panels.code_line == 4);
    try target(&t, expr, 3, true);
    try click(&t, "复制整行");
    try equal(expr, t.clipboard.items);
    try target(&t, expr, 3, true);
    try click(&t, "定位到反汇编");
    try expect(w.current.kind == .assembly and w.current.symbol == base and w.selected_address == 0x100c);
    try target(&t, "0000100c", 4, true);
    try click(&t, "定位到伪代码");
    try expect(w.current.kind == .pseudocode and w.panels.code_line == 4);
    try click(&t, "名称");
    try target(&t, "atomic_status", 2, true);
    try click(&t, "比较函数");
    try expect(w.dialog == .compare and w.current.symbol == base);
    try equal("atomic_status", w.functions()[w.compare.slots[0].index.?].name);
}
