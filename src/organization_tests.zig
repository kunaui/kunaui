const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const a = std.testing.allocator;
const io = std.testing.io;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";

test {
    _ = @import("listing_search_tests.zig");
    _ = @import("field_tests.zig");
}

fn openGroups(t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .key = 'g', .ctrl = true, .shift = true }));
    t.settle(0.12);
}

fn openLayouts(t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .key = 'l', .ctrl = true, .alt = true }));
    t.settle(0.12);
}

test "按筛选结果分组、折叠后搜索、右键移动单个目标" {
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    w.open(sample);
    try finish(&state, &t);
    try expect(t.shortcut(.{ .key = 'f', .ctrl = true }));
    t.settle(0.1);
    t.typeText("status");
    t.settle(0.1);
    const n = w.matches.items.len;
    try expect(n >= 2 and n < w.functions().len);
    try openGroups(&t);
    var label: [64]u8 = undefined;
    try t.clickText(try std.fmt.bufPrint(&label, "筛选结果 ({d})", .{n}));
    t.settle(0.1);
    t.typeText("Status checks");
    try t.clickText("新建并移入");
    t.settle(0.1);
    try expect(w.dialog == null and w.book.dirty);
    for (w.functions(), 0..) |f, i| try expect((w.groups.members[i] == 1) == (std.ascii.findIgnoreCase(f.name, "status") != null));
    try expect(w.jump("definite"));
    try finish(&state, &t);
    try t.clickText("Status checks");
    t.settle(0.1);
    try expect(!t.hasText("atomic_status"));
    try expect(t.shortcut(.{ .key = 'f', .ctrl = true }));
    t.settle(0.1);
    t.typeText("atomic");
    t.settle(0.1);
    const idx = w.matches.items[0];
    const r = t.findText("atomic_status") orelse return error.HiddenMatch;
    t.rightClick(r.x + 9, r.y + 5);
    t.settle(0.1);
    try t.clickText("函数分组");
    t.settle(0.1);
    t.typeText("Zero");
    try t.clickText("新建并移入");
    t.settle(0.1);
    try expect(w.groups.members[idx] == 2 and w.groups.members[w.current.symbol.?] == 0);
    try expect(t.hasText("Zero"));
}

test "命名布局保留阅读地址，侧栏宽度、分屏与函数分组离线恢复" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "input.so", io, .{});
    const file = try tmp.dir.realPathFileAlloc(io, "input.so", a);
    defer a.free(file);
    const db = try std.mem.concat(a, u8, &.{ file, ".kdb" });
    defer a.free(db);
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    w.open(file);
    try finish(&state, &t);
    try expect(w.jump("joined"));
    try finish(&state, &t);
    try openGroups(&t);
    t.typeText("Review");
    t.key(.enter);
    t.settle(0.15);
    try expect(t.hasText("Review"));
    t.drag(292, 350, 366, 350);
    t.settle(0.15);
    const width = w.layouts.width(1200);
    try expect(width > 350);
    try t.clickText("分屏");
    try finish(&state, &t);
    try expect(t.shortcut(.{ .key = 's', .ctrl = true, .alt = true }));
    t.settle(0.1);
    try expect(!w.panels.linked and t.hasText("独立"));
    try openLayouts(&t);
    t.typeText("Reader");
    try t.clickText("保存布局");
    t.settle(0.12);
    try expect(t.hasText("Reader"));
    t.key(.escape);
    t.settle(0.12);
    try t.clickText("独立");
    t.settle(0.12);
    try expect(w.panels.linked);
    try t.clickText("单屏");
    try finish(&state, &t);
    try t.clickText("0000100c");
    t.drag(width - 2, 350, 292, 350);
    t.settle(0.15);
    try expect(w.layouts.width(1200) < 310);
    try openLayouts(&t);
    try t.clickText("应用");
    try finish(&state, &t);
    try expect(w.panels.split(w.current) and w.selected_address == 0x100c);
    try expect(w.layouts.width(1200) == width and !w.panels.linked);
    try t.clickText("独立");
    t.settle(0.12);
    try t.clickText("单屏");
    try finish(&state, &t);
    w.save(db);
    try finish(&state, &t);
    try tmp.dir.deleteFile(io, "input.so");
    w.open(db);
    try finish(&state, &t);
    try expect(w.offline and !w.panels.enabled and w.panels.linked and t.hasText("Review"));
    try expect(w.groups.members[w.current.symbol.?] == 1);
    t.resize(390, 680);
    t.settle(0.12);
    try openLayouts(&t);
    try expect(t.hasText("Reader"));
    try t.clickText("应用");
    try finish(&state, &t);
    try expect(w.panels.enabled and !w.panels.split(w.current) and !w.panels.linked);
    t.resize(1200, 780);
    try finish(&state, &t);
    try expect(w.panels.split(w.current) and w.selected_address == 0x100c);
    try expect(w.layouts.width(1200) == width and t.hasText("0000100c"));
}

test "拒绝数据库中不存在的分组和非法布局尺寸" {
    var groups: @import("groups.zig").State = .{};
    defer groups.deinit(a);
    try std.testing.expectError(error.InvalidDatabase, groups.restore(a, .{ .groups = &.{.{ .name = "A" }}, .members = "\x02" }, 1));
    var layouts: @import("layouts.zig").State = .{};
    defer layouts.deinit(a);
    try std.testing.expectError(error.InvalidDatabase, layouts.restore(a, .{ .sidebar = -12 }));
}
