const std = @import("std");
const meta = @import("il2cpp_metadata.zig");
const types = @import("il2cpp_types.zig");
const interfaces = @import("il2cpp_interfaces.zig");
const expect = std.testing.expect;

fn m(name: []const u8, owner: usize, slot: u16, args: u16) meta.Method {
    return .{ .name = name, .owner = owner, .parameters = args, .token = 1, .slot = slot, .return_type = 1 };
}

test "IL2CPP 接口映射区分已实现、缺失和冲突" {
    var api_methods = [_]meta.Method{ m("Run", 0, 4, 0), m("Stop", 0, 5, 0), m("Load", 0, 6, 1) };
    var impl_methods = [_]meta.Method{ m("Run", 1, 4, 0), m("Load", 1, 6, 1), m("Load", 1, 6, 1) };
    var classes = [_]meta.Class{
        .{ .name = "IRun", .namespace = "Game", .fields = &.{}, .methods = &api_methods },
        .{ .name = "Actor", .namespace = "Game", .fields = &.{}, .methods = &impl_methods, .interfaces = &.{2} },
    };
    const data: meta.Metadata = .{ .version = 39, .classes = &classes, .fields = &.{}, .methods = &.{}, .images = &.{}, .literals = &.{} };
    const runtime: types.Runtime = .{ .width = 8, .types = &.{ .{ .bits = 0x110000, .class_index = 0 }, .{ .bits = 0x110000, .class_index = 1 }, .{ .bits = 0x120000, .class_index = 0 } }, .offsets = &.{ &.{}, &.{} } };
    const ctx: types.Context = .{ .data = data, .runtime = runtime };
    try expect(interfaces.resolve(ctx, 1, 2, api_methods[0]).status == .matched);
    try expect(interfaces.resolve(ctx, 1, 2, api_methods[1]).status == .missing);
    try expect(interfaces.resolve(ctx, 1, 2, api_methods[2]).status == .conflict);
    try expect(interfaces.map(ctx, 1, 2).len == 3);
    try expect(interfaces.map(ctx, 1, 99).len == 0);
}
