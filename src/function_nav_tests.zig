const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const W = @import("workspace.zig").Workspace;
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const sample = @import("config").root ++ "/tests/fixtures/field-offset-pointers/fields_x86_64.so";

fn setup(s: *State, t: *ui.Tester) !void {
    try t.init(std.testing.allocator, .init(s, State.view), .{ .width = 1200, .height = 1180, .scale = 1 });
    errdefer t.deinit();
    s.workspace.open(sample);
    try finish(s, t);
    try expect(s.workspace.jump("put_bss"));
    try finish(s, t);
}

fn filter(t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .key = 'f', .ctrl = true }));
    t.settle(0.1);
}

fn copy(t: *ui.Tester) ![]const u8 {
    try expect(t.shortcut(.{ .key = 'c', .ctrl = true }));
    return t.clipboard.items;
}

fn pair(w: *const W, t: *ui.Tester, first: usize, last: usize) !void {
    const a = w.functions()[first];
    const b = w.functions()[last];
    var buf: [256]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "0x{x}\t{s}\n0x{x}\t{s}", .{ a.address, w.book.name(a), b.address, w.book.name(b) });
    try equal(text, try copy(t));
}

test "函数键盘 · 筛选框保留文本键，方向键预览，回车才打开" {
    var s = State.init(std.testing.allocator, std.testing.io);
    defer s.deinit();
    var t: ui.Tester = undefined;
    try setup(&s, &t);
    defer t.deinit();
    const w = &s.workspace;
    const page = w.page();
    const history = w.cursor;
    try filter(&t);
    t.typeText("get_");
    t.key(.home);
    t.key(.end);
    _ = t.shortcut(.{ .key = 'a', .ctrl = true });
    try expect(t.ctx.focus == w.query.last_id and w.multi.count() == 0);
    t.textOps(&.{ .{ .command = .select_all }, .{ .command = .copy } });
    try equal("get_", t.clipboard.items);
    t.typeText("no_such_function");
    t.key(.down);
    try expect(w.matches.items.len == 0 and t.ctx.focus == w.query.last_id);
    t.textOps(&.{ .{ .command = .select_all }, .{ .insert = "get_" } });
    try expect(w.matches.items.len >= 3);
    try expect(t.shortcut(.{ .key = ui.Shortcut.down }));
    try expect(t.ctx.focus != w.query.last_id and w.highlight == 0);
    t.key(.down);
    const idx = w.matches.items[1];
    const addr = w.functions()[idx].address;
    w.book.put(w.engine.gpa, .{ .address = addr, .owner = addr, .alias = "结果别名" });
    var buf: [64]u8 = undefined;
    try equal(try std.fmt.bufPrint(&buf, "0x{x}\t结果别名", .{addr}), try copy(&t));
    try expect(w.page() == page and w.cursor == history and w.loading == null);
    t.key(.enter);
    try finish(&s, &t);
    try expect(w.current.symbol == idx and w.cursor == history + 1 and t.ctx.focus == 0);
}

test "函数键盘 · 折叠树跨标题连选，复制按显示顺序，Esc 退出不跳转" {
    var s = State.init(std.testing.allocator, std.testing.io);
    defer s.deinit();
    var t: ui.Tester = undefined;
    try setup(&s, &t);
    defer t.deinit();
    const w = &s.workspace;
    const before = w.cursor;
    try expect(t.shortcut(.{ .key = 'n', .ctrl = true, .alt = true }));
    t.settle(0.1);
    try t.clickText("名称");
    t.settle(0.1);
    try t.clickText("get");
    t.settle(0.1);
    const rows = w.matches.items;
    const start = for (rows, 0..) |idx, i| {
        if (std.mem.eql(u8, w.functions()[idx].name, "get_code")) break i;
    } else return error.NoBranch;
    const prev = rows[start - 1];
    const next = rows[start + 3];
    try filter(&t);
    t.key(.down);
    t.key(.home);
    for (0..start - 1) |_| t.key(.down);
    try expect(rows[w.highlight] == prev);
    try expect(t.shortcut(.{ .key = ui.Shortcut.down, .shift = true }));
    try expect(rows[w.highlight] == next and w.multi.count() == 2);
    try pair(w, &t, prev, next);
    try expect(t.shortcut(.{ .key = ui.Shortcut.up, .shift = true }));
    try expect(w.multi.count() == 1 and w.multi.contains(prev));
    try expect(t.shortcut(.{ .key = 'a', .ctrl = true }));
    try expect(w.multi.count() == rows.len - 3 and !w.multi.contains(rows[start]));
    t.key(.escape);
    try expect(w.multi.count() == 0 and w.cursor == before and !t.hasText("get_code"));
    t.setMods(.{ .ctrl = true });
    try t.clickText(w.functions()[next].name);
    t.settle(0.1);
    try t.clickText(w.functions()[prev].name);
    t.setMods(.{});
    try pair(w, &t, prev, next);
    // 树中只反转组内排序，平铺列表才反转这两个不同前缀的函数。
    try t.clickText("名称");
    t.settle(0.1);
    try expect(w.order.descending);
    try pair(w, &t, prev, next);
    try expect(t.shortcut(.{ .key = 'n', .ctrl = true, .alt = true }));
    t.settle(0.1);
    try filter(&t);
    t.key(.down);
    try pair(w, &t, next, prev);
    try expect(w.cursor == before and w.loading == null);
}

test "函数键盘 · 全部折叠时不误开隐藏行，搜索可临时显示" {
    var s = State.init(std.testing.allocator, std.testing.io);
    defer s.deinit();
    var t: ui.Tester = undefined;
    try setup(&s, &t);
    defer t.deinit();
    const w = &s.workspace;
    const history = w.cursor;
    try t.clickText("全选");
    t.settle(0.1);
    try t.clickText("分组");
    t.settle(0.1);
    t.typeText("All rows");
    try t.clickText("新建并移入");
    t.settle(0.1);
    try t.clickText("All rows");
    t.settle(0.1);
    try expect(w.groups.height == 1 and w.multi.count() == 0);
    try filter(&t);
    t.key(.down);
    try expect(t.ctx.focus == w.query.last_id);
    t.key(.enter);
    try expect(w.groups.height == 1 and w.cursor == history and w.loading == null);
    try filter(&t);
    t.typeText("near_leaf");
    t.key(.down);
    try expect(std.mem.endsWith(u8, try copy(&t), "\tnear_leaf"));
    t.key(.escape);
    try expect(w.cursor == history and w.groups.groups.items[0].folded);
}

test "函数键盘 · 窄窗翻页露出末行，返回正文不改历史" {
    var s = State.init(std.testing.allocator, std.testing.io);
    defer s.deinit();
    var t: ui.Tester = undefined;
    try setup(&s, &t);
    defer t.deinit();
    const w = &s.workspace;
    const before = w.current;
    const history = w.cursor;
    t.resize(640, 420);
    t.settle(0.1);
    try filter(&t);
    t.key(.down);
    t.key(.home);
    t.key(.page_down);
    try expect(w.highlight > 0 and w.highlight < w.matches.items.len - 1);
    t.key(.page_up);
    try expect(w.highlight == 0);
    t.key(.end);
    t.key(.down);
    t.settle(0.15);
    try expect(w.highlight == w.matches.items.len - 1);
    const last = w.functions()[w.matches.items[w.highlight]];
    const rect = t.findText(last.name) orelse return error.MissingLastRow;
    try expect(rect.y > 0 and rect.y + rect.h < t.size.h);
    t.key(.escape);
    t.moveTo(1, 1);
    t.settle(0.4);
    try expect(!w.show_list and t.ctx.focus == 0 and w.current.address == before.address and w.cursor == history);
    try expect(w.loading == null and !t.ctx.animating and t.ctx.frame_in == null);
}
