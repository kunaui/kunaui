const std = @import("std");
const ui = @import("nanoui").ui;
const App = @import("app.zig").State;
const kuna = @import("kuna.zig");
const gaps = @import("gaps.zig");
const support = @import("test_support.zig");
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";

fn section(address: u64, size: u64, executable: bool) kuna.Item {
    return .{ .address = address, .size = size, .code = executable, .name = "", .detail = if (executable) "r-x" else "rw-" };
}

fn expectPage(index: *const gaps.Index, row: usize, address: u64, size: u64) !void {
    const page = index.pageAt(row) orelse return error.MissingGap;
    try std.testing.expectEqual(address, page.address);
    try std.testing.expectEqual(size, page.size);
}

test "代码空隙 · 交叠函数、节区首尾、分页和新增入口" {
    var app = App.init(a, io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&app, App.view), .{ .width = 800, .height = 600, .scale = 1 });
    defer t.deinit();
    const w = &app.workspace;
    const functions = [_]kuna.Function{
        .{ .address = 0x3800, .size = 0x100, .name = "last" },
        .{ .address = 0x1200, .size = 0x10, .name = "inner" },
        .{ .address = 0x1100, .size = 0x300, .name = "outer" },
        .{ .address = 0x2400, .size = 0x100, .name = "inserted" },
    };
    var inventory: kuna.Snapshot = .{ .arena = .init(a), .request = .{ .kind = .functions, .path = "" }, .functions = functions[0..3] };
    w.inventory = &inventory;
    defer w.inventory = null;
    w.current = .{ .address = 0x3800, .symbol = 0 };
    const linear = &w.linear;
    linear.enabled = true;
    _ = linear.prepare(w, &t.ctx, 1, 20);
    try expect(linear.count(0) == 6 and gaps.span(w, 0x1400) == null);

    const max = std.math.maxInt(u64);
    const sections = [_]kuna.Item{
        section(0x9000, 4, true),      section(0x6000, 8, false), section(0x1000, 0x4000, true),
        section(0x4000, 0x1000, true), section(max - 3, 4, true), section(max - 8, 16, true),
    };
    var object: kuna.Snapshot = .{
        .arena = .init(a),
        .request = .{ .kind = .object, .path = "" },
        .object = .{ .format = "", .arch = "", .imports = &.{}, .exports = &.{}, .symbols = &.{}, .sections = &sections },
    };
    const key = @import("project.zig").Key{ .kind = .object, .address = 0 };
    try w.pages.put(a, key, &object);
    defer _ = w.pages.remove(key);
    try expect(gaps.span(w, 0x13ff) == null and gaps.span(w, 0x1400) == 0x2400);
    _ = linear.prepare(w, &t.ctx, 1, 20);
    try expect(linear.origin == 9 and linear.count(0) == 14);
    try expectPage(&linear.gaps, 0, 0x1000, 0x100);
    for (1..5) |row| try expect(linear.gaps.pageAt(row) == null);
    try expectPage(&linear.gaps, 5, 0x1400, 4096);
    try expectPage(&linear.gaps, 6, 0x2400, 4096);
    try expectPage(&linear.gaps, 7, 0x3400, 0x400);
    try expectPage(&linear.gaps, 10, 0x3900, 4096);
    try expectPage(&linear.gaps, 11, 0x4900, 0x700);
    try expectPage(&linear.gaps, 12, 0x9000, 4);
    try expectPage(&linear.gaps, 13, max - 3, 4);
    try expect(gaps.span(w, max) == 1 and gaps.span(w, 0x2401) == 0x13ff);
    for ([_]u64{ 0x13ff, 0x3800, 0x5000, 0x6000, max - 8 }) |addr| try expect(gaps.span(w, addr) == null);

    inventory.functions = &functions;
    w.map.deinit(a);
    linear.dirty = true;
    try expect(gaps.span(w, 0x2400) == null);
    _ = linear.prepare(w, &t.ctx, 1, 20);
    try expect(linear.origin == 11 and linear.gaps.pageAt(6) == null);
    try expectPage(&linear.gaps, 8, 0x2500, 4096);
    try expect(gaps.span(w, 0x23ff) == 1 and gaps.span(w, 0x2400) == null);
}

test "代码空隙 · 缩短边界后点击原始字节、返回和离线复用" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "sample.so", io, .{});
    const file = try tmp.dir.realPathFileAlloc(io, "sample.so", a);
    defer a.free(file);
    const db = try std.mem.concat(a, u8, &.{ file, ".kdb" });
    defer a.free(db);
    var app = App.init(a, io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&app, App.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &app.workspace;
    w.open(file);
    try support.finish(&app, &t);
    w.openAt(0x1000, .assembly);
    try support.finish(&app, &t);
    try expect(t.shortcut(.{ .key = '1', .ctrl = true, .alt = true }));
    t.settle(0.12);
    try expect(t.shortcut(.{ .key = 'p', .alt = true }));
    w.input.set("0x1022");
    t.settle(0.12);
    try support.clickTop(&t, "应用边界");
    try support.finish(&app, &t);
    try expect(gaps.span(w, 0x1022) == 10);
    const label = "0x1022 – 0x102b";
    try t.clickText(label);
    try support.finish(&app, &t);
    try expect(w.current.kind == .hex and w.current.symbol == null and w.current.data_only);
    try expect(w.current.address == 0x1022 and w.page().?.start == 0x1022 and w.page().?.count() == 10);
    t.key(.escape);
    t.settle(0.12);
    try expect(w.current.kind == .assembly and w.current.address == 0x1000 and t.hasText(label));
    w.save(db);
    try support.finish(&app, &t);
    try tmp.dir.deleteFile(io, "sample.so");
    w.open(db);
    try support.finish(&app, &t);
    try expect(w.offline);
    const cached = w.pages.get(.{ .kind = .hex, .address = 0x1022 }).?;
    try t.clickText(label);
    t.settle(0.12);
    try expect(w.page() == cached and w.loading == null and w.linear.loader == null);
}
