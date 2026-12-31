const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const W = @import("workspace.zig").Workspace;
const Snapshot = @import("kuna.zig").Snapshot;
const pseudo = @import("pseudocode.zig");
const flow = @import("data_flow.zig");
const finish = @import("test_support.zig").finish;
const click = @import("test_support.zig").clickTop;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const a = std.testing.allocator;
const sample = @import("config").root ++ "/decompiler/crates/kuna-analysis/tests/fixtures/passthrough_callfwd_x86_64";

fn select(w: *W, id: usize) void {
    const p = w.page().?;
    const local = p.index.locals[id];
    pseudo.jumpToken(w, p, local.line, local.token);
}

fn shortcut(t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .key = 'u', .ctrl = true, .alt = true, .shift = true }));
    t.settle(0.18);
}

test "数据流追踪 · 真实调用按形参序号双向跳转，精确选中同一行的第二个实参" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 900, .height = 620, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(sample);
    try finish(&state, &t);
    for ([_]u64{ 0x401020, 0x401040, 0x401000 }) |address| {
        w.openAt(address, .pseudocode);
        try finish(&state, &t);
    }
    const callee = w.page().?;
    select(w, 1);
    try shortcut(&t);
    try expect(w.dialog == .data_flow and t.hasText("上游 1") and t.hasText("下游 0"));
    try expect(t.hasText("第 2 参 · 调用点 0x401024"));
    t.key(.enter);
    try finish(&state, &t);
    try expect(w.dialog == null and w.current.address == 0x401020 and w.panels.code_line == 2);
    const arg = w.source.selected(w.page().?).?;
    try equal("a1", arg.text);
    try expect(arg.decl == null and arg.address == 0x401024);
    try shortcut(&t);
    try expect(t.hasText("下游 1"));
    try click(&t, "跳到去向");
    try finish(&state, &t);
    try expect(w.current.address == 0x401000 and w.source.token == callee.index.locals[1].token and w.panels.code_line == 0);
    select(w, 0);
    try shortcut(&t);
    try expect(t.hasText("上游 2"));
    t.key(.down);
    t.settle(0.12);
    try click(&t, "来源");
    try finish(&state, &t);
    try expect(w.current.address == 0x401040 and w.source.selected(w.page().?).?.address == 0x401049);
}

const head =
    \\{"text":"int g(","kind":"text"},{"text":"int ","kind":"type"},{"text":"x","kind":"parameter","decl":"param"},{"text":") {","kind":"text"},{"text":"\n","kind":"newline"},
    \\{"text":"int ","kind":"type"},{"text":"y","kind":"variable","variable":1,"decl":"local"},{"text":";","kind":"punctuation"},{"text":"\n","kind":"newline"},
;
const call =
    \\{"text":"g","kind":"function","function":4096,"address":4130},{"text":"(","kind":"punctuation"},
;
const forward =
    \\{"text":"k","kind":"function","function":4160,"address":4135},{"text":"(","kind":"punctuation"},
;
const x =
    \\{"text":"x","kind":"parameter"},
;
const y =
    \\{"text":"y","kind":"variable","variable":1},
;
const assign = y ++
    \\{"text":"=","kind":"operator"},
;
const tail =
    \\{"text":")","kind":"punctuation"},{"text":";","kind":"punctuation"},
;
const ret =
    \\{"text":"return","kind":"keyword"},{"text":" ","kind":"whitespace"},{"text":"(","kind":"punctuation"},
;
const identity = page("return (x);", ret ++ x ++ tail);
const send = page("y=g(x);k(y);", assign ++ call ++ x ++ tail ++ forward ++ y ++ tail);
const path = "flow.so";

fn page(comptime text: []const u8, comptime tokens: []const u8) []const u8 {
    return "{\"functions\":[{\"code\":\"int g(int x) {\\nint y;\\n" ++ text ++ "\\n}\",\"tokens\":[" ++ head ++ tokens ++
        \\{"text":"\n","kind":"newline"},{"text":"}","kind":"text"}]}]}
    ;
}

fn put(w: *W, address: u64, data: []const u8) !void {
    const p = try Snapshot.restore(a, .{ .path = path, .kind = .pseudocode, .address = address }, data);
    errdefer p.destroy();
    try expect(p.index.locals.len >= 2);
    if (try w.pages.fetchPut(a, .{ .kind = .pseudocode, .address = address }, p)) |old| old.value.destroy();
}

fn offline(w: *W) !void {
    w.inventory = try Snapshot.restore(a, .{ .path = path, .kind = .functions },
        \\{"functions":[{"name":"g","address":4096,"size":16},{"name":"f","address":4128,"size":16},{"name":"k","address":4160,"size":16},{"name":"other","address":4192,"size":16}]}
    );
    w.auto.paused = true;
    w.offline = true;
    try put(w, 4096, identity);
    try put(w, 4128, send);
    try put(w, 4160, page("g(x);", call ++ x ++ tail));
    try put(w, 4192, page("y=g(x);", assign ++ call ++ x ++ tail));
    w.openAt(4128, .pseudocode);
}

test "数据流追踪 · 离线多跳沿原调用返回，切换方向、上一跳和接收位置跳转" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    try offline(w);
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 520, .height = 620, .scale = 1 });
    defer t.deinit();
    t.settle(0.15);
    select(w, 0);
    try shortcut(&t);
    try expect(t.hasText("下游 4") and t.hasText("返回值 · 调用点 0x1022"));
    try expect(!t.ctx.animating and t.ctx.frame_in == null);
    try click(&t, "3 跳");
    try click(&t, "上一跳");
    try click(&t, "去向");
    try expect(w.dialog == null and w.current.address == 4128 and w.panels.code_line == 2);
    // 同一行 y=g(x);k(y);，必须落在左值而非下一个实参。
    try expect(w.source.token == w.page().?.index.starts[2]);
    try shortcut(&t);
    try click(&t, "上游 2");
    try expect(t.hasText("返回值 · 调用点 0x1022"));
    try click(&t, "跳到来源");
    try expect(w.current.address == 4096 and w.panels.code_line == 2);
    const tkn = w.source.selected(w.page().?).?;
    try expect(tkn.decl == null and tkn.is("parameter"));
    try equal("x", tkn.text);
    try expect(w.loading == null and !w.book.dirty);
}

test "数据流追踪 · 无目标、错位、复杂实参及同名声明不连边，过期证据必须刷新" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    try offline(w);
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 900, .height = 620, .scale = 1 });
    defer t.deinit();
    t.settle(0.12);
    select(w, 0);
    try shortcut(&t);
    const expr =
        \\{"text":"+","kind":"operator"},{"text":"1","kind":"constant"},
    ;
    try put(w, 4096, page("return (x+1);", ret ++ x ++ expr ++ tail));
    t.settle(0.1);
    try expect(t.containsText("伪代码已变化"));
    t.key(.enter);
    t.settle(0.1);
    try expect(w.dialog == .data_flow and w.current.address == 4128);
    try click(&t, "刷新追踪");
    try expect(t.hasText("下游 1") and !t.containsText("伪代码已变化"));
    t.key(.escape);
    t.settle(0.1);
    const unknown =
        \\{"text":"g","kind":"function","address":4130},{"text":"(","kind":"punctuation"},
    ;
    const comma =
        \\{"text":",","kind":"punctuation"},
    ;
    try put(w, 4128, page("g(x);g(x+1);g(x,x);", unknown ++ x ++ tail ++ call ++ x ++ expr ++ tail ++ call ++ x ++ comma ++ x ++ tail));
    select(w, 0);
    try shortcut(&t);
    try expect(t.hasText("下游 0") and t.containsText("离线项目"));
    t.key(.escape);
    t.settle(0.1);
    const duplicate =
        \\{"text":"int ","kind":"type"},{"text":"y","kind":"variable","variable":2,"decl":"local"},{"text":";","kind":"punctuation"},
    ;
    try put(w, 4128, page("int y;g(y);", duplicate ++ call ++ y ++ tail));
    select(w, 1);
    try expect(!flow.available(w));
}

test "数据流追踪 · 递归调用只显示一次，复杂接收表达式不产生返回边" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    try offline(w);
    const plus =
        \\{"text":")","kind":"punctuation"},{"text":"+","kind":"operator"},{"text":"1","kind":"constant"},{"text":";","kind":"punctuation"},
    ;
    try put(w, 4128, page("y=g(x)+1;", assign ++ call ++ x ++ plus));
    try put(w, 4096, page("g(x);return (x);", call ++ x ++ tail ++ ret ++ x ++ tail));
    select(w, 0);
    flow.open(w);
    const rows = w.data_flow.downstream.rows.items;
    try expect(rows.len == 2 and rows[1].depth == 2 and rows[1].edge.from.address == 4096 and rows[1].edge.to.address == 4096);
    select(w, 1);
    flow.open(w);
    try expect(w.data_flow.upstream.rows.items.len == 0);
}
