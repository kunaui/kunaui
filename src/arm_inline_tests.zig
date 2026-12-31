const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const support = @import("test_support.zig");
const kuna = @import("kuna.zig");
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const fixtures = @import("config").root ++ "/tests/fixtures/";
const elf = fixtures ++ "field-offset-pointers/fields_aarch64.so";

fn start(s: *State, t: *ui.Tester, path: []const u8, name: []const u8) !void {
    try t.init(a, .init(s, State.view), .{ .width = 1280, .height = 800, .scale = 1 });
    errdefer t.deinit();
    s.workspace.open(path);
    try support.finish(s, t);
    try expect(s.workspace.jump(name));
    try support.finish(s, t);
}

fn begin(t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .key = 'e', .alt = true }));
    t.settle(0.1);
}

fn preview(s: *State, t: *ui.Tester) !void {
    for (0..500) |_| {
        t.frame();
        if (s.workspace.arm_edit.job == null) {
            t.settle(0.1);
            try expect(s.workspace.dialog == .arm_edit and s.workspace.arm_edit.line.target == null);
            return;
        }
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    return error.Timeout;
}

test "ARM64 行内汇编 · 窄窗定位、文本键、取消、失焦与导航" {
    var s = State.init(a, io);
    defer s.deinit();
    var t: ui.Tester = undefined;
    try start(&s, &t, elf, "near_leaf");
    defer t.deinit();
    const w = &s.workspace;
    const line = &w.arm_edit.line;
    const first = w.selected_address;
    const second = w.page().?.instructions[1].address;
    t.resize(390, 680);
    t.settle(0.1);
    try begin(&t);
    const id = line.input.last_id;
    const rect = t.ctx.rects.get(id) orelse return error.MissingInlineField;
    var buf: [16]u8 = undefined;
    const addr = t.findText(try std.fmt.bufPrint(&buf, "{x:0>8}", .{first})) orelse return error.MissingAddress;
    try expect(t.ctx.focus == id and rect.x > addr.x + addr.w and rect.x + rect.w <= 390 and rect.w > 80);
    try expect(rect.y < addr.y + addr.h and rect.y + rect.h > addr.y);
    t.typeText("j");
    t.typeText("k");
    t.key(.left);
    t.typeText(";");
    try equal("j;k", line.input.text());
    try expect(w.dialog == null and w.selected_address == first);
    t.key(.escape);
    t.settle(0.1);
    try expect(w.dialog == null and w.current.kind == .assembly and w.selected_address == first and line.target == null);
    try begin(&t);
    t.typeText("nop");
    t.ctx.window_focused = false;
    t.frame();
    t.ctx.window_focused = true;
    try expect(line.target == null and t.ctx.focus != id);
    try begin(&t);
    t.typeText("nop");
    try t.clickText(try std.fmt.bufPrint(&buf, "{x:0>8}", .{second}));
    t.settle(0.1);
    try expect(w.selected_address == second and line.target == null);
    try begin(&t);
    t.typeText("nop");
    try expect(t.shortcut(.{ .key = 'e', .ctrl = true, .shift = true }));
    t.settle(0.1);
    try expect(w.dialog == .arm_edit and line.target == null and w.arm_edit.preview == null);
    try equal(w.arm_edit.original.text(), w.input.text());
    t.key(.escape);
    try begin(&t);
    t.typeText("nop");
    try expect(t.shortcut(.{ .key = ui.Shortcut.f(5) }));
    try support.finish(&s, &t);
    try expect(w.current.kind == .pseudocode and line.target == null and w.dialog == null);
    try expect(w.arm_edit.job == null and w.arm_edit.patches.rows.items.len == 0);
}

test "ARM64 行内汇编 · 无效指令不能暂存，回车预览后只保存数据库" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(elf, tmp.dir, "source.so", io, .{});
    const path = try tmp.dir.realPathFileAlloc(io, "source.so", a);
    defer a.free(path);
    const database = try std.mem.concat(a, u8, &.{ path, ".kdb" });
    defer a.free(database);
    var s = State.init(a, io);
    defer s.deinit();
    var t: ui.Tester = undefined;
    try start(&s, &t, path, "near_leaf");
    defer t.deinit();
    const w = &s.workspace;
    const first = w.selected_address;
    const digest = w.inventory.?.digest.?;
    const stamp = w.inventory.?.request.stamp.?;
    const patches = &w.arm_edit.patches;
    try begin(&t);
    t.typeText("nop;ret");
    t.key(.enter);
    try preview(&s, &t);
    try equal("nop;ret", w.input.text());
    try expect(w.dialog_error != null and w.arm_edit.preview == null and !t.hasText("应用"));
    try expect(patches.rows.items.len == 0 and w.database == null);
    t.key(.escape);
    try begin(&t);
    t.textOps(&.{ .{ .insert = "mov w2, #1" }, .{ .command = .insert_newline } });
    try preview(&s, &t);
    try expect(w.dialog_error == null and t.hasText("02 FC 4F B9") and t.hasText("22 00 80 52"));
    try expect(patches.rows.items.len == 0 and w.database == null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "source.so.kdb", .{}));
    try expect(!t.hasText("项目数据库") and !t.hasText("保存到数据库"));
    try t.clickText("应用");
    try support.finish(&s, &t);
    try expect(w.dialog == null and t.containsText("→ mov w2, #1"));
    try equal(database, w.database_path.text());
    try begin(&t);
    try equal("mov w2, #1", w.arm_edit.line.input.text());
    t.typeText("nop");
    try expect(t.shortcut(.{ .key = ui.Shortcut.enter }));
    try preview(&s, &t);
    try expect(t.hasText("1F 20 03 D5"));
    t.key(.escape);
    try equal("mov w2, #1", patches.find(first).?.text);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "source.so.patched", .{}));
    try std.testing.expectEqualSlices(u8, &digest, &try kuna.fingerprint(io, path, stamp));
    try tmp.dir.rename("source.so", tmp.dir, "detached", io);
    w.open(database);
    try support.finish(&s, &t);
    try expect(w.offline and patches.rows.items.len == 1);
    const saved = patches.find(first) orelse return error.MissingPatch;
    try equal("mov w2, #1", saved.text);
    try std.testing.expectEqualSlices(u8, &.{ 0x22, 0x00, 0x80, 0x52 }, &saved.after);
    _ = t.shortcut(.{ .key = 'e', .alt = true });
    t.settle(0.1);
    try expect(w.arm_edit.line.target == null and w.dialog == null);
}

test "ARM64 行内汇编 · 合并 ADRL 仍按选中地址预览第二条指令" {
    var s = State.init(a, io);
    defer s.deinit();
    var t: ui.Tester = undefined;
    try start(&s, &t, fixtures ++ "android-jni/aarch64-linux-android.so", "ordinary_lookup");
    defer t.deinit();
    const w = &s.workspace;
    try expect(t.shortcut(.{ .key = '1', .ctrl = true }));
    try expect(t.shortcut(.{ .key = 'a', .ctrl = true, .alt = true }));
    t.settle(0.1);
    try t.clickText("000048b4");
    try expect(t.shortcut(.{ .key = 'a', .ctrl = true, .alt = true }));
    try support.finish(&s, &t);
    try expect(t.hasText("ADRL") and !t.hasText("000048b4"));
    try begin(&t);
    try expect(t.hasText("+4 →"));
    t.typeText("nop");
    t.key(.enter);
    try preview(&s, &t);
    try expect(w.arm_edit.source.?.address == 0x48b4 and t.hasText("1F 20 03 D5"));
}
