const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const W = @import("workspace.zig").Workspace;
const frame = @import("frame.zig");
const kuna = @import("kuna.zig");
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const a = std.testing.allocator;
const io = std.testing.io;
const sample = @import("config").root ++ "/tests/fixtures/eh-frame-stack/ehstack32";
const request: kuna.Request = .{ .path = "frame.bin", .kind = .pseudocode, .address = 4096 };

fn show(t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .key = 'f', .ctrl = true, .alt = true }));
    t.settle(0.15);
    try expect(t.hasText("函数栈帧"));
}

fn click(t: *ui.Tester, text: []const u8) !void {
    try t.clickText(text);
    t.settle(0.15);
}

test "函数栈帧从反汇编请求分析，定位数组声明、引用、指令和离线参数" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "stack.elf", io, .{});
    const input = try tmp.dir.realPathFileAlloc(io, "stack.elf", a);
    defer a.free(input);
    const path = try std.mem.concat(a, u8, &.{ input, ".kdb" });
    defer a.free(path);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(input);
    try finish(&state, &t);
    try expect(w.jump("h"));
    try finish(&state, &t);
    try show(&t);
    try finish(&state, &t);
    try expect(t.hasText("-0x1c") and t.hasText("12 B") and t.hasText("unsigned int[3]"));
    try expect(t.hasText("重叠"));
    try click(&t, "复制摘要");
    try expect(std.mem.find(u8, t.clipboard.items, "v1") != null and std.mem.find(u8, t.clipboard.items, "-0x1c") != null);
    try click(&t, "变量");
    try expect(w.dialog == null and w.layouts.variables.visible and w.variables.last != null);
    w.layouts.variables.visible = false;
    try show(&t);
    w.frame.query.set("-0x1c");
    w.frame.filter(w, w.cached(.pseudocode).?);
    t.settle(0.15);
    try expect(w.frame.hits.items.len == 1 and t.hasText("v1"));
    try click(&t, "L3");
    try expect(w.dialog == null and w.current.kind == .pseudocode and w.panels.code_line == 2);
    try equal("v1", w.source.selected(w.page().?).?.text);
    try show(&t);
    w.frame.query.set("V1");
    w.frame.filter(w, w.cached(.pseudocode).?);
    t.settle(0.15);
    try click(&t, "2 处");
    try expect(w.dialog == .usages and w.usages.hits.items.len == 3);
    try click(&t, "L7");
    try expect(w.dialog == null and w.selected_address == 0x80480ac);
    try show(&t);
    w.frame.query.set("80480B7");
    w.frame.filter(w, w.cached(.pseudocode).?);
    t.settle(0.15);
    try click(&t, "0x80480b7");
    try expect(w.dialog == null and w.current.kind == .assembly and w.selected_address == 0x80480b7);
    w.save(path);
    try finish(&state, &t);
    try tmp.dir.deleteFile(io, "stack.elf");
    w.open(path);
    try finish(&state, &t);
    try expect(w.offline);
    t.resize(390, 680);
    t.settle(0.15);
    try show(&t);
    w.frame.query.set("+0x4");
    w.frame.filter(w, w.cached(.pseudocode).?);
    t.settle(0.15);
    try expect(t.hasText("+0x4") and t.hasText("参数") and t.hasText("a0"));
    try expect(w.frame.hits.items.len == 1);
    t.key(.enter);
    t.settle(0.15);
    try expect(w.dialog == null and w.panels.code_line == 0 and w.source.selected(w.page().?).?.is("parameter"));
    try expect(w.offline and !w.busy());
    try expect(w.frame.query.text().len != 0);
}

test "函数栈帧保留原始编号，排除寄存器，旧快照与空栈有别" {
    const legacy = try kuna.Snapshot.restore(a, request,
        \\{"functions":[{"code":"old"}]}
    );
    defer legacy.destroy();
    try expect(legacy.stack == null);
    const empty = try kuna.Snapshot.restore(a, request,
        \\{"functions":[{"code":"empty","variables":[{"kind":"arg","stack_offset":null,"arg_index":0}]}]}
    );
    defer empty.destroy();
    try expect(empty.stack.?.len == 0);
    const snap = try kuna.Snapshot.restore(a, request,
        \\{"functions":[{"code":"same","variables":[
        \\  {"kind":"register","name":"same","size":4},
        \\  {"kind":"stack","name":"same","stack_offset":0,"size":4},
        \\  {"kind":"stack","name":"same","stack_offset":-4}],
        \\ "tokens":[{"text":"same","kind":"variable","decl":"local","variable":2}]}]}
    );
    defer snap.destroy();
    const bytes = try snap.encode(a);
    defer a.free(bytes);
    const restored = try kuna.Snapshot.restore(a, request, bytes);
    defer restored.destroy();
    const slots = restored.stack.?;
    try expect(slots.len == 2 and slots[0].stack_offset == 0 and slots[1].size == null);
    try expect(slots[0].localId(&restored.index) == null and slots[1].localId(&restored.index) == 0);
}

fn frameView(w: *W, c: *ui.Context) void {
    const root = ui.div(c).column().sizeFull().p(12).gap(10);
    defer root.end();
    frame.view(w, c);
}

test "函数栈帧区分复用区间和空隙，筛选不改变区间，未知大小不外推" {
    const snap = try kuna.Snapshot.restore(a, request,
        \\{"functions":[{"code":"x","variables":[
        \\ {"name":"bottom","kind":"stack","stack_offset":-9223372036854775808,"size":8},
        \\ {"name":"next","kind":"stack","stack_offset":4,"size":0},
        \\ {"name":"last","kind":"stack","stack_offset":9223372036854775807,"size":8}],
        \\ "stack_objects":[{"name":"initial","id":"object_a_1","defined":true,"stack_offset":-16,"size":12,
        \\ "uses":[{"address":4098,"slot":1,"type":"Pair"},{"address":4100,"slot":2,"type":"Handle"}]},
        \\ {"name":"reuse","id":"object_b_1","defined":false,"stack_offset":-12,"size":4,"uses":[]}]}]}
    );
    defer snap.destroy();
    const bytes = try snap.encode(a);
    defer a.free(bytes);
    var w = W.init(a, io);
    defer w.deinit();
    w.current = .{ .address = request.address, .kind = .pseudocode };
    try w.pages.put(a, .{ .address = request.address, .kind = .pseudocode }, try kuna.Snapshot.restore(a, request, bytes));
    w.dialog = .frame;
    w.input.focus();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&w, frameView), .{ .width = 730, .height = 510, .scale = 1 });
    defer t.deinit();
    t.settle(0.2);
    const rows = w.frame.rows.items;
    try expect(rows.len == 5 and rows[0].id == 0 and rows[4].id == 2);
    try expect(rows[1].overlap and rows[2].overlap and !rows[3].overlap);
    try expect(rows[3].gap == 8 and rows[4].gap == 0 and t.hasText("大小未知"));
    try click(&t, "initial");
    try expect(t.hasText("0x1002") and t.hasText("输入 1 · Pair"));
    try expect(t.shortcut(.{ .key = 'c', .ctrl = true }));
    const initial = "initial\t多种引用类型\t-0x10\t12 B\t引用 2 处";
    try equal(initial, t.clipboard.items);
    try click(&t, "复制筛选结果");
    try expect(std.mem.find(u8, t.clipboard.items, initial ++ "\nreuse\t") != null);
    try expect(std.mem.find(u8, t.clipboard.items, "+0x4\t大小未知\t") != null);
    try expect(std.mem.countScalar(u8, t.clipboard.items, '\n') == 4);
    t.key(.end);
    t.settle(0.1);
    try expect(w.frame.cursor == w.frame.hits.items.len - 1);
    t.key(.home);
    t.settle(0.1);
    try expect(w.frame.cursor == 0);
    t.key(.page_down);
    t.settle(0.1);
    try expect(w.frame.cursor == @min(@as(usize, 8), w.frame.hits.items.len - 1));
    t.key(.page_up);
    t.settle(0.1);
    try expect(w.frame.cursor == 0);
    t.key(.down);
    t.settle(0.15);
    try expect(w.frame.cursor == 1);
    try click(&t, "-0x10");
    try expect(w.frame.hits.items.len == 1 and t.hasText("initial"));
    try click(&t, "复制筛选结果");
    try equal(initial, t.clipboard.items);
    try click(&t, "清除");
    try expect(w.frame.hits.items.len == 5 and t.hasText("reuse"));
    t.typeText("0x1004");
    t.settle(0.15);
    try expect(t.hasText("输入 2 · Handle") and t.hasText("0x1004") and t.hasText("重叠"));
    try expect(!t.hasText("reuse") and w.frame.hits.items.len == 1);
    t.key(.home);
    t.settle(0.1);
    try expect(w.frame.cursor == 0);
    t.typeText("zzz");
    t.settle(0.15);
    try expect(t.hasText("没有匹配的栈帧条目"));
    try click(&t, "复制筛选结果");
    try equal(initial, t.clipboard.items);
}
