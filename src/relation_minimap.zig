const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const v = @import("style.zig");
const W = @import("workspace.zig").Workspace;

pub const MaxNodes = 24;
pub const MaxEdges = 48;

pub const Node = struct {
    address: u64 = 0,
    x: f32 = 0.5,
    y: f32 = 0.5,
};

pub const Edge = struct {
    from: usize = 0,
    to: usize = 0,
};

/// 无分配的有界关系图，便于在窄面板中稳定重建。
pub const Graph = struct {
    nodes: [MaxNodes]Node = undefined,
    node_count: usize = 0,
    edges: [MaxEdges]Edge = undefined,
    edge_count: usize = 0,
    truncated: bool = false,
};

fn insertAddress(list: *[MaxNodes]u64, len: *usize, address: u64) bool {
    var pos: usize = 0;
    while (pos < len.* and list[pos] < address) : (pos += 1) {}
    if (pos < len.* and list[pos] == address) return true;
    const full = len.* == MaxNodes;
    if (pos == MaxNodes and full) return false;
    if (!full) {
        var i = len.*;
        while (i > pos) : (i -= 1) list[i] = list[i - 1];
        len.* += 1;
    } else {
        var i: usize = MaxNodes - 1;
        while (i > pos) : (i -= 1) list[i] = list[i - 1];
    }
    list[pos] = address;
    return !full;
}

fn indexOf(g: *const Graph, address: u64) ?usize {
    for (g.nodes[0..g.node_count], 0..) |node, i| {
        if (node.address == address) return i;
    }
    return null;
}

fn insertNode(g: *Graph, address: u64) bool {
    if (indexOf(g, address) != null) return true;
    if (g.node_count == MaxNodes) {
        g.truncated = true;
        return false;
    }
    g.nodes[g.node_count] = .{ .address = address };
    g.node_count += 1;
    return true;
}

fn edgeBefore(a: Edge, b: Edge) bool {
    return a.from < b.from or (a.from == b.from and a.to < b.to);
}

fn insertEdge(g: *Graph, edge: Edge) void {
    var pos: usize = 0;
    while (pos < g.edge_count and edgeBefore(g.edges[pos], edge)) : (pos += 1) {}
    if (pos < g.edge_count and g.edges[pos].from == edge.from and g.edges[pos].to == edge.to) return;
    const full = g.edge_count == MaxEdges;
    if (full) g.truncated = true;
    if (pos == MaxEdges) return;
    if (!full) {
        var i = g.edge_count;
        while (i > pos) : (i -= 1) g.edges[i] = g.edges[i - 1];
        g.edge_count += 1;
    } else {
        var i: usize = MaxEdges - 1;
        while (i > pos) : (i -= 1) g.edges[i] = g.edges[i - 1];
    }
    g.edges[pos] = edge;
}

fn placeColumn(g: *Graph, indices: []const usize, x: f32) void {
    if (indices.len == 0) return;
    for (indices, 0..) |index, i| {
        const fraction = if (indices.len == 1) 0.5 else @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(indices.len - 1));
        g.nodes[index].x = x;
        g.nodes[index].y = 0.16 + fraction * 0.68;
    }
}

fn layout(g: *Graph, center: u64) void {
    for (g.nodes[0..g.node_count]) |*node| {
        node.x = 0.5;
        node.y = 0.5;
    }
    var incoming: [MaxNodes]usize = undefined;
    var outgoing: [MaxNodes]usize = undefined;
    var middle: [MaxNodes]usize = undefined;
    var incoming_len: usize = 0;
    var outgoing_len: usize = 0;
    var middle_len: usize = 0;
    for (g.nodes[0..g.node_count], 0..) |node, i| {
        if (node.address == center) continue;
        var in_center = false;
        var out_center = false;
        for (g.edges[0..g.edge_count]) |edge| {
            if (edge.from == i and g.nodes[edge.to].address == center) in_center = true;
            if (edge.to == i and g.nodes[edge.from].address == center) out_center = true;
        }
        if (in_center and !out_center) {
            incoming[incoming_len] = i;
            incoming_len += 1;
        } else if (out_center and !in_center) {
            outgoing[outgoing_len] = i;
            outgoing_len += 1;
        } else {
            middle[middle_len] = i;
            middle_len += 1;
        }
    }
    placeColumn(g, incoming[0..incoming_len], 0.18);
    placeColumn(g, outgoing[0..outgoing_len], 0.82);
    if (middle_len != 0) {
        for (middle[0..middle_len], 0..) |index, i| {
            const fraction = if (middle_len == 1) 0.5 else @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(middle_len - 1));
            g.nodes[index].x = 0.5;
            g.nodes[index].y = 0.18 + fraction * 0.64;
        }
    }
    if (indexOf(g, center)) |i| g.nodes[i] = .{ .address = center, .x = 0.5, .y = 0.5 };
}

/// 先保留中心的直接关系，再按地址填充其余节点。
pub fn prepare(calls: []const kuna.Call, center: u64) Graph {
    var graph: Graph = .{};
    var direct: [MaxNodes]u64 = undefined;
    var direct_len: usize = 0;
    var all: [MaxNodes]u64 = undefined;
    var all_len: usize = 0;
    var capped = !insertAddress(&all, &all_len, center);
    for (calls) |call| {
        capped = !insertAddress(&all, &all_len, call.from) or capped;
        capped = !insertAddress(&all, &all_len, call.to) or capped;
        if (call.from == center and call.to != center) capped = !insertAddress(&direct, &direct_len, call.to) or capped;
        if (call.to == center and call.from != center) capped = !insertAddress(&direct, &direct_len, call.from) or capped;
    }
    _ = insertNode(&graph, center);
    for (direct[0..direct_len]) |address| {
        if (graph.node_count == MaxNodes) break;
        _ = insertNode(&graph, address);
    }
    for (all[0..all_len]) |address| {
        if (graph.node_count == MaxNodes) break;
        _ = insertNode(&graph, address);
    }
    graph.truncated = capped;
    // 先绘制中心边，再绘制其余边。
    for (calls) |call| {
        const from = indexOf(&graph, call.from) orelse continue;
        const to = indexOf(&graph, call.to) orelse continue;
        insertEdge(&graph, .{ .from = from, .to = to });
    }
    layout(&graph, center);
    return graph;
}

fn point(node: Node, width: f32, height: f32) ui.Point {
    return .{ .x = node.x * width, .y = node.y * height };
}

fn arrow(cv: *ui.Canvas, tip: ui.Point, from: ui.Point, color: ui.Color) void {
    const dx = tip.x - from.x;
    const dy = tip.y - from.y;
    const length = @sqrt(dx * dx + dy * dy);
    if (length <= 0.01) return;
    const ux = dx / length;
    const uy = dy / length;
    const base = ui.Point{ .x = tip.x - ux * 7, .y = tip.y - uy * 7 };
    cv.triangle(tip, .{ .x = base.x - uy * 3.5, .y = base.y + ux * 3.5 }, .{ .x = base.x + uy * 3.5, .y = base.y - ux * 3.5 }, color, 7);
}

fn edgeColor(g: *const Graph, edge: Edge, center: u64) ui.Color {
    const from = g.nodes[edge.from].address;
    const to = g.nodes[edge.to].address;
    if (from == center) return v.purple;
    if (to == center) return v.blue;
    return v.faint;
}

fn drawEdge(cv: *ui.Canvas, g: *const Graph, edge: Edge, center: u64, width: f32, height: f32, node_w: f32, node_h: f32) void {
    const color = edgeColor(g, edge, center).alpha(0.78);
    const a = point(g.nodes[edge.from], width, height);
    const b = point(g.nodes[edge.to], width, height);
    if (edge.from == edge.to) {
        const loop_x = @min(width - 5, a.x + node_w / 2 + 18);
        const tip = ui.Point{ .x = a.x + node_w / 2, .y = a.y - 5 };
        cv.polyline(&.{ .{ .x = a.x + node_w / 2, .y = a.y - node_h / 4 }, .{ .x = loop_x, .y = a.y - node_h / 4 }, .{ .x = loop_x, .y = a.y - node_h / 2 - 12 }, tip }, .{ .width = 1.4, .color = color });
        arrow(cv, tip, .{ .x = loop_x, .y = a.y - node_h / 2 - 12 }, color);
        return;
    }
    const dx = b.x - a.x;
    const dy = b.y - a.y;
    const ax = if (@abs(dx) > 0.01) node_w / 2 / @abs(dx) else 1000;
    const ay = if (@abs(dy) > 0.01) node_h / 2 / @abs(dy) else 1000;
    const start_scale = @min(ax, ay);
    const start: ui.Point = .{ .x = a.x + dx * start_scale, .y = a.y + dy * start_scale };
    const end_scale = @min(ax, ay);
    const tip: ui.Point = .{ .x = b.x - dx * end_scale, .y = b.y - dy * end_scale };
    cv.line(start, tip, .{ .width = 1.4, .color = color });
    arrow(cv, tip, start, color);
}

/// 绘制关系小图，点击节点只返回地址。
pub fn view(w: *const W, c: *ui.Context, calls: []const kuna.Call, center: u64) ?u64 {
    ui.key(c, "relation-minimap");
    const root = ui.div(c).column().wFull().h(184).rounded(9).bg(v.bg).border(v.border).clip();
    defer root.end();
    const graph = prepare(calls, center);
    if (calls.len == 0 or graph.node_count == 0) {
        const empty = ui.div(c).wFull().grow().center();
        defer empty.end();
        v.text(c, "暂无调用关系", 13, v.faint);
        return null;
    }
    const body = ui.div(c).wFull().grow().clip().control();
    defer body.end();
    const hit = body.interaction();
    const rect = hit.rect orelse return null;
    if (rect.w <= 0 or rect.h <= 0) return null;
    const cv = ui.canvas(c, .{ .width = .fill, .height = .fill });
    const node_w = @max(24, @min(140, rect.w * 0.30));
    const node_h = @min(38, @max(24, rect.h * 0.19));
    for (graph.edges[0..graph.edge_count]) |edge| drawEdge(cv, &graph, edge, center, rect.w, rect.h, node_w, node_h);
    var result: ?u64 = null;
    for (graph.nodes[0..graph.node_count], 0..) |node, i| {
        const color = if (node.address == center) v.mint else blk: {
            var incoming = false;
            var outgoing = false;
            for (graph.edges[0..graph.edge_count]) |edge| {
                if (edge.from == i and graph.nodes[edge.to].address == center) incoming = true;
                if (edge.to == i and graph.nodes[edge.from].address == center) outgoing = true;
            }
            break :blk if (incoming) v.blue else if (outgoing) v.purple else v.faint;
        };
        const p = point(node, rect.w, rect.h);
        const x = std.math.clamp(p.x - node_w / 2, 3, @max(3, rect.w - node_w - 3));
        const y = std.math.clamp(p.y - node_h / 2, 3, @max(3, rect.h - node_h - 3));
        ui.keyInt(c, i);
        const title = @import("calls.zig").name(w, c, node.address);
        const box = ui.div(c).absolute().offset(x, y).size(node_w, node_h).center().px(4).rounded(6).bg(if (node.address == center) v.selected else v.panel).border(color).hover(v.hover).clip().control().tooltip(c.print("{s} · 0x{x}", .{ title, node.address }), .{});
        defer box.end();
        ui.text(c, title, .{ .size = if (rect.w < 320) 10.5 else 11.5, .mono = true, .color = if (node.address == center) v.mint else v.ink, .truncate = .ellipsis });
        if (box.clicked()) result = node.address;
    }
    if (graph.truncated) {
        const note = ui.div(c).absolute().offset(7, rect.h - 20).size(@min(150, rect.w - 14), 17).itemsCenter();
        defer note.end();
        v.text(c, "关系过多，已截取部分", 10, v.faint);
    }
    return result;
}
