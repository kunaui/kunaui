const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const State = @import("app.zig").State;
const Row = @import("class_members.zig").Row;
const Map = @import("class_layout.zig").Map;
const support = @import("test_support.zig");
const click = support.clickTop;
const expect = std.testing.expect;
const a = std.testing.allocator;
const io = std.testing.io;

test "C++ 布局 · 只统计范围并集，基类起点不填补空隙，超大偏移不按字节分配" {
    var map = Map{};
    defer map.rows.deinit(a);
    const far = std.math.maxInt(u64) - 12;
    const rows = [_]Row{
        .{ .kind = .base, .table = 0, .offset = 0 },
        .{ .kind = .vptr, .table = 0, .offset = 8, .width = 8 },
        .{ .kind = .read, .table = 0, .offset = 8, .width = 8 },
        .{ .kind = .write, .table = 0, .offset = 12, .width = 8 },
        .{ .kind = .base, .table = 0, .offset = 24 },
        .{ .kind = .read, .table = 0, .offset = far, .width = 4 },
        .{ .kind = .field, .table = 0, .offset = far + 8, .width = 8 },
        .{ .kind = .field, .table = 0, .offset = null, .width = 4 },
    };
    try map.prepare(a, &rows, 4);
    try expect(map.covered == 16 and map.extent == far + 4 and map.gaps == 2);
    try expect(map.rows.items[map.cursor].index == 4);
    const leading = map.rows.items[map.locate(0).?];
    try expect(leading.index == null and leading.end == 8);
    const gap = map.rows.items[map.locate(24).?];
    try expect(gap.index == null and gap.start == 20 and gap.end == far);
    try expect(map.rows.items[map.locate(far).?].index == 5);
    try expect(map.locate(far + 4) == null and map.locate(far + 8) == null);
    for ([_]usize{ 1, 2, 3, 1 }) |index| {
        map.cursor = map.locate(12).?;
        try expect(map.rows.items[map.cursor].index == index);
    }
    map.reset(true);
    try map.prepare(a, rows[6..], 1);
    try expect(map.extent == 0 and map.locate(0) == null and map.rows.items[map.cursor].index == 1);
}

fn pick(t: *ui.Tester, map: *const Map, offset: f32) !void {
    const rect = map.bounds orelse return error.MissingScale;
    try expect(rect.x >= 0 and rect.w > 0 and rect.x + rect.w <= t.ctx.size.w);
    t.click(rect.x + rect.w * offset / @as(f32, @floatFromInt(map.extent)), rect.y + rect.h / 2);
    t.settle(0.15);
}

test "C++ 布局 · 色块切换重叠证据，列表共享选择，次表偏移还原到写指令" {
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    const file = "shape.so";
    w.inventory = try kuna.Snapshot.restore(a, .{ .path = file, .kind = .functions },
        \\{"functions":[{"address":4096,"name":"read","size":16},{"address":4128,"name":"write","size":16}]}
    );
    try w.pages.put(a, .{ .kind = .object, .address = 0 }, try kuna.Snapshot.restore(a, .{ .path = file, .kind = .object },
        \\{"format":"Elf","arch":"X86_64","imports":[],"exports":[],"sections":[],"symbols":[],"vtable_revision":2,"vtables":[
        \\ {"name":"Shape","address":8192,"abi":"Itanium","offset":0,"type_id":12288,"rtti":12288,
        \\  "bases":[{"name":"Remote","rtti":12300,"offset":24,"virtual":true}],
        \\  "slots":[{"address":8192,"target":4096,"name":"read()"}]},
        \\ {"name":"Shape","address":8240,"abi":"Itanium","offset":-16,"type_id":12288,"rtti":12288,
        \\  "slots":[{"address":8240,"target":4128,"name":"write()"}]},
        \\ {"name":"Shape","address":8256,"abi":"Itanium","offset":0,"type_id":12320,"rtti":12320,
        \\  "slots":[{"address":8256,"target":null,"name":"other()"}]}]}
    ));
    try w.pages.put(a, .{ .kind = .assembly, .address = 4096 }, try kuna.Snapshot.restore(a, .{ .path = file, .kind = .assembly, .address = 4096 },
        \\{"instructions":[{"address":4096,"mnemonic":"MOV","operands":"EAX,[RDI+8]","bytes":"8b4708"},
        \\ {"address":4099,"mnemonic":"MOVZX","operands":"ECX,[RDI+10]","bytes":"0fb64f0a"}]}
    ));
    try w.pages.put(a, .{ .kind = .assembly, .address = 4128 }, try kuna.Snapshot.restore(a, .{ .path = file, .kind = .assembly, .address = 4128 },
        \\{"instructions":[{"address":4128,"mnemonic":"ENDBR64","operands":"","bytes":"f30f1efa"},
        \\ {"address":4132,"mnemonic":"MOV","operands":"[RDI+8],EAX","bytes":"894708"}]}
    ));
    w.offline = true;
    w.auto.paused = true;
    w.navigate(.{ .kind = .object, .address = 0 });
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    t.settle(0.2);
    w.openDialog(.vtables);
    t.settle(0.2);
    try click(&t, "成员");
    try click(&t, "布局");
    const s = &w.vtables.members;
    const map = &s.map;
    try expect(t.hasText("总大小未知") and t.hasText("覆盖 24 B · 1 处空隙") and t.hasText("重叠"));
    try expect(t.hasText("虚基类") and t.hasText("偏移未知") and t.containsText("次表 +0x10 #0"));
    try click(&t, "查看证据");
    try expect(t.hasText("离线 · 目标未缓存") and w.dialog == .vtables and w.loading == null);
    try pick(&t, map, 10.5);
    try expect(t.containsText("0x1000  MOV "));
    try pick(&t, map, 10.5);
    try expect(t.containsText("0x1003  MOVZX") and s.rows.items[s.cursor].offset == 10);
    try click(&t, "列表");
    try expect(!map.visible and s.rows.items[s.cursor].offset == 10);
    try click(&t, "布局");
    try expect(t.containsText("0x1003  MOVZX"));
    try pick(&t, map, 14);
    t.key(.enter);
    t.settle(0.15);
    try expect(t.containsText("未知字节，无可跳转证据") and w.dialog == .vtables and w.loading == null);
    t.key(.right);
    t.key(.right);
    t.settle(0.15);
    try expect(map.visible and map.extent == 8 and !t.hasText("重叠"));
    t.key(.left);
    t.settle(0.15);
    try click(&t, "+0x18");
    try expect(t.containsText("0x1024  MOV") and s.rows.items[s.cursor].kind == .write);
    try click(&t, "查看证据");
    try expect(w.dialog == null and w.current.kind == .assembly and w.current.address == 4128);
    try expect(w.selected_address == 4132 and w.loading == null);
}

test "C++ 布局 · 窄屏离线 kdb 恢复主次表和基类，键盘跳到已缓存指令" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const fixture = @import("config").root ++ "/decompiler/crates/kuna-analysis/tests/fixtures/itaniumctors_O2_x86_64.so";
    try std.Io.Dir.cwd().copyFile(fixture, dir.dir, "cat.so", io, .{});
    const file = try dir.dir.realPathFileAlloc(io, "cat.so", a);
    defer a.free(file);
    const db = try std.mem.concat(a, u8, &.{ file, ".kdb" });
    defer a.free(db);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(file);
    try support.finish(&state, &t);
    w.openAt(0x1290, .assembly);
    try support.finish(&state, &t);
    w.save(db);
    try support.finish(&state, &t);
    try dir.dir.deleteFile(io, "cat.so");
    w.open(db);
    try support.finish(&state, &t);
    try expect(w.offline);
    try expect(t.shortcut(.{ .key = ui.Shortcut.f(8), .shift = true }));
    t.settle(0.2);
    try t.runScript("click:筛选类名、方法或地址;type:Cat;wait:0.2");
    try click(&t, "成员");
    try click(&t, "布局");
    const map = &w.vtables.members.map;
    try expect(map.extent == 24 and map.covered == 20 and t.hasText("总大小未知"));
    try expect(t.hasText("zoo::Animal"));
    t.key(.end);
    t.settle(0.2);
    try expect(t.hasText("zoo::Named") and t.containsText("次表 +0x10"));
    try pick(&t, map, 9);
    try expect(t.containsText("0x1294  MOV"));
    t.key(.enter);
    t.settle(0.2);
    try expect(w.dialog == null and w.current.kind == .assembly and w.current.address == 0x1290);
    try expect(w.selected_address == 0x1294 and w.loading == null);
}
