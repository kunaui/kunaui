const std = @import("std");
const ui = @import("nanoui").ui;
const App = @import("app.zig").State;
const Page = @import("kuna.zig").Snapshot;
const Token = @import("source.zig").Token;
const command = @import("commands.zig");
const expr = @import("expr_folds.zig");
const pseudo = @import("pseudocode.zig");
const simplify = @import("simplify.zig");
const literals = @import("literal_format.zig");
const finish = @import("test_support.zig").finish;
const a = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;

fn click(app: *App, t: *ui.Tester, text: []const u8, prefix: []const u8) !void {
    const r = t.findText(text) orelse return error.MissingSourceLine;
    const style = app.workspace.fonts.active.source.style();
    const x = r.x + ui.measureText(&t.ctx, prefix, style, null).w + ui.measureText(&t.ctx, "a", style, null).w / 2;
    t.click(x, r.y + r.h / 2);
    t.settle(0.1);
}

test "简化表达式 · 实际反编译的条件、选中词元、复制、折叠和转换共享原始位置" {
    var app = App.init(a, std.testing.io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, app.content(), .{ .width = 1280, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &app.workspace;
    try expect(!simplify.available(w));
    w.open(@import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so");
    try finish(&app, &t);
    try expect(w.jump("joined"));
    t.key(.f5);
    try finish(&app, &t);
    const page = w.page().?;
    const raw = "  status = (a0) ? 1 : 0;";
    const visible = "  status = a0 ? 1 : 0;";
    try expect(t.hasText(raw) and !simplify.enabled(w));
    command.execute(w, &t.ctx, .simplify);
    t.frame();
    try expect(simplify.enabled(w) and t.hasText(visible));
    try expect(t.shortcut(.{ .key = 'c', .ctrl = true }));
    try expect(std.mem.find(u8, t.clipboard.items, visible) != null);
    try click(&app, &t, visible, "  status = ");
    const line = w.panels.code_line.?;
    const id = w.source.token.?;
    try equal("a0", page.index.tokens[id].text);
    try expect(w.selected_address == 0x1008);
    const spans = try a.alloc(ui.Span, page.index.row(line).len);
    defer a.free(spans);
    try equal(visible, pseudo.lineText(w, &t.ctx, page, line, spans));
    const at = id - page.index.starts[line];
    try equal("a0", visible[spans[at].start..spans[at].end]);
    try expect(spans[at].underline and spans[at - 1].start == spans[at - 1].end and spans[at + 1].start == spans[at + 1].end);
    command.execute(w, &t.ctx, .simplify);
    t.frame();
    try expect(t.hasText(raw) and w.source.token == id and !w.book.dirty);
    command.execute(w, &t.ctx, .simplify);
    expr.toggle(w, expr.Target.at(a, page, line, w.source.cast.?.column).?);
    t.frame();
    const folded = "  status = (…) ? 1 : 0;";
    try expect(t.hasText(folded));
    try click(&app, &t, folded, "  status = (");
    try expect(t.hasText(visible));
    try click(&app, &t, visible, "  status = a0 ? ");
    const one = std.mem.find(u8, raw, "1").?;
    try expect(w.source.cast.?.column == one);
    const constant = for (page.index.row(line), 0..) |token, j| {
        if (std.mem.eql(u8, token.text, "1")) break j;
    } else return error.MissingLiteral;
    const target = literals.Target.at(page, line, constant).?;
    try expect(w.listing.literals.set(a, target, .hex));
    t.frame();
    try expect(t.hasText("  status = (a0) ? 0x1 : 0;"));
    try expect(w.listing.literals.set(a, target, .original));
    t.frame();
    try click(&app, &t, visible, "  status = ");
    try expect(t.shortcut(.{ .key = 'c', .shift = true }));
    t.settle(0.1);
    t.typeText("int");
    t.key(.enter);
    t.settle(0.1);
    const cast = "  status = ((int)a0) ? 1 : 0;";
    try expect(t.hasText(cast) and w.source.token == id);
    try expect(t.shortcut(.{ .key = 'c', .ctrl = true }));
    try expect(std.mem.find(u8, t.clipboard.items, cast) != null);
    try equal(raw, page.lines[line]);
}

// 合并标点的旧词元也要支持字节定位。只有显式给出的值才标成变量和常量。
fn sample(address: u64, typ: []const u8, parts: []const []const u8, mapped: bool) !*Page {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    const header = [_]Token{
        .{ .kind = "type", .text = typ, .decl = "local" },
        .{ .kind = "whitespace", .text = " " },
        .{ .kind = "variable", .text = "x", .variable = 0, .decl = "local" },
        .{ .kind = "punctuation", .text = ";" },
        .{ .kind = "newline", .text = "\n" },
    };
    const tokens = try temp.alloc(Token, header.len + parts.len);
    @memcpy(tokens[0..header.len], &header);
    for (parts, tokens[header.len..]) |part, *token| {
        token.* = if (std.mem.eql(u8, part, "x"))
            .{ .text = part, .kind = "variable", .variable = 0 }
        else if (std.ascii.isDigit(part[0]))
            .{ .text = part, .kind = "constant", .address = if (mapped) 4100 else null }
        else
            .{ .text = part, .kind = "text" };
    }
    const code = try std.mem.concat(temp, u8, &.{ typ, " x;\n", try std.mem.concat(temp, u8, parts) });
    const data = try std.json.Stringify.valueAlloc(temp, .{ .functions = .{.{ .code = code, .tokens = tokens }} }, .{});
    return Page.restore(a, .{ .path = "expr.so", .kind = .pseudocode, .address = address }, data);
}

fn check(typ: []const u8, parts: []const []const u8, expected: ?[]const u8, mapped: bool) !void {
    const page = try sample(4096, typ, parts, mapped);
    defer page.destroy();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    const row = page.index.row(1);
    try expect(row.len == parts.len);
    const spans = try temp.alloc(ui.Span, row.len);
    var offset: u32 = 0;
    for (row, spans) |token, *span| {
        span.* = .{ .start = offset, .end = offset + @as(u32, @intCast(token.text.len)) };
        offset = span.end;
    }
    const rendered = expr.render(null, temp, page, 1, page.lines[1], spans, &.{}, simplify.removals(temp, page, 1));
    try equal(expected orelse page.lines[1], rendered.text);
    rendered.mapSpans(spans);
    for (row, spans) |token, span| {
        try expect(span.start <= span.end and span.end <= rendered.text.len);
        if (token.local()) try equal(token.text, rendered.text[span.start..span.end]);
    }
}

test "简化表达式 · 按优先级和结合方向去括号，整型恒等式不消去变量" {
    try check("int", &.{ "return (((", "x", " + ", "0", ") * ", "1", ") ^ ", "0", ");" }, "return x;", false);
    try check("unsigned long", &.{ "x", " = ", "x", " | ", "0x0", ";" }, "x = x;", false);
    try check("float", &.{ "return ((", "x", " + ", "x", ") * (", "x", " - ", "x", "));" }, "return (x + x) * (x - x);", false);
    try check("int", &.{ "return (", "x", " - ", "x", ") - (", "x", " - ", "x", ");" }, "return x - x - (x - x);", false);
    try check("int", &.{ "if (((", "x", " * ", "x", ") + (", "x", "))) {" }, "if (x * x + x) {", false);
    try check("int", &.{ "return((", "x", "));" }, "return(x);", false);
}

test "简化表达式 · 拒绝浮点和窄整型恒等式、后缀、地址标注、转换、调用与副作用" {
    const zero: []const []const u8 = &.{ "return ", "x", " + ", "0", ";" };
    for ([_][]const u8{ "float", "short", "int *", "volatile int", "unknown" }) |typ| try check(typ, zero, null, false);
    try check("int", zero, null, true);
    try check("int", &.{ "return ", "x", " + ", "0U", ";" }, null, false);
    try check("int", &.{ "return (int)(", "x", " + ", "0", ");" }, null, false);
    try check("int", &.{ "return (", "x", "++) + ", "0", ";" }, null, false);
    try check("int", &.{ "return ((", "x", ")) + f();" }, null, false);
    try check("int", &.{ "return (", "x", " = ", "0", ");" }, null, false);
    try check("int", &.{ "return (", "x", " + ", "0", "); // (x)" }, null, false);
    try check("int", &.{ "return (", "x", " + ", "0", ";" }, null, false);
    const opens: [40]u8 = @splat('(');
    const closes: [40]u8 = @splat(')');
    try check("int", &.{ "return " ++ opens, "x", closes ++ ";" }, null, false);
}

test "简化表达式 · 同名变量分函数开关，无词元旧库不启用" {
    var app = App.init(a, std.testing.io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, app.content(), .{ .width = 960, .height = 640, .scale = 1 });
    defer t.deinit();
    const w = &app.workspace;
    for ([_]u64{ 4096, 8192 }) |address| {
        const p = try sample(address, "int", &.{ "return ((", "x", " + ", "0", "));" }, false);
        try w.pages.put(a, .{ .kind = .pseudocode, .address = address }, p);
    }
    w.current = .{ .address = 4096, .kind = .pseudocode };
    simplify.toggle(w);
    try equal("return x;", pseudo.lineText(w, &t.ctx, w.page().?, 1, null));
    w.current.address = 8192;
    try equal("return ((x + 0));", pseudo.lineText(w, &t.ctx, w.page().?, 1, null));
    w.current.address = 4096;
    try expect(simplify.enabled(w) and !w.book.dirty);
    const p = w.page().?;
    const target = literals.Target.at(p, 1, 3).?;
    try expect(w.listing.literals.set(a, target, .hex));
    try equal("return ((x + 0x0));", pseudo.lineText(w, &t.ctx, p, 1, null));
    try expect(w.listing.literals.set(a, target, .original));
    try equal("return x;", pseudo.lineText(w, &t.ctx, p, 1, null));
    const legacy = try Page.restore(a, .{ .path = "expr.so", .kind = .pseudocode, .address = 12288 },
        \\{"functions":[{"code":"return (x);"}]}
    );
    try w.pages.put(a, .{ .kind = .pseudocode, .address = 12288 }, legacy);
    w.current.address = 12288;
    try expect(!simplify.available(w));
    simplify.toggle(w);
    try equal("return (x);", pseudo.lineText(w, &t.ctx, legacy, 0, null));
}
