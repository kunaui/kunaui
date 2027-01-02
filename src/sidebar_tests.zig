const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const finish = @import("test_support.zig").finish;
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";

fn setup(state: *State, t: *ui.Tester, path: []const u8) !void {
    try t.init(a, .init(state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    errdefer t.deinit();
    const w = &state.workspace;
    w.open(path);
    try finish(state, t);
    try expect(w.jump("joined"));
    try finish(state, t);
}

fn grip(t: *ui.Tester, right: bool) ?ui.Point {
    const label = if (right) @as([]const u8, "侧栏移到左侧") else "侧栏移到右侧";
    for (t.ctx.a11y_items.items) |item| {
        if (!std.mem.eql(u8, item.label, label)) continue;
        const r = t.ctx.nodes.items[item.node_index].rect;
        return .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 };
    }
    return null;
}

fn openLayouts(t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .key = 'l', .ctrl = true, .alt = true }));
    t.settle(0.12);
}

fn clickSidebar(t: *ui.Tester, label: []const u8) !void {
    for (t.ctx.a11y_items.items) |item| {
        if (!std.mem.eql(u8, item.label, label)) continue;
        const rect = t.ctx.nodes.items[item.node_index].rect;
        t.click(rect.x + rect.w / 2, rect.y + rect.h / 2);
        t.settle(0.12);
        return;
    }
    return error.MissingSidebarButton;
}

test "侧栏 · 标题收起和边缘展开保留当前函数与布局" {
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t, sample);
    defer t.deinit();
    const w = &state.workspace;
    const address = w.current.address;
    for ([_]bool{ false, true }) |right| {
        w.layouts.sidebar_right = right;
        t.settle(0.1);
        const width = t.findText("反汇编").?.x;
        try clickSidebar(&t, "收起函数列表");
        try expect(w.layouts.hidden and grip(&t, right) == null);
        if (!right) {
            try expect(t.findText("反汇编").?.x < width);
            try t.screenshot(".zig-cache/sidebar-collapsed.png");
        }
        try clickSidebar(&t, "展开函数列表");
        try expect(!w.layouts.hidden and grip(&t, right) != null and w.current.address == address);
        try expect(t.findText("反汇编").?.x == width);
    }
}

test "旧数据库和命名布局缺少侧栏位置时仍从左侧恢复" {
    const layouts = @import("layouts.zig");
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const legacy =
        \\{"sidebar":310,"entries":[{"name":"Reader","sidebar":275,"notes":true,
        \\"layout":{"enabled":true,"root":0,"byte":null,"nodes":[{"mode":"tabs","ids":[0,1,2]}]}}]}
    ;
    const saved = try std.json.parseFromSliceLeaky(layouts.Saved, arena.allocator(), legacy, .{});
    var restored: layouts.State = .{};
    defer restored.deinit(a);
    try restored.restore(a, saved);
    try expect(!restored.sidebar_right and restored.width(1200) == 310);
    const preset = &restored.entries.items[0];
    try expect(!preset.sidebar_right and preset.sidebar == 275 and preset.notes);
}

test "侧栏预览不移动主视图，Esc 和无效投放不触发后退或换边" {
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t, sample);
    defer t.deinit();
    const w = &state.workspace;
    w.jumpAddress(0x1013);
    try finish(&state, &t);
    const cursor = w.cursor;
    const main = t.findText("反汇编").?;
    const handle = grip(&t, false).?;
    t.down(handle.x, handle.y);
    t.move(1180, 310);
    try expect(t.hasText("停靠左侧") and t.hasText("松开停靠右侧"));
    try expect(t.findText("反汇编").?.x == main.x and t.findText("函数").?.x < main.x);
    t.key(.escape);
    try expect(!t.hasText("松开停靠右侧"));
    t.up();
    t.drag(handle.x, handle.y, 600, 310);
    t.drag(handle.x, handle.y, 1180, 12);
    t.down(handle.x, handle.y);
    t.move(1180, 310);
    try expect(t.shortcut(.{ .key = ui.Shortcut.escape }));
    t.up();
    t.settle(0.2);
    try expect(!w.layouts.sidebar_right and w.cursor == cursor and w.selected_address == 0x1013);
    try expect(t.findText("反汇编").?.x == main.x);
}

test "侧栏拖到右侧后向左扩大，标注可拖回并双击换边" {
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t, sample);
    defer t.deinit();
    const w = &state.workspace;
    try t.clickText("0000100c");
    try t.clickText("分屏");
    try finish(&state, &t);
    const id = w.query.last_id;
    const side = w.layouts.width(1200);
    const main = t.findText("反汇编").?;
    const left = grip(&t, false).?;
    t.drag(left.x, left.y, 1190, 320);
    t.settle(0.2);
    try expect(w.layouts.sidebar_right and w.query.last_id == id);
    try expect(t.findText("函数").?.x > 1200 - side and t.findText("反汇编").?.x < main.x);
    try expect(w.panels.split(w.current) and w.selected_address == 0x100c);
    const dx = 1200 - side + 2;
    t.drag(dx, 350, dx - 70, 350);
    t.settle(0.2);
    try expect(w.layouts.width(1200) == side + 70);
    t.doubleClick(dx - 70, 350);
    t.settle(0.2);
    try expect(w.layouts.width(1200) == side);
    try t.clickText("标注");
    t.settle(0.2);
    const right = grip(&t, true).?;
    t.down(right.x, right.y);
    t.move(30, 230);
    try expect(t.hasText("松开停靠左侧") and t.hasText("停靠右侧"));
    t.up();
    t.settle(0.2);
    try expect(w.show_notes and t.findText("标注").?.x < side);
    t.doubleClick(left.x, left.y);
    t.settle(0.2);
    try expect(w.show_notes and t.findText("标注").?.x > 1200 - side);
    try expect(w.panels.split(w.current) and w.selected_address == 0x100c);
}

test "侧栏位置和标注随布局和离线数据库恢复，窄屏仅显示当前面板" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "example.so", io, .{});
    const input = try tmp.dir.realPathFileAlloc(io, "example.so", a);
    defer a.free(input);
    const path = try std.mem.concat(a, u8, &.{ input, ".kdb" });
    defer a.free(path);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t, input);
    defer t.deinit();
    const w = &state.workspace;
    const left = grip(&t, false).?;
    t.drag(left.x, left.y, 1190, 300);
    t.settle(0.2);
    try t.clickText("标注");
    try openLayouts(&t);
    t.typeText("Review");
    try t.clickText("保存布局");
    t.settle(0.12);
    try expect(t.hasText("单屏 · 标注 · 右侧"));
    t.key(.escape);
    try t.clickText("函数");
    w.save(path);
    try finish(&state, &t);
    try tmp.dir.deleteFile(io, "example.so");
    const right = grip(&t, true).?;
    t.doubleClick(right.x, right.y);
    try expect(!w.saved and !w.layouts.sidebar_right);
    w.open(path);
    try finish(&state, &t);
    try expect(w.offline and !w.show_notes and t.findText("函数").?.x > 900);
    t.doubleClick(right.x, right.y);
    t.settle(0.2);
    try expect(!w.layouts.sidebar_right);
    t.resize(390, 680);
    try openLayouts(&t);
    try t.clickText("应用");
    try finish(&state, &t);
    try expect(w.show_notes and w.layouts.sidebar_right and !t.hasText("标注") and t.hasText("反汇编"));
    try expect(t.shortcut(.{ .key = 'm', .ctrl = true }));
    t.settle(0.2);
    try expect(t.hasText("标注") and !t.hasText("反汇编") and grip(&t, true) == null);
    try t.clickText("函数");
    try expect(!w.show_notes and t.findText("函数").?.x < 195);
    t.key(.escape);
    t.resize(1200, 780);
    t.settle(0.2);
    try expect(t.findText("函数").?.x > 900 and t.findText("反汇编").?.x < 200);
}
