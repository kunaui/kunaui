const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const W = @import("workspace.zig").Workspace;
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";

fn setup(state: *State, t: *ui.Tester) !void {
    try t.init(std.testing.allocator, .init(state, State.view), .{ .width = 1200, .height = 1100, .scale = 1 });
    errdefer t.deinit();
    state.workspace.open(sample);
    try finish(state, t);
}

fn click(t: *ui.Tester, label: []const u8) !void {
    try t.clickText(label);
    t.settle(0.12);
}

fn row(w: *const W, t: *ui.Tester, idx: usize, ctrl: bool, shift: bool) !void {
    t.setMods(.{ .ctrl = ctrl, .shift = shift });
    defer t.setMods(.{});
    try click(t, w.functions()[idx].name);
}

fn selected(w: *const W, indices: []const usize) !void {
    try expect(w.multi.count() == indices.len);
    for (indices) |i| try expect(w.multi.contains(i));
}

fn group(t: *ui.Tester, name: []const u8) !void {
    try click(t, "分组");
    try expect(!t.hasText("单个函数"));
    t.typeText(name);
    try click(t, "新建并移入");
}

test "函数多选按显示顺序连选、追加与切换，不改变导航历史" {
    var state = State.init(std.testing.allocator, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t);
    defer t.deinit();
    const w = &state.workspace;
    const ids = w.matches.items[0..4].*;
    const before = w.current;
    const cursor = w.cursor;
    try row(w, &t, ids[3], true, false);
    try row(w, &t, ids[0], true, false);
    try row(w, &t, ids[1], true, true);
    try selected(w, &.{ ids[0], ids[1], ids[3] });
    try row(w, &t, ids[2], false, true);
    try selected(w, ids[0..3]);
    try row(w, &t, ids[1], true, false);
    try selected(w, &.{ ids[0], ids[2] });
    try expect(t.hasText("已选 2"));
    try click(&t, "地址");
    try expect(w.order.descending);
    try selected(w, &.{ ids[0], ids[2] });
    try row(w, &t, ids[3], false, true);
    try selected(w, ids[1..]);
    t.key(.escape);
    try selected(w, &.{});
    try expect(w.current.symbol == before.symbol and w.current.address == before.address and w.cursor == cursor);
    try row(w, &t, ids[1], true, false);
    try row(w, &t, ids[2], false, false);
    try finish(&state, &t);
    try selected(w, &.{});
    try expect(w.current.symbol == ids[2]);
}

test "多选工具条只给选中函数着色、设进度和分组，普通对话框保留原范围" {
    var state = State.init(std.testing.allocator, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t);
    defer t.deinit();
    const w = &state.workspace;
    const ids = [_]usize{ w.matches.items[1], w.matches.items[3] };
    for (ids) |idx| try row(w, &t, idx, true, false);
    try click(&t, "着色");
    try expect(t.hasText("仅应用于选中的 2 个函数") and !t.containsText("筛选结果 ("));
    try click(&t, "珊瑚红");
    try click(&t, "应用标签");
    try click(&t, "设进度");
    try click(&t, "设为已审阅");
    try expect(t.hasText("将更新 2 个函数"));
    try click(&t, "应用进度");
    try group(&t, "Review pair");
    try selected(w, &ids);
    for (0..w.functions().len) |i| {
        const pair = i == ids[0] or i == ids[1];
        try expect(w.colors.at(i) == @intFromBool(pair));
        const status: @import("review.zig").Status = if (pair) .reviewed else .unreviewed;
        try expect(w.review.at(i) == status);
        try expect(w.groups.members[i] == @intFromBool(pair));
    }
    try expect(t.shortcut(.{ .key = 'g', .ctrl = true, .shift = true }));
    t.settle(0.12);
    try expect(t.containsText("筛选结果 (") and !t.hasText("仅应用于选中的 2 个函数"));
    t.key(.escape);
    t.settle(0.12);
    try selected(w, &ids);
    try row(w, &t, ids[0], true, false);
    try click(&t, "设进度");
    try click(&t, "设为未审阅");
    try click(&t, "应用进度");
    try expect(w.review.at(ids[0]) == .reviewed and w.review.at(ids[1]) == .unreviewed);
}

test "筛选收窄时剔除隐藏函数，清除筛选后批量操作不会扩大选区" {
    var state = State.init(std.testing.allocator, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t);
    defer t.deinit();
    const w = &state.workspace;
    try click(&t, "全选");
    try selected(w, w.matches.items);
    try expect(t.shortcut(.{ .key = 'f', .ctrl = true }));
    t.settle(0.12);
    t.typeText("status");
    t.settle(0.12);
    try expect(w.matches.items.len > 0 and w.matches.items.len < w.functions().len);
    try selected(w, w.matches.items);
    try click(&t, "清空");
    try selected(w, &.{});
    try click(&t, "全选");
    try selected(w, w.matches.items);
    try expect(w.jump("definite"));
    try finish(&state, &t);
    try expect(w.matches.items.len == w.functions().len);
    try click(&t, "着色");
    try click(&t, "薄荷绿");
    try click(&t, "应用标签");
    for (w.functions(), 0..) |f, i| {
        const matched = std.ascii.findIgnoreCase(f.name, "status") != null;
        try expect(w.multi.contains(i) == matched);
        try expect((w.colors.at(i) == 3) == matched);
    }
}

test "折叠分组从选区移除，跨组连选和全选均跳过折叠行" {
    var state = State.init(std.testing.allocator, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t);
    defer t.deinit();
    const w = &state.workspace;
    const ids = w.matches.items[0..3].*;
    try row(w, &t, ids[0], true, false);
    try group(&t, "First group");
    try click(&t, "清空");
    try row(w, &t, ids[1], true, false);
    try group(&t, "Middle group");
    try click(&t, "Middle group");
    try selected(w, &.{});
    try row(w, &t, ids[0], true, false);
    try row(w, &t, ids[2], false, true);
    try selected(w, &.{ ids[0], ids[2] });
    try expect(t.shortcut(.{ .key = 'a', .ctrl = true }));
    try expect(w.multi.count() == w.matches.items.len - 1 and !w.multi.contains(ids[1]));
    try click(&t, "设进度");
    try click(&t, "设为待复查");
    try click(&t, "应用进度");
    try expect(w.review.at(ids[1]) == .unreviewed and w.review.at(ids[2]) == .revisit);
}

test "多行选区 · Ctrl+A 随侧栏和反汇编的最后一次选择切换" {
    var state = State.init(std.testing.allocator, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t);
    defer t.deinit();
    const w = &state.workspace;
    try expect(w.jump("joined"));
    try finish(&state, &t);
    const id = w.matches.items[1];
    try row(w, &t, id, true, false);
    try click(&t, "0000100c");
    try expect(t.shortcut(.{ .key = 'a', .ctrl = true }));
    try selected(w, &.{id});
    try expect(t.hasText("复制选区"));
    try row(w, &t, w.matches.items[2], true, false);
    try expect(t.shortcut(.{ .key = 'a', .ctrl = true }));
    try selected(w, w.matches.items);
    try expect(!t.hasText("复制选区"));
}
