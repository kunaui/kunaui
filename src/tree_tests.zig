const std = @import("std");
const ui = @import("nanoui").ui;
const calls = @import("calls.zig");
const kuna = @import("kuna.zig");
const State = @import("app.zig").State;
const W = @import("workspace.zig").Workspace;
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const a = std.testing.allocator;
const io = std.testing.io;

fn click(t: *ui.Tester, text: []const u8) !void {
    try t.clickText(text);
    t.settle(0.1);
}

test "引用树加载后可以切换调用图、跳转函数和精确调用点" {
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    w.open(@import("config").root ++ "/tests/fixtures/android-binder/x86_64-linux-android.so");
    try finish(&state, &t);
    try expect(w.jump("0x4a30"));
    calls.showTree(w);
    try finish(&state, &t);
    try expect(w.current.kind == .calls and t.hasText("根函数") and t.hasText("0x4a63"));
    const cached = w.page().?;
    try click(&t, "返回调用图");
    try expect(t.hasText("当前函数") and !t.hasText("根函数"));
    try click(&t, "跨函数引用树");
    try expect(w.page() == cached and t.hasText("根函数"));
    try click(&t, "0x4b20");
    try finish(&state, &t);
    try expect(w.current.kind == .assembly and w.current.address == 0x4b20);
    w.travel(false);
    t.resize(390, 680);
    t.settle(0.2);
    try expect(t.hasText("返回调用图") and w.page() == cached);
    try click(&t, "0x4a63");
    try finish(&state, &t);
    try expect(w.current.kind == .assembly and w.current.address == 0x4a30 and w.selected_address == 0x4a63);
    calls.showGraph(w);
    t.settle(0.2);
    try expect(t.hasText("当前函数") and w.page() == cached);
}

const Fixture = struct {
    workspace: W = .init(a, io),
    snapshot: kuna.Snapshot = .{
        .arena = .init(a),
        .request = .{ .path = "cycle", .kind = .calls },
        .calls = &.{
            .{ .from = 0x1000, .to = 0x2000, .site = 0x1004 },
            .{ .from = 0x1000, .to = 0x2000, .site = 0x1008 },
            .{ .from = 0x1000, .to = 0x3000, .site = 0x1010 },
            .{ .from = 0x2000, .to = 0x4000, .site = 0x2008 },
            .{ .from = 0x3000, .to = 0x4000, .site = 0x3008 },
            .{ .from = 0x4000, .to = 0x1000, .site = 0x4008 },
            .{ .from = 0x4000, .to = 0x4000, .site = 0x4010 },
        },
    },

    fn view(self: *Fixture, c: *ui.Context) void {
        if (self.workspace.current.kind == .calls) calls.view(&self.workspace, c, &self.snapshot);
    }
};

test "递归、循环与共享后继按路径展开，切换方向后保留分支和调用点" {
    var fixture: Fixture = .{};
    defer fixture.snapshot.arena.deinit();
    const w = &fixture.workspace;
    defer w.deinit();
    w.current = .{ .address = 0x1000, .kind = .calls };
    calls.showTree(w);
    var t: ui.Tester = undefined;
    try t.init(a, .init(&fixture, Fixture.view), .{ .width = 390, .height = 740, .scale = 1 });
    defer t.deinit();
    t.settle(0.2);
    try click(&t, "展开");
    try expect(t.hasText("0x2008") and !t.hasText("0x3008"));
    try click(&t, "展开");
    try expect(t.hasText("循环") and t.hasText("递归") and t.hasText("0x4010"));
    try click(&t, "展开");
    try expect(t.hasText("0x3008") and t.hasText("0x2008"));
    try click(&t, "收起");
    try expect(!t.hasText("0x2008") and !t.hasText("循环") and t.hasText("0x3008"));
    try click(&t, "调用者");
    try expect(t.hasText("0x4008") and !t.hasText("0x3008"));
    try click(&t, "展开");
    try expect(t.hasText("0x2008") and t.hasText("0x3008") and t.hasText("递归"));
    try click(&t, "被调用者");
    try expect(t.hasText("0x3008") and !t.hasText("0x2008"));
    try click(&t, "全部收起");
    try expect(!t.hasText("0x3008"));
    try click(&t, "2 处");
    try expect(t.hasText("0x1004") and t.hasText("0x1008"));
    try click(&t, "返回引用树");
    try expect(t.hasText("根函数") and w.current.address == 0x1000);
    try click(&t, "2 处");
    try click(&t, "0x1008");
    try expect(w.current.kind == .assembly and w.current.address == 0x1000 and w.selected_address == 0x1008);
}
