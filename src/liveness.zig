const std = @import("std");
const kuna = @import("kuna.zig");
const access = @import("access.zig");
const A = std.mem.Allocator;
const none = std.math.maxInt(usize);

pub const Event = struct {
    line: usize,
    token: usize,
    kind: ?access.Kind,
};

const Site = struct { block: usize, slot: usize };
const Edge = struct { from: usize, next: usize };
const Evidence = struct { slot: usize, line: usize };

pub const Row = struct {
    read: ?Evidence = null,
    write: ?Evidence = null,
    live_in: bool = false,
    live_out: bool = false,
    next: usize = none,

    // 同条指令先读后写，包括 x = x + 1 和复合赋值。
    pub fn use(self: Row) bool {
        const read = self.read orelse return false;
        return self.write == null or read.slot <= self.write.?.slot;
    }
};

/// 只保存块和指令索引。一个函数内切换变量时复用反向邻接表。
pub const Flow = struct {
    source: ?usize = null,
    variable: ?usize = null,
    sites: std.AutoHashMapUnmanaged(u64, Site) = .empty,
    heads: std.ArrayList(usize) = .empty,
    edges: std.ArrayList(Edge) = .empty,
    rows: std.ArrayList(Row) = .empty,
    incomplete: bool = false,
    unmapped: usize = 0,
    uncertain: usize = 0,
    ambiguous: bool = false,

    pub fn deinit(self: *Flow, a: A) void {
        self.sites.deinit(a);
        self.heads.deinit(a);
        self.edges.deinit(a);
        self.rows.deinit(a);
        self.* = .{};
    }

    pub fn partial(self: *const Flow) bool {
        return self.incomplete or self.unmapped != 0 or self.uncertain != 0 or self.ambiguous;
    }

    fn index(self: *Flow, a: A, graph: *const kuna.Snapshot) !void {
        self.variable = null;
        self.incomplete = graph.truncated;
        self.sites.clearRetainingCapacity();
        self.edges.clearRetainingCapacity();
        try self.rows.resize(a, graph.blocks.len);
        try self.heads.resize(a, graph.blocks.len);
        @memset(self.heads.items, none);
        for (graph.blocks, 0..) |block, b| {
            for (block.instructions, 0..) |ins, slot| {
                const entry = try self.sites.getOrPut(a, ins.address);
                if (entry.found_existing) self.incomplete = true;
                entry.value_ptr.* = .{ .block = if (entry.found_existing) none else b, .slot = slot };
            }
        }
        for (graph.blocks, 0..) |block, b| {
            for (block.successors) |edge| {
                const target = if (edge.target) |addr| self.sites.get(addr) else null;
                if (target == null or target.?.block == none or target.?.slot != 0) {
                    self.incomplete = true;
                    continue;
                }
                const head = &self.heads.items[target.?.block];
                try self.edges.append(a, .{ .from = b, .next = head.* });
                head.* = self.edges.items.len - 1;
            }
        }
        self.source = @intFromPtr(graph.blocks.ptr);
    }

    // 行映射可能横跨分支，只接受属于该行、能唯一定位到指令的标记。
    fn resolve(self: *const Flow, p: *const kuna.Snapshot, event: Event) ?Site {
        const address = p.index.tokens[event.token].address orelse return null;
        if (p.sourceSlot(event.line, address) == null) return null;
        const site = self.sites.get(address) orelse return null;
        return if (site.block == none) null else site;
    }

    pub fn blockFor(self: *const Flow, p: *const kuna.Snapshot, event: Event) ?usize {
        if (event.kind == null) return null;
        return (self.resolve(p, event) orelse return null).block;
    }

    /// 仅在图或变量变化时重算。裸声明不产生定义，取址不等同于读值。
    pub fn analyze(self: *Flow, a: A, graph: *const kuna.Snapshot, p: *const kuna.Snapshot, id: usize, events: []const Event) !void {
        if (self.source != @intFromPtr(graph.blocks.ptr)) try self.index(a, graph);
        if (self.variable == id) return;
        self.variable = id;
        self.unmapped = 0;
        self.uncertain = 0;
        self.ambiguous = p.index.localId(p.index.tokens[p.index.locals[id].token]) != id;
        @memset(self.rows.items, .{});
        for (events) |event| {
            const kind = event.kind orelse continue;
            if (kind == .unknown or kind == .address) {
                self.uncertain += 1;
                continue;
            }
            const site = self.resolve(p, event) orelse {
                self.unmapped += 1;
                continue;
            };
            const row = &self.rows.items[site.block];
            const evidence: Evidence = .{ .slot = site.slot, .line = event.line };
            if (kind != .write and (row.read == null or site.slot < row.read.?.slot)) row.read = evidence;
            if (kind != .read and (row.write == null or site.slot < row.write.?.slot)) row.write = evidence;
        }
        self.solve();
    }

    // OUT = 后继 IN 的并集，IN = USE ∪ (OUT − DEF)。单变量从假到真只变化一次，
    // 用块内链表传播新增的 IN，分支合流、自环和多块循环都无需猜测迭代上限。
    fn solve(self: *Flow) void {
        const rows = self.rows.items;
        var pending: usize = none;
        for (rows, 0..) |*row, b| {
            if (!row.use()) continue;
            row.live_in = true;
            row.next = pending;
            pending = b;
        }
        while (pending != none) {
            var edge = self.heads.items[pending];
            pending = rows[pending].next;
            while (edge != none) {
                const predecessor = self.edges.items[edge];
                edge = predecessor.next;
                const row = &rows[predecessor.from];
                row.live_out = true;
                if (row.live_in or row.write != null) continue;
                row.live_in = true;
                row.next = pending;
                pending = predecessor.from;
            }
        }
    }
};
