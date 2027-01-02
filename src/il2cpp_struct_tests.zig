const std = @import("std");
const ui = @import("nanoui").ui;
const App = @import("app.zig").State;
const support = @import("test_support.zig");
const kuna = @import("kuna.zig");
const meta = @import("il2cpp_metadata.zig");
const types = @import("il2cpp_types.zig");
const structs = @import("il2cpp_structs.zig");
const layout = @import("type_layout.zig");
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const sample = @import("config").root ++ "/tests/fixtures/field-offset-pointers/fields_x86_64.so";

fn wait(state: *App, t: *ui.Tester) !void {
    const s = &state.workspace.il2cpp;
    for (0..500) |_| {
        t.frame();
        if (s.job == null and s.structures.job == null) return support.finish(state, t);
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.Timeout;
}

test "IL2CPP 自动提示、取消、重试、添加结构体、拒绝错配和离线恢复" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "native.so", io, .{});
    const binary = try tmp.dir.realPathFileAlloc(io, "native.so", a);
    defer a.free(binary);
    var bytes = @import("il2cpp_metadata_tests.zig").fixture();
    std.mem.writeInt(u16, bytes[644..646], 1, .little);
    std.mem.writeInt(u16, bytes[606..608], 1, .little);
    std.mem.writeInt(u16, bytes[628..630], 0, .little);
    try tmp.dir.writeFile(io, .{ .sub_path = "global-metadata.dat", .data = &bytes });
    const path = try tmp.dir.realPathFileAlloc(io, "global-metadata.dat", a);
    defer a.free(path);
    const db = try std.mem.concat(a, u8, &.{ binary, ".kdb" });
    defer a.free(db);
    var state = App.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    const stamp = try kuna.Stamp.read(io, binary);
    w.inventory = try kuna.Snapshot.restore(a, .{ .kind = .functions, .path = binary, .stamp = stamp },
        \\{"functions":[{"name":"entry","address":4096,"size":64}]}
    );
    try w.pages.put(a, .{ .kind = .object, .address = 0 }, try kuna.Snapshot.restore(a, .{ .kind = .object, .path = binary, .stamp = stamp },
        \\{"format":"Elf","arch":"X86_64","symbols":[],"imports":[],"exports":[],"sections":[],"il2cpp":[{"name":"Game.dll","methods":[4096]}],
        \\ "il2cpp_runtime":{"width":8,"types":[{"bits":1179648,"class_index":0},{"bits":524288}],"offsets":[[24]],"usages":[[8192,2684354563],[8200,536870913],[8208,1610612737]]},"il2cpp_revision":4}
    ));
    try w.pages.put(a, .{ .kind = .strings, .address = 0 }, try kuna.Snapshot.restore(a, .{ .kind = .strings, .path = binary, .stamp = stamp },
        \\{"strings":[{"address":12345,"encoding":"ascii","text":"native","xrefs":[]}]}
    ));
    w.auto.paused = true;
    w.filter();
    w.select(0);
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    try support.finish(&state, &t);
    try expect(w.dialog == .il2cpp and t.hasText("已识别 IL2CPP"));
    t.key(.escape);
    t.settle(0.2);
    try expect(w.dialog == null and w.types.managed.text.len == 0);
    w.openDialog(.il2cpp);
    t.settle(0.2);
    t.key(.enter);
    t.settle(0.1);
    try expect(t.hasText("请输入 global-metadata.dat 路径。"));
    t.typeText(binary);
    t.key(.enter);
    try wait(&state, &t);
    try expect(t.hasText("文件不是 IL2CPP 元数据。") and w.types.managed.text.len == 0);
    w.input.set(path);
    try support.clickTop(&t, "重新解析");
    try wait(&state, &t);
    const name = "Namespace_Player_o";
    const decl = "struct Namespace_Player_o { void *klass; void *monitor; unsigned char _pad10[8]; int field; };";
    try equal(decl, w.types.managed.definitions.get(name).?);
    try expect(w.book.dirty and t.containsText("结构体 1"));
    const managed = &w.types.managed;
    try expect(managed.data.prototype(4096) != null);
    const strings = @import("strings.zig");
    try equal("\"A\x00\n中", strings.lookup(w.cached(.strings).?, 8192).?.text);
    try equal("native", strings.lookup(w.cached(.strings).?, 12345).?.text);
    const rendered = @import("pseudocode.zig").display(w, .{ .kind = "global", .global = 8192, .text = "data_2000" });
    try expect(std.mem.startsWith(u8, rendered, "StringLiteral_1 /* ") and std.mem.find(u8, rendered, "\\u0000\\n") != null);
    try equal("Namespace.Player_TypeInfo", @import("pseudocode.zig").display(w, .{ .kind = "global", .global = 8200, .text = "data_2008" }));
    const target: @import("assembly.zig").Target = .{ .addr = 8208, .start = 0, .data = true };
    try equal("Namespace.Player::method_MethodInfo", target.symbol(w).?);
    const header = try std.mem.concat(a, u8, &.{ binary, ".h" });
    defer a.free(header);
    try @import("il2cpp_export.zig").exportFile(io, header, w.il2cpp.metadata.?, w.il2cpp.context(w), .h, w.types.managed.text);
    const exported = try tmp.dir.readFileAlloc(io, "native.so.h", a, .limited(4096));
    defer a.free(exported);
    try expect(std.mem.find(u8, exported, decl) != null);
    t.key(.escape);
    t.resize(1100, 740);
    t.settle(0.15);
    w.openDialog(.structures);
    t.settle(0.2);
    try expect(t.hasText(name) and t.hasText("+0x18") and t.hasText("field"));
    t.key(.escape);
    w.openAt(4096, .pseudocode);
    try support.finish(&state, &t);
    try expect(t.containsText("Namespace_Player_o *") and t.containsText("__this"));
    try expect(w.page().?.request.edits.len == 0);
    bytes[542] = 'X';
    try tmp.dir.writeFile(io, .{ .sub_path = "global-metadata.dat", .data = &bytes });
    w.openDialog(.il2cpp);
    try w.il2cpp.load(w, path);
    try wait(&state, &t);
    try expect(t.containsText("未匹配方法"));
    try equal(decl, w.types.managed.definitions.get(name).?);
    try expect(w.book.managed.at(4096).len == 1);
    t.key(.escape);
    w.save(db);
    try support.finish(&state, &t);
    try tmp.dir.deleteFile(io, "native.so");
    try tmp.dir.deleteFile(io, "global-metadata.dat");
    w.openConfirmed(db);
    try support.finish(&state, &t);
    try expect(w.offline and w.dialog == null);
    try equal(decl, w.types.managed.definitions.get(name).?);
    try equal("\"A\x00\n中", strings.lookup(w.cached(.strings).?, 8192).?.text);
    try expect(w.cached(.strings).?.strings.len == 2 and managed.data.prototype(4096) != null);
}

test "IL2CPP 结构体区分继承、值类型、静态、常量、线程静态和重名，偏移按原生位宽校验" {
    const fields = [_]meta.Field{
        .{ .owner = 0, .name = "x", .type_index = 3 },
        .{ .owner = 1, .name = "x", .type_index = 2 },
        .{ .owner = 1, .name = "class-count", .type_index = 4 },
        .{ .owner = 1, .name = "constant", .type_index = 5 },
        .{ .owner = 1, .name = "thread", .type_index = 4 },
        .{ .owner = 2, .name = "int", .type_index = 3 },
    };
    const classes = [_]meta.Class{
        .{ .name = "Base", .namespace = "Game", .byval_type = 0, .fields = fields[0..1], .methods = &.{} },
        .{ .name = "Player", .namespace = "Game", .byval_type = 1, .parent = 0, .fields = fields[1..5], .methods = &.{} },
        .{ .name = "Player", .namespace = "Game", .byval_type = 2, .value_type = true, .fields = fields[5..], .methods = &.{} },
    };
    const descriptors = [_]types.Type{
        .{ .bits = 0x120000, .class_index = 0 }, .{ .bits = 0x120000, .class_index = 1 }, .{ .bits = 0x110000, .class_index = 2 },
        .{ .bits = 0x80000 },                    .{ .bits = 0x80010 },                    .{ .bits = 0x80050 },
    };
    var ctx: types.Context = .{
        .data = .{ .version = 29, .classes = &classes, .fields = &fields, .methods = &.{}, .images = &.{}, .literals = &.{} },
        .runtime = .{ .types = &descriptors, .width = 4, .offsets = &.{ &.{8}, &.{ 12, 0, 0, -1 }, &.{8} } },
    };
    var lib = try structs.generate(a, ctx, .ilp32, null);
    defer lib.deinit(a);
    try equal("struct Game_Player_2_o { int _int; };", lib.definitions.get("Game_Player_2_o").?);
    try equal("struct Game_Player_StaticFields { int class_count; };", lib.definitions.get("Game_Player_StaticFields").?);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const records = try layout.indexLibrary(arena.allocator(), .ilp32, .{ .text = "", .managed = lib });
    const args = try @import("source.zig").arguments(arena.allocator(), "kuna", "native", "0x1000", null, &.{.{ .kind = .type, .target = "a0", .value = "Game_Player_o *" }}, .{ .managed = &lib });
    var imported: usize = 0;
    for (args) |arg| {
        if (!std.mem.startsWith(u8, arg, "typedef struct ")) continue;
        if (imported == 0) try expect(std.mem.startsWith(u8, arg, "typedef struct Game_Player_2_o ")) else try expect(std.mem.startsWith(u8, arg, "typedef struct Game_Player_o "));
        imported += 1;
    }
    try expect(imported == 2);
    const slots = records.get("Game_Player_o").?.slots;
    try expect(slots.get("x").?.offset == 8 and slots.get("x_1").?.offset == 12);
    try std.testing.expectError(error.UnknownLayout, structs.generate(a, ctx, .lp64, null));
    ctx.runtime.offsets = &.{ &.{8}, &.{ 8, 0, 0, -1 }, &.{8} };
    var overlap = try structs.generate(a, ctx, .ilp32, null);
    defer overlap.deinit(a);
    try expect(!overlap.definitions.contains("Game_Player_o") and overlap.skipped == 1);
    try std.testing.expectError(error.InvalidDatabase, structs.Catalog.restore(a, "struct Bad { int x; }; --assert"));
}

test "IL2CPP 结构体在类型选择器中可用且仅传入引用的声明" {
    var state = App.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    w.open(sample);
    try support.finish(&state, &t);
    try expect(w.dialog == null);
    w.openAt(0x1000, .pseudocode);
    try support.finish(&state, &t);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(a);
    for (0..150) |i| try text.print(a, "struct Example_{d}_o {{ int x; int y; }};\n", .{i});
    w.types.managed = try structs.Catalog.restore(a, text.items);
    const line = w.page().?.lines[0];
    const r = t.findText(line) orelse return error.MissingLine;
    const offset = std.mem.find(u8, line, "a0") orelse return error.MissingVariable;
    t.rightClick(r.x + r.w * @as(f32, @floatFromInt(offset + 1)) / @as(f32, @floatFromInt(line.len)), r.y + r.h / 2);
    try t.runScript("click:修改变量类型;click:筛选类型;type:Example_149;click:Example_149_o *;key:enter");
    try support.finish(&state, &t);
    try expect(t.containsText("Example_149_o *a0") and t.containsText("].y"));
}
