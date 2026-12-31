const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const graph = @import("xref_graph.zig");
const support = @import("test_support.zig");
const expect = std.testing.expect;
const io = std.testing.io;
const a = std.testing.allocator;
const root = @import("config").root;

fn ready(state: *State, t: *ui.Tester) !void {
    const s = &state.workspace.xref_graph;
    for (0..500) |_| {
        t.frame();
        if (s.loader.worker == null and state.workspace.loading == null) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    t.settle(0.2);
    try expect(s.loader.failed.text().len == 0 and s.loader.worker == null);
}

test "交叉引用图按函数归组，同一指令读写分开，追溯返回保留引用并精确跳转" {
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(root ++ "/decompiler/crates/kuna-analysis/tests/fixtures/dwarf_globals_x86_64");
    try support.finish(&state, &t);
    const original = w.current;
    w.xrefs.pinned = 0x1040;
    graph.show(w, 0x4020);
    try ready(&state, &t);
    try expect(t.hasText("0x1054 · read") and t.hasText("来源 1/2"));
    try support.clickTop(&t, "bump");
    try expect(t.hasText("0x116b · read") and t.hasText("0x116b · write"));
    try support.clickTop(&t, "0x116b · read");
    try support.clickTop(&t, "追溯来源");
    try ready(&state, &t);
    try expect(w.xref_graph.loader.target == 0x1160 and t.hasText("0x1040 · 1 处"));
    try expect(std.meta.eql(original, w.current) and w.xrefs.pinned == 0x1040);
    try expect(t.shortcut(.{ .key = ui.Shortcut.left, .alt = true }));
    t.settle(0.25);
    try expect(w.xref_graph.loader.target == 0x4020 and t.hasText("引用 2/3"));
    t.key(.down);
    t.settle(0.1);
    try expect(t.hasText("引用 3/3"));
    t.key(.enter);
    try support.finish(&state, &t);
    try expect(w.dialog == null and w.current.address == 0x1160 and w.selected_address == 0x116b);
}

test "交叉引用图复用字符串索引，窄屏筛选和离线未缓存来源可返回" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(root ++ "/tests/fixtures/android-jni/x86_64-linux-gnu.so", tmp.dir, "bridge.so", io, .{});
    const file = try tmp.dir.realPathFileAlloc(io, "bridge.so", a);
    defer a.free(file);
    const path = try std.mem.concat(a, u8, &.{ file, ".kdb" });
    defer a.free(path);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(file);
    try support.finish(&state, &t);
    w.openAt(0x2000, .references);
    try support.finish(&state, &t);
    w.save(path);
    try support.finish(&state, &t);
    try tmp.dir.deleteFile(io, "bridge.so");
    w.open(path);
    try support.finish(&state, &t);
    try expect(w.offline);
    try expect(t.shortcut(.{ .key = 'x', .shift = true }));
    t.settle(0.2);
    try expect(w.dialog == .xref_graph and t.hasText("0x113d · data"));
    try expect(!w.pages.contains(.{ .kind = .references, .address = 0x2000 }) and w.xref_graph.loader.worker == null);
    t.typeText("jni_onload");
    t.settle(0.15);
    try expect(t.hasText("引用 1/1"));
    t.typeText("xyz");
    t.settle(0.15);
    try expect(t.hasText("没有匹配的引用"));
    t.key(.escape);
    t.settle(0.1);
    try support.clickTop(&t, "引用图");
    try support.clickTop(&t, "追溯来源");
    try expect(w.xref_graph.loader.worker == null);
    try expect(t.hasText("离线数据库未缓存该地址的引用"));
    try expect(t.shortcut(.{ .key = ui.Shortcut.left, .alt = true }));
    t.settle(0.15);
    try expect(t.hasText("0x113d · data"));
    try support.clickTop(&t, "引用列表");
    try expect(w.current.kind == .references and w.current.address == 0x2000 and w.dialog == null);
}
