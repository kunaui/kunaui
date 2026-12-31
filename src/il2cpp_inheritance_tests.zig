const std = @import("std");
const meta = @import("il2cpp_metadata.zig");
const inheritance = @import("il2cpp_inheritance.zig");
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;

const classes = [_]meta.Class{
    .{ .name = "Object", .namespace = "System", .fields = &.{}, .methods = &.{} },
    .{ .name = "Base", .namespace = "Game", .fields = &.{}, .methods = &.{}, .parent = 0 },
    .{ .name = "Player", .namespace = "Game", .fields = &.{}, .methods = &.{}, .parent = 1 },
};

test "IL2CPP 继承链从根类到当前类且点击坏索引不会越界" {
    var out: [inheritance.max_depth]usize = undefined;
    try expect(inheritance.chain(&classes, 2, &out) == 3);
    try expect(std.mem.eql(usize, out[0..3], &.{ 2, 1, 0 }));
    var text: [128]u8 = undefined;
    try equal("System.Object Game.Base Game.Player", inheritance.relation(&classes, 2, &text));
    try expect(inheritance.chain(&classes, classes.len, &out) == 0);
}

test "IL2CPP 继承循环在固定深度内停止" {
    var loop = classes;
    loop[0].parent = 2;
    var out: [inheritance.max_depth]usize = undefined;
    try expect(inheritance.chain(&loop, 2, &out) == 3);
    try expect(inheritance.relation(&loop, 2, &.{}).len == 0);
}

test "IL2CPP 方法保留虚槽和静态标记字段" {
    const method: meta.Method = .{ .name = "Tick", .owner = 0, .parameters = 0, .token = 1, .flags = 0x10, .slot = 7 };
    try expect(method.slot == 7 and method.flags & 0x10 != 0);
}
