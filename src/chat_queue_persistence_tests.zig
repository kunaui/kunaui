const std = @import("std");
const queue = @import("chat_queue.zig");
const t = std.testing;

test "分析队列快照往返并保持暂停" {
    var q: queue.Queue = .{};
    q.endpoint = try t.allocator.dupe(u8, "https://example.test/v1");
    q.model = try t.allocator.dupe(u8, "model");
    q.serial = 9;
    q.items[0] = .{ .id = 9, .prompt = try t.allocator.dupe(u8, "inspect"), .scope = .{ .entries = [_]u64{ 0x1000, 0x2000, 0, 0, 0, 0, 0, 0 }, .len = 2, .sites = [_]u64{ 0x1010, 0, 0, 0, 0, 0, 0 } } };
    q.len = 1;
    q.running = true;
    const saved = try q.snapshot(t.allocator);
    var restored: queue.Queue = .{};
    try restored.restore(t.allocator, &saved);
    try t.expect(!restored.running and restored.active == null);
    try t.expectEqualStrings("inspect", restored.items[0].prompt);
    try t.expectEqualSlices(u64, &.{ 0x1000, 0x2000 }, restored.items[0].scope.addresses());
    try t.expectEqual(@as(u64, 0x1010), restored.items[0].scope.sites.?[0]);
    restored.clear(t.allocator);
    q.clear(t.allocator);
    t.allocator.free(saved.tasks[0].prompt);
    t.allocator.free(saved.tasks[0].addresses);
    t.allocator.free(saved.tasks[0].call_sites);
    t.allocator.free(saved.tasks);
    t.allocator.free(saved.endpoint);
    t.allocator.free(saved.model);
}

test "分析队列拒绝损坏快照" {
    const bad = queue.SavedQueue{ .serial = 1, .tasks = &.{.{ .id = 1, .prompt = "bad", .addresses = &.{ 1, 2 }, .call_sites = &.{ 3, 4 } }} };
    try t.expectError(error.InvalidDatabase, bad.validate());
}
