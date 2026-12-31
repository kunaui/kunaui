const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const kuna = @import("kuna.zig");
const support = @import("test_support.zig");
const expect = std.testing.expect;
const a = std.testing.allocator;
const fixture = @import("config").root ++ "/decompiler/crates/kuna-analysis/tests/fixtures/switchtable_x86_64";

fn show(state: *State, t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .key = ui.Shortcut.f(11), .shift = true }));
    try support.finish(state, t);
    try expect(state.workspace.dialog == .switches);
}

test "跳转表 · 表址和槽位匹配原始字节，旧库补建后离线精确跳转" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(fixture, tmp.dir, "switch.elf", io, .{});
    const file = try tmp.dir.realPathFileAlloc(io, "switch.elf", a);
    defer a.free(file);
    const path = try std.mem.concat(a, u8, &.{ file, ".kdb" });
    defer a.free(path);
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    w.open(file);
    try support.finish(&state, &t);
    w.openAt(0x100007, .assembly);
    try support.finish(&state, &t);
    try expect(t.containsText("switch · 4 槽"));
    try show(&state, &t);
    const page = w.cached(.calls).?;
    const table = page.switches.?[0];
    try expect(table.dispatch == 0x100007 and table.table == 0x101000 and !table.truncated);
    try std.testing.expectEqualSlices(u64, &.{ 0x10000e, 0x100017, 0x100020, 0x100029 }, table.targets);
    try expect(t.hasText("4 个槽位  ·  4 个目标"));
    try support.clickTop(&t, "表址 0x101000");
    try support.finish(&state, &t);
    try expect(w.current.kind == .hex and w.page().?.start == 0x101000);
    page.switches = null;
    w.save(path);
    try support.finish(&state, &t);
    w.open(path);
    try support.finish(&state, &t);
    try expect(w.cached(.calls).?.switches == null);
    try show(&state, &t);
    try expect(w.cached(.calls).?.calls[0].site == 0x100039);
    try support.clickTop(&t, "分派 0x100007");
    try support.finish(&state, &t);
    try expect(w.selected_address == 0x100007);
    w.save(path);
    try support.finish(&state, &t);
    try tmp.dir.deleteFile(io, "switch.elf");
    w.open(path);
    try support.finish(&state, &t);
    t.resize(390, 680);
    try show(&state, &t);
    try expect(w.offline and w.loading == null and t.hasText("0x100029"));
    t.typeText("0x100017");
    t.settle(0.14);
    try expect(w.switches.slot == 1);
    t.key(.down);
    t.key(.enter);
    try support.finish(&state, &t);
    try expect(w.dialog == null and w.current.kind == .assembly and w.current.address == 0x100000 and w.selected_address == 0x100020);
}

test "跳转表 · 离线区分旧索引、共享目标、截断及缺少缓存" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    w.inventory = try kuna.Snapshot.restore(a, .{ .path = "missing", .kind = .functions },
        \\{"functions":[{"address":4096,"name":"select_mode","size":256}]}
    );
    const req: kuna.Request = .{ .path = "missing", .kind = .calls };
    const page = try kuna.Snapshot.restore(a, req, "  []");
    try w.pages.put(a, .{ .address = 0, .kind = .calls }, page);
    w.offline = true;
    w.filter();
    w.navigate(.{ .address = 4096, .symbol = 0, .kind = .calls });
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1050, .height = 720, .scale = 1 });
    defer t.deinit();
    t.settle(0.2);
    try show(&state, &t);
    try expect(w.loading == null and t.containsText("离线数据库缺少跳转表"));
    t.key(.escape);
    page.switches = &.{ .{ .dispatch = 4100, .targets = &.{ 4128, 4112, 4128 }, .truncated = true, .cases = 4 }, .{ .dispatch = 4114, .targets = &.{}, .truncated = true } };
    try show(&state, &t);
    try expect(t.hasText("3 个槽位  ·  2 个目标") and t.hasText("已截断"));
    try support.clickTop(&t, "#2");
    try expect(w.dialog == .switches and t.containsText("没有缓存目标页面"));
    try support.clickTop(&t, "0x1012");
    try expect(t.hasText("没有可读取的目标地址"));
    t.key(.down);
    t.key(.enter);
    try expect(w.dialog == .switches);
}
