const std = @import("std");
const ui = @import("nanoui").ui;
const App = @import("app.zig").State;
const kuna = @import("kuna.zig");
const defs = @import("data_defs.zig");
const support = @import("test_support.zig");
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const sample = "fffe002b4142c03f";

fn setup(app: *App, t: *ui.Tester, width: u16) !void {
    const path = "/offline/data-defs.bin";
    const w = &app.workspace;
    w.inventory = try kuna.Snapshot.restore(a, .{ .kind = .functions, .path = path, .stamp = .{ .size = 8, .mtime = 0 } },
        \\{"functions":[{"name":"values","address":4096,"size":8}]}
    );
    const page = try kuna.Snapshot.restore(a, .{ .kind = .hex, .path = path, .address = 4096 },
        \\{"start":4096,"hex":"fffe002b4142c03f"}
    );
    w.pages.put(a, .{ .kind = .hex, .address = 4096 }, page) catch |err| {
        page.destroy();
        return err;
    };
    w.offline = true;
    w.auto.paused = true;
    w.filter();
    w.navigate(.{ .kind = .hex, .symbol = 0, .address = 4096 });
    try t.init(a, .init(app, App.view), .{ .width = width, .height = 720, .scale = 1 });
    t.settle(0.2);
}

fn define(t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .key = 'd' }));
    t.settle(0.1);
}

test "数据定义 · 反选大端有符号数组，离线重开、从内部编辑和清除都不改原字节" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const db = try std.fs.path.join(a, &.{ dir, "data.kdb" });
    defer a.free(db);
    var app = App.init(a, io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    try setup(&app, &t, 1220);
    defer t.deinit();
    const w = &app.workspace;
    try t.clickText("2b");
    t.setMods(.{ .shift = true });
    try t.clickText("ff");
    t.setMods(.{});
    try define(&t);
    try expect(w.dialog == .define_data and t.hasText("u8[4]"));
    try t.clickText("i16");
    try t.clickText("大端");
    t.settle(0.1);
    try expect(t.hasText("i16[2] · 大端") and t.hasText("-2") and t.hasText("43"));
    try expect(!w.book.dirty);
    try support.clickTop(&t, "应用");
    try expect(w.dialog == null and w.book.dirty and w.recovery.pending and !w.saved);
    try expect(t.hasText("i16[2] · 大端"));
    try expect(w.data_defs.at(4099).?.address == 4096 and w.data_defs.at(4100) == null);
    try equal(sample, w.page().?.hex);
    w.save(db);
    try support.finish(&app, &t);
    w.open(db);
    try support.finish(&app, &t);
    try expect(w.offline and !w.book.dirty and w.data_defs.at(4097).?.endian == .big);
    try t.clickText("fe");
    try t.clickText("i16[2] · 大端");
    t.settle(0.1);
    try expect(t.hasText("-2") and t.hasText("清除定义"));
    t.key(.enter);
    t.settle(0.1);
    try expect(w.dialog == null and !w.book.dirty);
    try define(&t);
    try t.clickText("小端");
    try support.clickTop(&t, "应用");
    try expect(w.data_defs.at(4096).?.endian == .little and t.hasText("i16[2] · 小端"));
    try define(&t);
    try t.clickText("清除定义");
    t.settle(0.1);
    try expect(w.dialog == null and w.data_defs.at(4096) == null and w.book.dirty);
    try equal(sample, w.page().?.hex);
}

test "数据定义 · 窄屏拒绝跨页、过长和交叠数组，取消保留原定义" {
    var app = App.init(a, io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    try setup(&app, &t, 390);
    defer t.deinit();
    const w = &app.workspace;
    try t.clickText("3f");
    try define(&t);
    try t.clickText("f32");
    t.key(.enter);
    try expect(w.dialog == .define_data and t.hasText("数据超出缓存页") and !w.book.dirty);
    t.key(.escape);
    try t.clickText("41");
    try define(&t);
    t.typeText("4097");
    t.key(.enter);
    try expect(w.dialog == .define_data and t.hasText("元素个数须为 1 至 4096"));
    t.key(.escape);
    try define(&t);
    try t.clickText("char");
    try support.clickTop(&t, "应用");
    try expect(w.data_defs.at(4100).?.kind == .char);
    try t.clickText("2b");
    try define(&t);
    try t.clickText("u16");
    t.key(.enter);
    try expect(t.hasText("与已有数据重叠") and w.dialog == .define_data);
    t.key(.escape);
    try expect(w.data_defs.at(4099) == null and w.data_defs.at(4100).?.kind == .char);
    try equal(sample, w.page().?.hex);
}

test "数据定义 · 严格校验缓存键、边界、重叠及函数截断，支持最高虚拟地址" {
    var cache: @import("project.zig").Cache = .empty;
    defer cache.clear(a);
    const page = try kuna.Snapshot.restore(a, .{ .kind = .hex, .path = "bytes", .address = 4096 },
        \\{"start":4096,"hex":"0001020304050607"}
    );
    try cache.put(a, .{ .kind = .hex, .address = 4096 }, page);
    const edge = try kuna.Snapshot.restore(a, .{ .kind = .hex, .path = "bytes", .address = 8192 },
        \\{"start":18446744073709551614,"hex":"abff"}
    );
    try cache.put(a, .{ .kind = .hex, .address = 8192 }, edge);
    var s: defs.State = .{};
    defer s.deinit(a);
    const first: defs.Saved = .{ .page = 4096, .address = 4096, .kind = .u16, .count = 2, .endian = .little };
    const final: defs.Saved = .{ .page = 8192, .address = std.math.maxInt(u64), .kind = .i8, .count = 1, .endian = .little };
    try s.restore(a, &.{ first, final }, &cache);
    const snapshot = try s.snapshot(a);
    defer a.free(snapshot);
    try expect(!s.fits(4096, 4099, 4104) and s.fits(4096, 4100, 4104));
    try expect(s.at(std.math.maxInt(u64)).?.kind == .i8);
    try std.testing.expectError(error.InvalidDatabase, s.restore(a, &.{ first, first }, &cache));
    try std.testing.expectError(error.InvalidDatabase, s.restore(a, &.{ final, first }, &cache));
    var invalid = first;
    invalid.address += 3;
    try std.testing.expectError(error.InvalidDatabase, s.restore(a, &.{ first, invalid }, &cache));
    invalid.page = 99;
    try std.testing.expectError(error.InvalidDatabase, s.restore(a, &.{invalid}, &cache));
    invalid = final;
    invalid.kind = .u16;
    try std.testing.expectError(error.InvalidDatabase, s.restore(a, &.{invalid}, &cache));
    for ([_]usize{ 0, 4097, std.math.maxInt(usize) }) |count| {
        invalid = first;
        invalid.count = count;
        try std.testing.expectError(error.InvalidDatabase, s.restore(a, &.{invalid}, &cache));
    }
    try expect(s.at(4096).?.count == 2);
    try s.restore(a, &.{final}, &cache);
    try expect(s.at(4096) == null and snapshot[0].address == 4096);
}
