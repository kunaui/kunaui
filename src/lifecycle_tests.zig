const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const support = @import("test_support.zig");
const expect = std.testing.expect;
const a = std.testing.allocator;
const io = std.testing.io;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";

fn waitForAutomatic(state: *State, t: *ui.Tester) !void {
    for (0..500) |_| {
        if (state.workspace.auto.running) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        t.frame();
    }
    try expect(state.workspace.auto.running and t.containsText("自动分析"));
}

test "启动路径自动分析，退出等待写库，移除源文件后恢复全部入口视图" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "input file.so", io, .{});
    const input = try tmp.dir.realPathFileAlloc(io, "input file.so", a);
    defer a.free(input);
    const db = try std.mem.concat(a, u8, &.{ input, ".kdb" });
    defer a.free(db);
    {
        var state = State.init(a, io);
        defer state.deinit();
        const w = &state.workspace;
        w.startup_path = input;
        var t: ui.Tester = undefined;
        try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
        defer t.deinit();
        try waitForAutomatic(&state, &t);
        try expect(w.page().?.instructions.len > 0);
        w.bookmark();
        try expect(w.note().marked);
        try expect(!state.exit.request(w));
        t.settle(0.1);
        try expect(t.hasText("退出前保存数据库？"));
        try std.testing.expectEqualStrings(db, state.exit.path.text());
        try t.clickText("保存并退出");
        try expect(!t.ctx.close_request);
        try support.finish(&state, &t);
        try expect(w.saved and t.ctx.close_request and state.exit.request(w));
    }
    try tmp.dir.deleteFile(io, "input file.so");
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    w.open(db);
    try support.finish(&state, &t);
    try expect(w.note().marked and w.length == 1);
    try expect(w.cached(.strings).?.strings.len > 0 and w.cached(.object).?.object.?.sections.len > 0);
    try expect(w.cached(.calls) != null and w.cached(.references) != null);
    try expect(w.cached(.pseudocode).?.code.len > 0 and w.cached(.graph).?.blocks.len > 0 and w.cached(.hex).?.hex.len > 0);
    try expect(t.shortcut(.{ .key = 'q', .ctrl = true }));
    t.settle(0.1);
    try std.testing.expectEqualStrings(db, state.exit.path.text());
    try t.clickText("取消");
    try expect(!t.ctx.close_request and state.exit.phase == .idle);
}

test "退出写入失败时保留编辑，可取消或更换路径重试" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const target = try std.fs.path.join(a, &.{ dir, "saved.kdb" });
    defer a.free(target);
    const wrong = try std.fs.path.join(a, &.{ dir, "missing", "saved.kdb" });
    defer a.free(wrong);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    try expect(state.exit.request(w));
    w.open(sample);
    try support.finish(&state, &t);
    w.bookmark();
    try expect(t.shortcut(.{ .key = 'q', .ctrl = true }));
    t.settle(0.15);
    state.exit.path.set(wrong);
    try t.clickText("保存并退出");
    try support.waitForJobs(&state, &t);
    try expect(t.containsText("无法保存数据库") and !t.ctx.close_request and w.book.dirty);
    try expect(!state.exit.request(w));
    try std.testing.expectEqualStrings(wrong, state.exit.path.text());
    t.key(.escape);
    try expect(state.exit.phase == .idle and w.note().marked);
    try expect(t.shortcut(.{ .key = 'q', .ctrl = true }));
    t.settle(0.1);
    state.exit.path.set(target);
    try t.clickText("保存并退出");
    try support.finish(&state, &t);
    try expect(t.ctx.close_request and !w.book.dirty);
    const stat = try tmp.dir.statFile(io, "saved.kdb", .{});
    try expect(stat.size > 0);
}

test "刚打开即退出，允许提前保存已完成的分析" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "early.so", io, .{});
    const input = try tmp.dir.realPathFileAlloc(io, "early.so", a);
    defer a.free(input);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 900, .height = 600, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(input);
    try expect(!state.exit.request(w));
    try waitForAutomatic(&state, &t);
    try expect(t.hasText("early.so.kdb"));
    try t.clickText("保存并退出");
    t.settle(0.08);
    try t.clickText("保存已有结果");
    try support.finish(&state, &t);
    try expect(t.ctx.close_request and w.saved);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const data = try @import("database.zig").load(arena.allocator(), w.database_path.text());
    try expect(data.entries.len == w.pages.count() + 1);
    for (data.entries) |e| {
        if (std.mem.eql(u8, e.kind, "assembly")) return;
    }
    return error.NoSavedAssembly;
}
test "暂停存库后离线重开，恢复原文件再重试任务" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "entry.so", io, .{});
    const input = try tmp.dir.realPathFileAlloc(io, "entry.so", a);
    defer a.free(input);
    const db = try std.mem.concat(a, u8, &.{ input, ".kdb" });
    defer a.free(db);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(input);
    try waitForAutomatic(&state, &t);
    try t.clickText("暂停");
    t.settle(0.1);
    try expect(w.auto.paused and w.loading == null and w.cached(.hex) == null);
    try expect(t.shortcut(.{ .key = 'a', .ctrl = true, .shift = true }));
    t.settle(0.1);
    try expect(t.hasText("继续分析"));
    t.key(.escape);
    w.save(db);
    try support.finish(&state, &t);
    try tmp.dir.rename("entry.so", tmp.dir, "moved.so", io);
    w.open(db);
    try support.finish(&state, &t);
    try expect(w.saved and w.auto.paused and w.auto.failed() == 0);
    const assembly = w.page().?;
    t.resize(390, 680);
    t.settle(0.1);
    try t.clickText("任务中心");
    t.settle(0.1);
    try t.clickText("继续分析");
    try support.finish(&state, &t);
    try expect(w.auto.failed() > 0 and t.hasText("重试失败项") and t.containsText("原文件不可用"));
    try tmp.dir.rename("moved.so", tmp.dir, "entry.so", io);
    try t.clickText("重试失败项");
    try support.finish(&state, &t);
    try expect(w.auto.failed() == 0 and t.hasText("全部完成") and !w.saved);
    try expect(w.page() == assembly and w.cached(.hex).?.hex.len > 0 and w.cached(.graph).?.blocks.len > 0);
    try expect(t.containsText("有新结果未保存"));
    const entry = w.current.address;
    const label = t.findText("入口函数") orelse return error.MissingSection;
    for (t.ctx.nodes.items) |node| switch (node.content) {
        .text => |text| {
            if (node.rect.y <= label.y or !std.mem.eql(u8, text.str, "控制流图")) continue;
            t.click(node.rect.x + node.rect.w / 2, node.rect.y + node.rect.h / 2);
            break;
        },
        else => {},
    } else return error.MissingTask;
    try expect(w.dialog == null and w.current.kind == .graph and w.current.address == entry);
}

test "更换文件时先保存，写入失败允许重试并保留标注" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "first.so", io, .{});
    const input = try tmp.dir.realPathFileAlloc(io, "first.so", a);
    defer a.free(input);
    const db = try std.mem.concat(a, u8, &.{ input, ".kdb" });
    defer a.free(db);
    const wrong = try std.mem.concat(a, u8, &.{ input, "/missing.kdb" });
    defer a.free(wrong);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(input);
    try support.finish(&state, &t);
    w.bookmark();
    w.open(sample);
    t.settle(0.1);
    try std.testing.expectEqualStrings(db, w.input.text());
    w.input.set(wrong);
    try t.clickText("保存并打开");
    try support.waitForJobs(&state, &t);
    try expect(w.dialog == .discard and w.book.dirty and w.note().marked);
    try std.testing.expectEqualStrings(input, w.inventory.?.request.path);
    w.input.set(db);
    try t.clickText("保存并打开");
    try support.finish(&state, &t);
    try expect(w.dialog == null and !w.book.dirty and !w.note().marked);
    try std.testing.expectEqualStrings("status_x86_64.so", std.fs.path.basename(w.inventory.?.request.path));
    w.open(db);
    try support.finish(&state, &t);
    try expect(w.note().marked and w.saved);
    try std.testing.expectEqualStrings(input, w.inventory.?.request.path);
    w.open(input);
    t.settle(0.1);
    try t.clickText("重新分析");
    try support.finish(&state, &t);
    w.bookmark();
    w.open(db);
    t.settle(0.1);
    try std.testing.expectEqualStrings(db, w.input.text());
    try t.clickText("保存并打开");
    t.settle(0.1);
    try expect(w.dialog == .discard and w.database == null and w.book.dirty);
    try expect(t.containsText("保存位置与即将打开的数据库相同"));
    t.key(.escape);
    const relative = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path, "first.so.kdb" });
    defer a.free(relative);
    w.open(relative);
    t.settle(0.1);
    w.input.set(db);
    try t.clickText("保存并打开");
    try expect(w.dialog == .discard and w.database == null and w.book.dirty);
    try t.clickText("放弃并打开");
    try support.finish(&state, &t);
    try expect(w.saved and w.note().marked);
}
test "后台分析让位于跳转，取消退出保留草稿，不保存直接关闭" {
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    w.open(sample);
    try waitForAutomatic(&state, &t);
    w.switchTo(.graph);
    try support.finish(&state, &t);
    try expect(w.page().?.blocks.len != 0 and w.cached(.strings) != null and w.cached(.object) != null);
    t.typeText(";");
    t.settle(0.1);
    t.typeText("draft");
    try expect(!state.exit.request(w));
    t.settle(0.1);
    t.key(.escape);
    t.settle(0.1);
    try expect(w.dialog == .comment and !t.ctx.close_request);
    try std.testing.expectEqualStrings("draft", w.input.text());
    t.key(.escape);
    try expect(!state.exit.request(w));
    t.settle(0.1);
    try t.clickText("不保存");
    try expect(t.ctx.close_request and w.database == null and state.exit.request(w));
}
