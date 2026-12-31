const std = @import("std");
const ui = @import("nanoui").ui;
const calls = @import("calls.zig");
const kuna = @import("kuna.zig");
const State = @import("app.zig").State;
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const a = std.testing.allocator;

fn click(t: *ui.Tester, text: []const u8) !void {
    try t.clickText(text);
    t.settle(0.15);
}

fn filter(t: *ui.Tester, text: []const u8) !void {
    try expect(t.shortcut(.{ .key = 'f', .ctrl = true }));
    t.settle(0.1);
    t.typeText(text);
    t.settle(0.15);
}

fn binder(state: *State, t: *ui.Tester) !void {
    try t.init(a, .init(state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    errdefer t.deinit();
    const w = &state.workspace;
    w.open(@import("config").root ++ "/tests/fixtures/android-binder/x86_64-linux-android.so");
    try finish(state, t);
    try expect(w.jump("define_level"));
    calls.showGraph(w);
    try finish(state, t);
}

test "调用筛选按地址切换中心并在改名后同时匹配原名和别名" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try binder(&state, &t);
    defer t.deinit();
    try filter(&t, "4B20");
    try expect(w.calls.editing(&t.ctx) and t.hasText("0x4b20"));
    t.key(.escape);
    try expect(!w.calls.editing(&t.ctx) and w.current.kind == .calls);
    try click(&t, "0x4b20");
    try expect(w.current.address == 0x4b20 and w.current.kind == .calls);
    w.book.put(a, .{ .address = 0x4a30, .owner = 0x4a30, .alias = "BinderRoot" });
    w.filter();
    try filter(&t, "DEFINE_LEVEL");
    try expect(t.hasText("BinderRoot") and t.hasText("0x4a30"));
    try filter(&t, "binderroot");
    try expect(t.hasText("0x4a30"));
    w.book.put(a, .{ .address = 0x4a30, .owner = 0x4a30, .alias = "EntryPoint" });
    w.filter();
    t.settle(0.1);
    try expect(t.hasText("没有匹配的调用关系") and !t.hasText("0x4a30"));
    try click(&t, "清除");
    try expect(t.hasText("EntryPoint") and t.hasText("0x4a30"));
}

test "调用筛选在窄屏切换引用树并跳转到精确调用点" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try binder(&state, &t);
    defer t.deinit();
    t.resize(390, 680);
    t.settle(0.15);
    try filter(&t, "0X4A63");
    try expect(t.hasText("0x4b20") and !w.show_list and w.dialog == null);
    try click(&t, "跨函数引用树");
    try expect(t.hasText("已展开范围") and t.hasText("0x4a63"));
    try filter(&t, "not_a_target");
    try expect(t.hasText("没有匹配的调用关系"));
    const clear = t.findText("清除") orelse return error.MissingClearButton;
    try expect(clear.x >= 0 and clear.x + clear.w <= 390);
    try click(&t, "清除");
    try filter(&t, "4a63");
    try click(&t, "0x4a63");
    try finish(&state, &t);
    try expect(w.current.kind == .assembly and w.current.address == 0x4a30);
    try expect(w.selected_address == 0x4a63 and w.panels.byte == 0x4a63);
}

test "调用筛选保留已展开祖先、重复调用点和原始行号" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    w.inventory = try kuna.Snapshot.restore(a, .{ .path = "offline.bin", .kind = .functions },
        \\{"functions":[{"address":4096,"name":"init"},{"address":8192,"name":"first"},{"address":12288,"name":"second"},{"address":16384,"name":"child"}]}
    );
    {
        const page = try kuna.Snapshot.restore(a, .{ .path = "offline.bin", .kind = .calls },
            \\[{"from":4096,"to":8192,"site":4100},{"from":4096,"to":12288,"site":4104},{"from":12288,"to":16384,"site":12296},{"from":12288,"to":16384,"site":12300}]
        );
        errdefer page.destroy();
        try w.pages.put(a, .{ .kind = .calls, .address = 0 }, page);
    }
    w.offline = true;
    w.filter();
    w.navigate(.{ .kind = .calls, .address = 0x1000, .symbol = 0 });
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 390, .height = 740, .scale = 1 });
    defer t.deinit();
    t.settle(0.2);
    try filter(&t, "0x00001008");
    try expect(t.hasText("1/2") and !t.hasText("0x2000") and t.hasText("0x3000"));
    try click(&t, "跨函数引用树");
    try expect(t.hasText("0x1008") and !t.hasText("0x1004"));
    try click(&t, "清除");
    try click(&t, "展开");
    try filter(&t, "300C");
    try expect(t.hasText("1/3") and !t.hasText("0x2000") and t.hasText("0x3000") and t.hasText("0x4000"));
    try click(&t, "收起");
    try expect(t.hasText("0/2") and t.hasText("没有匹配的调用关系"));
    try click(&t, "清除");
    try expect(t.hasText("0x2000") and t.hasText("0x3000") and !t.hasText("0x4000"));
    try click(&t, "展开");
    try filter(&t, "300C");
    try click(&t, "2 处");
    try expect(t.hasText("0x3008") and t.hasText("0x300c"));
    try click(&t, "0x300c");
    try expect(w.current.kind == .assembly and w.current.address == 0x3000 and w.selected_address == 0x300c);
}
