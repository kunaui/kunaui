const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const notes = @import("notes.zig");
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const a = std.testing.allocator;
const io = std.testing.io;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";

fn click(t: *ui.Tester, text: []const u8) !void {
    try t.clickText(text);
    t.settle(0.12);
}

fn manage(t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .ctrl = true, .shift = true, .key = 'm' }));
    t.settle(0.12);
    try expect(t.hasText("书签管理"));
}

fn enter(t: *ui.Tester, value: []const u8) void {
    t.typeText(value);
    t.key(.enter);
    t.settle(0.12);
}

fn annotate(t: *ui.Tester, key: []const u8, value: []const u8) void {
    t.typeText(key);
    t.settle(0.12);
    enter(t, value);
}

fn cycle(t: *ui.Tester, forward: bool) !void {
    try expect(t.shortcut(.{ .key = if (forward) ui.Shortcut.down else ui.Shortcut.up, .alt = true }));
    t.settle(0.12);
}

test "书签管理按标签、原名、别名、地址与注释查找，键盘与鼠标定位指令" {
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    w.open(sample);
    try finish(&state, &t);
    try expect(w.jump("joined"));
    try finish(&state, &t);
    annotate(&t, "n", "check_state");
    try click(&t, "0000100c");
    annotate(&t, ";", "branch condition");
    try manage(&t);
    try expect(t.hasText("尚无书签"));
    try click(&t, "添加当前");
    try expect(w.note().marked and w.book.dirty and w.recovery.pending and !w.saved);
    try click(&t, "重命名");
    enter(&t, "Review Point");
    try equal("Review Point", w.book.at(0x100c).label);
    try equal("branch condition", w.note().comment);
    try equal("check_state", w.book.at(0x1000).alias);
    t.key(.escape);
    try click(&t, "00001008");
    try expect(t.shortcut(.{ .alt = true, .key = 'm' }));
    try manage(&t);
    t.key(.down);
    t.key(.up);
    t.key(.enter);
    try finish(&state, &t);
    try expect(w.dialog == null and w.selected_address == 0x1008);
    try manage(&t);
    t.key(.down);
    t.key(.enter);
    try finish(&state, &t);
    try expect(w.selected_address == 0x100c and w.page().?.instructions[w.selected_line].address == 0x100c);
    for ([_][]const u8{ "REVIEW", "Condition", "0X0000100C" }) |q| {
        try manage(&t);
        t.typeText(q);
        t.settle(0.12);
        try expect(t.hasText("Review Point") and t.hasText("1 / 2 个书签"));
        t.key(.escape);
    }
    t.resize(390, 680);
    for ([_][]const u8{ "JOINED", "Check_State" }) |q| {
        try manage(&t);
        t.typeText(q);
        t.settle(0.12);
        try expect(t.hasText("2 个书签") and t.hasText("Review Point"));
        t.key(.escape);
    }
    try cycle(&t, false);
    try expect(w.selected_address == 0x1008);
    try manage(&t);
    const row = t.findText("Review Point") orelse return error.MissingBookmark;
    try expect(row.x >= 0 and row.x + row.w <= 390 and row.y + row.h <= 680);
    t.doubleClick(row.x + 5, row.y + row.h * 0.5);
    try finish(&state, &t);
    try expect(w.dialog == null and w.selected_address == 0x100c);
    try manage(&t);
    try click(&t, "重命名");
    const too_long: [129]u8 = @splat('x');
    enter(&t, &too_long);
    try expect(t.containsText("最多 128 字节"));
    try equal("Review Point", w.note().label);
    try click(&t, "取消");
    try click(&t, "移除");
    try expect(!w.note().marked and w.note().label.len == 0);
    try equal("branch condition", w.note().comment);
    t.key(.escape);
    try cycle(&t, true);
    try expect(w.selected_address == 0x1008);
}

test "全局变量与代码书签按地址回绕，离线数据库和自动保存保留独立标签" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "marks.so", io, .{});
    const input = try tmp.dir.realPathFileAlloc(io, "marks.so", a);
    defer a.free(input);
    const base = std.fs.path.dirname(input).?;
    const db = try std.mem.concat(a, u8, &.{ input, ".kdb" });
    defer a.free(db);
    {
        var state = State.init(a, io);
        defer state.deinit();
        const w = &state.workspace;
        var t: ui.Tester = undefined;
        try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
        defer t.deinit();
        w.open(input);
        try finish(&state, &t);
        try expect(w.jump("joined"));
        try finish(&state, &t);
        try click(&t, "0000100c");
        w.bookmark();
        w.explorer.choose(w, .globals);
        try finish(&state, &t);
        try click(&t, "count");
        annotate(&t, "n", "tally");
        annotate(&t, ";", "累计值");
        try manage(&t);
        try click(&t, "添加当前");
        try click(&t, "重命名");
        enter(&t, "计数器");
        t.key(.escape);
        try cycle(&t, true);
        try expect(w.current.kind == .assembly and w.selected_address == 0x100c);
        try cycle(&t, false);
        try expect(w.global().?.address == 0x4000 and w.note().data);
        try cycle(&t, false);
        try expect(w.selected_address == 0x100c);
        try manage(&t);
        enter(&t, "COUNT");
        try expect(w.dialog == null and w.global().?.address == 0x4000);
        w.save(db);
        try finish(&state, &t);
        try tmp.dir.deleteFile(io, "marks.so");
        w.open(db);
        try finish(&state, &t);
        try expect(w.offline and w.saved and !w.book.dirty);
        try equal("计数器", w.note().label);
        w.recovery.init(w, base);
        try manage(&t);
        try click(&t, "重命名");
        enter(&t, "恢复后的计数器");
        try expect(w.book.dirty and !w.saved and w.recovery.pending);
        t.key(.escape);
        t.frame();
        t.time += 5.5;
        t.frame();
        try finish(&state, &t);
        try expect(w.recovery.saved);
    }
    var recovered = State.init(a, io);
    defer recovered.deinit();
    const w = &recovered.workspace;
    w.recovery.init(w, base);
    var t: ui.Tester = undefined;
    try t.init(a, .init(&recovered, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    try finish(&recovered, &t);
    try click(&t, "恢复");
    try finish(&recovered, &t);
    try expect(w.offline and w.recovered and w.global().?.address == 0x4000);
    try equal("恢复后的计数器", w.note().label);
    try expect(t.shortcut(.{ .alt = true, .key = 'm' }));
    try expect(!w.note().marked and w.note().label.len == 0 and w.recovery.pending);
    try equal("tally", w.note().alias);
    try equal("累计值", w.note().comment);
    try expect(t.shortcut(.{ .alt = true, .key = 'm' }));
    try expect(w.note().marked and w.note().label.len == 0);
}

test "旧版无标签书签兼容，拒绝孤立标签和多行标签，地址边界正确回绕" {
    const legacy = try std.json.parseFromSlice(notes.Note, a,
        \\{"owner":0,"address":0,"marked":true}
    , .{});
    defer legacy.deinit();
    var book: notes.Book = .{};
    defer book.deinit(a);
    try book.restore(a, &.{legacy.value});
    try expect(book.at(0).label.len == 0 and book.adjacent(0, false).?.address == 0);
    const last = std.math.maxInt(u64);
    book.put(a, .{ .owner = 1, .address = 1, .comment = "跳过" });
    book.put(a, .{ .owner = last, .address = last, .marked = true, .label = "末尾" });
    try expect(book.adjacent(last, true).?.address == 0 and book.adjacent(0, false).?.address == last);
    try expect(book.adjacent(1, true).?.address == last and book.adjacent(1, false).?.address == 0);
    var invalid: notes.Book = .{};
    defer invalid.deinit(a);
    try std.testing.expectError(error.InvalidDatabase, invalid.restore(a, &.{.{ .address = 0, .owner = 0, .comment = "保留", .label = "孤立" }}));
    try std.testing.expectError(error.InvalidDatabase, invalid.restore(a, &.{.{ .address = 0, .owner = 0, .marked = true, .label = "多\n行" }}));
}
