const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const a = std.testing.allocator;
const io = std.testing.io;
const file = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";

fn contains(text: []const u8, piece: []const u8) bool {
    return std.mem.find(u8, text, piece) != null;
}

fn open(t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .key = 'y', .ctrl = true, .shift = true }));
    t.settle(0.1);
    try expect(t.hasText("批量函数签名"));
}

test "批量函数签名按符号和地址提交，后条失败整批回滚，离线恢复新旧伪代码" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(file, tmp.dir, "sample.so", io, .{});
    const sample = try tmp.dir.realPathFileAlloc(io, "sample.so", a);
    defer a.free(sample);
    const db = try std.mem.concat(a, u8, &.{ sample, ".kdb" });
    defer a.free(db);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(sample);
    try finish(&state, &t);
    try expect(w.jump("joined"));
    t.key(.f5);
    try finish(&state, &t);
    w.recompile(&.{.{ .kind = .name, .target = "status", .value = "result" }});
    try finish(&state, &t);
    const old = w.page().?;
    try expect(contains(old.code, "result = (a0)"));
    const second: u64 = if (w.pages.contains(.{ .kind = .pseudocode, .address = 0x102c })) 0x1055 else 0x102c;
    const key = @import("project.zig").Key{ .kind = .pseudocode, .address = second };
    try expect(!w.pages.contains(key));
    w.save(db);
    try finish(&state, &t);
    w.openDialog(.find);
    t.settle(0.1);
    t.typeText("result");
    t.settle(0.1);
    try expect(w.find.hits.items.len != 0);
    t.key(.escape);
    try open(&t);
    try t.clickText("导入当前");
    t.settle(0.1);
    try expect(contains(w.input.text(), "0x1000:") and contains(w.input.text(), "joined("));
    try expect(t.hasText("未变化"));
    w.input.set("int joined(int x);\n0x1000: int other(int y);\nint missing(void);");
    t.settle(0.1);
    try expect(t.containsText("重复指定") and t.containsText("未找到原始符号"));
    try t.clickText("应用签名");
    try expect(w.types.batch == null and !w.book.dirty and w.saved);

    const first = "unsigned int joined(\n    int flag);\n";
    var buf: [180]u8 = undefined;
    w.input.set(try std.fmt.bufPrint(&buf, first ++ "0x{x}: short long invalid(void);", .{second}));
    t.settle(0.1);
    try expect(t.hasText("新建伪代码") and t.hasText("更新签名"));
    try t.clickText("应用签名");
    try finish(&state, &t);
    try expect(!w.types.success and contains(w.types.message.text(), try std.fmt.bufPrint(&buf, "0x{x}", .{second})));
    try expect(w.page().? == old and !w.pages.contains(key) and !w.book.dirty and w.saved);
    try expect(w.find.hits.items.len != 0);

    w.input.set(try std.fmt.bufPrint(&buf, first ++ "0x{x}: unsigned int other(void);", .{second}));
    t.settle(0.1);
    try expect(t.shortcut(.{ .key = ui.Shortcut.enter, .ctrl = true }));
    try finish(&state, &t);
    try expect(w.types.success and w.book.dirty and !w.saved);
    try expect(w.find.pages == null and w.find.hits.items.len == 0);
    const expected = if (second == 0x102c) "unsigned int wide_zero(" else "unsigned int atomic_status(";
    try expect(contains(w.page().?.code, "unsigned int joined(int flag)") and contains(w.page().?.code, "result = (flag)"));
    try expect(contains(w.pages.get(key).?.code, expected));
    try t.clickText("清空");
    t.settle(0.1);
    try t.clickText("导入已缓存");
    t.settle(0.1);
    try expect(contains(w.input.text(), "joined(int flag)") and contains(w.input.text(), expected));
    try expect(t.containsText("待更新 0"));
    t.key(.escape);
    w.save(db);
    try finish(&state, &t);
    try tmp.dir.deleteFile(io, "sample.so");
    w.open(db);
    try finish(&state, &t);
    const restored = w.cached(.pseudocode).?;
    try expect(contains(restored.code, "result = (flag)") and contains(w.pages.get(key).?.code, expected));
    try expect(restored.request.edits.len == 2 and restored.request.edits[0].kind == .name and restored.request.edits[1].kind == .prototype);
    try expect(w.pages.get(key).?.request.edits[0].kind == .prototype);
}

test "批量函数签名在窄屏反编译并导入当前函数，取消后保留原缓存" {
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(file);
    try finish(&state, &t);
    const name = if (w.pages.contains(.{ .kind = .pseudocode, .address = 0x102c })) "atomic_status" else "wide_zero";
    try expect(w.jump(name));
    try finish(&state, &t);
    try expect(w.cached(.pseudocode) == null);
    try open(&t);
    try t.clickText("导入当前");
    try finish(&state, &t);
    const original = w.cached(.pseudocode).?;
    try expect(contains(w.input.text(), name) and !w.book.dirty);
    w.input.set("int joined(int value)\nint missing(void);");
    t.settle(0.1);
    try expect(t.containsText("完整的 C 函数声明"));
    w.input.set("int joined(int value)");
    t.settle(0.1);
    try expect(t.containsText("缺少分号"));
    w.types.applySignatures(w, &.{.{ .address = w.current.address, .value = "unsigned int other(void)" }});
    w.dismiss(&t.ctx);
    try expect(w.types.batch == null and w.loading == null and w.dialog == null);
    try expect(w.cached(.pseudocode).? == original and !w.book.dirty);
}
