const std = @import("std");
const meta = @import("il2cpp_metadata.zig");
const types = @import("il2cpp_types.zig");
const A = std.mem.Allocator;

pub const MaxNodes = 64;
pub const MaxEdges = 128;
pub const EdgeKind = enum { parent, interface };
pub const Edge = struct {
    owner: ?u32 = null,
    type_index: ?u32 = null,
    interface: bool = false,
    from: usize = 0,
    to: usize = 0,
    kind: EdgeKind = .parent,
};

pub const Node = struct {
    class_index: usize = 0,
    x: f32 = 0.5,
    y: f32 = 0.5,
    selected: bool = false,
};

pub const Graph = struct {
    nodes: [MaxNodes]Node = undefined,
    node_count: usize = 0,
    edges: [MaxEdges]Edge = undefined,
    edge_count: usize = 0,
    selected: ?usize = null,
    truncated: bool = false,
};

const Span = struct { start: usize = 0, len: usize = 0 };

// 两个方向各存一份紧凑邻接表，翻页和切换焦点无需扫描整个工程。
pub const Index = struct {
    arena: ?std.heap.ArenaAllocator = null,
    generation: ?usize = null,
    edges: []Edge = &.{},
    spans: []Span = &.{},
    above: usize = 0,
    below: usize = 0,
    center: ?usize = null,
    api: ?u32 = null,
    slots: bool = false,

    pub fn deinit(self: *Index) void {
        if (self.arena) |*a| a.deinit();
        self.* = .{};
    }

    pub fn select(self: *Index, i: usize) void {
        if (self.center == i) return;
        self.above = 0;
        self.below = 0;
        self.center = i;
        self.api = null;
        self.slots = false;
    }

    pub fn neighbors(self: *const Index, i: usize, reverse: bool) []const Edge {
        if (i >= self.spans.len / 2) return &.{};
        const span = self.spans[i * 2 + @as(usize, @intFromBool(reverse))];
        return self.edges[span.start..][0..span.len];
    }

    pub fn prepare(self: *Index, gpa: A, data: meta.Metadata, ctx: ?types.Context, generation: usize) !void {
        if (self.generation == generation) return;
        self.deinit();
        self.arena = .init(gpa);
        errdefer self.deinit();
        const a = self.arena.?.allocator();
        var owners: std.AutoHashMapUnmanaged(u32, ?u32) = .empty;
        defer owners.deinit(gpa);
        if (ctx == null) {
            try owners.ensureTotalCapacity(gpa, @intCast(data.classes.len));
            for (data.classes, 0..) |class, i| {
                const entry = owners.getOrPutAssumeCapacity(class.byval_type orelse continue);
                entry.value_ptr.* = if (entry.found_existing) null else @intCast(i);
            }
        }
        var n: usize = 0;
        for (data.classes) |class| {
            n += class.interfaces.len + @as(usize, @intFromBool(class.parent != null or class.parent_type != null));
            if (n > 2_000_000) return error.TooManyRelations;
        }
        self.spans = try a.alloc(Span, data.classes.len * 2);
        @memset(self.spans, .{});
        self.edges = try a.alloc(Edge, n * 2);
        var count: usize = 0;
        for (data.classes, 0..) |class, i| {
            const span = &self.spans[i * 2];
            span.start = count;
            if (class.parent != null or class.parent_type != null) {
                const parent: ?usize = if (ctx) |typed| typed.parentIndex(i) else if (class.parent) |id| @intCast(id) else null;
                if (parent != i and (parent == null or parent.? < data.classes.len)) {
                    self.edges[count] = .{ .owner = if (parent) |id| @intCast(id) else null, .type_index = class.parent_type, .interface = false };
                    count += 1;
                }
            }
            for (class.interfaces) |id| {
                const target: ?usize = if (ctx) |typed| typed.classIndex(id) else if (owners.get(id)) |maybe| if (maybe) |idx| @intCast(idx) else null else null;
                self.edges[count] = .{ .owner = if (target) |idx| @intCast(idx) else null, .type_index = id, .interface = true };
                count += 1;
            }
            span.len = count - span.start;
        }
        for (self.edges[0..count]) |edge| self.spans[2 * @as(usize, edge.owner orelse continue) + 1].len += 1;
        for (0..data.classes.len) |i| {
            const span = &self.spans[i * 2 + 1];
            span.start = count;
            count += span.len;
            span.len = 0;
        }
        for (0..data.classes.len) |i| {
            for (self.neighbors(i, false)) |edge| {
                const span = &self.spans[2 * @as(usize, edge.owner orelse continue) + 1];
                self.edges[span.start + span.len] = .{ .owner = @intCast(i), .type_index = edge.type_index, .interface = edge.interface };
                span.len += 1;
            }
        }
        self.generation = generation;
    }
};
pub fn selection(graph: *const Graph, class_index: usize) ?usize {
    for (graph.nodes[0..graph.node_count], 0..) |node, index| if (node.class_index == class_index) return index;
    return null;
}
pub fn slotCount(interface_id: ?u32, interface_methods: usize, class_slots: usize) usize {
    return if (interface_id != null) interface_methods else class_slots;
}

pub fn prepare(classes: []const meta.Class, selected_class: ?usize) Graph {
    var result: Graph = .{};
    const chosen: ?usize = if (selected_class) |i| if (i < classes.len) i else null else null;
    if (chosen) |i| {
        result.nodes[0] = .{ .class_index = i, .selected = true };
        result.node_count = 1;
        result.selected = 0;
    }
    for (classes, 0..) |_, i| {
        if (chosen != null and chosen.? == i) continue;
        if (result.node_count == MaxNodes) {
            result.truncated = true;
            break;
        }
        result.nodes[result.node_count] = .{ .class_index = i };
        result.node_count += 1;
    }
    for (classes, 0..) |class, i| {
        const from = for (result.nodes[0..result.node_count], 0..) |node, j| if (node.class_index == i) break j else continue else continue;
        if (class.parent) |parent| {
            const to = for (result.nodes[0..result.node_count], 0..) |node, j| if (node.class_index == parent) break j else continue else null;
            if (to) |j| {
                if (result.edge_count < MaxEdges) {
                    result.edges[result.edge_count] = .{ .from = from, .to = j, .kind = .parent };
                    result.edge_count += 1;
                } else result.truncated = true;
            }
        }
        for (class.interfaces) |interface| {
            const to = for (result.nodes[0..result.node_count], 0..) |node, j| if (node.class_index == interface) break j else continue else null;
            if (to) |j| {
                var duplicate = false;
                for (result.edges[0..result.edge_count]) |edge| {
                    if (edge.from == from and edge.to == j and edge.kind == .interface) duplicate = true;
                }
                if (!duplicate and result.edge_count < MaxEdges) {
                    result.edges[result.edge_count] = .{ .from = from, .to = j, .kind = .interface };
                    result.edge_count += 1;
                } else if (!duplicate) result.truncated = true;
            }
        }
    }
    for (0..result.edge_count) |i| {
        for (i + 1..result.edge_count) |j| {
            const a = result.edges[i];
            const b = result.edges[j];
            if (a.from > b.from or (a.from == b.from and (a.kind == .interface and b.kind == .parent or (a.kind == b.kind and a.to > b.to)))) {
                result.edges[i] = b;
                result.edges[j] = a;
            }
        }
    }
    return result;
}
