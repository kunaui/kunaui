const std = @import("std");
const meta = @import("il2cpp_metadata.zig");
const types = @import("il2cpp_types.zig");
const overrides = @import("il2cpp_overrides.zig");
const expect = std.testing.expect;

fn method(name: []const u8, owner: usize, slot: u16, args: u16, address: ?u64) meta.Method {
    return .{ .name = name, .owner = owner, .parameters = args, .token = @intCast(slot + 1), .slot = slot, .address = address, .return_type = 1 };
}

test "IL2CPP 同槽位且签名一致才识别父类重写" {
    var base_methods = [_]meta.Method{method("Tick", 0, 2, 1, 0x1000)};
    var child_methods = [_]meta.Method{method("Tick", 1, 2, 1, 0x2000)};
    const other_methods = [_]meta.Method{method("Tick", 1, 2, 2, 0x3000)};
    var classes = [_]meta.Class{
        .{ .name = "Base", .namespace = "Game", .fields = &.{}, .methods = &base_methods },
        .{ .name = "Child", .namespace = "Game", .fields = &.{}, .methods = &child_methods, .parent = 0 },
    };
    const data: meta.Metadata = .{ .version = 39, .classes = &classes, .fields = &.{}, .methods = &.{}, .images = &.{}, .literals = &.{} };
    const runtime: types.Runtime = .{ .width = 8, .types = &.{ .{ .bits = 0x110000, .class_index = 0 }, .{ .bits = 0x110000, .class_index = 1 } }, .offsets = &.{ &.{}, &.{} } };
    const ctx: types.Context = .{ .data = data, .runtime = runtime };
    try expect(overrides.find(ctx, 1, child_methods[0]).?.owner == 0);
    try expect(overrides.find(ctx, 1, other_methods[0]) == null);
}

test "IL2CPP 接口实现需要已解析的类型描述和相同虚槽" {
    var impl_methods = [_]meta.Method{method("Run", 1, 4, 0, 0x4000)};
    var api_methods = [_]meta.Method{method("Run", 0, 4, 0, null)};
    var classes = [_]meta.Class{
        .{ .name = "IRun", .namespace = "Game", .fields = &.{}, .methods = &api_methods },
        .{ .name = "Actor", .namespace = "Game", .fields = &.{}, .methods = &impl_methods, .interfaces = &.{2} },
    };
    const data: meta.Metadata = .{ .version = 39, .classes = &classes, .fields = &.{}, .methods = &.{}, .images = &.{}, .literals = &.{}, .interface_defs = &.{2} };
    const runtime: types.Runtime = .{ .width = 8, .types = &.{ .{ .bits = 0x110000, .class_index = 0 }, .{ .bits = 0x110000, .class_index = 1 }, .{ .bits = 0x120000, .class_index = 0 } }, .offsets = &.{ &.{}, &.{} } };
    const ctx: types.Context = .{ .data = data, .runtime = runtime };
    try expect(overrides.find(ctx, 1, impl_methods[0]).?.interface);
}

test "IL2CPP 父类和接口循环不会产生伪造 override" {
    var methods = [_]meta.Method{method("Run", 0, 4, 0, 0x4000)};
    var classes = [_]meta.Class{
        .{ .name = "A", .namespace = "Game", .fields = &.{}, .methods = &methods, .parent = 1 },
        .{ .name = "B", .namespace = "Game", .fields = &.{}, .methods = &.{}, .parent = 0 },
    };
    const data: meta.Metadata = .{ .version = 39, .classes = &classes, .fields = &.{}, .methods = &.{}, .images = &.{}, .literals = &.{}, .interface_defs = &.{2} };
    const runtime: types.Runtime = .{ .width = 8, .types = &.{ .{ .bits = 0x110000, .class_index = 0 }, .{ .bits = 0x110000, .class_index = 1 }, .{ .bits = 0x120000, .class_index = 0 } }, .offsets = &.{ &.{}, &.{} } };
    const ctx: types.Context = .{ .data = data, .runtime = runtime };
    try expect(overrides.find(ctx, 0, methods[0]) == null);
}
