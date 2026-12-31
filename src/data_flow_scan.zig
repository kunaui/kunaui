const std = @import("std");
const source = @import("source.zig");
const scan = @import("argument_scan.zig");
const W = @import("workspace.zig").Workspace;
const Snapshot = @import("kuna.zig").Snapshot;
const A = std.mem.Allocator;
const eq = std.mem.eql;

pub const max_depth = 4;
const max_rows = 256;
const max_edges = 8192;

// 不保留缓存页的切片。声明确定变量身份，使用位置确定跳转目标。
pub const Point = struct {
    address: u64,
    generation: usize,
    local: usize,
    token: usize,
    line: usize,

    pub fn page(self: Point, w: *const W) ?*const Snapshot {
        const p = w.pages.get(.{ .kind = .pseudocode, .address = self.address }) orelse return null;
        return if (p.generation == self.generation) p else null;
    }

    fn same(self: Point, other: Point) bool {
        return self.address == other.address and self.local == other.local;
    }

    fn at(p: *const Snapshot, id: usize, token: usize) Point {
        const starts = p.index.starts;
        var lo: usize = 0;
        var hi = starts.len - 1;
        while (hi - lo > 1) {
            const mid = lo + (hi - lo) / 2;
            if (starts[mid] <= token) lo = mid else hi = mid;
        }
        return .{ .address = p.request.address, .generation = p.generation, .local = id, .token = token, .line = lo };
    }

    fn resolve(p: *const Snapshot, token: usize) ?Point {
        const index = &p.index;
        const t = index.tokens[token];
        const id = index.localId(t) orelse return null;
        const start = index.locals[id].token;
        const decl = index.tokens[start];
        if (start > token or !eq(u8, t.kind, decl.kind) or !eq(u8, t.text, decl.text) or !scan.unique(index, id)) return null;
        return at(p, id, token);
    }
};

pub fn selected(w: *const W) ?Point {
    if (w.current.kind != .pseudocode or w.show_list or w.source.ambiguous) return null;
    const p = w.page() orelse return null;
    const token = w.source.token orelse return null;
    if (token >= p.index.tokens.len) return null;
    return Point.resolve(p, token);
}

pub const Edge = struct {
    from: Point,
    to: Point,
    site: u64,
    call: usize,
    argument: ?usize,

    pub fn caller(self: Edge) Point {
        return if (self.argument != null) self.from else self.to;
    }

    pub fn next(self: Edge, upstream: bool) Point {
        return if (upstream) self.from else self.to;
    }
};

pub const Row = struct {
    edge: Edge,
    depth: usize,
    parent: ?usize,
    frame: ?usize,
};

pub const Trace = struct {
    rows: std.ArrayList(Row) = .empty,
    limited: bool = false,

    pub fn deinit(self: *Trace, a: A) void {
        self.rows.deinit(a);
    }

    // 两个方向分别广搜。进入被调函数后，只能沿同一次调用返回；
    // 不能把 f(x) 的实参经形参接到另一个调用方 y = f(z)。
    fn walk(self: *Trace, a: A, scratch: A, edges: []const Edge, root: Point, upstream: bool) !void {
        const Seen = struct { edge: usize, frame: ?usize };
        var seen: std.AutoHashMapUnmanaged(Seen, void) = .empty;
        var cursor: usize = 0;
        while (cursor <= self.rows.items.len) : (cursor += 1) {
            const parent: ?usize = if (cursor == 0) null else cursor - 1;
            const prev = if (parent) |i| self.rows.items[i] else null;
            const here = if (prev) |row| row.edge.next(upstream) else root;
            const depth = if (prev) |row| row.depth + 1 else 1;
            if (depth > max_depth) break;
            for (edges, 0..) |edge, i| {
                if (!edge.next(!upstream).same(here)) continue;
                const entering = (edge.argument == null) == upstream;
                var frame = if (prev) |row| row.frame else null;
                if (!entering) {
                    if (frame) |f| {
                        const back = self.rows.items[f];
                        if (back.edge.caller().address != edge.caller().address or back.edge.call != edge.call) continue;
                        frame = if (back.parent) |j| self.rows.items[j].frame else null;
                    }
                }
                // 同一条边在一个调用上下文中只展开一次，递归路径不重复经过同一条边。
                const key: Seen = .{ .edge = i, .frame = frame };
                if (seen.contains(key)) continue;
                var ancestor = parent;
                while (ancestor) |j| {
                    const row = self.rows.items[j];
                    if (row.edge.from.token == edge.from.token and row.edge.to.token == edge.to.token and
                        row.edge.call == edge.call and row.edge.caller().address == edge.caller().address) break;
                    ancestor = row.parent;
                }
                if (ancestor != null) continue;
                if (self.rows.items.len == max_rows) {
                    self.limited = true;
                    return;
                }
                try seen.put(scratch, key, {});
                try self.rows.append(a, .{ .edge = edge, .depth = depth, .parent = parent, .frame = if (entering) self.rows.items.len else frame });
            }
        }
    }
};

fn skip(tokens: []const source.Token, start: usize) usize {
    var pos = start;
    while (pos < tokens.len and (tokens[pos].is("whitespace") or tokens[pos].is("newline"))) pos += 1;
    return pos;
}

// 只有完整的 return x; 或 return ((x)); 才能定位返回源。
fn returned(p: *const Snapshot) ?Point {
    const tokens = p.index.tokens;
    var found: ?Point = null;
    for (tokens, 0..) |t, i| {
        if (!t.is("keyword") or !eq(u8, t.text, "return")) continue;
        if (found != null) return null;
        var pos = skip(tokens, i + 1);
        var depth: usize = 0;
        while (pos < tokens.len and eq(u8, tokens[pos].text, "(")) {
            pos = skip(tokens, pos + 1);
            depth += 1;
        }
        if (pos == tokens.len or tokens[pos].decl != null) return null;
        found = Point.resolve(p, pos) orelse return null;
        pos = skip(tokens, pos + 1);
        while (depth > 0) : (depth -= 1) {
            if (pos == tokens.len or !eq(u8, tokens[pos].text, ")")) return null;
            pos = skip(tokens, pos + 1);
        }
        if (pos == tokens.len or !eq(u8, tokens[pos].text, ";")) return null;
    }
    return found;
}

const Callee = struct {
    proto: scan.Prototype,
    result: ?Point,
};

const Graph = struct {
    edges: std.ArrayList(Edge) = .empty,
    targets: std.AutoHashMapUnmanaged(u64, ?Callee) = .empty,
    closes: std.ArrayList(u8) = .empty,

    fn target(self: *Graph, a: A, page: *const Snapshot) !?Callee {
        const entry = try self.targets.getOrPut(a, page.request.address);
        if (!entry.found_existing) {
            entry.value_ptr.* = if (try scan.Prototype.from(a, page)) |proto| .{
                .proto = proto,
                .result = if (proto.result != null) returned(page) else null,
            } else null;
        }
        return entry.value_ptr.*;
    }

    fn collect(self: *Graph, a: A, w: *const W, p: *const Snapshot) !void {
        const tokens = p.index.tokens;
        var depth: usize = 0;
        for (tokens, 0..) |t, call| {
            if (t.text.len == 1) switch (t.text[0]) {
                '(', '[' => depth += 1,
                ')', ']' => depth -|= 1,
                else => {},
            };
            const addr = t.function orelse continue;
            if (!t.is("function") or t.decl != null) continue;
            const site = t.address orelse continue;
            const callee = w.pages.get(.{ .kind = .pseudocode, .address = addr }) orelse continue;
            const info = try self.target(a, callee) orelse continue;
            const args = info.proto.args;
            const close = call + 1 + (try scan.parse(a, &p.index, tokens[call + 1 ..], args, &self.closes) orelse continue);
            // parse 已校验括号和参数个数。按顶层逗号定位每个实参，保留同行重复使用。
            var pos: usize = 0;
            var nested: usize = 0;
            const start = skip(tokens, call + 1) + 1;
            for (tokens[start..close], start..) |arg, token| {
                if (arg.text.len == 1) switch (arg.text[0]) {
                    '(', '[' => nested += 1,
                    ')', ']' => nested -= 1,
                    ',' => if (nested == 0) {
                        pos += 1;
                    },
                    else => {},
                };
                if (!arg.local() or args[pos] == null) continue;
                const from = Point.resolve(p, token) orelse continue;
                if (from.local != args[pos].?) continue;
                const to = Point.at(callee, pos, callee.index.locals[pos].token);
                try self.edges.append(a, .{ .from = from, .to = to, .call = call, .site = site, .argument = pos });
                if (self.edges.items.len == max_edges) return;
            }
            const from = info.result orelse continue;
            if (depth != 0) continue;
            const id = scan.receiver(&p.index, call, close) orelse continue;
            var token = call;
            while (p.index.localId(tokens[token]) != id) token -= 1;
            const to = Point.resolve(p, token) orelse continue;
            try self.edges.append(a, .{ .from = from, .to = to, .call = call, .site = site, .argument = null });
            if (self.edges.items.len == max_edges) return;
        }
    }
};

fn earlier(root: u64, lhs: *const Snapshot, rhs: *const Snapshot) bool {
    if (lhs.request.address == root) return rhs.request.address != root;
    return rhs.request.address != root and lhs.request.address < rhs.request.address;
}

pub fn build(w: *W, root: Point, upstream: *Trace, downstream: *Trace) !void {
    const a = w.engine.gpa;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    var pages: std.ArrayList(*const Snapshot) = .empty;
    var it = w.pages.ofKind(.pseudocode);
    while (it.next()) |page| {
        if (page.*.index.locals.len > 0) try pages.append(scratch, page.*);
    }
    std.mem.sortUnstable(*const Snapshot, pages.items, root.address, earlier);
    var graph: Graph = .{};
    for (pages.items) |p| {
        try graph.collect(scratch, w, p);
        if (graph.edges.items.len == max_edges) {
            upstream.limited = true;
            downstream.limited = true;
            break;
        }
    }
    try upstream.walk(a, scratch, graph.edges.items, root, true);
    try downstream.walk(a, scratch, graph.edges.items, root, false);
}
