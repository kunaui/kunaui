const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const State = @import("app.zig").State;
const W = @import("workspace.zig").Workspace;
const layout = @import("type_layout.zig");
const draft = @import("class_draft.zig");
const Row = @import("class_members.zig").Row;
const a = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

const meter = kuna.VTable{ .name = "Meter", .abi = "Itanium", .address = 8192, .offset = 0, .rtti = null, .slots = &.{} };
const ptr = Row{ .table = 0, .kind = .vptr, .offset = 0, .width = 4 };

test "结构草稿 · 32 位指针对齐，未对齐和未知宽度不挤动后续字段" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const storage = arena.allocator();
    const rows = [_]Row{
        ptr,
        .{ .table = 0, .kind = .field, .offset = 4, .width = 3 },
        .{ .table = 0, .kind = .read, .offset = 7, .width = 2 },
        .{ .table = 0, .kind = .write, .offset = 10, .width = 2 },
        .{ .table = 0, .kind = .read, .offset = 12, .width = 8 },
        .{ .table = 0, .kind = .read, .offset = 20, .width = 1 },
        .{ .table = 0, .kind = .field, .offset = 21, .width = 3 },
        .{ .table = 0, .kind = .base, .offset = 128 },
        .{ .table = 0, .kind = .field, .offset = null },
    };
    const result = try draft.build(storage, "", meter, .i386_sysv, &rows);
    const map = try layout.index(storage, .i386_sysv, result.append);
    const record = map.get("Meter").?;
    try expect(record.slots.get("vptr_0").?.size.bytes == 4);
    try expect(record.slots.get("gap_4").?.size.bytes == 6);
    try expect(record.slots.get("field_a").?.offset == 10);
    try expect(record.slots.get("field_c").?.offset == 12);
    try expect(record.slots.get("field_14").?.offset == 20);
    try expect(record.slots.get("gap_15").?.size.bytes == 3 and record.total == 24);
    const other = try draft.build(storage, "", meter, .ilp32, &rows);
    const win = (try layout.index(storage, .ilp32, other.append)).get("Meter").?;
    try expect(!win.slots.contains("field_c") and win.slots.get("gap_c").?.size.bytes == 8);
    try expect(win.slots.get("field_14").?.offset == 20);
}

test "结构草稿 · 非法类名、别名和同名标签不会污染原声明" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const storage = arena.allocator();
    var table = meter;
    table.name = "ns::Meter<int> {};";
    const library = "enum Class_2000 { Up };\ntypedef char Class_2000_2;\nunion Class_2000_3 { int x; };\n";
    const result = try draft.build(storage, library, table, .ilp32, &.{ptr});
    try equal("Class_2000_4", result.name);
    try expect(std.mem.startsWith(u8, result.append, "struct Class_2000_4 {"));
    try expect(std.mem.find(u8, result.append, table.name) == null);
}

test "结构草稿 · 无可靠范围、偏移溢出、字段及类型库上限" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const storage = arena.allocator();
    try expectError(error.NoEvidence, draft.build(storage, "", meter, .lp64, &.{ptr}));
    try expectError(error.SpanTooLarge, draft.build(storage, "", meter, .ilp32, &.{
        ptr, .{ .table = 0, .kind = .read, .offset = std.math.maxInt(u64), .width = 8 },
    }));
    var rows: [65]Row = undefined;
    for (&rows, 0..) |*row, i| row.* = .{ .table = 0, .kind = .read, .offset = i * 2, .width = 1 };
    try expectError(error.TooManyMembers, draft.build(storage, "", meter, .ilp32, &rows));
    const decl = "struct S;";
    var library: [32768]u8 = undefined;
    for (0..128) |i| @memcpy(library[i * decl.len ..][0..decl.len], decl);
    try expectError(error.TooManyDeclarations, draft.build(storage, library[0 .. 128 * decl.len], meter, .ilp32, &.{ptr}));
    @memset(library[decl.len..], ' ');
    try expectError(error.LibraryTooLarge, draft.build(storage, &library, meter, .ilp32, &.{ptr}));
}

const path = "meter.so";
const object =
    \\{"format":"Elf","arch":"X86_64","imports":[],"exports":[],"sections":[],"symbols":[],"vtable_revision":2,"vtables":[
    \\ {"name":"Meter","address":8192,"abi":"Itanium","offset":0,"type_id":12288,"rtti":12288,
    \\  "bases":[{"name":"Counter","rtti":12200,"offset":0,"virtual":false},{"name":"Shared","rtti":12300,"offset":40,"virtual":true}],
    \\  "slots":[{"address":8192,"target":4096,"name":"get"}]},
    \\ {"name":"Meter","address":8240,"abi":"Itanium","offset":-16,"type_id":12288,"rtti":12288,
    \\  "slots":[{"address":8240,"target":null,"name":"empty"}]}]}
;
const method =
    \\{"instructions":[{"address":4096,"mnemonic":"MOV","operands":"EAX,[RDI+8]","bytes":"8b4708"},
    \\ {"address":4099,"mnemonic":"MOVZX","operands":"ECX,[RDI+10]","bytes":"0fb64f0a"},
    \\ {"address":4103,"mnemonic":"MOV","operands":"EAX,[RDI+24]","bytes":"8b4718"},
    \\ {"address":4106,"mnemonic":"MOV","operands":"[RDI+24],EAX","bytes":"894718"}]}
;
const existing = "struct Meter { int saved; };\r\ntypedef int Meter_2;";

fn cache(w: *W, kind: kuna.Kind, addr: u64, data: []const u8) !void {
    const page = try kuna.Snapshot.restore(a, .{ .path = path, .kind = kind, .address = addr }, data);
    errdefer page.destroy();
    try w.pages.put(a, .{ .kind = kind, .address = addr }, page);
}

fn show(state: *State, t: *ui.Tester, width: u16) !void {
    const w = &state.workspace;
    w.inventory = try kuna.Snapshot.restore(a, .{ .path = path, .kind = .functions },
        \\{"functions":[{"address":4096,"name":"get","size":16}]}
    );
    try cache(w, .object, 0, object);
    try cache(w, .assembly, 4096, method);
    w.types.text = try a.dupe(u8, existing);
    w.offline = true;
    w.auto.paused = true;
    w.navigate(.{ .kind = .object, .address = 0 });
    try t.init(a, .init(state, State.view), .{ .width = width, .height = 680, .scale = 1 });
    errdefer t.deinit();
    t.settle(0.15);
    w.openDialog(.vtables);
    t.settle(0.15);
    try t.clickText("成员");
    t.settle(0.15);
}

test "结构草稿 · 窄屏生成到本地类型，保留原文，合并读写，重叠留空，取消不提交" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try show(&state, &t, 390);
    defer t.deinit();
    const w = &state.workspace;
    try t.clickText("生成结构");
    t.settle(0.15);
    try expect(w.dialog == .types and t.hasText("C 声明") and t.containsText("未应用"));
    try expect(std.mem.startsWith(u8, w.input.text(), existing ++ "\nstruct Meter_3 {"));
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const record = (try layout.index(arena.allocator(), .lp64, w.input.text())).get("Meter_3").?;
    try expect(record.slots.get("vptr_0").?.size.bytes == 8);
    try expect(record.slots.get("gap_8").?.size.bytes == 8);
    try expect(record.slots.get("vptr_10").?.offset == 16);
    try expect(record.slots.get("field_18").?.offset == 24 and record.end == 28);
    try expect(record.slots.count() == 4 and w.types.batch == null and w.loading == null);
    try t.runScript("type:X");
    try expect(std.mem.startsWith(u8, w.input.text(), existing ++ "\nXstruct Meter_3 {"));
    t.key(.escape);
    t.settle(0.15);
    try expect(w.dialog == null and w.types.committed == 0);
    try equal(existing, w.types.text);
}

test "结构草稿 · 未知 ABI 留在成员视图，保留筛选和本地类型" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try show(&state, &t, 1200);
    defer t.deinit();
    const w = &state.workspace;
    w.cached(.object).?.object.?.arch = "Unknown";
    w.input.focus();
    t.settle(0.15);
    try t.runScript("type:Meter");
    try t.clickText("生成结构");
    t.settle(0.15);
    try expect(w.dialog == .vtables and t.containsText("目标 ABI 未知"));
    try equal("Meter", w.input.text());
    try equal(existing, w.types.text);
}
