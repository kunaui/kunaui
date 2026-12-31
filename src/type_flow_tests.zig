const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const W = @import("workspace.zig").Workspace;
const Snapshot = @import("kuna.zig").Snapshot;
const source = @import("source.zig");
const Token = source.Token;
const support = @import("test_support.zig");
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const a = std.testing.allocator;
const sample = @import("config").root ++ "/tests/fixtures/android-binder/x86_64-linux-android.so";

test "返回值类型 · 直接赋值需主动勾选，应用后一次撤销保留被调原型" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(sample);
    try support.finish(&state, &t);
    const caller_key: @import("project.zig").Key = .{ .kind = .pseudocode, .address = 0x4a30 };
    w.openAt(caller_key.address, .pseudocode);
    try support.finish(&state, &t);
    const p = w.page().?;
    const original = try a.dupe(u8, p.code);
    defer a.free(original);
    const old = for (p.index.locals) |local| {
        if (std.mem.eql(u8, p.index.tokens[local.token].text, "v1")) break local.type_name;
    } else return error.MissingLocal;
    const types: @import("type_layout.zig").Types = .{ .abi = .lp64 };
    const size = types.resolve(old, "v1") orelse return error.UnknownLocalType;
    const result: []const u8 = switch (size.bytes) {
        4 => if (std.mem.eql(u8, old, "int")) "unsigned int" else "int",
        8 => if (std.mem.eql(u8, old, "long")) "unsigned long" else "long",
        else => return error.UnexpectedLocalSize,
    };
    w.openAt(0x4b20, .pseudocode);
    try support.finish(&state, &t);
    const prototype = try std.fmt.allocPrint(a, "{s} sub_4b20(int major, int minor, int patch)", .{result});
    defer a.free(prototype);
    w.recompile(&.{.{ .kind = .prototype, .value = prototype }});
    try support.finish(&state, &t);
    try expect(t.shortcut(.{ .key = 'y', .ctrl = true, .alt = true }));
    t.settle(0.2);
    try expect(t.containsText("返回值 · 0x4a30 → 0x4a63") and t.hasText("已选 0/1"));
    try t.clickText("应用类型");
    t.settle(0.1);
    try expect(t.containsText("请至少选择") and w.types.batch == null);
    try expect(w.pages.get(caller_key).?.request.edits.len == 0);
    const label = try std.fmt.allocPrint(a, "v1 · {s} → {s}", .{ old, result });
    defer a.free(label);
    try t.clickText(label);
    t.settle(0.1);
    try expect(t.hasText("已选 1/1"));
    try expect(t.shortcut(.{ .key = ui.Shortcut.enter, .ctrl = true }));
    try support.finish(&state, &t);
    try expect(t.containsText("已应用 1 项类型修改"));
    const edits = w.pages.get(caller_key).?.request.edits;
    try expect(edits.len == 1 and edits[0].kind == .type and !edits[0].parameter);
    try equal("v1", edits[0].target);
    try equal(result, edits[0].value);
    t.key(.escape);
    t.settle(0.1);
    try expect(t.shortcut(.{ .key = 'z', .ctrl = true }));
    try support.finish(&state, &t);
    try equal(original, w.pages.get(caller_key).?.code);
    try expect(w.pages.get(caller_key).?.request.edits.len == 0);
    try equal(prototype, w.page().?.request.edits[0].value);
}

const path = "flow.so";
const newline: Token = .{ .kind = "newline", .text = "\n" };
const x: Token = .{ .kind = "variable", .variable = 1, .text = "x" };
const y: Token = .{ .kind = "variable", .variable = 2, .text = "y" };
const param: Token = .{ .kind = "parameter", .text = "p" };
const assign = op("=");
const semi = op(";");
const left = op("(");
const right = op(")");
const f: Token = .{ .kind = "function", .text = "f", .function = 4096, .address = 4132 };
const second: Token = .{ .kind = "function", .text = "f", .function = 4096, .address = 4136 };
const g: Token = .{ .kind = "function", .text = "g", .function = 4160, .address = 4140 };
const number: Token = .{ .kind = "constant", .text = "1" };
const int: Token = .{ .kind = "type", .text = "int " };

fn op(text: []const u8) Token {
    return .{ .kind = "operator", .text = text };
}

fn cache(w: *W, address: u64, tokens: []const Token, edits: []const source.Edit) !void {
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(a);
    for (tokens) |token| try code.appendSlice(a, token.text);
    const data = try std.json.Stringify.valueAlloc(a, .{ .functions = .{.{ .code = code.items, .tokens = tokens }}, .edits = edits }, .{});
    defer a.free(data);
    const page = try Snapshot.restore(a, .{ .path = path, .kind = .pseudocode, .address = address }, data);
    errdefer page.destroy();
    try expect(page.index.tokens.len == tokens.len);
    if (try w.pages.fetchPut(a, .{ .kind = .pseudocode, .address = address }, page)) |old| old.value.destroy();
}

fn caller(w: *W, body: []const Token, edits: []const source.Edit) !void {
    const head = [_]Token{
        .{ .kind = "text", .text = "int caller(" },                           int,                                                                  .{ .kind = "parameter", .text = "p", .decl = "param" },
        .{ .kind = "text", .text = ") {" },                                   newline,                                                              int,
        .{ .kind = "variable", .variable = 1, .text = "x", .decl = "local" }, semi,                                                                 newline,
        int,                                                                  .{ .kind = "variable", .variable = 2, .text = "y", .decl = "local" }, semi,
        newline,
    };
    const tokens = try std.mem.concat(a, Token, &.{ &head, body, &.{ newline, op("}") } });
    defer a.free(tokens);
    try cache(w, 4128, tokens, edits);
}

fn setup(w: *W, prototype: []const Token) !void {
    w.inventory = try Snapshot.restore(a, .{ .path = path, .kind = .functions },
        \\{"functions":[{"name":"f","address":4096,"size":16},{"name":"caller","address":4128,"size":32},{"name":"g","address":4160,"size":16}]}
    );
    w.auto.paused = true;
    try cache(w, 4096, prototype, &.{});
    w.navigate(.{ .kind = .pseudocode, .address = 4096 });
}

const no_params = [_]Token{ .{ .kind = "text", .text = "char *f(void) {" }, newline, op("}") };
const receive = [_]Token{ x, assign, f, left, right, semi };

fn refresh(w: *W) void {
    @import("argument_types.zig").open(w);
}

test "返回值类型 · 无参指针结果合并，第二处调用变化使原预览失效" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    try setup(w, &no_params);
    try caller(w, &(receive ++ [_]Token{ x, assign, second, left, right, semi }), &.{});
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 390, .height = 700, .scale = 1 });
    defer t.deinit();
    t.settle(0.1);
    w.openDialog(.arguments);
    t.settle(0.2);
    try expect(t.hasText("x · int → char *") and t.hasText("已选 0/1"));
    try expect(w.arguments.rows[0].uses == 2 and w.arguments.rows[0].returns == 2);
    try t.clickText("x · int → char *");
    t.settle(0.1);
    try caller(w, &(receive ++ receive), &.{});
    try t.clickText("应用类型");
    t.settle(0.1);
    try expect(t.containsText("调用点已变化") and w.types.batch == null and !w.book.dirty);
    try t.clickText("刷新预览");
    t.settle(0.1);
    try expect(t.hasText("已选 0/1"));
}

test "返回值类型 · 忽略转换、嵌套、复合左值、错误参数个数和不确定身份" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    try setup(w, &no_params);
    const wrong: Token = .{ .kind = "variable", .variable = 2, .text = "x" };
    const missing: Token = .{ .kind = "function", .text = "f", .function = 4096 };
    const cases = [_][]const Token{
        &.{ x, assign, left, int, right, f, left, right, semi },
        &.{ x, assign, f, left, right, op("+"), number, semi },
        &.{ x, assign, g, left, f, left, right, right, semi },
        &.{ x, assign, y, assign, f, left, right, semi },
        &.{ x, op("+="), f, left, right, semi },
        &.{ op("*"), x, assign, f, left, right, semi },
        &.{ y, op("->"), x, assign, f, left, right, semi },
        &.{ x, op("["), number, op("]"), assign, f, left, right, semi },
        &.{ param, assign, f, left, right, semi },
        &.{ wrong, assign, f, left, right, semi },
        &.{ x, assign, missing, left, right, semi },
        &.{ x, assign, f, left, number, right, semi },
        &.{ x, assign, f, left, right },
        &.{ x, assign, f, left, semi },
        &.{ op("for"), left, semi, x, assign, f, left, right, semi, right },
        &.{ int, .{ .kind = "variable", .variable = 3, .text = "x", .decl = "local" }, semi, x, assign, f, left, right, semi },
    };
    for (cases) |body| {
        try caller(w, body, &.{});
        refresh(w);
        try expect(w.arguments.problem == null and w.arguments.rows.len == 0);
    }
    try caller(w, &receive, &.{ .{ .kind = .type, .target = "old", .value = "int" }, .{ .kind = .name, .target = "old", .value = "x" } });
    refresh(w);
    try expect(w.arguments.skipped == 1 and w.arguments.rows.len == 0);
    try caller(w, &receive, &.{});
    try cache(w, 4096, &.{ .{ .kind = "text", .text = "void f() {" }, newline, op("}") }, &.{});
    refresh(w);
    try expect(w.arguments.problem != null and w.arguments.rows.len == 0);
}

fn signature(comptime result: []const u8, comptime arg: []const u8) [6]Token {
    return .{
        .{ .kind = "text", .text = result ++ " f(" },           .{ .kind = "type", .text = arg ++ " " },
        .{ .kind = "parameter", .text = "v", .decl = "param" }, .{ .kind = "text", .text = ") {" },
        newline,                                                op("}"),
    };
}

test "返回值类型 · 实参和返回值共同推断，冲突时排除整个变量" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    try setup(w, &signature("long", "short"));
    try caller(w, &.{ x, assign, f, left, y, right, semi, second, left, x, right, semi }, &.{});
    refresh(w);
    try expect(w.arguments.conflicts == 1 and w.arguments.rows.len == 1);
    try equal("y", w.arguments.rows[0].edit.target);
    try equal("short", w.arguments.rows[0].edit.value);
    try caller(w, &.{ x, assign, f, left, x, right, semi }, &.{});
    refresh(w);
    try expect(w.arguments.conflicts == 1 and w.arguments.rows.len == 0);
    try cache(w, 4096, &signature("long", "long"), &.{});
    refresh(w);
    try expect(w.arguments.rows.len == 1 and w.arguments.selected == 0);
    try expect(w.arguments.rows[0].returns == 1 and w.arguments.rows[0].uses == 2);
    try equal("long", w.arguments.rows[0].edit.value);
    try cache(w, 4160, &.{ .{ .kind = "text", .text = "short g() {" }, newline, op("}") }, &.{});
    try caller(w, &.{ x, assign, g, left, right, semi, x, assign, f, left, number, right, semi }, &.{});
    refresh(w);
    try expect(w.arguments.conflicts == 1 and w.arguments.rows.len == 0);
    try cache(w, 4096, &signature("void", "short"), &.{});
    try caller(w, &.{ x, assign, f, left, y, right, semi }, &.{});
    refresh(w);
    try expect(w.arguments.rows.len == 1 and w.arguments.selected == 1);
    try equal("y", w.arguments.rows[0].edit.target);
    try equal("short", w.arguments.rows[0].edit.value);
}
