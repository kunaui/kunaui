const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const offsets = @import("offset_view.zig");
const assembly = @import("assembly.zig");
const support = @import("test_support.zig");
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const file = @import("config").root ++ "/tests/fixtures/field-offset-pointers/fields_x86_64.so";
const line = "dword ptr [RDI + 0x1000],ESI";

fn applyTypes(state: *State, t: *ui.Tester, text: []const u8) !void {
    const w = &state.workspace;
    w.openDialog(.types);
    t.settle(0.1);
    w.input.set(text);
    t.settle(0.1);
    try t.clickText("应用类型");
    try support.finish(state, t);
    try expect(w.types.success);
    t.key(.escape);
    t.settle(0.1);
}

fn selectNumber(state: *State, t: *ui.Tester) !void {
    const r = t.findText(line) orelse return error.MissingOperand;
    t.click(r.x + r.w * (19.5 / @as(f32, @floatFromInt(line.len))), r.y + r.h / 2);
    t.settle(0.1);
    const n = assembly.selected(&state.workspace) orelse return error.MissingSelection;
    try expect(n.address == 0x102c and n.value == 0x1000);
}

fn show(state: *State, t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .key = 't', .shift = true }));
    try support.finish(state, t);
    try expect(state.workspace.dialog == .offset_view);
}

test "结构体偏移 · 只列出字段起点，明确选择后保留原文、图和数据库" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(file, tmp.dir, "sample.so", io, .{});
    const path = try tmp.dir.realPathFileAlloc(io, "sample.so", a);
    defer a.free(path);
    const db = try std.mem.concat(a, u8, &.{ path, ".kdb" });
    defer a.free(db);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(path);
    try support.finish(&state, &t);
    w.recovery.init(w, std.fs.path.dirname(path).?);
    try applyTypes(&state, &t,
        \\struct Cell { char pad[4096]; int flag; };
        \\struct Page { char pad[4096]; int value; };
        \\struct Blob { char bytes[5000]; };
    );
    try expect(w.jump("page_leaf"));
    try support.finish(&state, &t);
    try selectNumber(&state, &t);
    try show(&state, &t);
    try expect(t.hasText("Cell.flag") and t.hasText("Page.value") and !t.hasText("Blob.bytes"));
    t.key(.enter);
    t.settle(0.1);
    try expect(w.dialog == .offset_view);
    t.typeText("paGE.va");
    t.settle(0.1);
    try expect(t.hasText("Page.value") and !t.hasText("Cell.flag"));
    t.key(.enter);
    t.settle(0.1);
    try expect(w.dialog == null and t.hasText(line) and t.hasText("  → Page.value"));
    try t.clickText("  → Page.value");
    try expect(t.shortcut(.{ .key = 'c', .ctrl = true }));
    try equal("0x1000", t.clipboard.items);
    t.typeText(" ");
    try support.finish(&state, &t);
    try expect(w.current.kind == .graph);
    try selectNumber(&state, &t);
    try expect(t.hasText("Page.value"));
    try show(&state, &t);
    try support.clickTop(&t, "Cell.flag");
    try support.clickTop(&t, "应用");
    try expect(t.hasText("Cell.flag"));
    t.typeText(" ");
    try support.finish(&state, &t);
    w.save(db);
    try support.finish(&state, &t);
    w.open(db);
    try support.finish(&state, &t);
    try expect(t.hasText("  → Cell.flag") and !w.book.dirty);
    try applyTypes(&state, &t, "struct Cell { int flag; };");
    try expect(!t.hasText("  → Cell.flag"));
    try selectNumber(&state, &t);
    t.resize(390, 680);
    try show(&state, &t);
    try expect(t.hasText("已失效  Cell.flag") and t.hasText("没有字段从此偏移开始"));
    try t.clickText("清除偏移");
    t.moveTo(1, 1);
    t.settle(0.4);
    try expect(w.dialog == null and !t.hasText("偏移已失效") and w.offset_view.entries.items.len == 0);
    // 清除也是一次编辑，等自动保存完成后再检查空闲状态。
    t.time += 5.5;
    t.frame();
    try support.finish(&state, &t);
    try expect(w.recovery.saved and w.book.dirty);
    try expect(!t.ctx.animating and t.ctx.frame_in == null);
}

test "结构体偏移 · 同值字面量按位置区分，畸形数据库不会覆盖原记录" {
    const text = "x12,#0x04,#0x04";
    const first: offsets.Saved = .{ .address = 17, .start = 4, .operands = text, .label = "Pair.y" };
    const second: offsets.Saved = .{ .address = 17, .start = 10, .operands = text, .label = "Packet.id" };
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    const s = &w.offset_view;
    try s.restore(a, &.{ first, second });
    try std.testing.expectError(error.InvalidDatabase, s.restore(a, &.{ first, first }));
    try std.testing.expectError(error.InvalidDatabase, s.restore(a, &.{ second, first }));
    for ([_]usize{ 0, 2, 5, 11, text.len, std.math.maxInt(usize) }) |i| {
        var bad = first;
        bad.start = i;
        try std.testing.expectError(error.InvalidDatabase, s.restore(a, &.{bad}));
    }
    for ([_][]const u8{ "Pair", ".x", "Pair.", "A.b.c", "x.1", "x.a\x00b" }) |name| {
        var bad = first;
        bad.label = name;
        try std.testing.expectError(error.InvalidDatabase, s.restore(a, &.{bad}));
    }
    for ([_][]const u8{ "x12,#-4", "x12,\"4\"", "x12,;4", "x12,4\x00", "x12,4\xff" }) |bad_text| {
        var bad = first;
        bad.operands = bad_text;
        try std.testing.expectError(error.InvalidDatabase, s.restore(a, &.{bad}));
    }
    const ins: @import("kuna.zig").Instruction = .{ .address = 17, .mnemonic = "TEST", .operands = text, .bytes = "" };
    const left = assembly.numberAt(17, text, first.start).?;
    const right = assembly.numberAt(17, text, second.start).?;
    try equal("Pair.y", offsets.current(w, ins, left).?.saved.label);
    try equal("Packet.id", offsets.current(w, ins, right).?.saved.label);
    var changed = ins;
    changed.operands = "x12,#0x08,#0x04";
    try expect(offsets.current(w, changed, left) == null);
}
