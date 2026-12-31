const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const W = @import("workspace.zig").Workspace;
const Snapshot = @import("kuna.zig").Snapshot;
const Key = @import("project.zig").Key;
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const a = std.testing.allocator;
const sample = @import("config").root ++ "/decompiler/crates/kuna-analysis/tests/fixtures/passthrough_callfwd_x86_64";

test "实参类型 · 直接调用按形参位置更新两个调用方，一次撤销保留原型" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(sample);
    try finish(&state, &t);
    const forward: Key = .{ .kind = .pseudocode, .address = 0x401020 };
    const clobber: Key = .{ .kind = .pseudocode, .address = 0x401040 };
    for ([_]u64{ forward.address, clobber.address, 0x401000 }) |addr| {
        w.navigate(.{ .kind = .pseudocode, .address = addr });
        try finish(&state, &t);
    }
    w.recompile(&.{.{ .kind = .prototype, .value = "int narrow(long left, short right)" }});
    try finish(&state, &t);
    try expect(w.page().?.request.edits.len == 1);
    try expect(t.shortcut(.{ .key = 'y', .ctrl = true, .alt = true }));
    t.settle(0.2);
    try expect(t.hasText("已选 3/3"));
    try expect(w.pages.get(forward).?.request.edits.len == 0 and w.pages.get(clobber).?.request.edits.len == 0);
    try t.clickText("全不选");
    t.settle(0.1);
    try t.clickText("应用类型");
    t.settle(0.1);
    try expect(t.containsText("请至少选择一个实参") and w.types.batch == null);
    try @import("test_support.zig").clickTop(&t, "全选");
    try expect(t.hasText("已选 3/3"));
    // short 无法写入八字节参数，整批失败后仍可重新选择。
    try t.clickText("应用类型");
    try @import("test_support.zig").waitForJobs(&state, &t);
    try expect(t.containsText("Parameter type must occupy 8 bytes"));
    try expect(w.pages.get(forward).?.request.edits.len == 0 and w.pages.get(clobber).?.request.edits.len == 0);
    // 只选择第一个形参，第二个调用方的常量 5 不得生成断言。
    const omit = w.arguments.rows[1];
    var buf: [256]u8 = undefined;
    try t.clickText(try std.fmt.bufPrint(&buf, "{s} · {s} → {s}", .{ omit.edit.target, omit.old, omit.edit.value }));
    t.settle(0.1);
    try expect(t.hasText("已选 2/3"));
    try expect(t.shortcut(.{ .key = ui.Shortcut.enter, .ctrl = true }));
    try finish(&state, &t);
    try expect(t.containsText("已应用 2 项类型修改"));
    for ([_]Key{ forward, clobber }) |key| {
        const p = w.pages.get(key).?;
        try expect(p.request.edits.len == 1 and p.request.edits[0].parameter);
        try equal("long", p.request.edits[0].value);
        try equal(p.index.tokens[p.index.locals[0].token].text, p.request.edits[0].target);
        try expect(std.mem.find(u8, p.lines[0], "(long a0") != null);
    }
    t.key(.escape);
    t.settle(0.1);
    try expect(t.shortcut(.{ .key = 'z', .ctrl = true }));
    try finish(&state, &t);
    try expect(w.pages.get(forward).?.request.edits.len == 0 and w.pages.get(clobber).?.request.edits.len == 0);
    try expect(w.page().?.request.edits.len == 1);

    // 第二页来自旧缓存，重新反编译后已没有这个局部变量。
    const narrow = std.fmt.comptimePrint("{{\"text\":\"narrow\",\"kind\":\"function\",\"function\":{d},\"address\":{d}}},{{\"text\":\"(\",\"kind\":\"operator\"}},", .{ 0x401000, 0x401049 });
    const stale = caller("narrow(y,5);", narrow ++ y ++ comma ++ "{\"text\":\"5\",\"kind\":\"constant\"}," ++ tail, "");
    const old = w.pages.get(clobber).?;
    const replaced = try Snapshot.restore(a, old.request, stale);
    w.pages.getPtr(clobber).?.* = replaced;
    old.destroy();
    const first = w.pages.get(forward).?;
    w.openDialog(.arguments);
    t.settle(0.2);
    try expect(t.hasText("y · int → long"));
    try t.clickText("a1 · unsigned long → short");
    t.settle(0.1);
    try expect(t.hasText("已选 2/3"));
    try t.clickText("应用类型");
    try @import("test_support.zig").waitForJobs(&state, &t);
    try expect(!w.types.success and (t.containsText("0x401040") or t.containsText("未找到所选实参类型")));
    try expect(w.pages.get(forward).? == first and w.pages.get(clobber).? == replaced);
}

const path = "calls.so";
const callee =
    \\{"functions":[{"code":"int f(char *p, short n) {\n}","tokens":[
    \\{"text":"int f(","kind":"text"},{"text":"char","kind":"type"},{"text":" ","kind":"whitespace"},{"text":"*","kind":"operator"},{"text":"p","kind":"parameter","decl":"param"},
    \\{"text":", ","kind":"text"},{"text":"short ","kind":"type"},{"text":"n","kind":"parameter","decl":"param"},{"text":") {","kind":"text"},{"text":"\n","kind":"newline"},{"text":"}","kind":"text"}]}]}
;
const head =
    \\{"text":"int g(","kind":"text"},{"text":"int ","kind":"type"},{"text":"x","kind":"parameter","decl":"param"},{"text":") {","kind":"text"},{"text":"\n","kind":"newline"},
    \\{"text":"int ","kind":"type"},{"text":"y","kind":"variable","variable":1,"decl":"local"},{"text":";","kind":"operator"},{"text":"\n","kind":"newline"},
;
const call =
    \\{"text":"f","kind":"function","function":4096,"address":4129},{"text":"(","kind":"operator"},
;
const comma =
    \\{"text":",","kind":"operator"},
;
const x =
    \\{"text":"x","kind":"parameter"},
;
const y =
    \\{"text":"y","kind":"variable","variable":1},
;
const begin =
    \\{"text":"(","kind":"operator"},
;
const end =
    \\{"text":")","kind":"operator"},
;
const tail = end ++
    \\{"text":";","kind":"operator"},
;

fn caller(comptime code: []const u8, comptime tokens: []const u8, comptime edits: []const u8) []const u8 {
    return "{\"functions\":[{\"code\":\"int g(int x) {\\nint y;\\n" ++ code ++ "\\n}\",\"tokens\":[" ++ head ++ tokens ++
        \\{"text":"\n","kind":"newline"},{"text":"}","kind":"text"}]}],"edits":[
    ++ edits ++ "]}";
}

fn cache(w: *W, address: u64, data: []const u8) !void {
    const page = try Snapshot.restore(a, .{ .path = path, .kind = .pseudocode, .address = address }, data);
    errdefer page.destroy();
    try expect(page.index.locals.len >= 2);
    if (try w.pages.fetchPut(a, .{ .kind = .pseudocode, .address = address }, page)) |old| old.value.destroy();
}

test "实参类型 · 仅传播括号内的唯一变量，拒绝冲突、错位、表达式、重名和过期预览" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    w.inventory = try Snapshot.restore(a, .{ .path = path, .kind = .functions },
        \\{"functions":[{"name":"f","address":4096,"size":16},{"name":"g","address":4128,"size":64}]}
    );
    w.auto.paused = true;
    try cache(w, 4096, callee);
    const nested =
        \\{"text":"h","kind":"function","function":4200,"address":4132},
    ;
    const expr =
        \\{"text":"+","kind":"operator"},{"text":"1","kind":"constant"},
    ;
    const good = caller("f((y),h(x,y));f(y,x);", call ++ begin ++ y ++ end ++ comma ++ nested ++ begin ++ x ++ comma ++ y ++ end ++ tail ++ call ++ y ++ comma ++ x ++ tail, "");
    try cache(w, 4128, good);
    w.navigate(.{ .kind = .pseudocode, .address = 4096 });
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 900, .height = 690, .scale = 1 });
    defer t.deinit();
    t.settle(0.1);
    w.openDialog(.arguments);
    t.settle(0.2);
    try expect(t.hasText("y · int → char *") and t.hasText("x · int → short"));
    try expect(w.arguments.rows[1].uses == 2 and !w.arguments.rows[1].edit.parameter);
    const mismatch =
        \\{"text":"]","kind":"operator"},
    ;
    const conflict = caller("f(x,x);f(y+1,x);f(y);f((x],y);", call ++ x ++ comma ++ x ++ tail ++ call ++ y ++ expr ++ comma ++ x ++ tail ++ call ++ y ++ tail ++ call ++ begin ++ x ++ mismatch ++ comma ++ y ++ tail, "");
    try cache(w, 4128, conflict);
    try t.clickText("应用类型");
    t.settle(0.1);
    try expect(t.containsText("调用点已变化") and w.types.batch == null and !w.book.dirty);
    try t.clickText("刷新预览");
    t.settle(0.1);
    try expect(w.arguments.conflicts == 1 and t.containsText("没有可更新的实参"));
    const duplicate =
        \\{"text":"int ","kind":"type"},{"text":"y","kind":"variable","variable":2,"decl":"local"},{"text":";","kind":"operator"},
    ;
    const assertion =
        \\{"kind":"type","target":"x","value":"int","parameter":true}
    ;
    try cache(w, 4128, caller("int y;f(y,x);", duplicate ++ call ++ y ++ comma ++ x ++ tail, assertion));
    try t.clickText("刷新预览");
    t.settle(0.1);
    try expect(t.containsText("没有可更新的实参") and w.arguments.skipped == 2);
    // 限制的是调用方数，每个函数有两项修改。
    const max_count = @import("signatures.zig").max_count;
    for (0..max_count + 1) |i| try cache(w, 4128 + 64 * i, good);
    try t.clickText("刷新预览");
    t.settle(0.1);
    try t.clickText("应用类型");
    t.settle(0.1);
    try expect(t.containsText("个调用方，请分批选择") and w.types.batch == null and !w.book.dirty);
}
