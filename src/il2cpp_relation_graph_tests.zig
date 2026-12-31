const std = @import("std");
const meta = @import("il2cpp_metadata.zig");
const graph = @import("il2cpp_relation_graph.zig");

fn class(name: []const u8) meta.Class {
    return .{ .name = name, .namespace = "Game", .fields = &.{}, .methods = &.{} };
}

test "IL2CPP 关系图空输入保持为空" {
    const result = graph.prepare(&.{}, null);
    try std.testing.expectEqual(@as(usize, 0), result.node_count);
    try std.testing.expectEqual(@as(usize, 0), result.edge_count);
    try std.testing.expect(!result.truncated);
    try std.testing.expect(result.selected == null);
}

test "IL2CPP 关系图循环只产生有限节点和边" {
    var classes = [_]meta.Class{ class("A"), class("B"), class("C") };
    classes[0].parent = 2;
    classes[1].parent = 0;
    classes[2].parent = 1;

    const result = graph.prepare(&classes, 1);
    try std.testing.expectEqual(@as(usize, 3), result.node_count);
    try std.testing.expectEqual(@as(usize, 3), result.edge_count);
    try std.testing.expect(!result.truncated);
    try std.testing.expectEqual(@as(usize, 1), result.nodes[0].class_index);
    try std.testing.expectEqual(@as(usize, 0), result.nodes[1].class_index);
    try std.testing.expectEqual(@as(usize, 2), result.nodes[2].class_index);
    try std.testing.expectEqual(@as(?usize, 1), graph.selection(&result, 0));
    try std.testing.expectEqual(@as(?usize, 0), graph.selection(&result, 1));
}

test "IL2CPP 离线接口没有运行时方法时保持空列表" {
    try std.testing.expectEqual(@as(usize, 0), graph.slotCount(7, 0, 12));
    try std.testing.expectEqual(@as(usize, 12), graph.slotCount(null, 0, 12));
}

test "IL2CPP 关系图节点和边均有上限" {
    var classes: [graph.MaxNodes + 8]meta.Class = undefined;
    for (&classes, 0..) |*item, index| {
        item.* = class("Type");
        if (index > 0) item.parent = @intCast(index - 1);
    }

    const result = graph.prepare(&classes, null);
    try std.testing.expectEqual(graph.MaxNodes, result.node_count);
    try std.testing.expectEqual(graph.MaxNodes - 1, result.edge_count);
    try std.testing.expect(result.truncated);
}

test "IL2CPP 关系图保留接口边并稳定排序" {
    var classes = [_]meta.Class{ class("Actor"), class("IRun"), class("IStop"), class("Base") };
    classes[0].parent = 3;
    classes[0].interfaces = &.{ 2, 1, 2 };

    const result = graph.prepare(&classes, 0);
    try std.testing.expectEqual(@as(usize, 4), result.node_count);
    try std.testing.expectEqual(@as(usize, 3), result.edge_count);
    try std.testing.expectEqual(graph.EdgeKind.parent, result.edges[0].kind);
    try std.testing.expectEqual(graph.EdgeKind.interface, result.edges[1].kind);
    try std.testing.expectEqual(graph.EdgeKind.interface, result.edges[2].kind);
    try std.testing.expectEqual(@as(usize, 0), result.edges[0].from);
    try std.testing.expectEqual(@as(usize, 3), result.edges[0].to);
    try std.testing.expectEqual(@as(usize, 1), result.edges[1].to);
    try std.testing.expectEqual(@as(usize, 2), result.edges[2].to);
    try std.testing.expectEqual(@as(usize, 0), result.selected.?);
}
