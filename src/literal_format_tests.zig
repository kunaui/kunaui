const std = @import("std");
const ui = @import("nanoui").ui;
const App = @import("app.zig").State;
const kuna = @import("kuna.zig");
const Token = @import("source.zig").Token;
const literals = @import("literal_format.zig");
const pseudo = @import("pseudocode.zig");
const a = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;

fn number(text: []const u8) ?literals.Number {
    return literals.Number.parse(.{ .kind = "constant", .text = text });
}

test "数值显示 · 保留符号、C 后缀和完整 64 位，字符转义仅限可打印值" {
    var buf: literals.Buffer = undefined;
    try equal("-0x8000000000000000LL", number("-9223372036854775808LL").?.render(.hex, &buf).?);
    try equal("18446744073709551615ULL", number("0xFFFFFFFFFFFFFFFFULL").?.render(.decimal, &buf).?);
    try equal("0b1111111111111111111111111111111111111111111111111111111111111111ULL", number("18446744073709551615ULL").?.render(.binary, &buf).?);
    try equal("65", number("0101").?.render(.decimal, &buf).?);
    try equal("0x41u", number("0B1000001u").?.render(.hex, &buf).?);
    try equal("'\\''", number("39").?.render(.character, &buf).?);
    try equal("'\\\\'", number("0x5c").?.render(.character, &buf).?);
    for ([_][]const u8{ "0", "31", "127", "-65", "0x141" }) |text| try expect(number(text).?.render(.character, &buf) == null);
    for ([_][]const u8{ "", "0x", "0x-1", "08", "1.0", "1e3", "0x1p+4", "12f", "12uu", "12lL", "1_2", "'A'", "\"65\"", "18446744073709551616" }) |text| try expect(number(text) == null);
    for ([_][]const u8{ "string", "comment", "float", "text", "variable" }) |kind| try expect(literals.Number.parse(.{ .kind = kind, .text = "65" }) == null);
}

const first = "return 65 + 65; /* 65 */";
const second = "print(\"65\", 1.5, 7);";

fn snapshot(comptime lhs: []const u8, address: u64) !*kuna.Snapshot {
    const tokens = [_]Token{
        .{ .text = "return ", .kind = "text" },
        .{ .text = lhs, .kind = "constant", .address = address },
        .{ .text = " + ", .kind = "text" },
        .{ .text = "65", .kind = "number" },
        .{ .text = "; ", .kind = "text" },
        .{ .text = "/* 65 */", .kind = "comment" },
        .{ .text = "\n", .kind = "newline" },
        .{ .text = "print(", .kind = "text" },
        .{ .text = "\"65\"", .kind = "string" },
        .{ .text = ", ", .kind = "text" },
        .{ .text = "1", .kind = "constant" },
        .{ .text = ".", .kind = "operator" },
        .{ .text = "5", .kind = "constant" },
        .{ .text = ", ", .kind = "text" },
        .{ .text = "7", .kind = "integer" },
        .{ .text = ");", .kind = "text" },
    };
    const code = "return " ++ lhs ++ " + 65; /* 65 */\n" ++ second ++ "\n";
    const payload = try std.json.Stringify.valueAlloc(a, .{ .functions = .{.{ .code = code, .tokens = &tokens }} }, .{});
    defer a.free(payload);
    return kuna.Snapshot.restore(a, .{ .path = "display.so", .kind = .pseudocode, .address = 4096 }, payload);
}

fn setup(app: *App, t: *ui.Tester) !void {
    try t.init(a, .init(app, App.view), .{ .width = 1240, .height = 780, .scale = 1 });
    errdefer t.deinit();
    const w = &app.workspace;
    w.inventory = try kuna.Snapshot.restore(a, .{ .path = "display.so", .kind = .functions },
        \\{"functions":[{"name":"test_display","address":4096,"size":64}]}
    );
    const page = try snapshot("65", 4096);
    try w.pages.put(a, .{ .kind = .pseudocode, .address = 4096 }, page);
    w.offline = true;
    w.filter();
    w.navigate(.{ .address = 4096, .symbol = 0, .kind = .pseudocode });
    t.settle(0.2);
}

fn rightClick(t: *ui.Tester, line: []const u8, offset: usize) !void {
    const rect = t.findText(line) orelse return error.MissingLine;
    const x = rect.x + rect.w * (@as(f32, @floatFromInt(offset)) + 0.5) / @as(f32, @floatFromInt(line.len));
    t.rightClick(x, rect.y + rect.h / 2);
    t.settle(0.1);
}

test "数值显示 · 右键精确命中重排后的第二个同值常量，复制文本、整行和全文" {
    var app = App.init(a, std.testing.io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    try setup(&app, &t);
    defer t.deinit();
    const w = &app.workspace;
    const page = w.page().?;
    try rightClick(&t, first, 7);
    try expect(t.hasText("数值显示格式"));
    t.key(.right);
    try expect(t.hasText("ASCII 字符"));
    t.key(.down);
    t.key(.down);
    t.key(.enter);
    t.settle(0.1);
    const expanded = "return 0b1000001 + 65; /* 65 */";
    try expect(t.hasText(expanded) and w.book.dirty);
    try expect(w.listing.literals.columns(page, &w.listing.enums) >= expanded.len + 2);
    try rightClick(&t, expanded, "return 0b1000001 + ".len);
    try t.clickText("数值显示格式");
    t.settle(0.1);
    try t.clickText("ASCII 字符");
    t.settle(0.1);
    const formatted = "return 0b1000001 + 'A'; /* 65 */";
    try expect(t.hasText(formatted));
    try equal(first, page.lines[0]);
    try equal("65", page.index.row(0)[3].text);
    try rightClick(&t, formatted, "return 0b1000001 + '".len);
    try expect(t.shortcut(.{ .key = 'c', .ctrl = true }));
    try equal("'A'", t.clipboard.items);
    try rightClick(&t, formatted, 9);
    try t.clickText("复制整行");
    try equal(formatted, t.clipboard.items);
    try expect(t.shortcut(.{ .key = 'c', .ctrl = true }));
    try equal(formatted ++ "\n" ++ second ++ "\n", t.clipboard.items);
    try rightClick(&t, formatted, 13);
    t.key(.right);
    t.key(.end);
    t.key(.enter);
    t.settle(0.1);
    try expect(t.hasText("return 65 + 'A'; /* 65 */"));
}

test "数值显示 · 排除注释、字符串、拆分浮点，非打印整数不提供字符选项" {
    var app = App.init(a, std.testing.io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    try setup(&app, &t);
    defer t.deinit();
    try rightClick(&t, first, "return 65 + 65; /* ".len);
    try expect(app.workspace.menu != null and !t.hasText("数值显示格式"));
    t.key(.escape);
    for ([_]usize{ 7, 12, 14 }) |offset| {
        try rightClick(&t, second, offset);
        try expect(app.workspace.menu != null and !t.hasText("数值显示格式"));
        t.key(.escape);
    }
    try rightClick(&t, second, 17);
    t.key(.right);
    try expect(t.hasText("二进制") and !t.hasText("ASCII 字符"));
}

test "数值显示 · 离线恢复核对重生成的行与指令，失效菜单不能改写新常量" {
    var app = App.init(a, std.testing.io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    try setup(&app, &t);
    defer t.deinit();
    const w = &app.workspace;
    const page = w.page().?;
    const target = literals.Target.at(page, 0, 1).?;
    const state = &w.listing.literals;
    try expect(state.set(a, target, .hex));
    const saved = try state.save(a);
    defer a.free(saved.entries);
    state.deinit(a);
    try state.restore(a, saved);
    const same = try snapshot("65", 4096);
    defer same.destroy();
    try equal("return 0x41 + 65; /* 65 */", pseudo.lineText(w, &t.ctx, same, 0, null));
    const moved = try snapshot("65", 4100);
    defer moved.destroy();
    try equal(first, pseudo.lineText(w, &t.ctx, moved, 0, null));
    t.settle(0.1);
    try rightClick(&t, "return 0x41 + 65; /* 65 */", 9);
    t.key(.right);
    try expect(t.hasText("二进制"));
    const changed = try snapshot("66", 4096);
    const slot = w.pages.getPtr(.{ .kind = .pseudocode, .address = 4096 }).?;
    slot.* = changed;
    defer page.destroy();
    t.key(.enter);
    t.settle(0.1);
    try expect(w.menu == null and t.hasText("return 66 + 65; /* 65 */"));
    try expect(state.get(literals.Target.at(changed, 0, 1).?) == .original);
}
