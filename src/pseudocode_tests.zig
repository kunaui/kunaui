const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const support = @import("test_support.zig");
const finish = support.finish;
const expect = std.testing.expect;
const fixtures = @import("config").root ++ "/tests/fixtures/";
const branching = fixtures ++ "got-slot-noreturn/status_x86_64.so";

fn token(t: *ui.Tester, text: []const u8, name: []const u8, twice: bool) !void {
    const rect = t.findText(text) orelse return error.MissingSourceLine;
    const offset = std.mem.find(u8, text, name) orelse return error.MissingName;
    const x = rect.x + rect.w * @as(f32, @floatFromInt(offset + name.len / 2)) / @as(f32, @floatFromInt(text.len));
    if (twice) t.doubleClick(x, rect.y + rect.h / 2) else t.click(x, rect.y + rect.h / 2);
    t.settle(0.1);
}

fn edit(t: *ui.Tester, key: []const u8, replacement: []const u8) void {
    t.typeText(key);
    t.settle(0.1);
    t.typeText(replacement);
    t.key(.enter);
}

test "重命名与类型交给引擎，拒绝修改保留结果，数据库离线恢复" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(branching, tmp.dir, "sample.so", io, .{});
    const file = try tmp.dir.realPathFileAlloc(io, "sample.so", a);
    defer a.free(file);
    const db = try std.mem.concat(a, u8, &.{ file, ".kdb" });
    defer a.free(db);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(file);
    try finish(&state, &t);
    try t.clickText("joined");
    t.key(.f5);
    try finish(&state, &t);
    const expr = "  status = (a0) ? 1 : 0;";
    try token(&t, expr, "a0", false);
    try expect(w.selected_address == 0x1008);
    t.typeText("]");
    try expect(w.selected_address == 0x100c);
    t.typeText("[");
    try expect(w.selected_address == 0x1008);
    try token(&t, expr, "status", false);
    try expect(w.selected_address == 0x100c and t.hasText("改名"));
    t.key(.enter);
    try expect(w.panels.code_line == 2);
    edit(&t, "n", "a0");
    try expect(w.dialog == .variable and w.dialog_error != null);
    t.key(.escape);
    edit(&t, "n", "result");
    try finish(&state, &t);
    try expect(t.containsText("error(result,0,\"status\")") and w.book.dirty);
    try token(&t, "  result = (a0) ? 1 : 0;", "result", false);
    edit(&t, "y", "unsigned int");
    try finish(&state, &t);
    try expect(t.containsText("unsigned int result;"));
    try token(&t, "  result = (a0) ? 1 : 0;", "result", false);
    edit(&t, "y", "UnknownType");
    try support.waitForJobs(&state, &t);
    try expect(w.error_message.text().len > 0 and t.containsText("unsigned int result;"));
    t.key(.escape);
    try expect(t.shortcut(.{ .key = 'z', .ctrl = true }));
    try finish(&state, &t);
    try expect(!t.containsText("unsigned int result;") and t.containsText("int result;"));
    edit(&t, "y", "unsigned int joined(int flag)");
    try finish(&state, &t);
    try expect(t.containsText("unsigned int joined(int flag)") and t.containsText("result = (flag)"));
    w.save(db);
    try finish(&state, &t);
    try tmp.dir.deleteFile(io, "sample.so");
    w.open(db);
    try finish(&state, &t);
    try expect(t.hasText("撤销") and t.containsText("unsigned int joined(int flag)"));
    try token(&t, "  result = (flag) ? 1 : 0;", "result", false);
    try expect(w.selected_address == 0x100c and t.hasText("改名"));
    try expect(t.shortcut(.{ .key = 'c', .ctrl = true }));
    try expect(std.mem.find(u8, t.clipboard.items, "error(result,0,\"status\")") != null);
    try t.clickText("撤销");
    try support.waitForJobs(&state, &t);
    try expect(t.containsText("原文件不可用") and t.containsText("result = (flag)"));
}

test "参数改名和类型随签名覆盖，撤销与恢复重新生成原函数" {
    var state = State.init(std.testing.allocator, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(&state, State.view), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(branching);
    try finish(&state, &t);
    try expect(w.jump("joined"));
    t.key(.f5);
    try finish(&state, &t);
    const original = try std.testing.allocator.dupe(u8, w.page().?.code);
    defer std.testing.allocator.free(original);
    try token(&t, "  status = (a0) ? 1 : 0;", "a0", false);
    edit(&t, "n", "enabled");
    try finish(&state, &t);
    try expect(t.containsText("joined(int enabled)"));
    try token(&t, "  status = (enabled) ? 1 : 0;", "enabled", false);
    edit(&t, "y", "unsigned int");
    try finish(&state, &t);
    try expect(t.containsText("joined(unsigned int enabled)"));
    edit(&t, "y", "int joined(int flag)");
    try finish(&state, &t);
    try expect(t.containsText("int joined(int flag)") and t.containsText("status = (flag)"));
    try t.clickText("撤销");
    try finish(&state, &t);
    try expect(t.containsText("joined(unsigned int enabled)"));
    try t.clickText("签名");
    t.settle(0.1);
    try t.clickText("恢复整个函数");
    try finish(&state, &t);
    try std.testing.expectEqualStrings(original, w.page().?.code);
    try expect(!t.hasText("撤销"));
}

test "双击被调函数并返回原调用位置" {
    var state = State.init(std.testing.allocator, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(fixtures ++ "android-binder/x86_64-linux-android.so");
    try finish(&state, &t);
    try t.clickText("define_level");
    t.key(.f5);
    try finish(&state, &t);
    try token(&t, "  v1 = sub_4b20(0x24,0,0);", "sub_4b20", true);
    try finish(&state, &t);
    try expect(w.current.address == 0x4b20 and w.current.kind == .pseudocode);
    t.key(.escape);
    try finish(&state, &t);
    try expect(w.current.address == 0x4a30 and w.selected_address == 0x4a63 and w.panels.code_line == 6);
}

test "窄分屏点击跟随后返回原行，标尺不随焦点移动" {
    const a = std.testing.allocator;
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1200, .height = 860, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(fixtures ++ "android-binder/x86_64-linux-android.so");
    try finish(&state, &t);
    try t.clickText("define_level");
    try finish(&state, &t);
    const tab = t.findText("伪代码").?;
    t.drag(tab.x + 4, tab.y + 4, 1100, 420);
    try finish(&state, &t);
    try expect(w.tabs.tree.count == 3 and w.current.kind == .pseudocode);
    const track = w.map.bounds.?;
    try expect(track.w > 530);
    try token(&t, "  v1 = sub_4b20(0x24,0,0);", "sub_4b20", false);
    try expect(w.selected_address == 0x4a63 and t.hasText("0x4a63"));
    try t.clickText("跟随");
    try finish(&state, &t);
    try expect(w.current.address == 0x4b20 and w.current.kind == .pseudocode);
    t.key(.escape);
    try finish(&state, &t);
    try expect(w.current.address == 0x4a30 and w.selected_address == 0x4a63 and w.panels.code_line == 6);
    try t.clickText("汇编");
    try finish(&state, &t);
    try expect(w.current.kind == .assembly and std.meta.eql(w.map.bounds.?, track));
}
