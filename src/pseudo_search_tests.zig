const std = @import("std");
const ui = @import("nanoui").ui;
const App = @import("app.zig").State;
const Snapshot = @import("kuna.zig").Snapshot;
const expr = @import("expr_folds.zig");
const a = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;

const first = "  call(p->field + p->field);";
const second = "  return p->field;";
const code = "int sample() {\n" ++ first ++ "\n" ++ second ++ "\n}";
const tokens = [_]@import("source.zig").Token{
    .{ .kind = "text", .text = "int sample() {" },
    .{ .kind = "newline", .text = "\n" },
    .{ .kind = "text", .text = "  " },
    .{ .kind = "function", .text = "call", .function = 8192 },
    .{ .kind = "operator", .text = "(" },
    .{ .kind = "parameter", .text = "p" },
    .{ .kind = "operator", .text = "->" },
    .{ .kind = "field", .text = "field", .address = 4100 },
    .{ .kind = "text", .text = " + " },
    .{ .kind = "parameter", .text = "p" },
    .{ .kind = "operator", .text = "->" },
    .{ .kind = "field", .text = "field", .address = 4100 },
    .{ .kind = "text", .text = ");" },
    .{ .kind = "newline", .text = "\n" },
    .{ .kind = "text", .text = "  return " },
    .{ .kind = "parameter", .text = "p" },
    .{ .kind = "operator", .text = "->" },
    .{ .kind = "field", .text = "field", .address = 4104 },
    .{ .kind = "text", .text = ";" },
    .{ .kind = "newline", .text = "\n" },
    .{ .kind = "text", .text = "}" },
};

fn start(app: *App, t: *ui.Tester, source: []const u8, input: []const @import("source.zig").Token) !*Snapshot {
    const w = &app.workspace;
    w.inventory = try Snapshot.restore(a, .{ .path = "find.so", .kind = .functions },
        \\{"functions":[{"name":"sample","address":4096,"size":32}]}
    );
    const data = try std.json.Stringify.valueAlloc(a, .{ .functions = .{.{ .code = source, .tokens = input }} }, .{});
    defer a.free(data);
    const page = try Snapshot.restore(a, .{ .path = "find.so", .kind = .pseudocode, .address = 4096 }, data);
    try w.pages.put(a, .{ .kind = .pseudocode, .address = 4096 }, page);
    w.offline = true;
    w.auto.paused = true;
    w.layouts.hidden = true;
    w.filter();
    w.navigate(.{ .kind = .pseudocode, .address = 4096, .symbol = 0 });
    try t.init(a, app.content(), .{ .width = 1100, .height = 740, .scale = 1 });
    t.settle(0.15);
    return page;
}

fn find(t: *ui.Tester, value: []const u8) !void {
    try expect(t.shortcut(.{ .ctrl = true, .key = 'f' }));
    t.settle(0.1);
    t.typeText(value);
    t.settle(0.1);
}

fn again(t: *ui.Tester, reverse: bool) !void {
    try expect(t.shortcut(.{ .key = ui.Shortcut.f(3), .shift = reverse }));
    t.settle(0.1);
}

test "伪代码查找 · 展开代码块和表达式、逐个命中、回绕与关闭后继续" {
    var app = App.init(a, std.testing.io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    const page = try start(&app, &t, code, &tokens);
    defer t.deinit();
    const w = &app.workspace;
    const face = &w.fonts.active.source;
    const family = "Liberation Mono";
    @memcpy(face.name[0..family.len], family);
    face.len = family.len;
    const target = expr.Target.at(a, page, 1, 7).?;
    expr.toggle(w, target);
    w.panels.code_line = 0;
    @import("source_folds.zig").toggle(w);
    t.settle(0.1);
    try expect(!t.hasText(first) and !t.hasText(second));
    try find(&t, "FiELD");
    try expect(w.dialog == null and t.hasText("1/3") and w.panels.code_line == 1);
    try expect(t.hasText(first) and t.hasText(second));
    for (t.ctx.nodes.items) |node| {
        if (node.content != .text or !std.mem.eql(u8, node.content.text.str, first)) continue;
        var n: usize = 0;
        for (node.content.text.spans) |span| {
            if (span.background == null) continue;
            try equal("field", first[span.start..span.end]);
            try expect(span.underline == (n == 0));
            n += 1;
        }
        try expect(n == 2);
        break;
    } else return error.MissingCode;
    t.key(.enter);
    try expect(t.hasText("2/3") and w.panels.code_line == 1);
    try expect(t.shortcut(.{ .key = ui.Shortcut.enter, .shift = true }));
    try expect(t.hasText("1/3"));
    try again(&t, true);
    try expect(t.hasText("3/3") and w.panels.code_line == 2);
    t.key(.escape);
    t.settle(0.1);
    try expect(!t.hasText("3/3") and w.current.kind == .pseudocode);
    try again(&t, false);
    try expect(t.hasText("1/3") and w.panels.code_line == 1);
    try find(&t, "absent");
    try expect(t.hasText("0/0"));
    t.key(.enter);
    try expect(w.dialog == null and t.hasText("0/0"));
}

test "伪代码查找 · Nerd Font 合字、跨词元别名、局部高亮与复制原文" {
    var app = App.init(a, std.testing.io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    const page = try start(&app, &t, code, &tokens);
    defer t.deinit();
    const w = &app.workspace;
    const family = "JetBrainsMono Nerd Font, JetBrains Mono";
    const face = &w.fonts.active.source;
    @memcpy(face.name[0..family.len], family);
    face.len = family.len;
    face.tracking = 2.5;
    w.book.put(a, .{ .address = 8192, .owner = 8192, .alias = "visit" });
    const prefix = "  visit(p→field + p→";
    const line = prefix ++ "field);";
    try find(&t, "visit(p->f");
    try expect(t.hasText("1/1") and t.hasText(line));
    w.book.put(a, .{ .address = 8192, .owner = 8192, .alias = "other" });
    t.settle(0.1);
    try expect(t.hasText("0/0"));
    w.book.put(a, .{ .address = 8192, .owner = 8192, .alias = "visit" });
    try find(&t, "→fi");
    try expect(t.hasText("1/3"));
    for (t.ctx.nodes.items) |node| {
        if (node.content != .text or !std.mem.eql(u8, node.content.text.str, line)) continue;
        var marks: usize = 0;
        for (node.content.text.spans) |span| {
            if (span.background == null) continue;
            try equal(if (marks % 2 == 0) "→" else "fi", line[span.start..span.end]);
            marks += 1;
        }
        try expect(marks == 4);
        break;
    } else return error.MissingCode;
    const bounds = t.findText(line) orelse return error.MissingCode;
    const x = bounds.x + ui.measureText(&t.ctx, prefix ++ "fiel", face.style(), null).w + 1;
    t.click(x, bounds.y + bounds.h / 2);
    t.settle(0.1);
    try expect(w.source.token == page.index.members[1].token);
    t.key(.escape);
    try expect(t.shortcut(.{ .key = 'c', .ctrl = true }));
    try equal("int sample() {\n  visit(p->field + p->field);\n" ++ second ++ "\n}", t.clipboard.items);
    try equal(code, page.code);
}

test "伪代码查找 · 旧库无词元，定位长行并按合字后的括号折叠" {
    var app = App.init(a, std.testing.io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    const raw = "x->head->next(needle);";
    const padding = comptime &@as([180]u8, @splat(' '));
    var source = std.Io.Writer.Allocating.init(a);
    defer source.deinit();
    try source.writer.writeAll("f() {\n");
    for (0..44) |_| try source.writer.writeAll("  skip();\n");
    try source.writer.writeAll(padding ++ raw ++ "\n}");
    _ = try start(&app, &t, source.written(), &.{});
    defer t.deinit();
    const w = &app.workspace;
    const family = "Maple Mono NF CN";
    const face = &w.fonts.active.source;
    @memcpy(face.name[0..family.len], family);
    face.len = family.len;
    try find(&t, "needle");
    const prefix = padding ++ "x→head→next";
    const r = t.findText(prefix ++ "(needle);") orelse return error.MissingCode;
    const x = r.x + ui.measureText(&t.ctx, prefix, face.style(), null).w + 1;
    try expect(x > 0 and x < t.ctx.size.w);
    t.rightClick(x, r.y + r.h / 2);
    t.settle(0.1);
    try t.clickText("折叠表达式");
    t.settle(0.1);
    try expect(t.hasText(prefix ++ "(…);"));
}
