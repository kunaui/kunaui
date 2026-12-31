const std = @import("std");
const metadata = @import("il2cpp_metadata.zig");
const a = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;

fn put32(bytes: []u8, at: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[at..][0..4], value, .little);
}

fn put16(bytes: []u8, at: usize, value: u16) void {
    std.mem.writeInt(u16, bytes[at..][0..2], value, .little);
}

const names = "Pair\x00Swap\x00first\x00second\x00";

fn section(bytes: []u8, slot: usize, start: u32, size: u32, count: ?u32) void {
    const at = 8 + slot * @as(usize, if (count == null) 8 else 12);
    put32(bytes, at, start);
    put32(bytes, at + 4, size);
    if (count) |n| put32(bytes, at + 8, n);
}

// 类型索引两字节，声明类索引一字节，参数表不依赖字段表。
fn compressed() [608]u8 {
    var bytes: [608]u8 = @splat(0);
    put32(&bytes, 0, 0xFAB11BAF);
    put32(&bytes, 4, 39);
    section(&bytes, 2, 380, names.len, 4);
    @memcpy(bytes[380..][0..names.len], names);
    section(&bytes, 5, 408, 3 * 29, 3);
    for (0..3) |i| {
        const row = 408 + i * 29;
        put32(&bytes, row, 5);
        put16(&bytes, row + 5, 0x8123);
        put32(&bytes, row + 7, 0x08000000);
        put32(&bytes, row + 11, if (i == 2) 0xffffffff else @intCast(i));
        put16(&bytes, row + 21, 0x0096);
        put16(&bytes, row + 27, @intFromBool(i < 2));
    }
    section(&bytes, 10, 496, 20, 2);
    put32(&bytes, 496, 10);
    put32(&bytes, 500, 0x08000001);
    put16(&bytes, 504, 0x7654);
    put32(&bytes, 506, 16);
    put32(&bytes, 510, 0x08000002);
    put16(&bytes, 514, 0x8567);
    section(&bytes, 19, 520, 76, 1);
    put16(&bytes, 528, 0x4321);
    put16(&bytes, 530, 0xffff);
    put16(&bytes, 572, 3);
    put32(&bytes, 588, 0x11);
    return bytes;
}

test "IL2CPP v39 压缩索引独立解码，重载按各自的起点借用参数，空方法允许哨兵" {
    const bytes = compressed();
    const data = try metadata.parse(a, &bytes);
    defer data.deinit(a);
    const class = data.classes[0];
    try expect(class.byval_type == 0x4321 and class.value_type);
    const first = class.methods[0];
    const second = class.methods[1];
    try expect(first.return_type == 0x8123 and first.flags == 0x0096);
    try expect(first.args.len == 1 and second.args.len == 1);
    try equal("first", first.args[0].name);
    try equal("second", second.args[0].name);
    try expect(first.args[0].type_index == 0x7654 and second.args[0].type_index == 0x8567);
    try expect(&second.args[0] == &data.parameter_defs[1]);
    try expect(class.methods[2].args.len == 0);
}

test "IL2CPP 参数表缺省时保留参数个数，未知类型不生成伪索引" {
    var bytes = compressed();
    section(&bytes, 10, 0, 0, 0);
    put16(&bytes, 413, 0xffff);
    put16(&bytes, 528, 0xffff);
    const data = try metadata.parse(a, &bytes);
    defer data.deinit(a);
    try expect(data.classes[0].byval_type == null and data.methods[0].return_type == null);
    try expect(data.methods[1].parameters == 1 and data.methods[1].args.len == 0);
}

test "IL2CPP 参数表存在时拒绝非法起点、越界计数和坏名称" {
    const original = compressed();
    for ([_][2]u32{ .{ 419, 0xffffffff }, .{ 448, 2 }, .{ 477, 3 }, .{ 506, names.len } }) |change| {
        var bytes = original;
        put32(&bytes, change[0], change[1]);
        try std.testing.expectError(error.InvalidMetadata, metadata.parse(a, &bytes));
    }
    var bytes = original;
    put16(&bytes, 408 + 29 + 27, 2);
    try std.testing.expectError(error.InvalidMetadata, metadata.parse(a, &bytes));
}

test "IL2CPP 旧版参数自定义属性、返回参数令牌和类型令牌按版本区分" {
    const Case = struct { version: u32, method: u32, class: u32, members: u32, parameter: u32 };
    for ([_]Case{
        .{ .version = 18, .method = 56, .class = 108, .members = 56, .parameter = 16 },
        .{ .version = 24, .method = 56, .class = 104, .members = 48, .parameter = 16 },
        .{ .version = 24, .method = 52, .class = 100, .members = 44, .parameter = 12 },
        .{ .version = 27, .method = 32, .class = 88, .members = 32, .parameter = 12 },
        .{ .version = 31, .method = 36, .class = 88, .members = 32, .parameter = 12 },
    }) |case| {
        var bytes: [560]u8 = @splat(0);
        put32(&bytes, 0, 0xFAB11BAF);
        put32(&bytes, 4, case.version);
        section(&bytes, 2, 320, names.len, null);
        @memcpy(bytes[320..][0..names.len], names);
        section(&bytes, 5, 352, case.method, null);
        put32(&bytes, 352, 5);
        put32(&bytes, 360, 0x12345);
        if (case.version == 31) put32(&bytes, 364, 0x08000000);
        put16(&bytes, 352 + case.method - 8, 0x0086);
        put16(&bytes, 352 + case.method - 2, 2);
        section(&bytes, 10, 408, 2 * case.parameter, null);
        put32(&bytes, 408, 10);
        put32(&bytes, 408 + case.parameter - 4, 0x24567);
        put32(&bytes, 408 + case.parameter, 16);
        put32(&bytes, 408 + 2 * case.parameter - 4, 0x34567);
        section(&bytes, 19, 440, case.class, null);
        put32(&bytes, if (case.parameter == 16) 452 else 448, 0x45678);
        put16(&bytes, 440 + case.members + 32, 1);
        put32(&bytes, 440 + case.members + 48, 0x13);

        const data = try metadata.parse(a, &bytes);
        defer data.deinit(a);
        const class = data.classes[0];
        try expect(class.byval_type == 0x45678 and class.value_type);
        const method = class.methods[0];
        try expect(method.return_type == 0x12345 and method.flags == 0x0086);
        try expect(method.args.len == 2 and method.args[0].type_index == 0x24567);
        try expect(method.args[1].type_index == 0x34567);
        try equal("second", method.args[1].name);
    }
}
