const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const a = std.testing.allocator;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";
const expr = "  status = (a0) ? 1 : 0;";

fn start(s: *State, t: *ui.Tester) !void {
    try t.init(a, .init(s, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    errdefer t.deinit();
    const w = &s.workspace;
    w.open(sample);
    try finish(s, t);
    try expect(w.jump("joined"));
    try finish(s, t);
    w.switchTo(.pseudocode);
    try finish(s, t);
    try clickToken(t, "status");
    try expect(w.selected_address == 0x100c);
}

fn clickToken(t: *ui.Tester, comptime name: []const u8) !void {
    const r = t.findText(expr) orelse return error.MissingSource;
    const column = comptime std.mem.find(u8, expr, name).? + name.len / 2;
    const fraction = @as(f32, @floatFromInt(column)) / @as(f32, @floatFromInt(expr.len));
    t.click(r.x + r.w * fraction, r.y + r.h / 2);
    t.settle(0.1);
}

fn begin(t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .key = ';', .shift = true }));
    t.settle(0.1);
}

test "伪代码行内输入 · 同行不同指令的注释、编辑、清空与撤销" {
    var s = State.init(a, std.testing.io);
    defer s.deinit();
    var t: ui.Tester = undefined;
    try start(&s, &t);
    defer t.deinit();
    const w = &s.workspace;
    try begin(&t);
    t.typeText("写入");
    t.typeText(";");
    t.typeText("j");
    t.key(.enter);
    t.settle(0.1);
    try expect(w.dialog == null and w.book.at(0x100c).owner == 0x1000);
    try expect(t.hasText("// 0x100c  写入;j"));
    t.typeText("[");
    t.settle(0.1);
    try expect(w.selected_address == 0x1008);
    try begin(&t);
    try equal("", w.listing.comment.input.text());
    t.textOps(&.{ .{ .insert = " 条件 " }, .{ .command = .insert_newline } });
    t.settle(0.1);
    try expect(t.hasText("// 0x1008  条件    ·    0x100c  写入;j"));
    try equal("", w.book.at(0x1000).comment);
    try begin(&t);
    try equal("条件", w.listing.comment.input.text());
    t.typeText("判断");
    t.key(.enter);
    t.settle(0.1);
    try equal("条件判断", w.book.at(0x1008).comment);
    try begin(&t);
    t.textOps(&.{ .{ .command = .select_all }, .{ .insert = "   " } });
    t.key(.enter);
    t.settle(0.1);
    try equal("", w.book.at(0x1008).comment);
    try expect(t.hasText("// 0x100c  写入;j"));
    try expect(t.shortcut(.{ .key = 'z', .ctrl = true }));
    t.settle(0.1);
    try equal("条件判断", w.book.at(0x1008).comment);
    try equal("写入;j", w.book.at(0x100c).comment);
    try clickToken(&t, "status");
    t.typeText(";");
    t.settle(0.1);
    try expect(w.dialog == .comment and w.listing.comment.target == null);
    try equal("写入;j", w.input.text());
}

test "伪代码行内输入 · 切换标记、失焦和无映射声明不提交草稿" {
    var s = State.init(a, std.testing.io);
    defer s.deinit();
    var t: ui.Tester = undefined;
    try start(&s, &t);
    defer t.deinit();
    const w = &s.workspace;
    try begin(&t);
    t.typeText("草稿");
    try clickToken(&t, "a0");
    try expect(w.selected_address == 0x1008 and w.listing.comment.target == null);
    try equal("a0", w.source.selected(w.page().?).?.text);
    try begin(&t);
    t.typeText("失焦");
    t.ctx.window_focused = false;
    t.frame();
    t.ctx.window_focused = true;
    try expect(w.listing.comment.target == null);
    try begin(&t);
    t.typeText("放弃");
    t.key(.escape);
    t.settle(0.1);
    try expect(w.listing.comment.target == null and w.selected_address == 0x1008);
    try begin(&t);
    t.typeText("切换行");
    try t.clickText(w.page().?.lines[2]);
    t.settle(0.1);
    try expect(w.panels.code_line == 2 and w.listing.comment.target == null);
    _ = t.shortcut(.{ .key = ';', .shift = true });
    t.settle(0.1);
    try expect(w.listing.comment.target == null and w.dialog == null);
    try equal("", w.book.at(0x100c).comment);
    try equal("", w.book.at(0x1008).comment);
    t.typeText(";");
    t.settle(0.1);
    try expect(w.dialog == .comment and t.containsText("无指令映射"));
}

test "伪代码行内输入 · 窄窗横向滚动时输入框保留在当前行视口内" {
    var s = State.init(a, std.testing.io);
    defer s.deinit();
    var t: ui.Tester = undefined;
    try start(&s, &t);
    defer t.deinit();
    const w = &s.workspace;
    t.resize(390, 680);
    t.settle(0.1);
    try begin(&t);
    t.typeText("初稿");
    t.key(.enter);
    t.settle(0.1);
    const before = t.findText(expr) orelse return error.MissingSource;
    t.hscroll(120, before.y + before.h / 2, -120);
    t.settle(0.1);
    const scrolled = t.findText(expr) orelse return error.MissingSource;
    try expect(scrolled.x < before.x - 80);
    try begin(&t);
    const id = w.listing.comment.input.last_id;
    const field = t.ctx.rects.get(id) orelse return error.MissingInlineField;
    try expect(t.ctx.focus == id and field.x > 0 and field.x + field.w <= 390 and field.w > 80);
    try expect(field.y < scrolled.y + scrolled.h and field.y + field.h > scrolled.y);
    t.click(field.x + field.w - 5, field.y + field.h / 2);
    t.typeText("修订");
    t.key(.enter);
    t.settle(0.1);
    try equal("初稿修订", w.book.at(0x100c).comment);
    const after = t.findText(expr) orelse return error.MissingSource;
    try expect(@abs(after.x - scrolled.x) < 1 and t.hasText("// 0x100c  初稿修订"));
}
