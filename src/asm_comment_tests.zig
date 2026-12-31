const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const a = std.testing.allocator;
const fixtures = @import("config").root ++ "/tests/fixtures/";
const sample = fixtures ++ "got-slot-noreturn/status_x86_64.so";

fn start(state: *State, t: *ui.Tester, path: []const u8, name: []const u8) !void {
    try t.init(a, .init(state, State.view), .{ .width = 1280, .height = 800, .scale = 1 });
    errdefer t.deinit();
    const w = &state.workspace;
    w.open(path);
    try finish(state, t);
    try expect(w.jump(name));
    try finish(state, t);
}

fn begin(t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .key = ';', .shift = true }));
    t.settle(0.1);
}

test "汇编行内注释 · 点击添加、撤销重做、取消与原注释对话框" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try start(&state, &t, sample, "joined");
    defer t.deinit();
    const w = &state.workspace;
    try t.clickText("00001004");
    t.settle(0.1);
    try t.clickText("; 注释");
    t.settle(0.1);
    t.typeText("j");
    t.typeText(";");
    t.typeText(" 验证  ");
    t.key(.left);
    try expect(w.selected_address == 0x1004 and w.dialog == null);
    try expect(t.shortcut(.{ .key = ui.Shortcut.enter }));
    t.settle(0.1);
    try expect(w.note().owner == 0x1000 and t.hasText("; j; 验证"));
    try equal("j; 验证", w.note().comment);
    try expect(t.shortcut(.{ .key = 'z', .ctrl = true }));
    t.settle(0.1);
    try equal("", w.note().comment);
    try expect(t.shortcut(.{ .key = 'z', .ctrl = true, .shift = true }));
    t.settle(0.1);
    t.typeText("j");
    t.settle(0.1);
    try expect(w.selected_address == 0x1006);
    try t.clickText("; j; 验证");
    t.settle(0.1);
    try expect(w.selected_address == 0x1004);
    try equal("j; 验证", w.listing.comment.input.text());
    t.typeText("不保存");
    t.key(.escape);
    t.settle(0.1);
    try expect(w.current.kind == .assembly and w.selected_address == 0x1004);
    try equal("j; 验证", w.note().comment);
    t.typeText(";");
    t.settle(0.1);
    try expect(w.dialog == .comment);
    try equal("j; 验证", w.input.text());
}

test "汇编行内注释 · 窄窗、输入法提交、长度校验与留空删除" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try start(&state, &t, sample, "joined");
    defer t.deinit();
    const w = &state.workspace;
    t.resize(390, 680);
    t.settle(0.1);
    try t.clickText("00001000");
    try expect(t.shortcut(.{ .key = ui.Shortcut.down, .shift = true }));
    w.book.put(a, .{ .owner = 0x1000, .address = 0x1004, .marked = true, .label = "标记" });
    try begin(&t);
    try expect(w.listing.selection == null and w.selected_address == 0x1004);
    const id = w.listing.comment.input.last_id;
    const rect = t.ctx.rects.get(id) orelse return error.MissingInlineField;
    const addr = t.findText("00001004") orelse return error.MissingAddress;
    try expect(t.ctx.focus == id and rect.x > addr.x + addr.w and rect.x + rect.w <= 390 and rect.w > 80);
    try expect(rect.y < addr.y + addr.h and rect.y + rect.h > addr.y);
    const large: [4097]u8 = @splat('x');
    t.typeText(&large);
    t.key(.enter);
    t.settle(0.1);
    try expect(t.hasText("超出 4096 字节") and t.ctx.focus == id and w.note().comment.len == 0);
    t.textOps(&.{ .{ .command = .select_all }, .{ .insert = " 边界 " }, .{ .command = .insert_newline } });
    t.settle(0.1);
    try equal("边界", w.note().comment);
    try begin(&t);
    t.textOps(&.{ .{ .command = .select_all }, .{ .insert = "   " } });
    t.key(.enter);
    t.settle(0.1);
    try expect(w.note().marked and w.note().comment.len == 0);
    try equal("标记", w.note().label);
}

test "汇编行内注释 · 切换指令、弹窗、视图和函数后不提交旧草稿" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try start(&state, &t, sample, "joined");
    defer t.deinit();
    const w = &state.workspace;
    try t.clickText("00001004");
    try begin(&t);
    t.typeText("指令草稿");
    try t.clickText("00001006");
    t.settle(0.1);
    try expect(w.selected_address == 0x1006);
    t.typeText("k");
    try expect(w.selected_address == 0x1004);
    try begin(&t);
    t.typeText("对话框草稿");
    w.openDialog(.comment);
    t.settle(0.1);
    t.typeText("弹窗内容");
    t.key(.enter);
    t.settle(0.1);
    try equal("弹窗内容", w.book.at(0x1004).comment);
    try begin(&t);
    t.typeText("视图草稿");
    try expect(t.shortcut(.{ .key = ui.Shortcut.f(5) }));
    try finish(&state, &t);
    try expect(w.current.kind == .pseudocode and w.listing.comment.target == null);
    w.switchTo(.assembly);
    try finish(&state, &t);
    try begin(&t);
    t.typeText("函数草稿");
    try expect(w.jump("wide_zero"));
    try finish(&state, &t);
    try expect(w.listing.comment.target == null and w.note().comment.len == 0);
    try equal("弹窗内容", w.book.at(0x1004).comment);
    try equal("", w.book.at(0x1006).comment);
}

test "汇编行内注释 · ADRL 合并行按原始指令分别编辑" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try start(&state, &t, fixtures ++ "android-jni/aarch64-linux-android.so", "ordinary_lookup");
    defer t.deinit();
    const w = &state.workspace;
    try expect(t.shortcut(.{ .key = '1', .ctrl = true }));
    try expect(t.shortcut(.{ .key = 'a', .ctrl = true, .alt = true }));
    t.settle(0.1);
    try t.clickText("000048b4");
    try begin(&t);
    t.typeText("第二条");
    t.key(.enter);
    try expect(t.shortcut(.{ .key = 'a', .ctrl = true, .alt = true }));
    try finish(&state, &t);
    try expect(t.hasText("ADRL") and !t.hasText("000048b4"));
    try t.clickText("000048b0");
    try begin(&t);
    t.typeText("第一条");
    t.key(.enter);
    t.settle(0.1);
    try t.clickText("  +4 · 第二条");
    t.settle(0.1);
    try expect(w.selected_address == 0x48b4);
    t.typeText("更新");
    t.key(.enter);
    t.settle(0.1);
    try equal("第一条", w.book.at(0x48b0).comment);
    try equal("第二条更新", w.book.at(0x48b4).comment);
}

test "汇编行内注释 · 复制只取输入框选区，外部修改不会被旧草稿覆盖" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try start(&state, &t, sample, "joined");
    defer t.deinit();
    const w = &state.workspace;
    try t.clickText("0000100c");
    try begin(&t);
    t.typeText("未提交");
    t.textOps(&.{ .{ .command = .select_all }, .{ .command = .copy } });
    try equal("未提交", t.clipboard.items);
    try expect(w.listing.selection == null and w.listing.comment.target != null);
    try expect(try @import("notes.zig").setComment(w, w.note(), "外部更新"));
    t.key(.enter);
    t.settle(0.12);
    try equal("外部更新", w.note().comment);
    try expect(w.listing.comment.target == null and t.containsText("注释已在其他位置修改"));
}
