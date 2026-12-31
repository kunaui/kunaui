const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const adrl = @import("adrl.zig");
const State = @import("app.zig").State;
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const a = std.testing.allocator;
const io = std.testing.io;
const sample = @import("config").root ++ "/tests/fixtures/android-jni/aarch64-linux-android.so";

test "ADRL · 负页偏移、寄存器、分支入口和不连续指令" {
    const p: kuna.Instruction = .{ .address = 0x48b0, .bytes = "e1ffff90", .mnemonic = "ADRP", .operands = "X1,0x0" };
    var add: kuna.Instruction = .{ .address = 0x48b4, .bytes = "214c1791", .mnemonic = "add", .operands = "X1,X1,#0x5d3" };
    try expect(adrl.target(p, add) == 0x5d3);
    for ([_][]const u8{ "224c1791", "414c1791", "214c5711", "21", "zzzzzzzz" }) |invalid| {
        add.bytes = invalid;
        try expect(adrl.target(p, add) == null);
    }
    add.bytes = "214c1791";
    add.address += 4;
    try expect(adrl.target(p, add) == null);
    const snap = try kuna.Snapshot.restore(a, .{ .kind = .assembly, .path = "arm" },
        \\{"instructions":[{"address":4096,"mnemonic":"B","operands":"0x1008","bytes":"02000014"},
        \\{"address":4100,"mnemonic":"ADRP","operands":"X1,0x1000","bytes":"01000090"},
        \\{"address":4104,"mnemonic":"ADD","operands":"X1,X1,#0x5d3","bytes":"214c1791"}]}
    );
    defer snap.destroy();
    try expect(snap.adrl.pairs.len == 0);
}

test "ADRL · 旧布局缺少合并选项时默认显示合并行" {
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    const saved = try std.json.parseFromSlice(@import("layouts.zig").Saved, a, "{\"hidden\":true}", .{});
    defer saved.deinit();
    try w.layouts.restore(a, saved.value);
    const page = try kuna.Snapshot.restore(a, .{ .kind = .assembly, .path = "arm" },
        \\{"instructions":[{"address":4096,"mnemonic":"ADRP","operands":"X1,0x1000","bytes":"01000090"},
        \\{"address":4100,"mnemonic":"ADD","operands":"X1,X1,#0x5d3","bytes":"214c1791"}]}
    );
    defer page.destroy();
    try std.testing.expectEqualStrings("ADRL", adrl.index(w, page).instruction(page, 0).mnemonic);
}

test "ADRL · 默认合并、真实字符串、原始地址步进、收起侧栏与离线重开" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "jni.so", io, .{});
    const file = try tmp.dir.realPathFileAlloc(io, "jni.so", a);
    defer a.free(file);
    const path = try std.mem.concat(a, u8, &.{ file, ".kdb" });
    defer a.free(path);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1300, .height = 820, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(file);
    try finish(&state, &t);
    try expect(w.jump("ordinary_lookup"));
    try finish(&state, &t);
    try expect(t.hasText("ADRL") and t.hasText("\"ordinary\"") and !t.hasText("000048b4"));
    try expect(t.shortcut(.{ .key = 'a', .ctrl = true, .alt = true }));
    t.settle(0.2);
    try expect(t.hasText("000048b4") and !t.hasText("内置 Kuna"));
    const before = t.findText("反汇编").?;
    try expect(t.shortcut(.{ .key = '1', .ctrl = true }));
    t.settle(0.15);
    try expect(!t.hasText("标注") and t.findText("反汇编").?.x < before.x - 200);
    try expect(t.shortcut(.{ .key = 'a', .ctrl = true, .alt = true }));
    try finish(&state, &t);
    try expect(t.hasText("ADRL") and t.hasText("\"ordinary\"") and !t.hasText("000048b4"));
    try t.clickText("000048b0");
    t.typeText("j");
    try expect(w.selected_address == 0x48b8);
    t.typeText("k");
    try expect(w.selected_address == 0x48b0);
    t.key(.enter);
    try finish(&state, &t);
    try expect(w.current.kind == .hex and w.current.address == 0x5d3);
    t.key(.escape);
    try finish(&state, &t);
    w.save(path);
    try finish(&state, &t);
    try tmp.dir.deleteFile(io, "jni.so");
    w.open(path);
    try finish(&state, &t);
    try expect(w.offline and w.layouts.hidden and t.hasText("\"ordinary\""));
    try expect(t.shortcut(.{ .key = 'a', .ctrl = true, .alt = true }));
    t.settle(0.2);
    try expect(t.hasText("000048b4") and !t.hasText("ADRL"));
    w.save(path);
    try finish(&state, &t);
    try expect(w.saved);
    adrl.toggle(w);
    t.settle(0.2);
    try expect(t.hasText("ADRL") and !w.saved);
    w.open(path);
    try finish(&state, &t);
    try expect(w.offline and !w.layouts.adrl and t.hasText("000048b4") and !t.hasText("ADRL"));
    try expect(t.shortcut(.{ .key = 'f', .ctrl = true }));
    t.settle(0.1);
    try expect(t.hasText("标注") and t.ctx.focus == w.query.last_id);
}
