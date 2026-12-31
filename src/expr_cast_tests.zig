const std = @import("std");
const ui = @import("nanoui").ui;
const App = @import("app.zig").State;
const Page = @import("kuna.zig").Snapshot;
const Token = @import("source.zig").Token;
const casts = @import("expr_cast.zig");
const pseudo = @import("pseudocode.zig");
const literals = @import("literal_format.zig");
const finish = @import("test_support.zig").finish;
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const path = "/offline/cast.so";
const raw = "return (x + 65) + x;";
const tokens = [_]Token{
    .{ .kind = "text", .text = "return (" },
    .{ .kind = "variable", .text = "x", .variable = 0, .address = 4100 },
    .{ .kind = "text", .text = " + " },
    .{ .kind = "constant", .text = "65", .address = 4100 },
    .{ .kind = "text", .text = ") + " },
    .{ .kind = "variable", .text = "x", .variable = 0, .address = 4100 },
    .{ .kind = "operator", .text = ";" },
};

fn snapshot(code: []const u8, input: []const Token) !*Page {
    const data = try std.json.Stringify.valueAlloc(a, .{ .functions = .{.{
        .code = code,
        .tokens = input,
        .line_mappings = .{.{ .line_number = 1, .addresses = .{4100} }},
    }} }, .{});
    defer a.free(data);
    return Page.restore(a, .{ .path = path, .kind = .pseudocode, .address = 4096 }, data);
}

fn setup(app: *App, t: *ui.Tester, code: []const u8, input: []const Token) !void {
    const w = &app.workspace;
    w.inventory = try Page.restore(a, .{ .kind = .functions, .path = path, .stamp = .{ .size = 64, .mtime = 0 } },
        \\{"functions":[{"name":"test_cast","address":4096,"size":64}]}
    );
    const page = try snapshot(code, input);
    try w.pages.put(a, .{ .kind = .pseudocode, .address = 4096 }, page);
    w.offline = true;
    w.auto.paused = true;
    w.layouts.hidden = true;
    w.filter();
    w.navigate(.{ .kind = .pseudocode, .address = 4096, .symbol = 0 });
    try t.init(a, app.content(), .{ .width = 1280, .height = 780, .scale = 1 });
    t.settle(0.2);
}

fn click(app: *App, t: *ui.Tester, line: []const u8, prefix: []const u8, right: bool) !void {
    const rect = t.findText(line) orelse return error.MissingLine;
    const style = app.workspace.fonts.active.source.style();
    const x = rect.x + ui.measureText(&t.ctx, prefix, style, null).w + ui.measureText(&t.ctx, "x", style, null).w / 2;
    if (right) t.rightClick(x, rect.y + rect.h / 2) else t.click(x, rect.y + rect.h / 2);
    t.settle(0.1);
}

fn open(t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .key = 'c', .shift = true }));
    t.settle(0.1);
}

fn enter(t: *ui.Tester, name: []const u8) void {
    t.typeText(name);
    t.key(.enter);
    t.settle(0.1);
}

test "Shift+C 预览同址第二次使用，保存与恢复只改变显示，点击类型可移除" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const db = try std.fs.path.join(a, &.{ dir, "cast.kdb" });
    defer a.free(db);
    var app = App.init(a, io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    try setup(&app, &t, raw, &tokens);
    defer t.deinit();
    const w = &app.workspace;
    const page = w.page().?;
    const before = "return (x + 65) + ";
    const updated = before ++ "(uint32_t)x;";
    try click(&app, &t, raw, before, false);
    try expect(w.source.token == 5 and w.selected_address == 4100 and casts.available(w));
    try open(&t);
    try expect(w.dialog == .expr_cast);
    t.typeText("uint32_t");
    t.settle(0.1);
    try expect(t.hasText(updated) and !w.book.dirty and !w.expr_cast.has(4096));
    t.key(.enter);
    t.settle(0.1);
    try expect(w.dialog == null and t.hasText(updated) and w.book.dirty);
    try expect(w.page() == page and page.request.edits.len == 0 and w.loading == null and w.source.token == 5);
    try equal(raw, page.code);
    try expect(pseudo.columns(w, page) >= updated.len + 2);
    var spans: [tokens.len]ui.Span = undefined;
    try equal(updated, pseudo.lineText(w, &t.ctx, page, 0, &spans));
    try equal("x", updated[spans[5].start..spans[5].end]);
    try expect(spans[5].underline and !spans[1].underline);
    try expect(t.shortcut(.{ .key = 'c', .ctrl = true }));
    try equal(updated, t.clipboard.items);
    try click(&app, &t, updated, before ++ "(uint32_t)", true);
    try expect(w.source.token == 5 and t.shortcut(.{ .key = 'c', .ctrl = true }));
    try equal("x", t.clipboard.items);
    w.save(db);
    try finish(&app, &t);
    w.open(db);
    try finish(&app, &t);
    try expect(w.offline and !w.book.dirty and t.hasText(updated));
    try click(&app, &t, updated, before ++ "(uin", false);
    try expect(w.source.token == 5);
    try open(&t);
    try equal("uint32_t", w.input.text());
    t.key(.enter);
    t.settle(0.1);
    try expect(!w.book.dirty and t.hasText(updated));
    try open(&t);
    try t.clickText("移除转换");
    t.settle(0.1);
    try expect(w.book.dirty and !w.expr_cast.has(4096) and t.hasText(raw));
    try equal(raw, w.page().?.code);
}

test "类型转换与数字显示及折叠共用原位置，折叠时仍复制完整表达式" {
    var app = App.init(a, io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    try setup(&app, &t, raw, &tokens);
    defer t.deinit();
    const w = &app.workspace;
    const page = w.page().?;
    try expect(w.listing.literals.set(a, literals.Target.at(page, 0, 3).?, .hex));
    t.frame();
    const formatted = "return (x + 0x41) + x;";
    try click(&app, &t, formatted, "return (x + 0x", true);
    try expect(t.hasText("数值显示格式"));
    try t.clickText("表达式类型转换");
    t.settle(0.1);
    enter(&t, "unsigned char");
    const number = "return (x + (unsigned char)0x41) + x;";
    try expect(t.hasText(number));
    try click(&app, &t, number, "return (x + (unsigned char)0x41", false);
    try open(&t);
    enter(&t, "const char *");
    const full = "return (const char *)(x + (unsigned char)0x41) + x;";
    try expect(t.hasText(full) and w.expr_cast.entries.items.len == 2);
    try click(&app, &t, full, "return (const char *)(x + (unsigned char)0", true);
    try expect(t.hasText("数值显示格式") and t.shortcut(.{ .key = 'c', .ctrl = true }));
    try equal("0x41", t.clipboard.items);
    try click(&app, &t, full, "return (const char *)", true);
    try t.clickText("折叠表达式");
    t.settle(0.1);
    const folded = "return (const char *)(…) + x;";
    try expect(t.hasText(folded));
    try click(&app, &t, folded, "return (const char *)(…) + ", true);
    try expect(w.source.token == 5);
    try t.clickText("复制整行");
    try equal(full, t.clipboard.items);
    try click(&app, &t, folded, "return (const char *)(", false);
    try expect(t.hasText(full));
    try click(&app, &t, full, "return (con", false);
    try open(&t);
    try t.clickText("移除转换");
    t.settle(0.1);
    try expect(t.hasText(number));
    try equal(raw, page.code);
}

test "排除声明、赋值目标、调用参数列表和注释，类型输入不可注入语句" {
    const code = "int x; x = f(x); /* (x) */";
    var app = App.init(a, io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    try setup(&app, &t, code, &.{
        .{ .kind = "type", .text = "int " },
        .{ .kind = "variable", .text = "x", .variable = 0, .decl = "local" },
        .{ .kind = "text", .text = "; " },
        .{ .kind = "variable", .text = "x", .variable = 0 },
        .{ .kind = "text", .text = " = f(" },
        .{ .kind = "variable", .text = "x", .variable = 0 },
        .{ .kind = "text", .text = "); " },
        .{ .kind = "comment", .text = "/* (x) */" },
    });
    defer t.deinit();
    const w = &app.workspace;
    for ([_][]const u8{ "int ", "int x; ", "int x; x = f", "int x; x = f(x); /* " }) |prefix| {
        try click(&app, &t, code, prefix, false);
        try expect(!casts.available(w));
    }
    try click(&app, &t, code, "int x; x = f(", false);
    try open(&t);
    enter(&t, "int); exit(0");
    try expect(w.dialog == .expr_cast and !w.book.dirty and !w.expr_cast.has(4096));
    t.key(.escape);
    try expect(w.dialog == null and t.hasText(code));
}

test "重建后相同字面文本不同变量编号、改动的原行和失效对话框都不能套用旧转换" {
    var app = App.init(a, io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    try setup(&app, &t, raw, &tokens);
    defer t.deinit();
    const w = &app.workspace;
    const page = w.page().?;
    pseudo.jumpToken(w, page, 0, 1);
    try open(&t);
    enter(&t, "uint16_t");
    try expect(t.hasText("return ((uint16_t)x + 65) + x;"));
    var changed = tokens;
    changed[1].variable = 9;
    const other = try snapshot(raw, &changed);
    defer other.destroy();
    try equal(raw, pseudo.lineText(w, &t.ctx, other, 0, null));
    changed = tokens;
    changed[2].text = " - ";
    const updated = "return (x - 65) + x;";
    const fresh = try snapshot(updated, &changed);
    try open(&t);
    try expect(w.dialog == .expr_cast);
    w.pages.getPtr(.{ .kind = .pseudocode, .address = 4096 }).?.* = fresh;
    defer page.destroy();
    t.frame();
    try expect(w.dialog == null and t.hasText(updated));
    try equal(updated, pseudo.lineText(w, &t.ctx, fresh, 0, null));
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const saved = try w.expr_cast.save(arena.allocator());
    var bad = saved.entries[0];
    bad.type_name = "unsigned int); junk";
    try std.testing.expectError(error.InvalidDatabase, w.expr_cast.restore(a, .{ .entries = &.{bad} }));
    try std.testing.expectError(error.InvalidDatabase, w.expr_cast.restore(a, .{ .entries = &.{ saved.entries[0], saved.entries[0] } }));
    try equal("return ((uint16_t)x + 65) + x;", pseudo.lineText(w, &t.ctx, page, 0, null));
}
