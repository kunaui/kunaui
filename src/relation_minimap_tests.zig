const std = @import("std");
const kuna = @import("kuna.zig");
const minimap = @import("relation_minimap.zig");

const expect = std.testing.expect;

// 重复调用只保留一条有向边。
test "关系小图去重并稳定排序边" {
    const graph = minimap.prepare(&.{
        .{ .from = 0x30, .to = 0x10, .site = 1 },
        .{ .from = 0x30, .to = 0x10, .site = 2 },
        .{ .from = 0x10, .to = 0x30, .site = 3 },
        .{ .from = 0x30, .to = 0x20, .site = 4 },
    }, 0x30);
    try expect(graph.node_count == 3);
    try expect(graph.edge_count == 3);
    try expect(graph.edges[0].from != graph.edges[1].from or graph.edges[0].to != graph.edges[1].to);
    try expect(graph.edges[0].from <= graph.edges[1].from);
}

// 节点和边上限固定，输入顺序不会改变结果。
test "关系小图对大图有确定上限" {
    var calls: [96]kuna.Call = undefined;
    for (&calls, 0..) |*call, i| {
        call.* = .{ .from = 0x1000 + i, .to = 0x2000 + i, .site = i };
    }
    calls[0] = .{ .from = 0x1000, .to = 0x1001, .site = 1 };
    const a = minimap.prepare(&calls, 0x1000);
    var reversed = calls;
    std.mem.reverse(kuna.Call, &reversed);
    const b = minimap.prepare(&reversed, 0x1000);
    try expect(a.node_count <= minimap.MaxNodes);
    try expect(a.edge_count <= minimap.MaxEdges);
    try expect(a.truncated);
    try expect(a.node_count == b.node_count and a.edge_count == b.edge_count);
    for (a.nodes[0..a.node_count], b.nodes[0..b.node_count]) |left, right| try expect(left.address == right.address and left.x == right.x and left.y == right.y);
}

// 中心节点固定，调用者和被调用者分居两侧。
test "关系小图布局中心和方向稳定" {
    const graph = minimap.prepare(&.{
        .{ .from = 0x10, .to = 0x20, .site = 1 },
        .{ .from = 0x20, .to = 0x30, .site = 2 },
    }, 0x20);
    var center: ?minimap.Node = null;
    var caller: ?minimap.Node = null;
    var callee: ?minimap.Node = null;
    for (graph.nodes[0..graph.node_count]) |node| {
        if (node.address == 0x20) center = node;
        if (node.address == 0x10) caller = node;
        if (node.address == 0x30) callee = node;
    }
    try expect(center != null and center.?.x == 0.5 and center.?.y == 0.5);
    try expect(caller != null and caller.?.x < 0.5);
    try expect(callee != null and callee.?.x > 0.5);
}
