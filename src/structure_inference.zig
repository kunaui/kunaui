const std = @import("std");
const source = @import("source.zig");
const access = @import("pointer_access.zig");
const layout = @import("type_layout.zig");
const models = @import("structure_index.zig");
const Snapshot = @import("kuna.zig").Snapshot;
const A = std.mem.Allocator;
const eql = std.mem.eql;
const max_chain = 8;

const Use = struct {
    offset: u64,
    width: u64,
    child: ?usize,
    index: ?usize,
    indirect: bool,
};

const Node = struct {
    name: []const u8,
    kind: []const u8,
    parameter: bool,
    blocked: bool = false,
    linked: bool = false,
    writes: usize = 0,
    uses: std.ArrayList(Use) = .empty,

    fn add(node: *Node, a: A, use: Use) !void {
        for (node.uses.items) |*old| {
            if (old.offset != use.offset) continue;
            if (old.width == 0) old.width = use.width;
            if ((use.width != 0 and old.width != use.width) or old.index != use.index) node.blocked = true;
            if (old.child == null) old.child = use.child else if (use.child != null and old.child != use.child) node.blocked = true;
            old.indirect = old.indirect or use.indirect;
            return;
        }
        if (node.uses.items.len >= 64) {
            node.blocked = true;
            return;
        }
        try node.uses.append(a, use);
    }
};

fn next(row: []const source.Token, start: usize) ?usize {
    for (row[start..], start..) |t, i| if (!t.is("whitespace")) return i;
    return null;
}

fn collect(a: A, page: *const Snapshot, types: *const layout.Types, review: ?*access.Observations) ![]Node {
    const index = &page.index;
    const nodes = try a.alloc(Node, index.locals.len);
    var names: std.StringHashMapUnmanaged(usize) = .empty;
    const word = types.resolve("void *", "").?.bytes;
    for (index.locals, nodes, 0..) |local, *node, id| {
        const decl = index.tokens[local.token];
        const kind = access.declared(page, local) orelse "";
        const size = types.resolve(kind, "");
        node.* = .{
            .name = decl.text,
            .kind = kind,
            .parameter = decl.is("parameter"),
            .blocked = size == null or size.?.bytes != word or index.localId(decl) != id or eql(u8, kind, "float") or eql(u8, kind, "double"),
        };
        const pos = try names.getOrPut(a, decl.text);
        if (pos.found_existing) {
            nodes[pos.value_ptr.*].blocked = true;
            node.blocked = true;
        } else pos.value_ptr.* = id;
    }
    var bounds: std.AutoHashMapUnmanaged(usize, usize) = .empty;
    for (page.lines, 0..) |line, line_no| {
        const row = index.row(line_no);
        const first = next(row, 0) orelse continue;
        var dest: ?usize = null;
        if (index.localId(row[first])) |id| {
            if (next(row, first + 1)) |op| if (eql(u8, row[op].text, "=")) {
                dest = id;
                nodes[id].writes += 1;
            };
        }
        var pos: usize = 0;
        for (row, 0..) |t, i| {
            const start = pos;
            pos += t.text.len;
            if (t.decl != null) continue;
            const id = index.localId(t) orelse continue;
            if (eql(u8, row[first].text, "while")) {
                if (next(row, i + 1)) |op| if (eql(u8, row[op].text, "<")) {
                    const limit = next(row, op + 1) orelse continue;
                    if (index.localId(row[limit])) |end| {
                        const entry = try bounds.getOrPut(a, end);
                        entry.value_ptr.* = if (entry.found_existing and entry.value_ptr.* != id) std.math.maxInt(usize) else id;
                    }
                };
            }
            const node = &nodes[id];
            const inspecting = review != null and review.?.id == id;
            if (node.blocked and !inspecting) continue;
            var evidence: access.Evidence = .{};
            const field = access.parse(types, node.kind, line[0..start], line[pos..], line_no, &evidence) orelse continue;
            if (inspecting) try review.?.record(a, page, t, field);
            // 手动预览允许由已核对的操作数标注补足未知宽度。
            if (field.width == null and !inspecting) node.blocked = true;
            const width = field.width orelse 0;
            const subscript = if (evidence.index) |name| names.get(name) orelse {
                node.blocked = true;
                continue;
            } else null;
            if (subscript != null and evidence.step != width) node.blocked = true;
            const child = if (evidence.whole) dest else null;
            if (child) |other| nodes[other].linked = true;
            try node.add(a, .{ .offset = field.offset, .width = width, .child = child, .index = subscript, .indirect = evidence.indirect });
        }
    }
    for (nodes) |*node| {
        if (node.writes > 1 or (node.parameter and node.writes != 0)) node.blocked = true;
        for (node.uses.items) |use| {
            const idx = use.index orelse continue;
            for (node.uses.items) |other| {
                const limit = other.child orelse continue;
                if (bounds.get(limit)) |counter| if (counter != idx) {
                    node.blocked = true;
                };
            }
        }
    }
    return nodes;
}

const Match = struct {
    evidence: usize = 0,
    tags: [max_chain][]const u8 = undefined,
    len: usize = 0,

    fn edit(m: *const Match, a: A, node: Node) !source.Edit {
        return .{
            .kind = .type,
            .target = node.name,
            .parameter = node.parameter,
            .value = try std.mem.concat(a, u8, &.{ m.tags[0], " *" }),
            .related = try a.dupe([]const u8, m.tags[1..m.len]),
        };
    }
};

const Search = struct {
    local: *const models.Index,
    managed: *const models.Index,
    nodes: []const Node,
    remaining: usize = 2_000_000,

    fn lookup(s: *const Search, name: []const u8) ?models.Model {
        return s.local.records.get(name) orelse s.managed.records.get(name);
    }

    fn fits(s: *Search, id: usize, model: models.Model, match: *Match) bool {
        const node = s.nodes[id];
        if (node.blocked or match.len == max_chain or node.uses.items.len > model.fields.len) return false;
        match.tags[match.len] = model.name;
        match.len += 1;
        for (node.uses.items) |use| {
            if (use.child) |child| if (child == id) return false;
            if (s.remaining == 0) return false;
            s.remaining -= 1;
            const field = model.at(use.offset) orelse return false;
            if ((use.width != 0 and field.width != use.width) or field.array != (use.index != null) or (use.indirect and !field.pointer)) return false;
            if (!field.header) match.evidence += 1;
            const child = use.child orelse continue;
            if (s.nodes[child].uses.items.len == 0) continue;
            const target = s.lookup(field.target) orelse return false;
            if (!s.fits(child, target, match)) return false;
        }
        return true;
    }

    fn unique(s: *Search, id: usize) ?Match {
        var result: ?Match = null;
        for ([_]*const models.Index{ s.local, s.managed }) |table| {
            for (table.records.values()) |model| {
                if (s.remaining == 0) return null;
                s.remaining -= 1;
                if (model.inherited or (table == s.managed and s.local.records.contains(model.name))) continue;
                var attempt: Match = .{};
                if (!s.fits(id, model, &attempt) or attempt.evidence < 2) continue;
                if (result != null) return null;
                result = attempt;
            }
        }
        return if (s.remaining == 0) null else result;
    }
};

pub const Candidate = struct {
    model: models.Model,
    managed: bool,
    related: []const []const u8,

    fn less(_: void, lhs: Candidate, rhs: Candidate) bool {
        return std.mem.lessThan(u8, lhs.model.name, rhs.model.name);
    }
};

pub const Review = struct {
    rows: []const access.Access = &.{},
    choices: []const Candidate = &.{},

    pub fn find(self: *Review, a: A, page: *const Snapshot, observed: *access.Observations, abi: layout.Abi) !?[]const u8 {
        const library = &observed.w.types;
        const managed = &library.managed.models;
        const types = try layout.Types.init(a, abi, library.text);
        const local = try models.Index.localIndex(a, &types, library.text);
        if (local.records.count() == 0 and managed.records.count() == 0) return "没有可计算布局的结构体。请应用本地声明或导入 IL2CPP 元数据。";
        if (managed.abi != null and managed.abi != abi) return "IL2CPP 结构体与当前目标 ABI 不一致。";
        const nodes = try collect(a, page, &types, observed);
        const id = observed.id;
        const node = nodes[id];
        var search: Search = .{ .local = &local, .managed = managed, .nodes = nodes };
        var words = std.mem.tokenizeAny(u8, node.kind, " *");
        while (words.next()) |word| if (search.lookup(word) != null) return "当前变量已有结构体类型。如需修改，请使用 Y。";
        self.rows = observed.found.values();
        if (self.rows.len == 0) return "没有可核对的直接内存访问。";
        for (self.rows) |item| {
            if (item.conflict) return "同一偏移的访问宽度或操作数标注冲突，无法确定结构体。";
            if (item.width == null and item.label == null) return "存在宽度未知的访问。请在反汇编中为对应偏移标注结构体字段。";
        }
        if (node.blocked) return "变量宽度、赋值或下标不符合结构体指针访问。";
        if (self.rows.len == 1 and self.rows[0].offset == 0 and self.rows[0].label == null) {
            const child = node.uses.items[0].child;
            if (child == null or nodes[child.?].uses.items.len == 0) return "只有偏移 0 的访问，无法区分普通指针和结构体指针。";
        }
        var matches: std.ArrayList(Candidate) = .empty;
        for ([_]*const models.Index{ &local, managed }) |table| {
            candidates: for (table.records.values()) |model| {
                if (table == managed and local.records.contains(model.name)) continue;
                var match: Match = .{};
                if (!search.fits(id, model, &match)) continue;
                for (self.rows) |item| {
                    const label = item.label orelse continue;
                    const dot = std.mem.findScalar(u8, label, '.') orelse continue :candidates;
                    if (!eql(u8, model.name, label[0..dot]) or !eql(u8, model.at(item.offset).?.name, label[dot + 1 ..])) continue :candidates;
                }
                try matches.append(a, .{ .model = model, .managed = table == managed, .related = try a.dupe([]const u8, match.tags[1..match.len]) });
            }
        }
        if (search.remaining == 0) return "候选过多，无法完成核对。请使用 Y 指定类型。";
        if (matches.items.len == 0) return "没有结构体同时符合所有字段起点、访问宽度和有效标注。";
        std.mem.sortUnstable(Candidate, matches.items, {}, Candidate.less);
        self.choices = matches.items;
        return null;
    }
};

pub const Result = struct {
    edits: std.ArrayList(source.Edit) = .empty,
};

pub fn infer(a: A, page: *const Snapshot, lib: source.Declarations) !Result {
    if (page.request.edits.len != 0 or lib.automatic != null or page.index.locals.len == 0) return .{};
    const empty: models.Index = .{};
    const managed = if (lib.managed) |catalog| &catalog.models else &empty;
    const abi = lib.abi orelse managed.abi orelse return .{};
    const types = try layout.Types.init(a, abi, lib.text);
    const local = try models.Index.localIndex(a, &types, lib.text);
    if (local.records.count() == 0 and managed.records.count() == 0) return .{};
    const nodes = try collect(a, page, &types, null);
    var search: Search = .{ .local = &local, .managed = managed, .nodes = nodes };
    var result: Result = .{};
    roots: for (nodes, 0..) |node, id| {
        if (node.blocked or node.linked or node.uses.items.len == 0) continue;
        if (node.uses.items.len == 1) {
            const child = node.uses.items[0].child orelse continue;
            if (nodes[child].uses.items.len == 0) continue;
        }
        var words = std.mem.tokenizeAny(u8, node.kind, " *");
        while (words.next()) |word| if (search.lookup(word) != null) continue :roots;
        const match = search.unique(id) orelse continue;
        const edit = try match.edit(a, node);
        if (!edit.valid()) continue;
        try result.edits.append(a, edit);
        if (result.edits.items.len == source.limit) break;
    }
    return result;
}

// 第二次反编译只使用临时断言，拒绝时仍保留第一次结果。
pub fn refine(page: *Snapshot, io: std.Io, lib: source.Declarations) !void {
    const a = page.arena.child_allocator;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const result = try infer(scratch.allocator(), page, lib);
    if (result.edits.items.len == 0) return;
    var req = page.request;
    req.edits = result.edits.items;
    const output = @import("worker_process.zig").analyze(a, io, req, lib) catch |err| {
        if (err == error.LibraryTooLarge) return;
        return err;
    };
    defer a.free(output.stdout);
    defer a.free(output.stderr);
    if (!output.term.success()) return;
    const typed = Snapshot.restore(a, page.request, output.stdout) catch |err| switch (err) {
        error.InvalidSnapshot, error.MissingFunction => return,
        else => return err,
    };
    typed.managed_stamp = page.managed_stamp;
    page.arena.deinit();
    page.* = typed.*;
    a.destroy(typed);
}
