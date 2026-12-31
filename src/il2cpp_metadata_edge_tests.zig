const std = @import("std");
const metadata = @import("il2cpp_metadata.zig");

fn put32(bytes: []u8, at: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[at..][0..4], value, .little);
}

const a = std.testing.allocator;

fn emptyV39() [380]u8 {
    var bytes: [380]u8 = @splat(0);
    put32(&bytes, 0, 0xFAB11BAF);
    put32(&bytes, 4, 39);
    return bytes;
}

fn duplicateInterfaceV39() [808]u8 {
    var bytes: [808]u8 = @splat(0);
    put32(&bytes, 0, 0xFAB11BAF);
    put32(&bytes, 4, 39);
    put32(&bytes, 8 + 2 * 12, 652);
    put32(&bytes, 8 + 2 * 12 + 4, 15);
    put32(&bytes, 8 + 19 * 12, 500);
    put32(&bytes, 8 + 19 * 12 + 4, 152);
    put32(&bytes, 8 + 19 * 12 + 8, 2);
    put32(&bytes, 8 + 16 * 12, 804);
    put32(&bytes, 8 + 16 * 12 + 4, 4);
    put32(&bytes, 8 + 16 * 12 + 8, 2);
    std.mem.copyForwards(u8, bytes[652..], "Type\x00Namespace\x00");
    for (0..2) |i| {
        const row = 500 + i * 76;
        put32(&bytes, row, 0);
        put32(&bytes, row + 4, 5);
        put32(&bytes, row + 40, 0);
        std.mem.writeInt(u16, bytes[row + 64 ..][0..2], 1, .little);
    }
    return bytes;
}

test "IL2CPP 空或裁剪后的 v39 表可安全解析为空数据" {
    var bytes = emptyV39();
    const parsed = try metadata.parse(a, &bytes);
    defer parsed.deinit(a);
    try std.testing.expectEqual(@as(u32, 39), parsed.version);
    try std.testing.expectEqual(@as(usize, 0), parsed.classes.len);
    try std.testing.expectEqual(@as(usize, 0), parsed.fields.len);
    try std.testing.expectEqual(@as(usize, 0), parsed.methods.len);
    try std.testing.expectEqual(@as(usize, 0), parsed.images.len);
    try std.testing.expectEqual(@as(usize, 0), parsed.literals.len);
}

test "IL2CPP 拒绝未被类型范围覆盖的接口索引" {
    var bytes: [382]u8 = @splat(0);
    put32(&bytes, 0, 0xFAB11BAF);
    put32(&bytes, 4, 39);
    put32(&bytes, 8 + 16 * 12, 380);
    put32(&bytes, 8 + 16 * 12 + 4, 2);
    put32(&bytes, 8 + 16 * 12 + 8, 1);
    try std.testing.expectError(error.InvalidMetadata, metadata.parse(a, &bytes));
}

test "IL2CPP 拒绝非 UTF-8 字面量" {
    var bytes: [389]u8 = @splat(0);
    put32(&bytes, 0, 0xFAB11BAF);
    put32(&bytes, 4, 39);
    put32(&bytes, 8, 380);
    put32(&bytes, 12, 8);
    put32(&bytes, 16, 2);
    put32(&bytes, 20, 388);
    put32(&bytes, 24, 1);
    put32(&bytes, 28, 1);
    put32(&bytes, 380, 0);
    put32(&bytes, 384, 1);
    bytes[388] = 0xff;
    try std.testing.expectError(error.InvalidMetadata, metadata.parse(a, &bytes));
}

test "IL2CPP 拒绝重复的接口范围" {
    const bytes = duplicateInterfaceV39();
    try std.testing.expectError(error.InvalidMetadata, metadata.parse(a, &bytes));
}
