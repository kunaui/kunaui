const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const Allocator = std.mem.Allocator;

pub const title_h = 30;
pub const body_y = title_h + 6;
pub const row_h = 21;
pub const pad_x = 13;
const gap_x = 42;
const none = std.math.maxInt(usize);

pub const Kind = enum { taken, fallthrough, jump };

pub const Node = struct {
    rect: ui.Rect = .{},
    rank: usize = 0,
    address_w: f32 = 0,
    mnemonic_w: f32 = 0,
    // 图外目标只画端点，不冒充基本块。
    target: ?u64 = null,
    kind: Kind = .jump,
    open_h: ?f32 = null,

    pub fn folded(self: Node) bool {
        return self.open_h != null;
    }
};

pub const Link = struct {
    from: usize,
    to: usize,
    kind: Kind,
    points: [6]ui.Point = undefined,
    bounds: ui.Rect = undefined,

    fn verticalBounds(self: *Link) void {
        const p = &self.points;
        self.bounds.y = @min(p[0].y, p[1].y, p[4].y, p[5].y);
        self.bounds.h = @max(p[0].y, p[1].y, p[4].y, p[5].y) - self.bounds.y;
    }
};

pub const Layer = struct {
    first: usize = 0,
    count: usize = 0,
    y: f32 = 0,
    height: f32 = 0,
    width: f32 = 0,
    bottom_shift: f32 = 0,
};

pub const Layout = struct {
    nodes: []Node,
    order: []usize,
    layers: []Layer,
    links: []Link,
    size: ui.Size,

    /// 保留列宽和布线通道，只移动层和端口。
    pub fn setFolded(self: *Layout, first: usize, end: usize, folded: bool) void {
        var changed = false;
        for (self.nodes[first..end]) |*node| {
            if (node.folded() == folded) continue;
            if (folded) {
                node.open_h = node.rect.h;
                node.rect.h = title_h;
            } else {
                node.rect.h = node.open_h.?;
                node.open_h = null;
            }
            changed = true;
        }
        if (!changed) return;
        var shift: f32 = 0;
        for (self.layers) |*layer| {
            layer.y += shift;
            var height: f32 = 0;
            for (self.order[layer.first..][0..layer.count]) |i| {
                const rect = &self.nodes[i].rect;
                rect.y = layer.y;
                height = @max(height, rect.h);
            }
            shift += height - layer.height;
            layer.bottom_shift = shift;
            layer.height = height;
        }
        self.size.h += shift;
        for (self.links) |*link| {
            const from = self.nodes[link.from];
            const to = self.nodes[link.to].rect;
            const p = &link.points;
            p[0].y = from.rect.y + from.rect.h;
            p[1].y += self.layers[from.rank].bottom_shift;
            p[2].y = p[1].y;
            p[3].y += to.y - p[5].y;
            p[4].y = p[3].y;
            p[5].y = to.y;
            link.verticalBounds();
        }
    }

    pub fn firstVisible(self: Layout, y: f32) usize {
        var lo: usize = 0;
        var hi = self.layers.len;
        while (lo < hi) {
            const i = lo + (hi - lo) / 2;
            const layer = self.layers[i];
            if (layer.y + layer.height < y) lo = i + 1 else hi = i;
        }
        return lo;
    }
};

fn num(n: usize) f32 {
    return @floatFromInt(n);
}

fn measure(block: kuna.Block, cell: f32) Node {
    var digits: usize = 8;
    var mnemonic: usize = 4;
    var operands: usize = 0;
    for (block.instructions) |ins| {
        if (ins.address > 0xffffffff) digits = 16;
        mnemonic = @max(mnemonic, ins.mnemonic.len);
        operands = @max(operands, ins.operands.len);
    }
    const address_w = num(digits) * cell * 0.9 + 14;
    const mnemonic_w = num(mnemonic) * cell + 10;
    return .{
        .address_w = address_w,
        .mnemonic_w = mnemonic_w,
        .rect = .{
            .w = @max(286, 2 * pad_x + address_w + mnemonic_w + num(operands) * cell),
            .h = body_y + num(block.instructions.len) * row_h + 6,
        },
    };
}

// raw-pcode 的单个 branch 和单个 fallthrough 都是无条件边。
fn kindOf(edge: kuna.Edge, count: usize) Kind {
    if (count == 1) return .jump;
    if (std.mem.eql(u8, edge.kind, "fallthrough")) return .fallthrough;
    return .taken;
}

const Vertex = struct {
    state: enum { unseen, visiting, done } = .unseen,
    first: usize = 0,
    outgoing: usize = 0,
    incoming: usize = 0,
    scan: usize = 0,
};

const Route = struct {
    back: bool = false,
    lane: usize = none,
    next: usize = none,
    exit_slot: usize = 0,
    entry_slot: usize = 0,
};

// 显式栈标记回边，再按逆后序取最长路径。深循环不占用调用栈。
fn rankNodes(tmp: Allocator, nodes: []Node, vertices: []Vertex, links: []Link, routes: []Route) !usize {
    const stack = try tmp.alloc(usize, nodes.len);
    const order = try tmp.alloc(usize, nodes.len);
    var count = nodes.len;
    for (vertices, 0..) |*root, i| {
        if (root.state != .unseen) continue;
        var depth: usize = 1;
        root.state = .visiting;
        stack[0] = i;
        while (depth > 0) {
            const id = stack[depth - 1];
            const v = &vertices[id];
            if (v.scan == v.outgoing) {
                v.state = .done;
                depth -= 1;
                count -= 1;
                order[count] = id;
                continue;
            }
            const idx = v.first + v.scan;
            v.scan += 1;
            const child = links[idx].to;
            switch (vertices[child].state) {
                .visiting => routes[idx].back = true,
                .done => {},
                .unseen => {
                    vertices[child].state = .visiting;
                    stack[depth] = child;
                    depth += 1;
                },
            }
        }
    }
    var rows: usize = 1;
    for (order) |i| {
        const v = vertices[i];
        for (v.first..v.first + v.outgoing) |idx| {
            if (routes[idx].back) continue;
            const dest = &nodes[links[idx].to];
            dest.rank = @max(dest.rank, nodes[i].rank + 1);
            rows = @max(rows, dest.rank + 1);
        }
    }
    return rows;
}

const Band = struct {
    start: usize = none,
    stop: usize = none,
    slots: usize = 0,
    y: f32 = 0,

    fn reserve(self: *Band) usize {
        self.slots += 1;
        return self.slots - 1;
    }
};

const Lanes = struct {
    free: []usize,
    len: usize = 0,
    width: usize = 0,

    fn take(self: *Lanes) usize {
        if (self.len > 0) {
            self.len -= 1;
            return self.free[self.len];
        }
        self.width += 1;
        return self.width - 1;
    }

    fn release(self: *Lanes, lane: usize) void {
        self.free[self.len] = lane;
        self.len += 1;
    }

    fn margin(self: Lanes) f32 {
        return if (self.width == 0) 0 else 14 + 14 * num(self.width);
    }
};

// 回边走左侧，跨层前向边走右侧。纵向范围不重叠的边复用通道。
fn channels(tmp: Allocator, nodes: []Node, links: []Link, routes: []Route, bands: []Band) ![2]f32 {
    var counts = [2]usize{ 0, 0 };
    for (links, routes, 0..) |link, *route, i| {
        const a = nodes[link.from].rank + 1;
        const b = nodes[link.to].rank;
        route.exit_slot = bands[a].reserve();
        if (a == b) continue;
        route.entry_slot = bands[b].reserve();
        const start = &bands[@min(a, b)];
        route.next = start.start;
        start.start = i;
        counts[@intFromBool(!route.back)] += 1;
    }
    var lanes = [2]Lanes{ .{ .free = try tmp.alloc(usize, counts[0]) }, .{ .free = try tmp.alloc(usize, counts[1]) } };
    for (bands) |band| {
        var idx = band.start;
        while (idx != none) {
            const route = &routes[idx];
            const link = links[idx];
            const stop = &bands[@max(nodes[link.from].rank + 1, nodes[link.to].rank)];
            route.lane = lanes[@intFromBool(!route.back)].take();
            const current = idx;
            idx = route.next;
            route.next = stop.stop;
            stop.stop = current;
        }
        idx = band.stop;
        while (idx != none) {
            const route = routes[idx];
            lanes[@intFromBool(!route.back)].release(route.lane);
            idx = route.next;
        }
    }
    return .{ lanes[0].margin(), lanes[1].margin() };
}

fn position(nodes: []Node, order: []usize, layers: []Layer, bands: []Band, margins: [2]f32) ui.Size {
    var width: f32 = 0;
    for (nodes) |node| {
        const layer = &layers[node.rank];
        if (layer.count != 0) layer.width += gap_x;
        layer.width += node.rect.w;
        layer.height = @max(layer.height, node.rect.h);
        layer.count += 1;
        width = @max(width, layer.width);
    }
    var y: f32 = 0;
    var first: usize = 0;
    for (bands, 0..) |*band, i| {
        if (band.slots != 0) {
            band.y = y + 24;
            y += 48 + 10 * num(band.slots - 1);
        } else if (i > 0 and i < layers.len) y += 48;
        if (i == layers.len) break;
        const layer = &layers[i];
        layer.first = first;
        first += layer.count;
        layer.count = 0;
        layer.y = y;
        y += layer.height;
    }
    for (nodes, 0..) |node, i| {
        const layer = &layers[node.rank];
        order[layer.first + layer.count] = i;
        layer.count += 1;
    }
    for (layers) |layer| {
        var x = margins[0] + (width - layer.width) / 2;
        for (order[layer.first..][0..layer.count]) |idx| {
            const r = &nodes[idx].rect;
            r.x = x;
            r.y = layer.y;
            x += r.w + gap_x;
        }
    }
    return .{ .w = margins[0] + width + margins[1], .h = y };
}

const Ports = struct {
    links: []Link,
    nodes: []Node,
    routes: []Route,
    width: f32,
    entry: bool,

    fn id(self: Ports, i: usize) usize {
        return if (self.entry) self.links[i].to else self.links[i].from;
    }

    fn bend(self: Ports, i: usize) f32 {
        const route = self.routes[i];
        if (route.lane != none) return if (route.back) 14 * num(route.lane) else self.width - 14 * num(route.lane);
        const link = self.links[i];
        const rect = self.nodes[if (self.entry) link.from else link.to].rect;
        return rect.x + rect.w / 2;
    }

    fn less(self: Ports, a: usize, b: usize) bool {
        if (self.id(a) != self.id(b)) return self.id(a) < self.id(b);
        if (self.bend(a) != self.bend(b)) return self.bend(a) < self.bend(b);
        return a < b;
    }

    // 按连接方向排列端口，保留同一目标的真假两条边。
    fn assign(self: Ports, indices: []usize, vertices: []Vertex) void {
        std.mem.sort(usize, indices, self, less);
        var prev: usize = none;
        var slot: usize = 0;
        for (indices) |i| {
            const idx = self.id(i);
            if (prev != idx) slot = 0;
            const v = vertices[idx];
            const n = if (self.entry) v.incoming else v.outgoing;
            const r = self.nodes[idx].rect;
            const spread = @min(if (self.entry) @as(f32, 32) else 76, (r.w - 28) / num(n));
            const x = r.x + r.w / 2 + (num(slot) - num(n - 1) / 2) * spread;
            self.links[i].points[if (self.entry) @as(usize, 5) else 0] = .{ .x = x, .y = if (self.entry) r.y else r.y + r.h };
            slot += 1;
            prev = idx;
        }
    }
};

fn connect(tmp: Allocator, layout: Layout, routes: []Route, vertices: []Vertex, bands: []Band) !void {
    const indices = try tmp.alloc(usize, layout.links.len);
    for (indices, 0..) |*idx, i| idx.* = i;
    var ports = Ports{ .nodes = layout.nodes, .links = layout.links, .routes = routes, .width = layout.size.w, .entry = false };
    ports.assign(indices, vertices);
    ports.entry = true;
    ports.assign(indices, vertices);
    for (layout.links, routes, 0..) |*link, route, i| {
        const a = link.points[0];
        const b = link.points[5];
        const y1 = bands[layout.nodes[link.from].rank + 1].y + 10 * num(route.exit_slot);
        const y2 = if (route.lane == none) y1 else bands[layout.nodes[link.to].rank].y + 10 * num(route.entry_slot);
        const mid = if (route.lane == none) b.x else ports.bend(i);
        link.points[1] = .{ .x = a.x, .y = y1 };
        link.points[2] = .{ .x = mid, .y = y1 };
        link.points[3] = .{ .x = mid, .y = y2 };
        link.points[4] = .{ .x = b.x, .y = y2 };
        const x = @min(a.x, mid, b.x);
        link.bounds = .{ .x = x, .w = @max(a.x, mid, b.x) - x };
        link.verticalBounds();
    }
}

pub fn build(a: Allocator, tmp: Allocator, blocks: []const kuna.Block, cell: f32) !Layout {
    var by_start: std.AutoHashMapUnmanaged(u64, usize) = .empty;
    try by_start.ensureTotalCapacity(tmp, @intCast(blocks.len));
    var edge_count: usize = 0;
    for (blocks, 0..) |block, i| {
        by_start.putAssumeCapacity(block.start, i);
        edge_count += block.successors.len;
    }
    const links = try a.alloc(Link, edge_count);
    var n = blocks.len;
    var cursor: usize = 0;
    for (blocks, 0..) |block, i| {
        for (block.successors) |edge| {
            const dest = if (edge.target) |addr| by_start.get(addr) else null;
            links[cursor] = .{ .from = i, .to = dest orelse n, .kind = kindOf(edge, block.successors.len) };
            if (dest == null) n += 1;
            cursor += 1;
        }
    }
    const vertices = try tmp.alloc(Vertex, n);
    @memset(vertices, .{});
    const nodes = try a.alloc(Node, n);
    cursor = 0;
    for (blocks, 0..) |block, i| {
        nodes[i] = measure(block, cell);
        vertices[i].first = cursor;
        vertices[i].outgoing = block.successors.len;
        for (block.successors) |edge| {
            const link = links[cursor];
            vertices[link.to].incoming += 1;
            if (link.to >= blocks.len) nodes[link.to] = .{
                .rect = .{ .w = if (edge.target != null) 222 else 132, .h = 34 },
                .target = edge.target,
                .kind = link.kind,
            };
            cursor += 1;
        }
    }
    const routes = try tmp.alloc(Route, edge_count);
    @memset(routes, .{});
    const rows = try rankNodes(tmp, nodes, vertices, links, routes);
    const layers = try a.alloc(Layer, rows);
    @memset(layers, .{});
    const bands = try tmp.alloc(Band, rows + 1);
    @memset(bands, .{});
    const margins = try channels(tmp, nodes, links, routes, bands);
    const order = try a.alloc(usize, n);
    const size = position(nodes, order, layers, bands, margins);
    const layout = Layout{ .nodes = nodes, .links = links, .layers = layers, .order = order, .size = size };
    try connect(tmp, layout, routes, vertices, bands);
    return layout;
}
