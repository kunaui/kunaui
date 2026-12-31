const std = @import("std");
const ui = @import("nanoui").ui;
const App = @import("app.zig").State;
const W = @import("workspace.zig").Workspace;
const kuna = @import("kuna.zig");
const support = @import("test_support.zig");
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const sample = @import("config").root ++ "/tests/fixtures/android-jni/aarch64-linux-android.so";

fn copy(t: *ui.Tester) ![]const u8 {
    try expect(t.shortcut(.{ .key = 'c', .ctrl = true }));
    return t.clipboard.items;
}

test "数据反汇编 · 真实 ARM64 选区定义、字符复制、离线重开与取消定义后重新合并 ADRL" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "jni.so", io, .{});
    const file = try tmp.dir.realPathFileAlloc(io, "jni.so", a);
    defer a.free(file);
    const db = try std.mem.concat(a, u8, &.{ file, ".kdb" });
    defer a.free(db);
    var app = App.init(a, io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&app, App.view), .{ .width = 1340, .height = 800, .scale = 1 });
    defer t.deinit();
    const w = &app.workspace;
    w.open(file);
    try support.finish(&app, &t);
    try expect(w.jump("ordinary_lookup"));
    try support.finish(&app, &t);
    try expect(t.shortcut(.{ .key = 'a', .ctrl = true, .alt = true }));
    try support.finish(&app, &t);
    try t.clickText("000048b0");
    try expect(t.shortcut(.{ .key = ui.Shortcut.down, .shift = true }));
    try expect(t.shortcut(.{ .key = 'd' }));
    try support.finish(&app, &t);
    try expect(t.hasText("u8[8]") and w.data_defs.draft.address == 0x48b0);
    try support.clickTop(&t, "u16");
    try support.clickTop(&t, "大端");
    try support.clickTop(&t, "应用");
    w.book.put(a, .{ .address = 0x48b0, .owner = w.current.address, .comment = "页" });
    w.book.put(a, .{ .address = 0x48b4, .owner = w.current.address, .comment = "偏移" });
    try expect(t.shortcut(.{ .key = 'a', .ctrl = true, .alt = true }));
    try support.finish(&app, &t);
    try expect(t.hasText("dw") and t.hasText("8524, 6033") and t.hasText("000048b4"));
    try t.clickText("000048b0");
    try expect(t.shortcut(.{ .key = ui.Shortcut.down, .shift = true }));
    try equal("0x48b0\te1ffff90\tdw 57855, 65424  ; u16[4] · 大端  ; 页\n0x48b4\t214c1791\tdw 8524, 6033  ; u16[4] · 大端  ; 偏移\n", try copy(&t));
    t.key(.escape);
    t.settle(0.12);
    const rect = t.findText("8524, 6033") orelse return error.MissingValues;
    const y = rect.y + rect.h / 2;
    t.drag(rect.x + rect.w - 1, y, rect.x + rect.w * 0.6, y);
    t.settle(0.12);
    try equal("6033", try copy(&t));
    try expect(t.hasText("已选 4 字符"));
    t.key(.escape);
    t.settle(0.12);
    w.save(db);
    try support.finish(&app, &t);
    try tmp.dir.deleteFile(io, "jni.so");
    w.open(db);
    try support.finish(&app, &t);
    try expect(w.offline and t.hasText("8524, 6033"));
    try t.clickText("000048b4");
    t.typeText("u");
    t.settle(0.12);
    try support.clickTop(&t, "确认清除");
    try expect(t.hasText("ADRL") and !t.hasText("000048b4"));
    try expect(std.mem.find(u8, try copy(&t), "e1ffff90214c1791\tADRL X1,0x5d3  ; 页  ; +4 · 偏移") != null);
    t.typeText("j");
    try expect(w.selected_address == 0x48b8);
}

fn put(w: *W, kind: kuna.Kind, address: u64, bytes: []const u8) !void {
    const page = try kuna.Snapshot.restore(a, .{ .path = "rows", .kind = kind, .address = address }, bytes);
    errdefer page.destroy();
    try w.pages.put(a, .{ .kind = kind, .address = address }, page);
}

test "数据反汇编 · 部分重叠、跨行双字、连续视图空隙与相邻函数保留原地址" {
    var app = App.init(a, io);
    defer app.deinit();
    const w = &app.workspace;
    w.inventory = try kuna.Snapshot.restore(a, .{ .kind = .functions, .path = "rows" },
        \\{"functions":[{"name":"one","address":4096,"size":16},{"name":"two","address":4116,"size":4}]}
    );
    try put(w, .object, 0,
        \\{"format":"ELF","arch":"aarch64","imports":[],"exports":[],"symbols":[],"sections":[{"name":".text","address":4096,"size":24,"code":true,"detail":"r-x"}]}
    );
    try put(w, .assembly, 4096,
        \\{"instructions":[{"address":4096,"bytes":"11223344","mnemonic":"MOV","operands":"X0,X1"},
        \\{"address":4100,"bytes":"0000c03f","mnemonic":"ADD","operands":"X0,X0,#1"},
        \\{"address":4104,"bytes":"01000000","mnemonic":"NOP","operands":""},
        \\{"address":4108,"bytes":"00000000","mnemonic":"NOP","operands":""}]}
    );
    try put(w, .assembly, 4116,
        \\{"instructions":[{"address":4116,"bytes":"41275c0a","mnemonic":"RET","operands":""}]}
    );
    try put(w, .hex, 4096,
        \\{"start":4095,"hex":"ff112233440000c03f0100000000000000fe01020341275c0a"}
    );
    try w.data_defs.restore(a, &.{
        .{ .page = 4096, .address = 4097, .kind = .i16, .count = 1, .endian = .big },
        .{ .page = 4096, .address = 4100, .kind = .f32, .count = 1, .endian = .little },
        .{ .page = 4096, .address = 4104, .kind = .u64, .count = 1, .endian = .little },
        .{ .page = 4096, .address = 4112, .kind = .i8, .count = 1, .endian = .little },
        .{ .page = 4096, .address = 4116, .kind = .char, .count = 4, .endian = .little },
    }, &w.pages);
    w.book.put(a, .{ .address = 4108, .owner = 4096, .comment = "续行" });
    w.offline = true;
    w.auto.paused = true;
    w.linear.enabled = true;
    w.filter();
    w.navigate(.{ .address = 4096, .symbol = 0 });
    var t: ui.Tester = undefined;
    try t.init(a, .init(&app, App.view), .{ .width = 1400, .height = 820, .scale = 1 });
    defer t.deinit();
    t.settle(0.2);
    try expect(t.hasText("MOV") and t.containsText("0x1001 · dw 8755 · i16 · 大端"));
    try expect(t.hasText("dd") and t.hasText("1.5e0") and t.hasText("dq"));
    try expect(t.containsText("0x1010 · db -2 · i8"));
    try expect(t.hasText("'A', '\\'', '\\\\', '\\n'"));
    try t.clickText("00001008");
    t.typeText("j");
    try expect(w.selected_address == 4108);
    const copied = try copy(&t);
    try expect(std.mem.find(u8, copied, "0x1008\t01000000\tdq 1  ; u64 · 小端\n0x100c\t00000000\t; 0x1008+4 · dq 1  ; u64 · 小端  ; 续行") != null);
    try t.clickText("00001014");
    t.settle(0.1);
    try expect(w.current.address == 4116 and w.selected_address == 4116);
    try equal("0x1014\t41275c0a\tdb 'A', '\\'', '\\\\', '\\n'  ; char[4]\n", try copy(&t));
}

test "数据反汇编 · 只拆开部分覆盖的 ADRL，最高地址保留有符号值" {
    var app = App.init(a, io);
    defer app.deinit();
    const w = &app.workspace;
    try put(w, .assembly, 4096,
        \\{"instructions":[{"address":4096,"mnemonic":"ADRP","operands":"X1,0x1000","bytes":"01000090"},
        \\{"address":4100,"mnemonic":"ADD","operands":"X1,X1,#0x5d3","bytes":"214c1791"},
        \\{"address":4104,"mnemonic":"ADRP","operands":"X1,0x1000","bytes":"01000090"},
        \\{"address":4108,"mnemonic":"ADD","operands":"X1,X1,#0x5d3","bytes":"214c1791"}]}
    );
    try put(w, .hex, 4096,
        \\{"start":4100,"hex":"214c1791"}
    );
    try put(w, .hex, 8192,
        \\{"start":18446744073709551615,"hex":"ff"}
    );
    const max = std.math.maxInt(u64);
    try w.data_defs.restore(a, &.{
        .{ .page = 4096, .address = 4101, .kind = .u8, .count = 1, .endian = .little },
        .{ .page = 8192, .address = max, .kind = .i8, .count = 1, .endian = .little },
    }, &w.pages);
    const p = w.pages.get(.{ .kind = .assembly, .address = 4096 }).?;
    const adrl = @import("adrl.zig");
    const pairs = adrl.index(w, p);
    try equal("ADRP", pairs.instruction(p, 0).mnemonic);
    try equal("ADRL", pairs.instruction(p, 2).mnemonic);
    w.data_defs.remove(4101);
    try equal("ADRL", adrl.index(w, p).instruction(p, 0).mnemonic);
    var t: ui.Tester = undefined;
    try t.init(a, .init(&app, App.view), .{ .width = 800, .height = 600, .scale = 1 });
    defer t.deinit();
    const shown = @import("data_listing.zig").row(w, &t.ctx, .{ .address = max, .bytes = "ff", .mnemonic = "NOP", .operands = "" });
    try equal("db", shown.ins.mnemonic);
    try equal("-1", shown.ins.operands);
}
