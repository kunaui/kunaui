const std = @import("std");
const source = @import("source.zig");
const Snapshot = @import("kuna.zig").Snapshot;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub const Site = struct {
    line: usize,
    token: usize,
    operand: usize,
    reason: enum { copy, address, dereference, literal, stack },

    pub fn label(s: Site) []const u8 {
        return switch (s.reason) {
            .copy => "复制",
            .address => "取址",
            .dereference => "解引用",
            .literal => "字面量",
            .stack => "栈槽",
        };
    }
};

pub const Result = struct {
    token: usize,
    type_name: []const u8 = "",
    confidence: enum { declared, inferred, conflict } = .inferred,
    site: ?Site = null,
    origin_line: ?usize = null,
};

// 缓存仅保留下标及指针层数。切换函数、替换快照后不持有旧字符串。
const Root = union(enum) {
    none,
    local: usize,
    slot: usize,
    integer,
    boolean,
    string,

    fn text(root: Root, index: *const source.Index, slots: []const source.StackSlot) []const u8 {
        return switch (root) {
            .none => "",
            .local => |id| index.locals[id].type_name,
            .slot => |id| slots[id].type.?,
            .integer => "int",
            .boolean => "bool",
            .string => "char *",
        };
    }
};

fn literal(t: source.Token) ?Root {
    if (t.is("literal") or t.is("constant") or t.is("boolean") or t.is("bool")) {
        if (eql(u8, t.text, "true") or eql(u8, t.text, "false")) return .boolean;
    }
    if (t.is("literal") or t.is("constant") or t.is("string") or t.is("string_literal")) {
        if (t.text.len >= 2 and t.text[0] == '"' and t.text[t.text.len - 1] == '"') return .string;
    }
    const n = @import("literal_format.zig").Number.parse(t) orelse return null;
    if (n.suffix.len != 0 or n.value > std.math.maxInt(i32)) return null;
    return .integer;
}

fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t");
}

// 只处理普通对象和尾随的指针星号，不剥离限定符或猜测数组、函数指针。
const Shape = struct {
    base: []const u8,
    depth: usize,

    fn parse(text: []const u8) Shape {
        var base = trim(text);
        var depth: usize = 0;
        while (std.mem.endsWith(u8, base, "*")) : (depth += 1) base = trim(base[0 .. base.len - 1]);
        return .{ .base = base, .depth = depth };
    }

    fn object(s: Shape) bool {
        if (s.base.len == 0 or (s.depth == 0 and eql(u8, s.base, "void"))) return false;
        for (s.base) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != ' ' and ch != '\t' and ch != ':') return false;
        return true;
    }

    fn same(lhs: Shape, rhs: Shape) bool {
        return lhs.depth == rhs.depth and eql(u8, lhs.base, rhs.base);
    }
};

const Fact = struct {
    root: Root = .none,
    depth: usize = 0,
    declared: bool = false,
    conflict: bool = false,
    site: ?Site = null,
    origin_line: ?usize = null,

    fn shape(f: Fact, index: *const source.Index, slots: []const source.StackSlot) Shape {
        return .{ .base = Shape.parse(f.root.text(index, slots)).base, .depth = f.depth };
    }

    fn result(f: Fact, a: Allocator, index: *const source.Index, slots: []const source.StackSlot, id: usize) !Result {
        var out = Result{ .token = index.locals[id].token, .site = f.site, .origin_line = f.origin_line };
        if (f.conflict) {
            out.confidence = .conflict;
            return out;
        }
        if (f.declared) out.confidence = .declared;
        const text = trim(f.root.text(index, slots));
        const original = Shape.parse(text);
        if (original.depth == f.depth) {
            out.type_name = text;
        } else if (f.depth < original.depth) {
            var shortened = text;
            for (f.depth..original.depth) |_| shortened = trim(shortened[0 .. shortened.len - 1]);
            out.type_name = shortened;
        } else {
            const name = try a.alloc(u8, original.base.len + 1 + f.depth);
            @memcpy(name[0..original.base.len], original.base);
            name[original.base.len] = ' ';
            @memset(name[original.base.len + 1 ..], '*');
            out.type_name = name;
        }
        return out;
    }
};

const Edge = struct { next: ?usize, dest: usize, site: Site };

const Graph = struct {
    a: Allocator,
    index: *const source.Index,
    slots: []const source.StackSlot,
    facts: []Fact,
    heads: []?usize,
    edges: std.ArrayList(Edge) = .empty,
    work: std.ArrayList(usize) = .empty,

    fn merge(g: *Graph, dest: usize, incoming: Fact) !void {
        const f = &g.facts[dest];
        if (f.conflict) return;
        if (incoming.conflict) {
            f.* = incoming;
        } else if (f.root == .none) {
            f.* = incoming;
        } else if (!f.shape(g.index, g.slots).same(incoming.shape(g.index, g.slots))) {
            f.conflict = true;
            f.site = incoming.site;
        } else {
            // 声明和赋值吻合时，仍保留可跳转的赋值依据。
            if (incoming.site) |site| if (site.reason != .stack and (f.site == null or f.site.?.reason == .stack)) {
                f.site = site;
                f.origin_line = incoming.origin_line;
            };
            return;
        }
        try g.work.append(g.a, dest);
    }

    fn seed(g: *Graph, id: usize, root: Root, site: ?Site, declared: bool) !void {
        const text = trim(root.text(g.index, g.slots));
        if (text.len == 0) return;
        try g.merge(id, .{
            .root = root,
            .depth = Shape.parse(text).depth,
            .declared = declared,
            .site = site,
            .origin_line = if (site) |s| s.line else g.index.locals[id].line,
        });
    }

    fn edge(g: *Graph, from: usize, dest: usize, site: Site) !void {
        try g.edges.append(g.a, .{ .next = g.heads[from], .dest = dest, .site = site });
        g.heads[from] = g.edges.items.len - 1;
    }

    fn propagate(g: *Graph, from: usize, e: Edge) !void {
        const f = g.facts[from];
        if (f.conflict) {
            return g.merge(e.dest, .{ .conflict = true, .site = e.site, .origin_line = if (f.site) |s| s.line else f.origin_line });
        }
        var kind = f.shape(g.index, g.slots);
        if (!kind.object()) return;
        switch (e.site.reason) {
            .address => kind.depth += 1,
            .dereference => {
                if (kind.depth == 0) return;
                kind.depth -= 1;
                if (!kind.object()) return;
            },
            .copy => {},
            else => unreachable,
        }
        try g.merge(e.dest, .{ .root = f.root, .depth = kind.depth, .site = e.site, .origin_line = if (f.declared) g.index.locals[from].line else f.origin_line });
    }

    fn solve(g: *Graph) !void {
        @memset(g.heads, null);
        @memset(g.facts, .{});
        for (g.index.locals, 0..) |_, i| try g.seed(i, .{ .local = i }, null, true);
        for (g.slots, 0..) |*slot, i| {
            if (slot.type == null or eql(u8, slot.kind, "object")) continue;
            const id = slot.localId(g.index) orelse blk: {
                if (slot.variable != null) continue;
                const arg = slot.arg_index orelse continue;
                if (arg >= g.index.locals.len) continue;
                const param = g.index.tokens[g.index.locals[arg].token];
                if (!param.is("parameter") or param.variable != null or g.index.localId(param) != arg) continue;
                break :blk arg;
            };
            const local = g.index.locals[id];
            try g.seed(id, .{ .slot = i }, .{ .token = local.token, .operand = local.token, .line = local.line, .reason = .stack }, true);
        }
        try g.scan();
        // 未知 → 已知 → 冲突。无种子的环不会入队，冲突也会传给所有下游。
        var i: usize = 0;
        while (i < g.work.items.len) : (i += 1) {
            const from = g.work.items[i];
            var next = g.heads[from];
            while (next) |j| {
                const e = g.edges.items[j];
                try g.propagate(from, e);
                next = e.next;
            }
        }
    }

    fn skip(g: *const Graph, start: usize) usize {
        var pos = start;
        while (pos < g.index.tokens.len and g.index.tokens[pos].is("whitespace")) pos += 1;
        return pos;
    }

    fn at(g: *const Graph, i: usize, word: []const u8) bool {
        return i < g.index.tokens.len and eql(u8, g.index.tokens[i].text, word);
    }

    fn assignment(g: *const Graph, token: usize) ?usize {
        const ts = g.index.tokens;
        if (token >= ts.len or !ts[token].local()) return null;
        const eq = g.skip(token + 1);
        if (!g.at(eq, "=")) return null;
        return g.skip(eq + 1);
    }

    // 仅解析完整的简单赋值。先验证整个右值，再连入 a = b = c 的各条边。
    fn statement(g: *Graph, start: usize, line: usize) !?usize {
        const ts = g.index.tokens;
        const first = if (ts[start].is("type")) g.skip(start + 1) else start;
        if (first != start and (first >= ts.len or ts[first].decl == null)) return null;
        var lhs = first;
        var pos = g.assignment(lhs) orelse return null;
        while (g.assignment(pos)) |next| {
            lhs = pos;
            pos = next;
        }
        const dest = g.index.localId(ts[lhs]) orelse return null;
        var site = Site{ .line = line, .token = lhs, .operand = pos, .reason = .copy };
        var depth: usize = 0;
        while (g.at(pos, "(") or g.at(pos, "&") or g.at(pos, "*")) : (pos = g.skip(pos + 1)) {
            if (g.at(pos, "(")) {
                depth += 1;
            } else {
                if (site.reason != .copy) return null;
                site.reason = if (g.at(pos, "&")) .address else .dereference;
            }
        }
        if (pos >= ts.len) return null;
        site.operand = pos;
        const operand = ts[pos];
        pos = g.skip(pos + 1);
        for (0..depth) |_| {
            if (!g.at(pos, ")")) return null;
            pos = g.skip(pos + 1);
        }
        if (pos < ts.len and !g.at(pos, ";")) {
            var next = pos;
            while (next < ts.len and ts[next].is("newline")) next = g.skip(next + 1);
            if (next == pos and g.index.starts.len != 0) return null;
            if (next < ts.len and g.assignment(next) == null) return null;
        }
        if (g.index.localId(operand)) |from| {
            try g.edge(from, dest, site);
        } else {
            if (site.reason != .copy) return null;
            site.reason = .literal;
            try g.seed(dest, literal(operand) orelse return null, site, false);
        }
        var prev = first;
        while (prev != lhs) {
            const rhs = g.assignment(prev).?;
            const from = g.index.localId(ts[rhs]) orelse break;
            const to = g.index.localId(ts[prev]) orelse break;
            try g.edge(from, to, .{ .line = line, .token = prev, .operand = rhs, .reason = .copy });
            prev = rhs;
        }
        return pos;
    }

    fn scan(g: *Graph) !void {
        const ts = g.index.tokens;
        var line: usize = 0;
        var start = true;
        var i: usize = 0;
        while (i < ts.len) {
            const t = ts[i];
            if (t.is("newline")) {
                line += 1;
                start = true;
            } else if (!t.is("whitespace")) {
                if (start) if (try g.statement(i, line)) |end| {
                    i = end;
                    continue;
                };
                start = g.at(i, ";") or g.at(i, "{") or g.at(i, "}");
            }
            i += 1;
        }
    }
};

fn analyze(a: Allocator, page: *const Snapshot, index: *const source.Index, facts: []Fact) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();
    var lookup = index.*;
    // 也支持调用者直接提供的、未建立查找表的标记流。
    if (index.starts.len == 0 and index.ids.count() == 0 and index.params.count() == 0) {
        lookup.ids = .empty;
        lookup.params = .empty;
        for (index.locals, 0..) |local, i| {
            const t = index.tokens[local.token];
            if (t.variable) |id| {
                const entry = try lookup.ids.getOrPut(tmp, id);
                entry.value_ptr.* = if (entry.found_existing) std.math.maxInt(usize) else i;
            }
            if (t.is("parameter")) {
                const entry = try lookup.params.getOrPut(tmp, t.text);
                entry.value_ptr.* = if (entry.found_existing) std.math.maxInt(usize) else i;
            }
        }
    }
    var graph = Graph{ .a = tmp, .index = &lookup, .slots = page.stack orelse &.{}, .facts = facts, .heads = try tmp.alloc(?usize, facts.len) };
    try graph.solve();
}

pub const Cache = struct {
    generation: ?usize = null,
    facts: std.ArrayList(Fact) = .empty,

    pub fn deinit(self: *Cache, a: Allocator) void {
        self.facts.deinit(a);
        self.* = .{};
    }

    pub fn get(self: *Cache, a: Allocator, frame: Allocator, page: *const Snapshot, id: usize) Result {
        if (self.generation != page.generation) {
            self.facts.resize(a, page.index.locals.len) catch @panic("OOM");
            analyze(a, page, &page.index, self.facts.items) catch @panic("OOM");
            self.generation = page.generation;
        }
        return self.facts.items[id].result(frame, &page.index, page.stack orelse &.{}, id) catch @panic("OOM");
    }
};

/// 单次查询。新增指针层级时，类型名分配在 a 中。
pub fn infer(a: Allocator, page: *const Snapshot, index: *const source.Index, variable: usize) !Result {
    if (variable >= index.locals.len) return .{ .token = variable };
    const facts = try a.alloc(Fact, index.locals.len);
    defer a.free(facts);
    try analyze(a, page, index, facts);
    return facts[variable].result(a, index, page.stack orelse &.{}, variable);
}
