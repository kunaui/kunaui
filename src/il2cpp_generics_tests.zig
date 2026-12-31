const std = @import("std");
const meta = @import("il2cpp_metadata.zig");
const types = @import("il2cpp_types.zig");
const generics = @import("il2cpp_generics.zig");
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;

const classes = [_]meta.Class{
    .{ .name = "Box`1", .namespace = "Demo", .fields = &.{}, .methods = &.{} },
    .{ .name = "Pair`2", .namespace = "", .fields = &.{}, .methods = &.{} },
    .{ .name = "Point", .namespace = "Math", .fields = &.{}, .methods = &.{} },
};

fn context(table: []const types.Type) types.Context {
    return .{
        .data = .{
            .version = 39,
            .classes = &classes,
            .fields = &.{},
            .methods = &.{},
            .images = &.{},
            .literals = &.{},
            .generic_parameters = &.{ "TKey", "TValue", "", "bad\nname" },
        },
        .runtime = .{ .width = 8, .types = table, .offsets = &.{} },
    };
}

test "IL2CPP 泛型嵌套按定义和实参展开，同一子类型可重复使用" {
    const ctx = context(&.{
        .{ .bits = 0x130000, .parameter = 1 },
        .{ .bits = 0x1e0000, .parameter = 0 },
        .{ .bits = 0x150000, .definition = 0, .generic_args = &.{0} },
        .{ .bits = 0x150000, .definition = 1, .generic_args = &.{ 2, 2 } },
        .{ .bits = 0x1d0000, .element = 3 },
        .{ .bits = 0x200f0002, .element = 4 },
        .{ .bits = 0x110000, .class_index = 2 },
        .{ .bits = 0x80000 },
        .{ .bits = 0x150000, .definition = 1, .generic_args = &.{ 7, 6 } },
    });
    var buf: types.Buffer = undefined;
    try expect(generics.resolve(ctx, 5) == .resolved);
    try equal("Pair<int, Math.Point>", generics.typeName(ctx, 8, &buf));
    try equal("", generics.typeName(ctx, 8, buf[0..5]));
    const method: meta.Method = .{
        .name = "Read",
        .owner = 0,
        .token = 1,
        .flags = 0x10,
        .return_type = 1,
        .parameters = 1,
        .args = &.{.{ .name = "value", .type_index = 5 }},
    };
    try equal("static TKey Read(out Pair<Demo.Box<TValue>, Demo.Box<TValue>>[]* value)", ctx.signature(&buf, method, method.name));
}

test "IL2CPP 泛型缺失索引、空参数和非法名称保留原编号" {
    const ctx = context(&.{
        .{ .bits = 0x150000, .definition = 0, .generic_args = &.{99} },
        .{ .bits = 0x150000, .definition = 99, .generic_args = &.{0} },
        .{ .bits = 0x150000, .definition = 0 },
        .{ .bits = 0x150000, .class_index = 0, .generic_args = &.{1} },
        .{ .bits = 0x130000 },
        .{ .bits = 0x1e0000, .parameter = 99 },
        .{ .bits = 0x130000, .parameter = 2 },
        .{ .bits = 0x1e0000, .parameter = 3 },
    });
    var buf: [128]u8 = undefined;
    try equal("Demo.Box<type#99>", generics.typeName(ctx, 0, &buf));
    try equal("type#3", generics.typeName(ctx, 3, &buf));
    try equal("type#7", generics.typeName(ctx, 7, &buf));
    try equal("type#99", generics.typeName(ctx, 99, &buf));
    for (0..ctx.runtime.types.len) |i| try expect(generics.resolve(ctx, @intCast(i)) == .unresolved);
    try expect(generics.resolve(ctx, 99) == .unresolved);
}

test "IL2CPP 泛型元数或类索引冲突不猜测，嵌套冲突优先于缺失" {
    const ctx = context(&.{
        .{ .bits = 0x80000 },
        .{ .bits = 0x150000, .definition = 1, .generic_args = &.{0} },
        .{ .bits = 0x150000, .definition = 0, .class_index = 1, .generic_args = &.{0} },
        .{ .bits = 0x150000, .definition = 1, .generic_args = &.{ 99, 1 } },
        .{ .bits = 0x150000, .definition = 1, .generic_args = &.{ 1, 99 } },
    });
    var buf: [128]u8 = undefined;
    for (1..5) |i| try expect(generics.resolve(ctx, @intCast(i)) == .conflict);
    try equal("type#1", generics.typeName(ctx, 1, &buf));
    try equal("type#2", generics.typeName(ctx, 2, &buf));
    try equal("Pair<type#99, type#1>", generics.typeName(ctx, 3, &buf));
}

test "IL2CPP 泛型与数组间的循环只截断当前路径" {
    const ctx = context(&.{
        .{ .bits = 0x150000, .definition = 1, .generic_args = &.{ 1, 2 } },
        .{ .bits = 0x1d0000, .element = 0 },
        .{ .bits = 0x130000, .parameter = 0 },
    });
    var buf: [128]u8 = undefined;
    try expect(generics.resolve(ctx, 0) == .unresolved);
    try equal("Pair<type#0[], TKey>", generics.typeName(ctx, 0, &buf));
}

test "IL2CPP 泛型深度边界保留最后一个可解析节点" {
    var args: [generics.max_depth]u32 = undefined;
    var table: [generics.max_depth + 1]types.Type = undefined;
    for (&args, 0..) |*arg, i| {
        arg.* = @intCast(i + 1);
        table[i] = .{ .bits = 0x150000, .definition = 0, .generic_args = args[i..][0..1] };
    }
    table[generics.max_depth] = .{ .bits = 0x80000 };
    const ctx = context(&table);
    var buf: [256]u8 = undefined;
    try expect(generics.resolve(ctx, 1) == .resolved);
    try expect(generics.resolve(ctx, 0) == .unresolved);
    try expect(std.mem.find(u8, generics.typeName(ctx, 1, &buf), "Demo.Box<int>") != null);
    const last = std.fmt.comptimePrint("Demo.Box<type#{d}>", .{generics.max_depth});
    try expect(std.mem.find(u8, generics.typeName(ctx, 0, &buf), last) != null);
}
