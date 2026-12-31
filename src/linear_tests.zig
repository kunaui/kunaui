const std = @import("std");
const ui = @import("nanoui").ui;
const App = @import("app.zig").State;
const support = @import("test_support.zig");
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";

fn open(app: *App, t: *ui.Tester, file: []const u8) !void {
    try t.init(a, .init(app, App.view), .{ .width = 1200, .height = 780, .scale = 1 });
    errdefer t.deinit();
    const w = &app.workspace;
    w.open(file);
    try support.finish(app, t);
    w.openAt(0x1000, .assembly);
    try support.finish(app, t);
}

fn bounds(t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .key = 'p', .alt = true }));
    t.settle(0.12);
    try expect(t.hasText("调整函数边界"));
}

test "连续反汇编 · 按地址跨函数跳转、反向落到末指令并离线恢复" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "sample.so", io, .{});
    const file = try tmp.dir.realPathFileAlloc(io, "sample.so", a);
    defer a.free(file);
    const db = try std.mem.concat(a, u8, &.{ file, ".kdb" });
    defer a.free(db);
    var app = App.init(a, io);
    defer app.deinit();
    const w = &app.workspace;
    var t: ui.Tester = undefined;
    try open(&app, &t, file);
    defer t.deinit();
    try expect(t.shortcut(.{ .key = '1', .ctrl = true, .alt = true }));
    for (0..300) |_| {
        t.frame();
        if (w.pages.contains(.{ .kind = .assembly, .address = 0x102c })) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    t.settle(0.12);
    try expect(w.linear.enabled and w.current.address == 0x1000 and t.hasText("0000102c"));
    const last = @import("linear.zig").last(w, w.page().?);
    try t.clickText("0000102c");
    t.settle(0.12);
    try expect(w.current.address == 0x102c);
    t.typeText("k");
    t.settle(0.12);
    try expect(w.current.address == 0x1000 and w.selected_address == last);
    t.typeText("j");
    t.settle(0.12);
    try expect(w.current.address == 0x102c and w.selected_address == 0x102c);
    t.key(.escape);
    t.settle(0.12);
    try expect(w.current.address == 0x1000 and w.selected_address == last);
    w.save(db);
    try support.finish(&app, &t);
    try tmp.dir.deleteFile(io, "sample.so");
    w.open(db);
    try support.finish(&app, &t);
    try expect(w.offline and w.linear.enabled and w.linear.loader == null);
    t.typeText("j");
    t.settle(0.15);
    try expect(w.selected_address == 0x102c and w.loading == null);
    try expect(t.shortcut(.{ .key = '1', .ctrl = true, .alt = true }));
    t.settle(0.1);
    try expect(!w.linear.enabled and !t.hasText("0000100c"));
}

test "函数边界 · 校验完整指令、相邻入口、重分析后保存并恢复原范围" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(folder);
    const db = try std.fs.path.join(a, &.{ folder, "extent.kdb" });
    defer a.free(db);
    var app = App.init(a, io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    try open(&app, &t, sample);
    defer t.deinit();
    const w = &app.workspace;
    w.switchTo(.hex);
    try support.finish(&app, &t);
    w.switchTo(.assembly);
    try support.finish(&app, &t);
    const f = w.symbol().?;
    const old = w.page().?;
    try bounds(&t);
    for ([_][]const u8{ "xyz", "1000", "1001", "102d" }) |bad| {
        w.input.set(bad);
        t.settle(0.1);
        try expect(!t.hasText("应用边界") and w.symbol().?.size == f.size and w.page().? == old);
    }
    w.input.set("0x1022");
    t.settle(0.1);
    try support.clickTop(&t, "应用边界");
    try support.finish(&app, &t);
    if (w.dialog != null) std.debug.print("范围错误 {s}\n", .{w.bounds.problem.text()});
    try expect(w.dialog == null and w.symbol().?.size == 0x22 and w.symbol().?.original_size == f.size);
    try expect(w.cached(.hex).?.count() == 0x22 and w.book.dirty and !w.saved);
    try expect(@import("linear.zig").last(w, w.page().?) == 0x101c);
    w.save(db);
    try support.finish(&app, &t);
    w.open(db);
    try support.finish(&app, &t);
    try expect(w.symbol().?.size == 0x22 and w.cached(.hex).?.count() == 0x22);
    t.resize(390, 680);
    t.settle(0.1);
    try bounds(&t);
    try support.clickTop(&t, "原始边界");
    try support.clickTop(&t, "应用边界");
    try support.finish(&app, &t);
    try expect(w.dialog == null and w.symbol().?.original_size == null and w.symbol().?.size == f.size);
    try expect(w.cached(.hex).?.count() == f.size);
}

test "函数边界 · 源文件失效后撤回分析并保留原缓存" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "gone.so", io, .{});
    const file = try tmp.dir.realPathFileAlloc(io, "gone.so", a);
    defer a.free(file);
    var app = App.init(a, io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    try open(&app, &t, file);
    defer t.deinit();
    const w = &app.workspace;
    const original = w.page().?;
    try bounds(&t);
    w.input.set("1022");
    t.settle(0.15);
    try tmp.dir.deleteFile(io, "gone.so");
    try support.clickTop(&t, "应用边界");
    try support.waitForJobs(&app, &t);
    try expect(w.dialog == .bounds and w.bounds.problem.text().len > 0 and !w.bounds.running);
    try expect(w.page().? == original and w.symbol().?.original_size == null and !w.book.dirty);
}
