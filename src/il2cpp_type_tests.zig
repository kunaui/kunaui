const std = @import("std");
const meta = @import("il2cpp_metadata.zig");
const types = @import("il2cpp_types.zig");
const Index = @import("il2cpp_symbols.zig").Index;
const a = std.testing.allocator;
const eq = std.testing.expectEqualStrings;
const expect = std.testing.expect;

const fields = [_]meta.Field{
    .{ .name = "x", .type_index = 1, .owner = 0 },
    .{ .name = "cache", .type_index = 2, .owner = 0 },
    .{ .name = "max", .type_index = 3, .owner = 0 },
    .{ .name = "current", .type_index = 2, .owner = 0 },
};
const descriptors = [_]types.Type{
    .{ .bits = 0x110000, .class_index = 0 }, .{ .bits = 0x80000 },                .{ .bits = 0x120010, .class_index = 0 },
    .{ .bits = 0x80050 },                    .{ .bits = 0x1d0000, .element = 1 }, .{ .bits = 0x200f0000, .element = 4 },
    .{ .bits = 0x1d0000, .element = 6 },     .{ .bits = 0x150000 },
};
const runtime: types.Runtime = .{ .width = 8, .types = &descriptors, .offsets = &.{&.{ 16, 0, 0, -1 }} };

fn data(classes: []const meta.Class, methods: []const meta.Method) meta.Metadata {
    return .{ .version = 39, .classes = classes, .fields = &fields, .methods = methods, .literals = &.{}, .images = &.{.{ .name = "Math.dll", .type_count = 1, .type_start = 0 }} };
}

const point: meta.Class = .{ .name = "Point", .namespace = "Math", .fields = &fields, .methods = &.{}, .byval_type = 0, .value_type = true };

test "IL2CPP 区分未装箱实例、静态零偏移、常量与线程槽，拒绝错位和缺失的表" {
    var classes = [_]meta.Class{point};
    var ctx: types.Context = .{ .runtime = runtime, .data = data(&classes, &.{}) };
    var buf: types.Buffer = undefined;
    try expect(ctx.runtime.matches(ctx.data));
    try expect(ctx.field(&buf, 0, 0).offset == 0);
    const cache = ctx.field(&buf, 0, 1);
    try expect(cache.offset == 0 and cache.storage == .static);
    try eq("Math.Point cache", cache.declaration);
    const max = ctx.field(&buf, 0, 2);
    try expect(max.storage == .constant and max.offset == null);
    const current = ctx.field(&buf, 0, 3);
    try expect(current.storage == .thread and current.offset == null);
    ctx.runtime.width = 4;
    try expect(ctx.field(&buf, 0, 0).offset == 8);
    classes[0].value_type = false;
    try expect(ctx.field(&buf, 0, 0).offset == 16);
    ctx.runtime.offsets = &.{&.{16}};
    try expect(ctx.field(&buf, 0, 0).offset == null);
    classes[0].byval_type = 6;
    try expect(!ctx.runtime.matches(ctx.data));
    classes[0].byval_type = null;
    try expect(!ctx.runtime.matches(ctx.data));
}

test "IL2CPP 共享实现保留各自签名和参数，未知泛型、循环元素和不完整参数不猜类型" {
    var ms = [_]meta.Method{
        .{ .name = "Load", .parameters = 1, .owner = 0, .token = (6 << 24) + 1, .address = 4096, .return_type = 0, .flags = 16, .args = &.{.{ .name = "src", .type_index = 5 }} },
        .{ .name = "Clone", .parameters = 0, .owner = 0, .token = (6 << 24) + 2, .address = 4096, .return_type = 7 },
    };
    var class = point;
    class.methods = &ms;
    const ctx: types.Context = .{ .runtime = runtime, .data = data(&.{class}, &ms) };
    var index = try Index.collect(a, ctx.data, 2, 1, ctx);
    defer index.deinit();
    const methods = index.at(4096);
    try expect(methods.len == 2);
    for (methods) |m| {
        if ((m.token & 0xffffff) == 1) try eq("static Math.Point Math.Point::Load(ref int[]* src)", m.signature) else try eq("type#7 Math.Point::Clone()", m.signature);
    }
    const json = try std.json.Stringify.valueAlloc(a, types.Export{ .classes = ctx.data.classes, .ctx = ctx }, .{});
    defer a.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, json, .{});
    defer parsed.deinit();
    const obj = parsed.value.array.items[0].object;
    try eq("static Math.Point Load(ref int[]* src)", obj.get("methods").?.array.items[0].object.get("signature").?.string);
    try expect(obj.get("fields").?.array.items[0].object.get("offset").?.integer == 0);
    var buf: types.Buffer = undefined;
    ms[0].parameters = 2;
    try eq("", ctx.signature(&buf, ms[0], "Load"));
    ms[1].return_type = 6;
    try expect(std.mem.find(u8, ctx.signature(&buf, ms[1], "Clone"), "type#6") != null);
    var saved = index.images[0];
    saved.details.?.slots = &.{ .{ .owner = 7 }, .{} };
    try std.testing.expectError(error.InvalidDatabase, Index.restore(a, &.{saved}, &.{.{ .name = "Math.dll", .methods = &.{ 4096, 4096 } }}, 2));
}
