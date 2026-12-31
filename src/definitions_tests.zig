const std = @import("std");
const ui = @import("nanoui").ui;
const App = @import("app.zig").State;
const support = @import("test_support.zig");
const expect = std.testing.expect;
const a = std.testing.allocator;
const io = std.testing.io;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";

fn init(app: *App, t: *ui.Tester, file: []const u8) !void {
    try t.init(a, .init(app, App.view), .{ .width = 1200, .height = 780, .scale = 1 });
    errdefer t.deinit();
    const w = &app.workspace;
    w.open(file);
    try support.finish(app, t);
    w.openAt(0x1000, .assembly);
    try support.finish(app, t);
    try expect(t.shortcut(.{ .key = 'p', .alt = true }));
    w.input.set("1022");
    t.settle(0.1);
    try support.clickTop(t, "应用边界");
    try support.finish(app, t);
    w.openAt(0x1022, .hex);
    try support.finish(app, t);
    try expect(w.page().?.count() == 10);
}

fn key(t: *ui.Tester, text: []const u8) void {
    t.typeText(text);
    t.settle(0.15);
}

test "手动建函数 · 非完整指令回滚、代码升级、缓存与离线恢复" {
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
    try init(&app, &t, file);
    defer t.deinit();
    const w = &app.workspace;
    const n = w.functions().len;
    const original = w.page().?;
    key(&t, "p");
    try expect(w.dialog == .make_function);
    for ([_][]const u8{ "0x1022", "0x102d", "xyz" }) |bad| {
        w.input.set(bad);
        t.settle(0.12);
        try expect(!t.hasText("加入函数列表"));
    }
    w.input.set("1023");
    t.settle(0.12);
    try support.clickTop(&t, "加入函数列表");
    try support.finish(&app, &t);
    try expect(w.dialog == .make_function and w.bounds.problem.text().len > 0);
    try expect(w.functions().len == n and w.page() == original and w.cached(.assembly) == null);
    t.key(.escape);
    t.settle(0.1);
    try expect(t.shortcut(.{ .key = 'a', .ctrl = true }));
    key(&t, "c");
    try expect(w.dialog == .make_code and std.mem.eql(u8, w.input.text(), "0x102c"));
    try support.clickTop(&t, "应用代码");
    try support.finish(&app, &t);
    try expect(w.current.kind == .assembly and w.current.symbol == null and w.functions().len == n);
    try expect(w.definitions.at(0x102b).?.address == 0x1022 and w.definitions.at(0x102c) == null);
    w.save(db);
    try support.finish(&app, &t);
    w.open(db);
    try support.finish(&app, &t);
    try expect(w.definitions.at(0x1027).?.size == 10);
    w.jumpAddress(0x1027);
    try expect(w.current.address == 0x1022 and w.selected_address == 0x1027 and w.loading == null);
    t.resize(390, 680);
    t.settle(0.15);
    key(&t, "p");
    try expect(t.hasText("sub_1022"));
    try support.clickTop(&t, "加入函数列表");
    try support.finish(&app, &t);
    try expect(w.dialog == null and w.current.symbol == n and w.symbol().?.manual);
    try expect(w.functions().len == n + 1 and w.definitions.rows.items.len == 0);
    try std.testing.expectEqualStrings("sub_1022", w.symbol().?.name);
    try expect(w.page().?.instructions[0].address == 0x1022 and w.symbol().?.size == 10);
    w.switchTo(.pseudocode);
    try support.finish(&app, &t);
    try expect(w.page().?.request.extent == 10 and w.page().?.code.len > 0);
    w.save(db);
    try support.finish(&app, &t);
    try tmp.dir.deleteFile(io, "sample.so");
    w.open(db);
    try support.finish(&app, &t);
    try expect(w.offline and w.functions().len == n + 1 and w.symbol().?.manual);
    try expect(w.jump("sub_1022"));
    w.switchTo(.assembly);
    try support.finish(&app, &t);
    try expect(w.symbol().?.size == 10 and w.page().?.instructions.len >= 2);
    key(&t, "p");
    try expect(w.dialog == null);
}

test "代码定义 · 数据冲突、取消和确认清除，汇编中直接定义数据" {
    var app = App.init(a, io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    try init(&app, &t, sample);
    defer t.deinit();
    const w = &app.workspace;
    key(&t, "d");
    try support.clickTop(&t, "应用");
    key(&t, "c");
    try expect(t.containsText("与数据定义重叠") and !t.hasText("应用代码"));
    t.key(.escape);
    t.settle(0.1);
    key(&t, "u");
    try support.clickTop(&t, "取消");
    try expect(w.data_defs.at(0x1022) != null);
    key(&t, "u");
    try support.clickTop(&t, "确认清除");
    try expect(w.data_defs.at(0x1022) == null);
    key(&t, "c");
    try support.clickTop(&t, "应用代码");
    try support.finish(&app, &t);
    key(&t, "d");
    try expect(t.containsText("与代码定义重叠"));
    t.key(.escape);
    t.settle(0.12);
    key(&t, "u");
    try support.clickTop(&t, "确认清除");
    try expect(w.definitions.at(0x1022) == null and w.page().?.instructions[0].address == 0x1022);
    w.openAt(0x102c, .assembly);
    try support.finish(&app, &t);
    key(&t, "d");
    try support.finish(&app, &t);
    try support.clickTop(&t, "应用");
    try expect(w.data_defs.at(0x102c) != null and w.current.kind == .assembly);
}

test "代码定义 · 拒绝缺失缓存、错误长度和重叠范围" {
    const kuna = @import("kuna.zig");
    const defs = @import("definitions.zig");
    var r: @import("project.zig").Result = .{};
    r.inventory = try kuna.Snapshot.restore(a, .{ .path = "example", .kind = .functions },
        \\{"functions":[{"address":16,"size":8,"name":"entry"}]}
    );
    defer r.inventory.?.destroy();
    var state: defs.State = .{};
    defer state.deinit(a);
    const code: defs.Code = .{ .address = 32, .size = 2 };
    try std.testing.expectError(error.InvalidDatabase, state.restore(a, &.{code}, &r));
    const page = try kuna.Snapshot.restore(a, .{ .path = "example", .kind = .assembly, .address = 32 },
        \\{"instructions":[{"address":32,"bytes":"90","mnemonic":"NOP","operands":""},{"address":33,"bytes":"c3","mnemonic":"RET","operands":""}]}
    );
    defer page.destroy();
    try r.cache.put(a, .{ .address = 32, .kind = .assembly }, page);
    defer r.cache.deinit(a);
    try std.testing.expectError(error.InvalidDatabase, state.restore(a, &.{ code, code }, &r));
    try std.testing.expectError(error.InvalidDatabase, state.restore(a, &.{.{ .address = 32, .size = 1 }}, &r));
    try state.restore(a, &.{code}, &r);
    try expect(state.at(33).?.address == 32 and state.at(34) == null);
}
