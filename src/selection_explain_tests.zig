const std = @import("std");
const explain = @import("selection_explain.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "空状态没有可预览内容" {
    const state: explain.State = .{};
    try expect(!state.available());
    try expectEqualStrings("", state.capturedText());
}

test "detach 释放捕获文本和地址映射" {
    var state: explain.State = .{
        .visible = true,
        .text = try std.testing.allocator.dupe(u8, "mov x0, x0"),
        .address = 0x1000,
        .lines = 1,
        .mappings = try std.testing.allocator.dupe(explain.Mapping, &.{.{ .line = 1, .address = 0x1000 }}),
        .status = "已捕获选区。",
        .error_text = "旧错误",
    };
    state.detach(std.testing.allocator);
    try expect(!state.available());
    try expectEqual(@as(usize, 0), state.lines);
    try expectEqual(@as(usize, 0), state.mappings.len);
    try expectEqualStrings("", state.status);
    try expectEqualStrings("", state.error_text);
}

test "close 同时隐藏并清空选区" {
    var state: explain.State = .{
        .visible = true,
        .text = try std.testing.allocator.dupe(u8, "return 0"),
    };
    state.close(std.testing.allocator);
    try expect(!state.visible);
    try expect(!state.available());
}
