const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const finish = @import("test_support.zig").finish;
const marks = @import("gutter_marks.zig");
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";
const expr = "  status = (a0) ? 1 : 0;";

fn source(state: *State, t: *ui.Tester, path: []const u8) !void {
    try t.init(a, .init(state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    errdefer t.deinit();
    state.workspace.open(path);
    try finish(state, t);
    state.workspace.openAt(0x1000, .pseudocode);
    try finish(state, t);
}

fn point(t: *ui.Tester, text: []const u8, dx: f32) !ui.Point {
    const r = t.findText(text) orelse return error.MissingSourceLine;
    return .{ .x = r.x + dx, .y = r.y + r.h / 2 };
}

fn click(t: *ui.Tester, p: ui.Point) void {
    t.click(p.x, p.y);
    t.settle(0.12);
}

fn tooltip(t: *ui.Tester, p: ui.Point, text: []const u8) !void {
    t.moveTo(p.x, p.y);
    t.advance(0.7);
    const shown = t.tooltipText() orelse return error.MissingGutterTooltip;
    try expect(std.mem.find(u8, shown, text) != null);
}

test "伪代码行书签 · 点击保留词元和正文位置，F2 区分映射与函数书签" {
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try source(&state, &t, sample);
    defer t.deinit();
    const w = &state.workspace;
    const start = try point(&t, expr, 0);
    click(&t, try point(&t, expr, 28));
    const token = w.source.token orelse return error.MissingVariable;
    const line = w.panels.code_line.?;
    const cursor = w.cursor;
    try expect(w.selected_address == 0x100c and marks.available(w));
    const dot = try point(&t, expr, -56);
    try tooltip(&t, dot, "添加行书签  0x100c");
    click(&t, dot);
    try expect(w.book.at(0x100c).marked and w.book.at(0x100c).owner == 0x1000);
    try expect(!w.book.at(0x1008).marked and w.book.dirty and w.recovery.pending and !w.saved);
    try expect(w.selected_address == 0x100c and w.source.token == token and w.panels.code_line == line and w.cursor == cursor);
    try std.testing.expectApproxEqAbs(start.x, (try point(&t, expr, 0)).x, 0.1);
    t.typeText(";");
    t.settle(0.12);
    t.typeText("store flag");
    t.key(.enter);
    t.settle(0.12);
    t.typeText("[");
    try expect(w.selected_address == 0x1008);
    t.key(.f2);
    try expect(w.book.at(0x1008).marked and w.book.at(0x100c).marked and !w.book.at(0x1000).marked);
    for ([_]bool{ true, false }) |marked| {
        try expect(t.shortcut(.{ .alt = true, .key = 'm' }));
        try expect(w.book.at(0x1000).marked == marked and w.book.at(0x1008).marked);
    }

    const decl = w.page().?.lines[2];
    try t.clickText(decl);
    t.settle(0.12);
    try expect(!marks.available(w));
    t.key(.f2);
    const unmapped = try point(&t, decl, -36);
    try tooltip(&t, unmapped, "没有指令映射");
    click(&t, unmapped);
    try tooltip(&t, dot, "本行有多个书签");
    click(&t, dot);
    try expect(w.panels.code_line == 2 and !w.book.at(0x1000).marked);
    try expect(w.book.at(0x1008).marked and w.book.at(0x100c).marked);
    click(&t, try point(&t, expr, 28));
    t.key(.f2);
    try expect(!w.book.at(0x100c).marked and w.book.at(0x1008).marked);
    try std.testing.expectEqualStrings("store flag", w.book.at(0x100c).comment);
    try t.clickText(decl);
    t.settle(0.12);
    click(&t, try point(&t, expr, -33));
    try expect(!w.book.at(0x1008).marked and !w.book.at(0x100c).marked and w.panels.code_line == 2);
    t.moveTo(0, 0);
    t.settle(1);
    try expect(!t.ctx.animating and t.ctx.frame_in == null);
}

test "伪代码行书签 · 折叠提示、离线循环定位与筛选" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "marks.so", io, .{});
    const file = try tmp.dir.realPathFileAlloc(io, "marks.so", a);
    defer a.free(file);
    const db = try std.mem.concat(a, u8, &.{ file, ".kdb" });
    defer a.free(db);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try source(&state, &t, file);
    defer t.deinit();
    const w = &state.workspace;
    click(&t, try point(&t, expr, 28));
    t.key(.f2);
    t.typeText("[");
    t.key(.f2);
    try expect(w.selected_address == 0x1008 and w.book.at(0x1008).marked and w.book.at(0x100c).marked);
    try expect(t.shortcut(.{ .ctrl = true, .alt = true, .key = 'q' }));
    t.settle(0.12);
    try t.clickText("有书签");
    t.key(.enter);
    t.settle(0.12);
    try std.testing.expectEqualSlices(usize, &.{w.current.symbol.?}, w.matches.items);
    w.save(db);
    try finish(&state, &t);
    try tmp.dir.deleteFile(io, "marks.so");
    w.open(db);
    try finish(&state, &t);
    try expect(w.offline and w.saved and !w.book.dirty and w.book.at(0x100c).marked);
    const page = w.page().?;
    const header = for (page.lines) |text| {
        if (std.mem.endsWith(u8, text, "{")) break text;
    } else return error.MissingHeader;
    const arrow = try point(&t, header, -10);
    click(&t, arrow);
    try expect(!t.hasText(expr) and t.containsText("已折叠") and w.selected_address == 0x1008);
    t.moveTo(0, 0);
    try tooltip(&t, arrow, "折叠区内有书签");
    for ([_]bool{ true, true, false }, [_]u64{ 0x100c, 0x1008, 0x100c }) |forward, expected| {
        try expect(t.shortcut(.{ .alt = true, .key = if (forward) ui.Shortcut.down else ui.Shortcut.up }));
        try finish(&state, &t);
        try expect(w.current.kind == .pseudocode and w.selected_address == expected and t.hasText(expr));
        try expect(page.sourceSlot(w.panels.code_line.?, expected) != null);
    }
    t.key(.f2);
    try expect(w.book.dirty and w.recovery.pending and !w.saved and !w.book.at(0x100c).marked);
    try expect(w.book.at(0x1008).marked and w.matches.items.len == 1);
    t.typeText("[");
    click(&t, try point(&t, expr, -56));
    try expect(!w.book.at(0x1008).marked and w.matches.items.len == 0);
}
