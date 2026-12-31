const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const kuna = @import("kuna.zig");
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const a = std.testing.allocator;

fn show(state: *State, t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .key = 'p', .ctrl = true, .alt = true }));
    try finish(state, t);
    try expect(t.hasText("函数调用路径"));
}

fn click(t: *ui.Tester, text: []const u8) !void {
    try t.clickText(text);
    t.settle(0.15);
}

fn choose(t: *ui.Tester, query: []const u8) void {
    t.typeText(query);
    t.key(.enter);
    t.settle(0.15);
}

test "调用路径按地址加载并精确跳转到调用点和目标函数" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    w.open(@import("config").root ++ "/tests/fixtures/android-binder/x86_64-linux-android.so");
    try finish(&state, &t);
    try expect(w.jump("define_level"));
    try finish(&state, &t);
    try show(&state, &t);
    const page = w.cached(.calls).?;
    choose(&t, "0x4B20");
    try expect(t.hasText("1 次调用") and t.hasText("入口 0x4b20"));
    try click(&t, "调用点 0x4a63");
    try finish(&state, &t);
    try expect(w.dialog == null and w.current.kind == .assembly and w.current.address == 0x4a30);
    try expect(w.selected_address == 0x4a63 and w.panels.byte == 0x4a63);
    t.resize(390, 680);
    try show(&state, &t);
    choose(&t, "4b20");
    try click(&t, "入口 0x4b20");
    try finish(&state, &t);
    try expect(w.dialog == null and w.current.kind == .assembly and w.current.address == 0x4b20);
    try expect(w.selected_address == 0x4b20 and w.cached(.calls) == page);
}

test "离线调用路径按别名和原名筛选，交换方向后区分不可达和同一函数" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    w.inventory = try kuna.Snapshot.restore(a, .{ .path = "offline.bin", .kind = .functions },
        \\{"functions":[{"address":4096,"name":"init"},{"address":8192,"name":"dispatch"},{"address":12288,"name":"on_event"}]}
    );
    {
        const page = try kuna.Snapshot.restore(a, .{ .path = "offline.bin", .kind = .calls },
            \\[{"from":4096,"site":4100,"to":8192},{"from":8192,"site":8200,"to":12288}]
        );
        errdefer page.destroy();
        try w.pages.put(a, .{ .kind = .calls, .address = 0 }, page);
    }
    w.offline = true;
    w.book.put(a, .{ .owner = 12288, .address = 12288, .alias = "HandleMessage" });
    w.filter();
    w.navigate(.{ .address = 4096, .symbol = 0, .kind = .calls });
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    t.settle(0.2);
    try show(&state, &t);
    t.typeText("missing_function");
    t.settle(0.1);
    try expect(t.hasText("没有匹配的函数"));
    try click(&t, "终点");
    choose(&t, "message");
    try expect(t.hasText("2 次调用") and t.hasText("调用点 0x1004") and t.hasText("调用点 0x2008"));
    try click(&t, "交换");
    try expect(t.hasText("没有可达路径") and !t.hasText("调用点 0x2008"));
    try click(&t, "终点");
    choose(&t, "ON_EVENT");
    try expect(t.hasText("0 次调用") and t.hasText("入口 0x3000"));
    try click(&t, "起点");
    choose(&t, "dispatch");
    try expect(t.hasText("1 次调用") and t.hasText("调用点 0x2008"));
    t.key(.escape);
    try expect(w.dialog == null and w.current.kind == .calls and w.current.address == 4096);
}
