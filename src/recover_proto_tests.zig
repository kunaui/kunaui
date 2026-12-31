const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const W = @import("workspace.zig").Workspace;
const Snapshot = @import("kuna.zig").Snapshot;
const source = @import("source.zig");
const Token = source.Token;
const recovery = @import("recover_proto.zig");
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const a = std.testing.allocator;
const sample = @import("config").root ++ "/decompiler/crates/kuna-analysis/tests/fixtures/passthrough_callfwd_x86_64";
const shortcut: ui.Shortcut = .{ .key = 'f', .ctrl = true, .alt = true, .shift = true };

test "恢复原型 · 从转发调用恢复类型，原生重编译可撤销且保留调用方断言" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(sample);
    try finish(&state, &t);
    const callee = 0x401000;
    const forward = 0x401020;
    w.navigate(.{ .kind = .pseudocode, .address = callee });
    try finish(&state, &t);
    const original = try a.dupe(u8, w.page().?.code);
    defer a.free(original);
    const first = w.page().?.index.locals[0];
    const param = try a.dupe(u8, w.page().?.index.tokens[first.token].text);
    defer a.free(param);
    const old = @import("argument_scan.zig").declared(w.page().?, 0) orelse return error.MissingParameter;
    const kind: []const u8 = if (std.mem.eql(u8, old, "long")) "unsigned long" else "long";
    w.navigate(.{ .kind = .pseudocode, .address = forward });
    try finish(&state, &t);
    w.recompile(&.{.{ .kind = .type, .parameter = true, .target = "a0", .value = kind }});
    try finish(&state, &t);
    w.navigate(.{ .kind = .pseudocode, .address = callee });
    try finish(&state, &t);
    try expect(t.shortcut(shortcut));
    t.settle(0.2);
    try expect(w.dialog == .recover_proto and t.containsText("0x401020 → 0x401024"));
    try expect(w.page().?.request.edits.len == 0 and t.hasText("应用原型"));
    const proposed = try a.dupe(u8, w.recover_proto.proposal.proposed.?);
    defer a.free(proposed);
    try expect(t.shortcut(.{ .key = ui.Shortcut.enter, .ctrl = true }));
    try finish(&state, &t);
    const page = w.page().?;
    try expect(w.dialog == null and page.request.edits.len == 1 and page.request.edits[0].kind == .prototype);
    try equal(proposed, page.request.edits[0].value);
    try expect(@import("argument_scan.zig").matches(page, .{ .kind = .type, .parameter = true, .target = param, .value = kind }));
    try expect(t.shortcut(.{ .key = 'z', .ctrl = true }));
    try finish(&state, &t);
    try equal(original, w.page().?.code);
    try expect(w.page().?.request.edits.len == 0);
    const caller = w.pages.get(.{ .kind = .pseudocode, .address = forward }).?;
    try equal(kind, caller.request.edits[0].value);
}

const path = "recover.so";
const nl: Token = .{ .kind = "newline", .text = "\n" };
const x: Token = .{ .kind = "parameter", .text = "x" };
const y: Token = .{ .kind = "variable", .variable = 1, .text = "y" };
const f: Token = .{ .kind = "function", .text = "f", .address = 0x1044, .function = 0x1000 };
const second: Token = .{ .kind = "function", .text = "f", .address = 0x1064, .function = 0x1000 };
const call = [_]Token{ f, op("("), x, op(")"), op(";") };
const second_call = [_]Token{ second, op("("), x, op(")"), op(";") };
const receive = [_]Token{ y, op("=") } ++ call;

fn op(text: []const u8) Token {
    return .{ .kind = "operator", .text = text };
}

fn cache(w: *W, address: u64, tokens: []const Token, edits: []const source.Edit) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();
    var code: std.ArrayList(u8) = .empty;
    for (tokens) |token| try code.appendSlice(tmp, token.text);
    const data = try std.json.Stringify.valueAlloc(tmp, .{ .functions = .{.{ .code = code.items, .tokens = tokens }}, .edits = edits }, .{});
    const page = try Snapshot.restore(a, .{ .path = path, .kind = .pseudocode, .address = address }, data);
    errdefer page.destroy();
    try expect(page.index.tokens.len == tokens.len);
    if (try w.pages.fetchPut(a, .{ .kind = .pseudocode, .address = address }, page)) |old| old.value.destroy();
}

fn target(w: *W, edits: []const source.Edit) !void {
    try cache(w, 0x1000, &.{
        .{ .kind = "text", .text = "int f(" },
        .{ .kind = "type", .text = "int " },
        .{ .kind = "parameter", .decl = "param", .text = "p" },
        .{ .kind = "text", .text = ") {" },
        nl,
        op("}"),
    }, edits);
}

fn addCaller(w: *W, address: u64, kind: []const u8, body: []const Token) !void {
    const prefix = [_]Token{
        .{ .kind = "text", .text = "int g(" },
        .{ .kind = "type", .text = kind },
        .{ .kind = "parameter", .decl = "param", .text = "x" },
        .{ .kind = "text", .text = ") {" },
        nl,
        .{ .kind = "type", .text = "short " },
        .{ .kind = "variable", .variable = 1, .decl = "local", .text = "y" },
        op(";"),
        nl,
    };
    const tokens = try std.mem.concat(a, Token, &.{ &prefix, body, &.{ nl, op("}") } });
    defer a.free(tokens);
    try cache(w, address, tokens, &.{});
}

fn preview(w: *W, tmp: std.mem.Allocator) !recovery.Proposal {
    return recovery.propose(tmp, w.pages.get(.{ .kind = .pseudocode, .address = 0x1000 }).?, &w.pages);
}

test "恢复原型 · 仅采纳准确的直接实参和返回赋值，保护手工声明" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();
    const w = &state.workspace;
    try target(w, &.{});
    const missing: Token = .{ .kind = "function", .text = "f", .function = 0x1000 };
    const other: Token = .{ .kind = "function", .text = "f", .function = 0x2000, .address = 0x1048 };
    const constant: Token = .{ .kind = "constant", .text = "1" };
    const invalid = [_]Token{ missing, op("("), x, op(")"), op(";") } ++
        [_]Token{ other, op("("), y, op(")"), op(";") } ++
        [_]Token{ f, op("("), x, op(","), y, op(")"), op(";") } ++
        [_]Token{ y, op("="), f, op("("), x, op("+"), constant, op(")"), op("+"), constant, op(";") };
    try addCaller(w, 0x1040, "char *", &invalid);
    const empty = try preview(w, tmp);
    try expect(empty.proposed == null and empty.reason != null and empty.skipped == 3);
    try addCaller(w, 0x1040, "char *", &(invalid ++ receive));
    const exact = try preview(w, tmp);
    try equal("short f(char *p)", exact.proposed.?);
    try expect(exact.rows[0].position == 0 and exact.rows[1].position == null);
    try expect(exact.rows[0].evidence.len == 1 and exact.rows[1].evidence.len == 1);
    try expect(exact.rows[1].evidence[0].site == 0x1044);
    try addCaller(w, 0x1060, "char*", &second_call);
    const consistent = try preview(w, tmp);
    try equal("short f(char *p)", consistent.proposed.?);
    try expect(consistent.rows[0].evidence.len == 2 and consistent.conflicts == 0);
    try target(w, &.{.{ .kind = .prototype, .value = "int __stdcall f(int p)" }});
    const manual = try preview(w, tmp);
    try expect(manual.proposed == null and std.mem.find(u8, manual.reason.?, "手动指定") != null);
    try equal("int __stdcall f(int p)", manual.original);
    try target(w, &.{.{ .kind = .type, .parameter = true, .target = "p", .value = "int" }});
    try expect((try preview(w, tmp)).proposed == null);
}

test "恢复原型 · 缓存变化阻止旧提案，冲突显示两处证据且不可提交" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    w.inventory = try Snapshot.restore(a, .{ .path = path, .kind = .functions },
        \\{"functions":[{"name":"f","address":4096,"size":16},{"name":"g","address":4160,"size":32},{"name":"h","address":4192,"size":32}]}
    );
    w.auto.paused = true;
    try target(w, &.{});
    try addCaller(w, 0x1040, "char *", &receive);
    w.navigate(.{ .kind = .pseudocode, .address = 0x1000 });
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 390, .height = 700, .scale = 1 });
    defer t.deinit();
    t.settle(0.1);
    try expect(t.shortcut(shortcut));
    t.settle(0.2);
    try expect(t.hasText("short f(char *p)"));
    try addCaller(w, 0x1060, "long ", &second_call);
    try t.clickText("应用原型");
    t.settle(0.1);
    try expect(t.containsText("调用点已变化") and !w.book.dirty and w.loading == null);
    try t.clickText("刷新预览");
    t.settle(0.1);
    try expect(t.hasText("冲突") and t.containsText("0x1040 → 0x1044 · char *") and t.containsText("0x1060 → 0x1064 · long"));
    try expect(!t.hasText("应用原型") and w.recover_proto.proposal.conflicts == 1);
    _ = t.shortcut(.{ .key = ui.Shortcut.enter, .ctrl = true });
    t.settle(0.1);
    try expect(w.dialog == .recover_proto and w.page().?.request.edits.len == 0 and w.loading == null);
}
