const std = @import("std");
const ui = @import("nanoui").ui;
const source = @import("source.zig");
const Snapshot = @import("kuna.zig").Snapshot;
const propagation = @import("type_propagation.zig");
const State = @import("app.zig").State;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const a = std.testing.allocator;
const Token = source.Token;
const path = "inferred.bin";

fn op(text: []const u8) Token {
    return .{ .text = text, .kind = "operator" };
}

fn variable(id: usize, text: []const u8) Token {
    return .{ .text = text, .kind = "variable", .variable = id };
}

fn decl(t: Token) Token {
    var d = t;
    d.decl = if (t.is("parameter")) "param" else "local";
    return d;
}

fn ty(text: []const u8) Token {
    return .{ .text = text, .kind = "type" };
}

const p: Token = .{ .text = "p", .kind = "parameter" };
const x = variable(7, "x");
const y = variable(9, "y");
const z = variable(42, "z");
const one: Token = .{ .text = "1", .kind = "constant" };
const yes: Token = .{ .text = "true", .kind = "constant" };
const nl: Token = .{ .text = "\n", .kind = "newline" };
const semi = op(";");
const eq = op("=");
const star = op("*");
const addr = op("&");
const locals = [_]Token{ decl(x), semi, nl, decl(y), semi, nl, decl(z), semi, nl };

fn page(tokens: []const Token, stack: []const source.StackSlot) !*Snapshot {
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(a);
    for (tokens) |token| try code.appendSlice(a, token.text);
    const bytes = try std.json.Stringify.valueAlloc(a, .{ .functions = .{.{ .code = code.items, .tokens = tokens, .stack = stack }} }, .{});
    defer a.free(bytes);
    const result = try Snapshot.restore(a, .{ .path = path, .kind = .pseudocode, .address = 4096 }, bytes);
    errdefer result.destroy();
    try expect(result.index.tokens.len == tokens.len);
    return result;
}

test "类型依据 · 逆序复制、唯一形参、保留多级指针和来源行" {
    const head = [_]Token{ ty("const Widget *"), decl(p), semi, nl };
    const body = [_]Token{ z, eq, star, y, semi, nl, y, eq, x, semi, nl, x, eq, addr, op("("), p, op(")"), semi };
    const snap = try page(&(head ++ locals ++ body), &.{});
    defer snap.destroy();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var cache: propagation.Cache = .{};
    defer cache.deinit(a);
    const last = cache.get(a, arena.allocator(), snap, 3);
    try equal("const Widget *", last.type_name);
    try expect(last.confidence == .inferred and last.origin_line == 0);
    try expect(last.site.?.reason == .dereference and last.site.?.line == 4);
    try equal("y", snap.index.tokens[last.site.?.operand].text);
    const middle = cache.get(a, arena.allocator(), snap, 2);
    try equal("const Widget **", middle.type_name);
    try expect(middle.site.?.reason == .copy and middle.site.?.line == 5);
    const first = cache.get(a, arena.allocator(), snap, 1);
    try equal("const Widget **", first.type_name);
    try expect(first.site.?.reason == .address and first.site.?.line == 6);
}

test "类型依据 · 无证据环不猜测，种子可传播，冲突撤销所有下游结果" {
    const cycle = locals ++ [_]Token{ x, eq, y, semi, y, eq, x, semi, z, eq, x, semi };
    var cache: propagation.Cache = .{};
    defer cache.deinit(a);
    const unknown = try page(&cycle, &.{});
    defer unknown.destroy();
    const none = cache.get(a, a, unknown, 2);
    try expect(none.type_name.len == 0 and none.site == null);
    const seeded = try page(&(cycle ++ [_]Token{ x, eq, one, semi }), &.{});
    defer seeded.destroy();
    try equal("int", cache.get(a, a, seeded, 2).type_name);
    const conflict = try page(&(cycle ++ [_]Token{ x, eq, one, semi, nl, y, eq, yes, semi }), &.{});
    defer conflict.destroy();
    for (0..3) |id| {
        const result = cache.get(a, a, conflict, id);
        try expect(result.confidence == .conflict and result.type_name.len == 0 and result.site != null);
    }
}

test "类型依据 · 长链不受递归深度限制，指针层数不同的环判冲突" {
    var tokens: std.ArrayList(Token) = .empty;
    defer tokens.deinit(a);
    for (0..96) |id| try tokens.appendSlice(a, &.{ decl(variable(id, "v")), semi, nl });
    for (0..95) |id| try tokens.appendSlice(a, &.{ variable(id, "v"), eq, variable(id + 1, "v"), semi, nl });
    try tokens.appendSlice(a, &.{ variable(95, "v"), eq, one, semi });
    const snap = try page(tokens.items, &.{});
    defer snap.destroy();
    try equal("int", (try propagation.infer(a, snap, &snap.index, 0)).type_name);
    try tokens.appendSlice(a, &.{ nl, variable(95, "v"), eq, addr, variable(0, "v"), semi });
    const cycle = try page(tokens.items, &.{});
    defer cycle.destroy();
    try expect((try propagation.infer(a, cycle, &cycle.index, 0)).confidence == .conflict);
}

test "类型依据 · 只接受完整右值，不把间接写入、转换、表达式或无效解引用当作复制" {
    const head = [_]Token{ ty("int"), decl(p), semi, nl } ++ locals;
    const invalid = [_][]const Token{
        &.{ x, eq, p, op("+"), one, semi },
        &.{ x, eq, op("("), ty("bool"), op(")"), p, semi },
        &.{ x, eq, p, op("["), one, op("]"), semi },
        &.{ x, eq, p, op("->"), y, semi },
        &.{ x, eq, star, p, semi },
        &.{ star, x, eq, p, semi },
        &.{ x, eq, addr, one, semi },
        &.{ x, eq, .{ .text = "1.25", .kind = "number" }, semi },
        &.{ x, eq, .{ .text = "0xffffffffffffffff", .kind = "constant" }, semi },
        &.{ x, eq, y, eq, p, op("?"), one, op(":"), one, semi },
    };
    for (invalid) |body| {
        const tokens = try std.mem.concat(a, Token, &.{ &head, body });
        defer a.free(tokens);
        const snap = try page(tokens, &.{});
        defer snap.destroy();
        for (1..3) |id| {
            const result = try propagation.infer(a, snap, &snap.index, id);
            try expect(result.type_name.len == 0 and result.site == null);
        }
    }
}

test "类型依据 · 仅按唯一编号连接栈槽和赋值链，重名不串联，声明冲突不传播" {
    const alias = variable(17, "x");
    const head = [_]Token{ ty("bool"), decl(alias), semi, nl } ++ locals;
    const slots = [_]source.StackSlot{.{ .name = "x", .variable = 7, .type = "Node*", .kind = "stack" }};
    const snap = try page(&(head ++ [_]Token{ y, eq, z, eq, x, semi }), &slots);
    defer snap.destroy();
    const got = try propagation.infer(a, snap, &snap.index, 2);
    try equal("Node*", got.type_name);
    try expect(got.site.?.reason == .copy and got.origin_line == 1);
    const mismatch = try page(&([_]Token{ty("int")} ++ locals ++ [_]Token{ y, eq, x, semi }), &slots);
    defer mismatch.destroy();
    try expect((try propagation.infer(a, mismatch, &mismatch.index, 1)).confidence == .conflict);
    const ambiguous = try page(&([_]Token{ ty("int"), decl(x), semi, nl } ++ locals ++ [_]Token{ y, eq, x, semi }), &slots);
    defer ambiguous.destroy();
    try equal("", (try propagation.infer(a, ambiguous, &ambiguous.index, 2)).type_name);
}

test "类型依据 · 变量面板和栈帧按推断类型筛选并跳到证据行，不改写声明" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    w.inventory = try Snapshot.restore(a, .{ .path = path, .kind = .functions },
        \\{"functions":[{"name":"read","address":4096,"size":16}]}
    );
    w.auto.paused = true;
    const tokens = locals ++ [_]Token{ x, eq, yes, semi, nl, y, eq, addr, x, semi, nl, z, eq, star, y, semi };
    const snap = try page(&tokens, &.{.{ .name = "y", .variable = 9, .kind = "stack", .stack_offset = -8 }});
    try w.pages.put(a, .{ .kind = .pseudocode, .address = 4096 }, snap);
    w.offline = true;
    w.filter();
    w.navigate(.{ .kind = .pseudocode, .address = 4096, .symbol = 0 });
    w.layouts.variables.visible = true;
    w.layouts.variables_front = true;
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1200, .height = 760, .scale = 1 });
    defer t.deinit();
    t.settle(0.2);
    try t.clickText("筛选变量名或类型");
    t.typeText("bool *");
    t.settle(0.15);
    try expect(t.hasText("1/3") and t.hasText("取址 L5"));
    try t.clickText("取址 L5");
    t.settle(0.15);
    try expect(w.panels.code_line == 4 and w.source.selected(snap).?.variable == 9);
    w.layouts.variables.visible = false;
    w.openDialog(.frame);
    t.settle(0.15);
    w.frame.query.set("bool *");
    w.frame.filter(w, snap);
    t.settle(0.15);
    try expect(t.hasText("推断 bool *") and t.hasText("取址 L5"));
    try t.clickText("取址 L5");
    t.settle(0.2);
    try expect(w.dialog == null and w.panels.code_line == 4 and w.source.token == snap.index.starts[4]);
    try expect(!w.book.dirty and w.types.batch == null and snap.index.locals[1].type_name.len == 0);
}

test "类型依据 · 真实 Binder 反编译悬停展示解引用所在行和来源，不移动选择" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1100, .height = 760, .scale = 1 });
    defer t.deinit();
    const finish = @import("test_support.zig").finish;
    const w = &state.workspace;
    w.open(@import("config").root ++ "/tests/fixtures/android-binder/x86_64-linux-android.so");
    try finish(&state, &t);
    w.openAt(0x4ac0, .pseudocode);
    try finish(&state, &t);
    const before = w.source.token;
    const line = t.findText("    value = *value_00;") orelse return error.MissingAssignment;
    const width = ui.measureText(&t.ctx, "    val", .{ .size = 14, .mono = true }, null).w;
    t.moveTo(line.x + width, line.y + line.h / 2);
    t.advance(0.55);
    try expect(t.hasText("依据 · L10 解引用 value_00 · 来源 L4") and t.hasText("value = *value_00;"));
    try expect(w.source.token == before and !w.book.dirty);
}
