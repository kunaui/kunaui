const std = @import("std");
const Log = @import("output.zig").Log;

const expect = std.testing.expect;
const kuna = @import("kuna.zig");

test "输出历史可恢复错误状态和数量" {
    var log: Log = .{};
    defer log.deinit(std.testing.allocator);
    const rows = [_]@import("output.zig").SavedRow{
        .{ .text = "旧日志", .failed = false, .number = 4 },
        .{ .text = "失败日志", .failed = true, .number = 5, .target = .{ .kind = .assembly, .address = 0x1008 } },
    };
    try log.restore(std.testing.allocator, &rows);
    try expect(log.total == 5);
    try expect(log.failures == 1);
    try expect(log.rows.items.len == 2);
}

test "输出历史限制恢复数量" {
    var log: Log = .{};
    defer log.deinit(std.testing.allocator);
    var rows: [257]@import("output.zig").SavedRow = undefined;
    for (&rows) |*row| row.* = .{ .text = "日志", .failed = false, .number = 1 };
    try std.testing.expectError(error.InvalidOutputHistory, log.restore(std.testing.allocator, &rows));
}

test "清空筛选结果保留隐藏日志" {
    var log: Log = .{};
    defer log.deinit(std.testing.allocator);
    const rows = [_]@import("output.zig").SavedRow{
        .{ .text = "保留的日志", .failed = false, .number = 1 },
        .{ .text = "删除的日志", .failed = false, .number = 2 },
    };
    try log.restore(std.testing.allocator, &rows);
    log.query.set("删除");
    log.clearVisible(std.testing.allocator);
    try expect(log.rows.items.len == 1);
    try expect(std.mem.eql(u8, log.rows.items[0].text, "保留的日志"));
}

test "清空全部输出重置计数" {
    var log: Log = .{};
    defer log.deinit(std.testing.allocator);
    const rows = [_]@import("output.zig").SavedRow{.{ .text = "日志", .failed = true, .number = 7 }};
    try log.restore(std.testing.allocator, &rows);
    log.clearAll(std.testing.allocator);
    try expect(log.rows.items.len == 0);
    try expect(log.total == 0 and log.failures == 0);
}

test "输出跟随最新默认开启" {
    const log: Log = .{};
    try expect(log.follow_latest);
}

test "输出目标保留分析视图和地址" {
    const target: @import("output.zig").Target = .{ .kind = .assembly, .address = 0x1008 };
    try expect(target.kind == kuna.Kind.assembly);
    try expect(target.address == 0x1008);
}

test "输出筛选忽略大小写并允许空查询" {
    try expect(Log.matchesText("打开数据库 · sample.kdb", "SAMPLE"));
    try expect(Log.matchesText("交叉引用 · 0x113d", "0X113D"));
    try expect(Log.matchesText("正在分析", "  "));
    try expect(!Log.matchesText("已保存数据库", "失败"));
}

test "导出日志只包含当前可见筛选结果" {
    var log: Log = .{};
    defer log.deinit(std.testing.allocator);
    const rows = [_]@import("output.zig").SavedRow{
        .{ .text = "完成函数索引", .failed = false, .number = 1 },
        .{ .text = "失败反汇编", .failed = true, .number = 2 },
        .{ .text = "完成字符串", .failed = false, .number = 3 },
    };
    try log.restore(std.testing.allocator, &rows);
    log.query.set("反汇编");
    log.errors_only = true;
    const exported = try log.exportText(std.testing.allocator);
    defer std.testing.allocator.free(exported);
    try expect(std.mem.eql(u8, exported, "2\t错误\t失败反汇编\n"));
    try expect(log.rows.items.len == 3 and log.total == 3);
}

test "输出键盘选择保持在可见范围" {
    try expect(Log.pageIndex(null, 20, 8, true) == 0);
    try expect(Log.pageIndex(0, 20, 8, true) == 8);
    try expect(Log.pageIndex(17, 20, 8, true) == 19);
    try expect(Log.pageIndex(3, 20, 8, false) == 0);
    try expect(Log.pageIndex(null, 0, 8, false) == null);
    try expect(Log.edgeIndex(3, true) == 0);
    try expect(Log.edgeIndex(3, false) == 2);
    try expect(Log.edgeIndex(0, true) == null);
    try expect(Log.nextIndex(null, 3, true) == 0);
    try expect(Log.nextIndex(0, 3, true) == 1);
    try expect(Log.nextIndex(2, 3, true) == 2);
    try expect(Log.nextIndex(0, 3, false) == 0);
    try expect(Log.nextIndex(2, 3, false) == 1);
    try expect(Log.nextIndex(null, 0, true) == null);
}
