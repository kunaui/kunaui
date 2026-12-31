const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const a = std.testing.allocator;
const io = std.testing.io;
const fixtures = @import("config").root ++ "/tests/fixtures/";
const status = fixtures ++ "got-slot-noreturn/status_x86_64.so";
const binder = fixtures ++ "android-binder/x86_64-linux-android.so";

fn start(state: *State, t: *ui.Tester, path: []const u8, function: []const u8) !void {
    try t.init(a, .init(state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    errdefer t.deinit();
    const w = &state.workspace;
    w.open(path);
    try finish(state, t);
    try expect(w.jump(function));
    try finish(state, t);
}

fn point(t: *ui.Tester, line: []const u8, word: []const u8, right: bool) !void {
    const r = t.findText(line) orelse return error.MissingLine;
    const offset = std.mem.find(u8, line, word) orelse return error.MissingWord;
    const x = r.x + r.w * @as(f32, @floatFromInt(offset + word.len / 2)) / @as(f32, @floatFromInt(line.len));
    const y = r.y + r.h / 2;
    if (right) t.rightClick(x, y) else t.click(x, y);
    t.settle(0.1);
}

fn rename(t: *ui.Tester) void {
    t.typeText("n");
    t.settle(0.1);
}

fn submit(t: *ui.Tester, text: []const u8) void {
    t.typeText(text);
    t.key(.enter);
    t.settle(0.12);
}

test "原地改名 · 调用操作数和伪代码共享被调函数，保留调用位置与历史" {
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try start(&state, &t, binder, "define_level");
    defer t.deinit();
    const w = &state.workspace;
    const cursor = w.cursor;
    const p = w.page().?;
    const call = p.instructions[p.instructionAt(0x4a63).?];
    try t.clickText(call.operands);
    rename(&t);
    try expect(w.dialog == .rename and w.rename_target == 0x4b20 and t.hasText("重命名被调函数"));
    try equal("sub_4b20", w.input.text());
    submit(&t, "define_level");
    try expect(w.dialog_error != null and w.book.at(0x4b20).alias.len == 0);
    t.key(.escape);
    try expect(w.rename_target == null);
    try point(&t, call.operands, call.operands, true);
    try t.clickText("重命名被调函数");
    t.settle(0.1);
    submit(&t, "make_level");
    try expect(w.dialog == null and w.book.dirty and w.recovery.pending and !w.saved);
    try expect(w.page() == p and w.cursor == cursor and w.selected_address == 0x4a63);
    try equal("make_level", w.book.at(0x4b20).alias);
    try equal("define_level", w.book.name(w.symbol().?));
    try expect(w.matches.items[w.highlight] == w.current.symbol.?);
    t.key(.f5);
    try finish(&state, &t);
    try point(&t, "  v1 = make_level(0x24,0,0);", "make_level", true);
    try t.clickText("重命名被调函数");
    t.settle(0.1);
    try equal("make_level", w.input.text());
    try t.clickText("恢复原名");
    t.settle(0.1);
    try expect(w.current.kind == .pseudocode and w.current.address == 0x4a30 and w.selected_address == 0x4a63);
    try expect(t.hasText("  v1 = sub_4b20(0x24,0,0);") and w.book.at(0x4b20).alias.len == 0);
}

test "原地改名 · 全局数据链接与查找同步，离线恢复原名保留书签和注释" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(status, tmp.dir, "sample.so", io, .{});
    const input = try tmp.dir.realPathFileAlloc(io, "sample.so", a);
    defer a.free(input);
    const db = try std.mem.concat(a, u8, &.{ input, ".kdb" });
    defer a.free(db);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try start(&state, &t, input, "joined");
    defer t.deinit();
    const w = &state.workspace;
    w.recovery.init(w, std.fs.path.dirname(input).?);
    const line = "RDX,[0x2000]";
    try expect(t.hasText("message"));
    try point(&t, line, "0x2000", true);
    try t.clickText("重命名全局变量");
    t.settle(0.1);
    try equal("message", w.input.text());
    submit(&t, "count");
    try expect(w.dialog == .rename and w.dialog_error != null);
    t.key(.escape);
    rename(&t);
    submit(&t, "joined");
    try expect(w.dialog_error != null and w.book.at(0x2000).alias.len == 0);
    t.key(.escape);
    rename(&t);
    submit(&t, "error");
    try expect(w.dialog_error != null and w.book.at(0x2000).alias.len == 0);
    t.key(.escape);
    rename(&t);
    submit(&t, "status_text");
    try expect(w.current.kind == .assembly and w.selected_address == 0x1013 and t.hasText("status_text"));
    try expect(w.book.at(0x2000).data and w.book.at(0x2000).owner == 0x2000);
    try expect(w.book.at(0x1000).alias.len == 0 and w.book.at(0x1013).alias.len == 0);
    t.time += 5.5;
    t.frame();
    try finish(&state, &t);
    try expect(w.recovery.saved and w.book.dirty);
    try expect(t.shortcut(.{ .key = 't', .alt = true }));
    t.settle(0.1);
    t.typeText("status_text");
    t.settle(0.1);
    try expect(t.hasText("0x00001013") and t.hasText("1/1"));
    t.key(.escape);
    try expect(w.jump("status_text"));
    try finish(&state, &t);
    try expect(w.global().?.address == 0x2000);
    t.typeText(";");
    t.settle(0.1);
    submit(&t, "status string");
    try expect(t.shortcut(.{ .alt = true, .key = 'm' }));
    w.openAt(0x1000, .assembly);
    try finish(&state, &t);
    w.save(db);
    try finish(&state, &t);
    try tmp.dir.deleteFile(io, "sample.so");
    w.open(db);
    try finish(&state, &t);
    try expect(w.offline and t.hasText("status_text"));
    try point(&t, "status_text", "status_text", true);
    try t.clickText("重命名全局变量");
    t.settle(0.1);
    try equal("status_text", w.input.text());
    try t.clickText("恢复原名");
    t.settle(0.1);
    const note = w.book.at(0x2000);
    try expect(note.data and note.marked and note.alias.len == 0 and t.hasText("message"));
    try equal("status string", note.comment);
    try expect(w.current.kind == .assembly and w.selected_address == 0x1013 and w.book.dirty);
}

test "原地改名 · 分支、普通立即数和导入槽不会误改函数，地址列仍改当前函数" {
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try start(&state, &t, status, "joined");
    defer t.deinit();
    const w = &state.workspace;
    try point(&t, "EAX,0x29", "0x29", false);
    rename(&t);
    try expect(w.dialog == null);
    try point(&t, "error", "error", true);
    try expect(w.menu != null and t.hasText("打开目标数据") and !t.hasText("重命名函数") and !t.hasText("重命名全局变量"));
    t.key(.escape);
    try t.clickText("00001013");
    rename(&t);
    try equal("joined", w.input.text());
    t.key(.escape);
    try t.clickText("0000100a");
    t.typeText(" ");
    try finish(&state, &t);
    try point(&t, "0x1011", "0x1011", false);
    rename(&t);
    try expect(w.dialog == null and w.current.kind == .graph and w.selected_address == 0x100a);
    t.key(.enter);
    try finish(&state, &t);
    try expect(w.selected_address == 0x1011);
    try point(&t, "RDX,[0x2000]", "0x2000", false);
    rename(&t);
    try equal("message", w.input.text());
    submit(&t, "graph_message");
    try expect(w.current.kind == .graph and w.selected_address == 0x1013);
    t.typeText(" ");
    try finish(&state, &t);
    try expect(t.hasText("graph_message") and w.book.at(0x1000).alias.len == 0);
}
