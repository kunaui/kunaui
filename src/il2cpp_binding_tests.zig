const std = @import("std");
const types = @import("il2cpp_types.zig");
const meta = @import("il2cpp_metadata.zig");
const structs = @import("il2cpp_structs.zig");
const source = @import("source.zig");
const a = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;

const fields = [_]meta.Field{.{ .owner = 0, .name = "score", .type_index = 1 }};
const ty = [_]types.Type{ .{ .bits = 0x120000, .class_index = 0 }, .{ .bits = 0x80000 }, .{ .bits = 0x10000 } };
const class: meta.Class = .{ .name = "Player", .namespace = "Demo", .byval_type = 0, .fields = &fields, .methods = &.{} };
const method: meta.Method = .{ .name = "Load", .token = (6 << 24) + 1, .owner = 0, .parameters = 1, .args = &.{.{ .name = "other", .type_index = 0 }}, .return_type = 1, .address = 4096 };
const base: types.Context = .{
    .data = .{ .version = 29, .fields = &fields, .classes = &.{class}, .methods = &.{method}, .images = &.{}, .literals = &.{.{ .text = "中文", .length = 6 }} },
    .runtime = .{ .width = 8, .types = &ty, .offsets = &.{&.{16}} },
};

test "IL2CPP 实例与静态原型只应用于唯一入口，保留用户参数和原型" {
    var items: [6]meta.Method = @splat(method);
    for (&items, 0..) |*m, i| m.address = 4096 + 16 * i;
    items[1].flags = 0x10;
    items[1].return_type = 2;
    items[2].address = items[3].address;
    items[3].args = &.{};
    items[4].return_type = 999;
    items[5].args = &.{};
    var ctx = base;
    ctx.data.methods = &items;
    var lib = try structs.generate(a, ctx, .lp64, null);
    defer lib.deinit(a);
    try expect(lib.data.prototypes.len == 2);
    try equal("int il2cpp_6000001(Demo_Player_o *__this, Demo_Player_o * arg0_other, const void *__method)", lib.data.prototype(4096).?);
    try equal("void il2cpp_6000001(Demo_Player_o * arg0_other, const void *__method)", lib.data.prototype(4112).?);
    const library: source.Declarations = .{ .managed = &lib };
    var stamp: ?u64 = null;
    const user = library.prepared(4096, &.{.{ .kind = .prototype, .value = "int manual(int x)" }}, &stamp);
    try expect(user.automatic == null and stamp == null);
    const typed = library.prepared(4096, &.{.{ .kind = .type, .target = "a0", .value = "int", .parameter = true }}, &stamp);
    try expect(typed.automatic == null);
    const automatic = library.prepared(4096, &.{}, &stamp);
    try expect(automatic.automatic != null and stamp != null);
}

test "IL2CPP 数据用途拒绝错位、偶数、越界、重叠槽并映射字段和泛型方法" {
    var ctx = base;
    ctx.data.field_refs = &@as([8]u8, @splat(0));
    ctx.runtime.method_specs = &.{0};
    ctx.runtime.usages = &.{
        .{ 32, 0x80000001 }, .{ 24, 0xa0000001 }, .{ 40, 0xc0000001 }, .{ 8, 0x40000001 },
        .{ 41, 0xa0000001 }, .{ 48, 0xa0000002 }, .{ 56, 0xa0000003 }, .{ 64, 0x60000001 },
        .{ 64, 0x20000001 },
    };
    var lib = try structs.generate(a, ctx, .lp64, null);
    defer lib.deinit(a);
    try expect(lib.data.usages.len == 4);
    try equal("Demo.Player_Type", lib.data.usage(8).?.label);
    try equal("StringLiteral_0 /* \"中文\" */", lib.data.usage(24).?.label);
    try equal("Demo.Player::score_FieldInfo", lib.data.usage(32).?.label);
    try equal("Demo.Player::Load_MethodRef", lib.data.usage(40).?.label);
    try expect(lib.data.usage(64) == null);
}

test "IL2CPP v24 通过列表和目标槽还原字面量，保留空槽" {
    var ctx = base;
    ctx.data.version = 24;
    ctx.data.usage_lists = &.{ 0, 0, 0, 0, 2, 0, 0, 0 };
    ctx.data.usage_pairs = &.{ 0, 0, 0, 0, 0, 0, 0, 160, 1, 0, 0, 0, 0, 0, 0, 160 };
    ctx.runtime.usage_slots = &.{ 0, 0x8000 };
    var lib = try structs.generate(a, ctx, .lp64, null);
    defer lib.deinit(a);
    try expect(lib.data.usages.len == 1);
    try equal("中文", lib.data.usage(0x8000).?.text);
}

test "IL2CPP 多播委托仅在数组、循环和同一元素的调用槽都匹配时推导接收者" {
    const members = [_]meta.Field{
        .{ .owner = 0, .name = "invoke_impl", .type_index = 2 },
        .{ .owner = 0, .name = "method", .type_index = 2 },
        .{ .owner = 0, .name = "method_code", .type_index = 2 },
        .{ .owner = 1, .name = "delegates", .type_index = 3 },
    };
    const classes = [_]meta.Class{
        .{ .name = "Delegate", .namespace = "System", .byval_type = 0, .fields = members[0..3], .methods = &.{} },
        .{ .name = "MulticastDelegate", .namespace = "System", .byval_type = 1, .fields = members[3..], .parent = 0, .methods = &.{} },
    };
    const records = [_]types.Type{ .{ .bits = 0x120000, .class_index = 0 }, .{ .bits = 0x120000, .class_index = 1 }, .{ .bits = 0x180000 }, .{ .bits = 0x1d0000, .element = 0 } };
    var ctx = base;
    ctx.data.methods = &.{};
    ctx.data.classes = &classes;
    ctx.data.fields = &members;
    ctx.runtime = .{ .width = 8, .types = &records, .offsets = &.{ &.{ 24, 40, 64 }, &.{120} } };
    var lib = try structs.generate(a, ctx, .llp64, null);
    defer lib.deinit(a);
    const info = lib.models.records.get("System_MulticastDelegate_o").?;
    try equal("System_Delegate_array", info.at(120).?.target);
    const declarations: source.Declarations = .{ .managed = &lib };
    var stamp: ?u64 = null;
    _ = declarations.prepared(0x1200, &.{.{ .kind = .type, .target = "a0", .value = "void *", .parameter = true }}, &stamp);
    try expect(stamp == null);
    _ = declarations.prepared(0x1200, &.{}, &stamp);
    try expect(stamp != null);
    const samples = @import("structure_inference_tests.zig");
    const infer = @import("structure_inference.zig").infer;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    const code =
        \\void run(void *obj) {
        \\long long list;
        \\long long elem;
        \\long long len;
        \\long long i;
        \\long long j;
        \\list = ((long long *)obj)[0xf];
        \\len = *(long long *)(list + 0x18);
        \\while (i < len) {
        \\elem = *(long long *)(list + 0x20 + i * 8);
        \\(**(int (**)(void *))(elem + 0x18))(*(long long *)(elem + 0x40),*(long long *)(elem + 0x28));
        \\}
        \\}
    ;
    const page = try samples.parse(temp, code);
    const result = try infer(temp, page, declarations);
    try expect(result.edits.items.len == 1);
    try equal("System_MulticastDelegate_o *", result.edits.items[0].value);
    for ([_][2][]const u8{ .{ "0x40", "0x48" }, .{ "i * 8", "j * 8" }, .{ "i * 8", "i * 4" } }) |change| {
        const wrong = try std.mem.replaceOwned(u8, temp, code, change[0], change[1]);
        const conflict = try infer(temp, try samples.parse(temp, wrong), declarations);
        try expect(conflict.edits.items.len == 0);
    }
}
