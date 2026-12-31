const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const variables = @import("variables.zig");
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const a = std.testing.allocator;
const io = std.testing.io;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";

fn shortcut(t: *ui.Tester, key: u8) !void {
    try expect(t.shortcut(.{ .key = key, .ctrl = true, .alt = true }));
    t.settle(0.15);
}

fn click(t: *ui.Tester, label: []const u8) !void {
    try t.clickText(label);
    t.settle(0.15);
}

test "变量面板从反汇编选中精确变量，按声明或使用次数跳转，数据库离线恢复" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "vars.so", io, .{});
    const input = try tmp.dir.realPathFileAlloc(io, "vars.so", a);
    defer a.free(input);
    const path = try std.mem.concat(a, u8, &.{ input, ".kdb" });
    defer a.free(path);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(input);
    try finish(&state, &t);
    try expect(w.jump("joined"));
    try finish(&state, &t);
    try shortcut(&t, 'v');
    try finish(&state, &t);
    try expect(w.current.kind == .assembly and t.hasText("2/2"));
    const title = t.findText("函数变量") orelse return error.MissingVariables;
    try expect(title.x > 900);
    const p = w.cached(.pseudocode).?;
    try click(&t, "0000100c");
    const local = variables.selected(w, p).?;
    try equal("status", p.index.tokens[local.token].text);
    try equal("int", local.type_name);
    try expect(local.uses == 2 and local.line == 2);
    try expect(variables.marks(local, 0x100c) and variables.marks(local, 0x101c));
    try expect(!variables.marks(local, 0x1008));
    try click(&t, "00001008");
    try equal("a0", w.source.selected(p).?.text);
    try click(&t, "00001000");
    try expect(w.source.token == null);
    try click(&t, "筛选变量名或类型");
    t.typeText("STAT");
    t.settle(0.15);
    try expect(t.hasText("1/2") and !t.hasText("参数"));
    t.key(.enter);
    t.settle(0.18);
    try expect(w.current.kind == .pseudocode and w.panels.code_line == 2 and w.source.token == local.token);
    try click(&t, "2 处");
    try expect(w.dialog == .usages and w.usages.hits.items.len == 3);
    try click(&t, "L6");
    try expect(w.dialog == null and w.selected_address == 0x101c);
    try shortcut(&t, 'l');
    t.typeText("Locals");
    t.key(.enter);
    t.key(.escape);
    t.settle(0.15);
    w.save(path);
    try finish(&state, &t);
    try tmp.dir.deleteFile(io, "vars.so");
    w.open(path);
    try finish(&state, &t);
    try expect(w.offline and w.layouts.variables.visible and w.layouts.entries.items[0].variables.visible);
    try expect(t.hasText("2 处") and t.hasText("1 处"));
    t.resize(390, 680);
    t.settle(0.2);
    try expect(t.findText("函数变量").?.y > 360);
    try click(&t, "a0");
    try expect(w.panels.code_line == 0 and w.source.selected(w.page().?).?.is("parameter"));
    try shortcut(&t, 'x');
    try expect(t.hasText("引用来源") and !t.hasText("函数变量"));
    try click(&t, "变量");
    try expect(t.hasText("函数变量") and !t.hasText("引用来源"));
    t.resize(1200, 780);
    t.settle(0.2);
    const head = t.findText("函数变量").?;
    t.drag(head.x + 6, head.y + 6, 610, 707);
    t.settle(0.2);
    try expect(w.layouts.variables.bottom and !w.layouts.xrefs.bottom);
    try expect(t.hasText("函数变量") and t.hasText("引用来源"));
}

test "同一指令关联不同变量时只联动行，不推断单个变量" {
    const kuna = @import("kuna.zig");
    const p = try kuna.Snapshot.restore(a, .{ .path = "offline.bin", .kind = .pseudocode, .address = 4096 },
        \\{"functions":[{"code":"a+b","tokens":[{"kind":"variable","variable":2,"text":"a","address":4096},{"kind":"operator","text":"+"},{"kind":"variable","variable":3,"text":"b","address":4096}],"line_mappings":[{"line_number":1,"addresses":[4096]}]}]}
    );
    defer p.destroy();
    try expect(p.sourceLine(4096) == 0 and variables.atAddress(p, 4096) == null);
}
