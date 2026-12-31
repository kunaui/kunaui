const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const support = @import("test_support.zig");
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";
const recovery_status = @import("recovery_status.zig");
const expectEqual = std.testing.expectEqual;

test "恢复状态统计有界且不清理副本" {
    const items = [_]recovery_status.Item{
        .{ .modified = 90, .size = 6 },
        .{ .modified = 90, .size = 1, .lock = .held },
        .{ .modified = 0, .size = 1 },
        .{ .modified = 89, .size = 5 },
    };
    const report = recovery_status.inspect(items[0..], 100, .{
        .max_entries = 1,
        .max_bytes = 10,
        .max_age_seconds = 50,
    });
    try expectEqual(@as(usize, 4), report.scanned);
    try expectEqual(@as(usize, 1), report.active);
    try expectEqual(@as(usize, 1), report.stale);
    try expectEqual(@as(usize, 1), report.limited);
    try expectEqual(@as(usize, 1), report.retained);
    try expectEqual(@as(u64, 6), report.retained_bytes);
    try expectEqual(recovery_status.Status.limited, report.status);
    try expectEqual(@as(i64, 0), items[2].modified);
}

test "恢复状态区分空目录、活动锁和全过期副本" {
    const empty = recovery_status.inspect(&[_]recovery_status.Item{}, 100, .{});
    try expectEqual(recovery_status.Status.empty, empty.status);

    const held = [_]recovery_status.Item{
        .{ .modified = 100, .size = 1, .lock = .held },
    };
    const active = recovery_status.inspect(held[0..], 100, .{});
    try expectEqual(recovery_status.Status.active, active.status);
    try expectEqual(@as(usize, 1), active.active);

    const stale = [_]recovery_status.Item{.{ .modified = 0, .size = 1 }};
    const old = recovery_status.inspect(stale[0..], 100, .{ .max_age_seconds = 10 });
    try expectEqual(recovery_status.Status.stale, old.status);
    try expectEqual(@as(usize, 1), old.stale);

    const extreme = [_]recovery_status.Item{.{ .modified = std.math.minInt(i64), .size = 1 }};
    const ancient = recovery_status.inspect(extreme[0..], std.math.maxInt(i64), .{});
    try expectEqual(recovery_status.Status.stale, ancient.status);
}
test "拖放路径还原盘符、共享目录和转义文件名" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const dropped = @import("desktop_paths.zig").dropped;
    if (@import("builtin").os.tag == .windows) {
        try equal("C:/工作 目录/%#.kdb", try dropped(alloc, "file:///C:/工作%20目录/%25%23.kdb"));
        try equal("\\\\server/share/工作 目录", try dropped(alloc, "file://server/share/工作%20目录"));
    } else {
        try equal("/工作 目录/%#.kdb", try dropped(alloc, "file:///工作%20目录/%25%23.kdb"));
        try std.testing.expectError(error.InvalidPath, dropped(alloc, "file://server/share/file.kdb"));
    }
    try std.testing.expectError(error.InvalidPath, dropped(alloc, "file:///bad%00name"));
    try std.testing.expectError(error.InvalidPath, dropped(alloc, "https://example.org/a.kdb"));
}

test "数据库路径保留中文、井号和百分号，外部替换后拒绝覆盖" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const db = @import("database.zig");
    const base = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const path = try std.fs.path.join(alloc, &.{ base, "中文 100%23 #1.kdb" });
    var revision: db.Revision = .{};
    var data: db.Data = .{ .path = sample, .session = "original", .entries = &.{} };
    try db.saveChecked(alloc, path, data, &revision, null);
    try equal("original", (try db.load(alloc, path)).session);
    data.session = "replacement";
    try db.save(alloc, path, data);
    data.session = "stale";
    try std.testing.expectError(error.DatabaseChanged, db.saveChecked(alloc, path, data, &revision, null));
    try equal("replacement", (try db.load(alloc, path)).session);
}

test "最近文件跨进程恢复，同名数据库选择及清空记录不影响文件" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "left file.so", io, .{});
    const input = try tmp.dir.realPathFileAlloc(io, "left file.so", a);
    defer a.free(input);
    const db = try std.mem.concat(a, u8, &.{ input, ".kdb" });
    defer a.free(db);
    const history = try std.mem.concat(a, u8, &.{ input, ".json" });
    defer a.free(history);
    {
        var state = State.init(a, io);
        defer state.deinit();
        const w = &state.workspace;
        w.recent.load(a, io, history);
        var t: ui.Tester = undefined;
        try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
        defer t.deinit();
        w.open(input);
        try support.finish(&state, &t);
        w.bookmark();
        w.save(db);
        try support.finish(&state, &t);
        w.open(db);
        try support.finish(&state, &t);
        w.open("absent file.so");
        try support.waitForJobs(&state, &t);
        try expect(w.error_message.text().len > 0 and w.recent.len == 2);
    }
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    w.recent.load(a, io, history);
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    t.settle(0.15);
    try equal(db, w.recent.paths[0]);
    try equal(input, w.recent.paths[1]);
    const first = t.findText("left file.so.kdb") orelse return error.NoHistory;
    t.click(345, first.y + first.h);
    t.settle(0.1);
    try expect(w.recent.len == 1 and !t.hasText("left file.so.kdb"));
    try t.clickText("left file.so");
    t.settle(0.1);
    try expect(t.hasText("发现已有数据库") and w.inventory == null);
    t.key(.escape);
    try expect(w.inventory == null and w.dialog == null);
    try t.clickText("left file.so");
    t.settle(0.1);
    try t.clickText("打开数据库");
    try support.finish(&state, &t);
    try expect(w.note().marked);
    try expect(t.shortcut(.{ .key = 'o', .ctrl = true, .shift = true }));
    t.settle(0.1);
    try t.clickText("清空记录");
    t.settle(0.1);
    try expect(t.hasText("暂无最近打开的文件"));
    var saved: @import("recent.zig").List = .{};
    defer saved.deinit(a);
    saved.load(a, io, history);
    try expect(saved.len == 0);
    try expect((try tmp.dir.statFile(io, "left file.so.kdb", .{})).size > 0);
    try expect((try tmp.dir.statFile(io, "left file.so", .{})).size > 0);
}

test "重连拒绝同大小的错误文件，核对副本后保留缓存与标注并更新数据库" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "original.so", io, .{});
    const input = try tmp.dir.realPathFileAlloc(io, "original.so", a);
    defer a.free(input);
    const db = try std.mem.concat(a, u8, &.{ input, ".kdb" });
    defer a.free(db);
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    w.open(input);
    try support.finish(&state, &t);
    w.bookmark();
    w.save(db);
    try support.finish(&state, &t);
    try tmp.dir.rename("original.so", tmp.dir, "renamed.so", io);
    try tmp.dir.copyFile("renamed.so", tmp.dir, "alternative.so", io, .{});
    const wrong = try tmp.dir.realPathFileAlloc(io, "alternative.so", a);
    defer a.free(wrong);
    const right = try tmp.dir.realPathFileAlloc(io, "renamed.so", a);
    defer a.free(right);
    const changed = try tmp.dir.openFile(io, "alternative.so", .{ .mode = .read_write });
    defer changed.close(io);
    try changed.writePositionalAll(io, "X", 0);
    w.open(db);
    try support.finish(&state, &t);
    try expect(w.offline and w.note().marked);
    const asm_page = w.page().?;
    try t.clickText("离线 · 关联原文件");
    t.settle(0.1);
    w.input.set(wrong);
    try t.clickText("校验并关联");
    try support.finish(&state, &t);
    try expect(w.offline and w.saved and w.dialog == .relink and t.containsText("文件内容不匹配"));
    try equal(input, w.inventory.?.request.path);
    w.input.set(right);
    try t.clickText("校验并关联");
    try support.finish(&state, &t);
    try expect(!w.offline and w.note().marked and w.book.dirty and w.page() == asm_page);
    try equal(right, w.cached(.pseudocode).?.request.path);
    try expect(t.shortcut(.{ .key = 's', .ctrl = true }));
    try support.finish(&state, &t);
    w.open(db);
    try support.finish(&state, &t);
    try equal(right, w.inventory.?.request.path);
    try expect(w.saved and !w.offline and w.note().marked);
    try t.clickText("wide_zero");
    try support.finish(&state, &t);
    try equal(right, w.page().?.request.path);
    try expect(w.page().?.instructions.len > 0);
}

test "使用中丢失原文件与旧库缺少指纹" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "old.so", io, .{});
    const path = try tmp.dir.realPathFileAlloc(io, "old.so", a);
    defer a.free(path);
    const db = try std.mem.concat(a, u8, &.{ path, ".kdb" });
    defer a.free(db);
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    w.open(path);
    try support.finish(&state, &t);
    w.save(db);
    try support.finish(&state, &t);
    const storage = @import("database.zig");
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    var data = try storage.load(alloc, db);
    var doc = try std.json.parseFromSliceLeaky(std.json.Value, alloc, data.session, .{});
    _ = doc.object.orderedRemove("digest");
    data.session = try std.json.Stringify.valueAlloc(alloc, doc, .{});
    try storage.save(alloc, db, data);
    try tmp.dir.deleteFile(io, "old.so");
    try t.clickText("wide_zero");
    try support.waitForJobs(&state, &t);
    try expect(w.offline and t.hasText("离线 · 关联原文件"));
    w.open(db);
    try support.finish(&state, &t);
    try expect(w.offline and w.page().?.instructions.len > 0);
    try expect(t.shortcut(.{ .key = 'l', .ctrl = true, .shift = true }));
    t.settle(0.1);
    try expect(t.containsText("没有原文件指纹") and !t.hasText("校验并关联"));
    t.key(.escape);
    try expect(w.dialog == null and w.saved);
}
