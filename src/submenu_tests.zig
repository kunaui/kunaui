const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const finish = @import("test_support.zig").finish;
const a = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const sample = @import("config").root ++ "/tests/fixtures/field-offset-pointers/fields_x86_64.so";

fn openMenu(state: *State, t: *ui.Tester) !u64 {
    const w = &state.workspace;
    const target = t.findText("page_leaf") orelse return error.NoTarget;
    t.rightClick(target.x + target.w / 2, target.y + target.h / 2);
    t.settle(0.1);
    try expect(w.menu != null and w.menu.?.kind == .functions);
    return w.functions()[w.menu.?.index].address;
}

fn hover(t: *ui.Tester, name: []const u8) !void {
    const r = t.findText(name) orelse return error.NoTarget;
    t.move(r.x + 5, r.y + r.h / 2);
    t.settle(0.1);
}

test "右键子菜单悬停展开，跨菜单复制右键目标，外部点击关闭全部" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(sample);
    try finish(&state, &t);
    const current = w.current;
    const address = try openMenu(&state, &t);
    try expect(!t.hasText("复制十进制地址"));
    try hover(&t, "更多复制格式");
    const parent = t.findText("更多复制格式") orelse return error.NoParent;
    const child = t.findText("复制十进制地址") orelse return error.NoChild;
    try expect(child.x >= parent.x + parent.w or child.x + child.w <= parent.x);
    try t.clickText("复制十进制地址");
    var buf: [32]u8 = undefined;
    try equal(try std.fmt.bufPrint(&buf, "{d}", .{address}), t.clipboard.items);
    try expect(w.menu == null and std.meta.eql(current, w.current));
    _ = try openMenu(&state, &t);
    try hover(&t, "更多视图");
    try expect(t.hasText("查看调用图"));
    t.click(1, 1);
    try expect(w.menu == null and std.meta.eql(current, w.current));
}

test "右键子菜单键盘逐层返回，回车按右键函数切换视图" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(sample);
    try finish(&state, &t);
    const address = try openMenu(&state, &t);
    try hover(&t, "更多视图");
    t.key(.left);
    try expect(w.menu != null and !t.hasText("查看调用图"));
    t.key(.right);
    try expect(t.hasText("查看控制流图"));
    t.key(.escape);
    try expect(w.menu != null and !t.hasText("查看控制流图"));
    t.key(.enter);
    try expect(t.hasText("查看控制流图"));
    t.key(.down);
    t.key(.up);
    t.key(.enter);
    try finish(&state, &t);
    try expect(w.menu == null and w.current.kind == .graph and w.current.address == address);
}

test "窄屏子菜单在同一列切换，可点返回并再次选择格式" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(sample);
    try finish(&state, &t);
    const address = try openMenu(&state, &t);
    t.resize(320, 550);
    t.settle(0.1);
    try t.clickText("更多复制格式");
    t.settle(0.1);
    const child = t.findText("复制无前缀地址") orelse return error.NoChild;
    try expect(child.x >= 0 and child.x + child.w <= 320 and child.y + child.h <= 550);
    try expect(!t.hasText("复制名称"));
    try t.clickText("返回上级");
    t.settle(0.1);
    try expect(t.hasText("复制名称") and !t.hasText("复制无前缀地址"));
    t.key(.right);
    t.key(.end);
    t.key(.home);
    t.key(.enter);
    var buf: [32]u8 = undefined;
    try equal(try std.fmt.bufPrint(&buf, "{x}", .{address}), t.clipboard.items);
    try expect(w.menu == null);
}
