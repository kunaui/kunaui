const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const recent = @import("recent.zig");
const finish = @import("test_support.zig").finish;
const io = std.testing.io;
const a = std.testing.allocator;
const equal = std.testing.expectEqualStrings;
const expect = std.testing.expect;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";

fn click(t: *ui.Tester, name: []const u8) !void {
    try t.clickText(name);
    t.settle(0.1);
}

fn showHome(t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .key = 'h', .ctrl = true, .shift = true }));
    t.settle(0.1);
}

test "旧版最近记录去重并保留缺失项，固定分组和筛选跨重启可用" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const file = try std.fs.path.join(a, &.{ dir, "recent.json" });
    defer a.free(file);
    const missing = try std.fs.path.join(a, &.{ dir, "未归档.KDB.BAK" });
    defer a.free(missing);
    const binary = try std.fs.path.join(a, &.{ dir, "Core Sample.so" });
    defer a.free(binary);
    try tmp.dir.writeFile(io, .{ .sub_path = "Core Sample.so", .data = "saved" });
    const old = try std.json.Stringify.valueAlloc(a, [_][]const u8{ binary, "relative.so", binary, missing, "" }, .{});
    defer a.free(old);
    try tmp.dir.writeFile(io, .{ .sub_path = "recent.json", .data = old });
    {
        var state = State.init(a, io);
        defer state.deinit();
        const w = &state.workspace;
        const list = &w.recent;
        list.load(a, io, file);
        try expect(!list.warning and list.len == 2 and list.pinned == 0);
        try equal(missing, list.paths[1]);
        list.togglePin(w, 1);
        list.remember(w, binary);
        try expect(list.pinned == 1 and list.info[0].status == .missing and list.info[1].size == 5);
        try equal(missing, list.paths[0]);
    }
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    const list = &w.recent;
    list.load(a, io, file);
    try expect(list.pinned == 1 and list.len == 2 and list.info[0].status == .missing);
    try equal(missing, list.paths[0]);
    list.filter = .database;
    list.query.set("  未归档.kdb  ");
    list.rebuild();
    try expect(list.count == 1 and list.indices[0] == 0);
    list.filter = .binary;
    list.rebuild();
    try expect(list.count == 0);
    list.query.set("core SAMPLE");
    list.rebuild();
    try expect(list.count == 1 and list.indices[0] == 1);
    try tmp.dir.writeFile(io, .{ .sub_path = "未归档.KDB.BAK", .data = "restored" });
    list.refresh(io);
    try expect(list.info[0].size == 8 and list.info[0].status == .available);
    list.togglePin(w, 0);
    list.remember(w, binary);
    try expect(list.pinned == 0 and list.info[0].size == 5);
    try equal(binary, list.paths[0]);
}

test "最近列表满时保留固定项，清空记录和移除固定项均不删除文件" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const file = try std.fs.path.join(a, &.{ dir, "recent.json" });
    defer a.free(file);
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    w.recent.load(a, io, file);
    for (0..12) |i| {
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "data-{d}.so", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = name });
        const path = try tmp.dir.realPathFileAlloc(io, name, a);
        defer a.free(path);
        w.recent.remember(w, path);
        if (i == 0) w.recent.togglePin(w, 0);
    }
    try expect(w.recent.len == 11 and w.recent.pinned == 1);
    try equal("data-0.so", std.fs.path.basename(w.recent.paths[0]));
    try equal("data-11.so", std.fs.path.basename(w.recent.paths[1]));
    try equal("data-2.so", std.fs.path.basename(w.recent.paths[10]));
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    t.settle(0.2);
    try expect(t.shortcut(.{ .key = 'o', .ctrl = true, .shift = true }));
    t.settle(0.1);
    try click(&t, "清空未固定记录");
    try expect(w.recent.len == 1 and w.recent.pinned == 1);
    t.key(.escape);
    t.settle(0.1);
    const pin = t.findText("已固定") orelse return error.NoPinnedProject;
    t.click(pin.x + pin.w / 2 + 44, pin.y + pin.h / 2);
    t.settle(0.1);
    try expect(t.hasText("暂无最近打开的文件"));
    var saved: recent.List = .{};
    defer saved.deinit(a);
    saved.load(a, io, file);
    try expect(saved.len == 0 and !saved.warning);
    try expect((try tmp.dir.statFile(io, "data-0.so", .{})).size > 0);
    try expect((try tmp.dir.statFile(io, "data-11.so", .{})).size > 0);
}

test "窄屏首页按类型固定、搜索、定位缺失路径后可打开恢复的文件" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "gx.so", io, .{});
    const path = try tmp.dir.realPathFileAlloc(io, "gx.so", a);
    defer a.free(path);
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    t.settle(0.2);
    try expect(t.hasText("暂无最近打开的文件") and t.hasText("载入示例"));
    w.recent.remember(w, path);
    try tmp.dir.rename("gx.so", tmp.dir, "moved.so", io);
    t.settle(0.1);
    try showHome(&t);
    try expect(t.hasText("文件缺失"));
    try click(&t, "固定");
    try click(&t, "数据库");
    try expect(t.hasText("没有匹配的项目") and !t.hasText("gx.so"));
    try click(&t, "重置筛选");
    try click(&t, "仅固定");
    try expect(t.hasText("gx.so"));
    try click(&t, "gx.so");
    try expect(w.dialog == .open and w.dialog_error != null and w.recent.len == 1);
    try equal(path, w.input.text());
    t.key(.escape);
    try tmp.dir.rename("moved.so", tmp.dir, "gx.so", io);
    try expect(t.shortcut(.{ .key = 'f', .ctrl = true }));
    t.settle(0.1);
    t.typeText("g");
    t.typeText("x");
    try equal("gx", w.recent.query.text());
    t.key(.enter);
    try finish(&state, &t);
    try equal(path, w.inventory.?.request.path);
    try expect(w.recent.info[0].status == .available and w.recent.pinned == 1);
}

test "项目首页遮罩与返回按钮不打断分析，键盘切换项目经过未保存确认" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "target.so", io, .{});
    const other = try tmp.dir.realPathFileAlloc(io, "target.so", a);
    defer a.free(other);
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    w.recent.remember(w, other);
    w.open(sample);
    try finish(&state, &t);
    w.bookmark();
    try showHome(&t);
    try click(&t, "返回工作区");
    try expect(w.dialog == null and w.note().marked);
    try showHome(&t);
    t.click(4, 4);
    t.settle(0.1);
    try expect(w.dialog == null and w.note().marked);
    try showHome(&t);
    t.key(.escape);
    try expect(w.dialog == null and w.book.dirty);
    try showHome(&t);
    t.key(.down);
    t.key(.enter);
    t.settle(0.1);
    try expect(w.dialog == .discard and w.note().marked);
    try equal(other, w.pending_open.text());
    try click(&t, "放弃并打开");
    try finish(&state, &t);
    try equal(other, w.inventory.?.request.path);
    try expect(!w.note().marked and !w.book.dirty);
}

test "关闭启动提示后仍可从项目首页恢复自动保存的标注" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    {
        var state = State.init(a, io);
        defer state.deinit();
        const w = &state.workspace;
        w.recovery.init(w, base);
        var t: ui.Tester = undefined;
        try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
        defer t.deinit();
        w.open(sample);
        try finish(&state, &t);
        w.bookmark();
        t.frame();
        t.time += 5.5;
        t.frame();
        try finish(&state, &t);
        try expect(w.recovery.saved);
    }
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    w.recovery.init(w, base);
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    t.settle(0.2);
    try expect(w.dialog == .recovery);
    t.key(.escape);
    try showHome(&t);
    try click(&t, "恢复工作区");
    try expect(w.dialog == .recovery);
    try click(&t, "恢复");
    try finish(&state, &t);
    try expect(w.recovered and w.note().marked and w.book.dirty and w.recent.len == 0);
}
