const std = @import("std");
const ui = @import("nanoui").ui;
const App = @import("app.zig").State;
const kuna = @import("kuna.zig");
const Token = @import("source.zig").Token;
const expr = @import("expr_folds.zig");
const pseudo = @import("pseudocode.zig");
const a = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;

fn snapshot(code: []const u8, input_tokens: []const Token) !*kuna.Snapshot {
    const data = try std.json.Stringify.valueAlloc(a, .{ .functions = .{.{ .code = code, .tokens = input_tokens }} }, .{});
    defer a.free(data);
    return kuna.Snapshot.restore(a, .{ .path = "expr.so", .kind = .pseudocode, .address = 4096 }, data);
}

fn at(page: *const kuna.Snapshot, line: usize, word: []const u8) ?expr.Target {
    return expr.Target.at(a, page, line, std.mem.find(u8, page.lines[line], word).?);
}

test "表达式折叠 · 排除注释、转义引号、跨行和空括号，嵌套选择最内层" {
    const page = try snapshot(
        \\call("a\"(b)", ')', /* (c) */ (value + 1)); // (d)
        \\f(); g(  ); h(/* x */); k((  )); /*
        \\ (comment) */ pair(alpha, beta); // \
        \\ (hidden)
        \\broken(
        \\  other)
        \\s = "start\
        \\ (text)"; real(a);
    , &.{});
    defer page.destroy();
    for ([_][]const u8{ "(b)", ")'", "(c)", "(d)" }) |word| try expect(at(page, 0, word) == null);
    const inner = at(page, 0, "value").?;
    try equal("(value + 1)", page.lines[0][inner.open .. inner.close + 1]);
    try std.testing.expectEqual(inner, at(page, 0, "));").?);
    const outer = at(page, 0, "(\"").?;
    try expect(outer.open == 4 and outer.close == inner.close + 1);
    for ([_][]const u8{ "()", "(  );", "(/*", "((" }) |word| try expect(at(page, 1, word) == null);
    try expect(at(page, 2, "comment") == null and at(page, 2, "alpha") != null);
    try expect(at(page, 3, "hidden") == null and at(page, 4, "(") == null and at(page, 5, "other") == null);
    try expect(at(page, 7, "text") == null and at(page, 7, "(a)") != null);
}

const raw = "return f(65) + wrap((x + 1), y) + tail(z);";
const tokens = [_]Token{
    .{ .kind = "text", .text = "return " },
    .{ .kind = "function", .text = "f", .function = 8192 },
    .{ .kind = "text", .text = "(" },
    .{ .kind = "constant", .text = "65" },
    .{ .kind = "text", .text = ") + wrap((" },
    .{ .kind = "variable", .text = "x", .variable = 0, .address = 4100 },
    .{ .kind = "text", .text = " + 1), " },
    .{ .kind = "variable", .text = "y", .variable = 1, .address = 4104 },
    .{ .kind = "text", .text = ") + tail(" },
    .{ .kind = "variable", .text = "z", .variable = 2, .address = 4108 },
    .{ .kind = "text", .text = ");" },
};

fn setup(app: *App, t: *ui.Tester, code: []const u8, input: []const Token) !void {
    try t.init(a, .init(app, App.view), .{ .width = 1280, .height = 780, .scale = 1 });
    errdefer t.deinit();
    const w = &app.workspace;
    w.inventory = try kuna.Snapshot.restore(a, .{ .path = "expr.so", .kind = .functions },
        \\{"functions":[{"name":"example","address":4096,"size":64}]}
    );
    const page = try snapshot(code, input);
    try w.pages.put(a, .{ .kind = .pseudocode, .address = 4096 }, page);
    w.offline = true;
    w.filter();
    w.navigate(.{ .address = 4096, .symbol = 0, .kind = .pseudocode });
    t.settle(0.2);
}

fn click(app: *App, t: *ui.Tester, line: []const u8, prefix: []const u8, glyph: []const u8, secondary: bool) !void {
    const rect = t.findText(line) orelse return error.MissingLine;
    const style = app.workspace.fonts.active.source.style();
    const x = rect.x + ui.measureText(&t.ctx, prefix, style, null).w + ui.measureText(&t.ctx, glyph, style, null).w / 2;
    if (secondary) t.rightClick(x, rect.y + rect.h / 2) else t.click(x, rect.y + rect.h / 2);
    t.settle(0.1);
}

test "表达式折叠 · 别名和数值重排后命中同一词元内的括号，省略号展开，复制保留内容" {
    var app = App.init(a, std.testing.io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    try setup(&app, &t, raw, &tokens);
    defer t.deinit();
    const w = &app.workspace;
    const page = w.page().?;
    w.book.put(a, .{ .address = 8192, .owner = 8192, .alias = "long_name" });
    try expect(w.listing.literals.set(a, @import("literal_format.zig").Target.at(page, 0, 3).?, .binary));
    t.frame();
    const prefix = "return long_name(0b1000001) + wrap(";
    const full = prefix ++ "(x + 1), y) + tail(z);";
    const folded = prefix ++ "(…), y) + tail(z);";
    try click(&app, &t, full, prefix, "(", true);
    try t.clickText("折叠表达式");
    t.settle(0.1);
    try expect(t.hasText(folded));
    try click(&app, &t, folded, prefix ++ "(…), ", "y", false);
    try expect(w.source.token == 7);
    try expect(t.shortcut(.{ .key = 'c', .ctrl = true }));
    try equal(full, t.clipboard.items);
    try click(&app, &t, folded, prefix ++ "(", "…", true);
    try expect(t.hasText("展开表达式"));
    try t.clickText("复制整行");
    try equal(full, t.clipboard.items);
    try click(&app, &t, folded, prefix ++ "(", "…", false);
    try expect(t.hasText(full));
    try equal(raw, page.lines[0]);
}

test "表达式折叠 · 跳转仅展开所经层级，重新反编译后丢弃旧折叠和旧菜单" {
    var app = App.init(a, std.testing.io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    try setup(&app, &t, raw, &tokens);
    defer t.deinit();
    const w = &app.workspace;
    const page = w.page().?;
    const inner = at(page, 0, "x").?;
    const outer = at(page, 0, "y").?;
    const sibling = at(page, 0, "z").?;
    for ([_]expr.Target{ inner, outer, sibling }) |target| expr.toggle(w, target);
    t.frame();
    try expect(t.hasText("return f(65) + wrap(…) + tail(…);"));
    pseudo.jumpToken(w, page, 0, 5);
    t.frame();
    t.settle(0.1);
    try expect(t.hasText("return f(65) + wrap((x + 1), y) + tail(…);") and w.source.token == 5);
    w.source = .{ .reveal = 0 };
    t.frame();
    try expect(t.hasText(raw));
    expr.toggle(w, sibling);
    const fresh = try snapshot(raw, &tokens);
    w.pages.getPtr(.{ .kind = .pseudocode, .address = 4096 }).?.* = fresh;
    defer page.destroy();
    expr.toggle(w, outer);
    t.frame();
    try expect(t.hasText(raw));
    expr.toggle(w, at(fresh, 0, "x").?);
    t.frame();
    try expect(t.hasText("return f(65) + wrap((…), y) + tail(z);"));
    @import("source_folds.zig").expandAll(w);
    t.frame();
    try expect(t.hasText(raw));
}

test "表达式折叠 · 无词元的旧库按改名后的声明定位，字符串和注释不提供折叠" {
    const code = "int example(int x) { return f(\"(a)\", x); } /* (c) */";
    const full = "int g(int x) { return f(\"(a)\", x); } /* (c) */";
    var app = App.init(a, std.testing.io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    try setup(&app, &t, code, &.{});
    defer t.deinit();
    const w = &app.workspace;
    w.book.put(a, .{ .address = 4096, .owner = 4096, .alias = "g" });
    t.frame();
    for ([_][]const u8{ "int g(int x) { return f(\"", "int g(int x) { return f(\"(a)\", x); } /* " }) |prefix| {
        try click(&app, &t, full, prefix, "(", true);
        try expect(w.menu != null and !t.hasText("折叠表达式"));
        t.key(.escape);
    }
    try click(&app, &t, full, "int g(int x) { return f", "(", true);
    try t.clickText("折叠表达式");
    t.settle(0.1);
    try expect(t.hasText("int g(int x) { return f(…); } /* (c) */"));
    try expect(t.shortcut(.{ .key = 'c', .ctrl = true }));
    try equal(full, t.clipboard.items);
}
