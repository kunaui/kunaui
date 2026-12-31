const std = @import("std");
const ui = @import("nanoui").ui;
const tabs = @import("tabs.zig");
const layout = @import("tab_layout.zig");
const State = @import("app.zig").State;
const Location = @import("workspace.zig").Location;
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";

test "标签分屏 · 校验对照页和分隔比例，兼容普通标签" {
    var h = [_]Location{.{ .address = 0x1000 }};
    const entries = [_]tabs.Tab{ .{}, .{ .history = &h } };
    var saved: tabs.Saved = .{ .entries = &entries, .active = 0 };
    try saved.validate(&.{});
    saved.pair = .{ .peer = 1, .first = false, .stacked = false, .ratio = 0.5 };
    try saved.validate(&.{});
    for ([_]f32{ 0.1, 0.9, std.math.nan(f32) }) |ratio| {
        saved.pair.?.ratio = ratio;
        try std.testing.expectError(error.InvalidDatabase, saved.validate(&.{}));
    }
    saved.pair.?.ratio = 0.5;
    for ([_]usize{ 0, 4 }) |peer| {
        saved.pair.?.peer = peer;
        try std.testing.expectError(error.InvalidDatabase, saved.validate(&.{}));
    }
}

test "标签分屏 · 旧版比例迁移与不完整的布局" {
    var tree: layout.Layout = .{};
    tree.restore(&.{}, .{ .first = false, .stacked = true, .ratio = 0.35, .peer = 0 }, 3, 1);
    try expect(tree.count == 3 and tree.nodes[0].stacked);
    try std.testing.expectApproxEqAbs(@as(f32, 0.65), tree.nodes[0].ratio, 0.001);
    try expect(tree.nodes[1].front == 1 and tree.nodes[1].contains(2) and tree.nodes[2].front == 0);
    try layout.validate(tree.nodes[0..3], 3, 1);
    try std.testing.expectError(error.InvalidDatabase, layout.validate(tree.nodes[0..2], 3, 1));
    try std.testing.expectError(error.InvalidDatabase, layout.validate(tree.nodes[0..3], 3, 2));
    tree.nodes[2].mask |= layout.bit(1);
    try std.testing.expectError(error.InvalidDatabase, layout.validate(tree.nodes[0..3], 3, 1));
    tree.nodes[2].mask = layout.bit(0);
    tree.nodes[0].ratio = std.math.nan(f32);
    try std.testing.expectError(error.InvalidDatabase, layout.validate(tree.nodes[0..3], 3, 1));
}

test "标签分屏 · 左右子树内移动、合组、重排、关闭和满载" {
    var tree: layout.Layout = .{};
    tree.merge(5, 0);
    tree.place(1, 0, .right);
    tree.place(2, 0, .top);
    tree.place(3, 1, .bottom);
    try layout.validate(tree.nodes[0..tree.count], 5, 0);
    try expect(tree.count == 7 and tree.nodes[2].front == 2 and tree.nodes[6].front == 3);
    tree.place(1, 2, .center);
    try expect(tree.count == 5 and tree.group(1) == tree.group(2) and tree.nodes[4].front == 3);
    tree.place(3, 2, .left);
    try expect(tree.nodes[2].front == 3 and tree.nodes[3].front == 1);
    tree.reorder(4, 0);
    try layout.validate(tree.nodes[0..tree.count], 5, 1);
    try expect(tree.group(0) == tree.group(1) and tree.nodes[2].front == 4);
    try expect(tree.close(1) == 0);
    try expect(tree.close(0) == 2);
    try layout.validate(tree.nodes[0..tree.count], 3, 2);
    tree.merge(layout.limit, 0);
    for (1..layout.limit) |i| tree.place(i, i - 1, .right);
    try layout.validate(tree.nodes[0..tree.count], layout.limit, 0);
    try expect(tree.count == layout.capacity);
    var len: usize = layout.limit;
    while (len > 1) {
        _ = tree.close(len - 1);
        len -= 1;
        try layout.validate(tree.nodes[0..tree.count], len, 0);
    }
}

test "标签分屏 · 从一个视图拖出三窗格、调整比例、点选与离线恢复" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "tabs.so", io, .{});
    const file = try tmp.dir.realPathFileAlloc(io, "tabs.so", a);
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
    w.openAt(0x1000, .assembly);
    try finish(&state, &t);
    try t.clickText("0000100c");
    const toolbar = t.findText("0x1000") orelse return error.MissingToolbar;
    const tree = &w.tabs.tree;
    const source = t.findText("伪代码") orelse return error.MissingTab;
    t.down(source.x + 6, source.y + 5);
    t.move(1100, 400);
    try expect(t.hasText("松开在右侧分屏"));
    t.key(.escape);
    t.up();
    try expect(w.tabs.len == 1 and w.current.kind == .assembly);
    t.drag(source.x + 6, source.y + 5, 1100, 400);
    try finish(&state, &t);
    try expect(tree.count == 3 and tree.nodes[1].front == 0 and tree.nodes[2].front == 1);
    try expect(w.current.kind == .pseudocode and w.tabs.active == 1);
    try expect(std.meta.eql(toolbar, t.findText("0x1000").?));
    try expect(!t.hasText("单函数"));
    const split_tab = t.findText("汇编").?;
    w.switchTo(.strings);
    try finish(&state, &t);
    try expect(t.hasText("字符串 · tabs.so") and std.meta.eql(split_tab, t.findText("汇编").?));
    w.switchTo(.pseudocode);
    try finish(&state, &t);
    const nav = t.findText("反汇编").?;
    w.openAt(0x102c, .pseudocode);
    try finish(&state, &t);
    const left = &w.tabs.entries[0];
    try expect(left.history[left.cursor].address == 0x102c and t.hasText("0000102c"));
    w.openAt(0x100c, .pseudocode);
    try finish(&state, &t);
    try expect(left.history[left.cursor].address == 0x1000 and left.history[left.cursor].focus == 0x100c);
    try expect(t.shortcut(.{ .key = 's', .ctrl = true, .alt = true }));
    try expect(!w.panels.linked);
    w.openAt(0x102c, .pseudocode);
    try finish(&state, &t);
    const divider = (1200 + w.layouts.width(1200) + 1) / 2;
    t.drag(divider, 350, divider - 42, 350);
    t.settle(0.2);
    const ratio = tree.nodes[0].ratio;
    try expect(ratio < 0.49 and ratio > 0.4);
    const hex = t.findText("十六进制") orelse return error.MissingTab;
    t.drag(hex.x + 6, hex.y + 5, 990, 706);
    try finish(&state, &t);
    try expect(tree.count == 5 and tree.nodes[2].stacked and tree.nodes[4].front == 2);
    try expect(w.current.kind == .hex and w.tabs.active == 2);
    const hex_header = t.findText("0x102c") orelse return error.MissingToolbar;
    try expect(hex_header.x == toolbar.x and hex_header.y == toolbar.y);
    try t.clickText("00001013");
    t.settle(0.2);
    try expect(w.current.kind == .assembly and w.selected_address == 0x1013 and w.tabs.active == 0);
    try expect(std.meta.eql(toolbar, t.findText("0x1000").?) and t.hasText("单函数"));
    try expect(t.findText("反汇编").?.x == nav.x and t.findText("反汇编").?.y == nav.y);
    w.save(db);
    try finish(&state, &t);
    try tmp.dir.deleteFile(io, "tabs.so");
    w.open(db);
    try finish(&state, &t);
    try expect(w.offline and w.selected_address == 0x1013 and tree.count == 5);
    try std.testing.expectApproxEqAbs(ratio, tree.nodes[0].ratio, 0.001);
    try expect(tree.nodes[2].stacked and tree.nodes[3].front == 1 and tree.nodes[4].front == 2);
    t.resize(390, 820);
    t.settle(0.25);
    const narrow = t.findText("0x1000") orelse return error.MissingToolbar;
    const top = t.findText("汇编") orelse return error.MissingHeader;
    const bottom = t.findText("字节") orelse return error.MissingHeader;
    try expect(bottom.y > top.y + 300 and bottom.y < 790);
    try t.clickText("字节");
    t.settle(0.2);
    try expect(w.current.kind == .hex and tree.count == 5);
    const narrow_hex = t.findText("0x102c") orelse return error.MissingToolbar;
    try expect(narrow_hex.x == narrow.x and narrow_hex.y == narrow.y and narrow.y < top.y);
    t.resize(1200, 780);
    t.settle(0.25);
    const bytes = t.findText("字节") orelse return error.MissingHeader;
    t.drag(bytes.x + 5, bytes.y + 6, 500, 420);
    t.settle(0.2);
    try expect(tree.count == 3 and tree.group(0) == tree.group(2) and w.current.kind == .hex);
    const asm_tab = t.findText("汇编") orelse return error.MissingHeader;
    const hex_tab = t.findText("字节") orelse return error.MissingHeader;
    t.drag(asm_tab.x + 6, asm_tab.y + 5, hex_tab.x + 6, hex_tab.y + 5);
    t.settle(0.2);
    try expect(w.tabs.active == 1 and w.current.kind == .hex and tree.group(1) == tree.group(2));
    t.resize(390, 680);
    t.settle(0.25);
    const upper = t.findText("反汇编") orelse return error.MissingPrimary;
    try expect(upper.y < 400 and tree.count == 3 and !tree.nodes[0].stacked);
    try expect(t.shortcut(.{ .ctrl = true, .key = 'w' }));
    t.settle(0.2);
    try expect(w.current.kind == .assembly and w.selected_address == 0x1013);
    for ([_]usize{ 1, 3 }) |count| {
        try expect(t.shortcut(.{ .ctrl = true, .alt = true, .key = '2' }));
        t.settle(0.15);
        try expect(tree.count == count);
    }
    try expect(t.shortcut(.{ .ctrl = true, .key = 'w' }));
    t.settle(0.2);
    try expect(w.tabs.len == 1 and tree.count == 1 and w.current.kind == .pseudocode and w.current.address == 0x102c);
}
