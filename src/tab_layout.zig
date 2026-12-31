const std = @import("std");

pub const limit = 32;
pub const capacity = limit * 2 - 1;
const max_links = limit / 2;
pub const Zone = enum { left, right, top, bottom, center };

// 旧版只保存对照页占比。
pub const Pair = struct {
    peer: usize,
    first: bool,
    stacked: bool,
    ratio: f32 = 0.45,
};

pub fn bit(id: usize) u32 {
    return @as(u32, 1) << @intCast(id);
}

pub fn all(len: usize) u32 {
    return if (len == limit) std.math.maxInt(u32) else bit(len) - 1;
}

// 前序存储。分支的 mask 为零，叶子按全局标签顺序显示。
pub const Node = struct {
    mask: u32 = 0,
    front: usize = 0,
    // 旧布局都在 A 组，0 表示独立。分支不参与同步。
    link: u8 = 1,
    stacked: bool = false,
    ratio: f32 = 0.5,

    pub fn contains(n: Node, id: usize) bool {
        return n.mask & bit(id) != 0;
    }

    fn discard(n: *Node, id: usize) void {
        n.mask &= ~bit(id);
        if (n.front == id and n.mask != 0) {
            const after = n.mask & ~(bit(id) - 1);
            n.front = if (after != 0) @ctz(after) else 31 - @as(usize, @clz(n.mask));
        }
    }
};

pub fn validate(nodes: []const Node, len: usize, active: usize) !void {
    if (len > limit or active >= len or nodes.len > len * 2 - 1) return error.InvalidDatabase;
    var pending: usize = 1;
    var seen: u32 = 0;
    for (nodes) |n| {
        if (pending == 0 or n.link > max_links or !(n.ratio >= 0.05 and n.ratio <= 0.95)) return error.InvalidDatabase;
        if (n.mask == 0) {
            pending += 1;
            continue;
        }
        if (n.front >= len or !n.contains(n.front) or seen & n.mask != 0) return error.InvalidDatabase;
        if (n.contains(active) and n.front != active) return error.InvalidDatabase;
        seen |= n.mask;
        pending -= 1;
    }
    if (pending != 0 or seen != all(len)) return error.InvalidDatabase;
}

pub fn moved(idx: usize, from: usize, to: usize) usize {
    if (idx == from) return to;
    if (idx > from and idx <= to) return idx - 1;
    if (idx >= to and idx < from) return idx + 1;
    return idx;
}

pub const Layout = struct {
    nodes: [capacity]Node = @splat(.{ .mask = 1 }),
    count: usize = 1,

    pub fn restore(self: *Layout, nodes: []const Node, pair: ?Pair, len: usize, active: usize) void {
        if (nodes.len != 0) {
            @memcpy(self.nodes[0..nodes.len], nodes);
            self.count = nodes.len;
            self.pruneLinks();
            return;
        }
        self.merge(len, active);
        if (pair) |p| {
            const zone: Zone = if (p.stacked) (if (p.first) .top else .bottom) else if (p.first) .left else .right;
            self.place(p.peer, active, zone);
            self.nodes[0].ratio = if (p.first) p.ratio else 1 - p.ratio;
        }
    }

    pub fn merge(self: *Layout, len: usize, active: usize) void {
        self.count = 1;
        self.nodes[0] = .{ .mask = all(len), .front = active };
    }

    pub fn group(self: *const Layout, id: usize) usize {
        for (self.nodes[0..self.count], 0..) |n, i| if (n.contains(id)) return i;
        unreachable;
    }

    pub fn fronts(self: *const Layout, link: ?u8) u32 {
        var mask: u32 = 0;
        for (self.nodes[0..self.count]) |n| {
            if (n.mask != 0 and (link == null or n.link == link.?)) mask |= bit(n.front);
        }
        return mask;
    }

    // 成员不足两个的组解散，避免复用组号时带入旧窗格。
    fn pruneLinks(self: *Layout) void {
        if (self.count == 1) {
            self.nodes[0].link = 1;
            return;
        }
        var counts: [max_links + 1]u8 = @splat(0);
        for (self.nodes[0..self.count]) |n| {
            if (n.mask != 0) counts[n.link] += 1;
        }
        for (self.nodes[0..self.count]) |*n| {
            if (n.mask != 0 and counts[n.link] == 1) n.link = 0;
        }
    }

    // 选择只在对话框内用前台标签表示，保存时组号跟随叶子。
    pub fn setLinks(self: *Layout, selected: u32) void {
        for (self.nodes[0..self.count]) |*n| {
            if (n.mask != 0 and selected & bit(n.front) != 0) n.link = 0;
        }
        self.pruneLinks();
        if (@popCount(selected) < 2) return;
        var link: u8 = 1;
        while (self.fronts(link) != 0) link += 1;
        for (self.nodes[0..self.count]) |*n| {
            if (n.mask != 0 and selected & bit(n.front) != 0) n.link = link;
        }
    }

    pub fn focus(self: *Layout, id: usize) void {
        self.nodes[self.group(id)].front = id;
    }

    pub fn add(self: *Layout, beside: usize, id: usize) void {
        const n = &self.nodes[self.group(beside)];
        n.mask |= bit(id);
        n.front = id;
    }

    fn erase(self: *Layout, index: usize) void {
        self.count -= 1;
        std.mem.copyForwards(Node, self.nodes[index..self.count], self.nodes[index + 1 .. self.count + 1]);
    }

    // 最后一页移走后，兄弟子树直接顶替父节点。
    fn detach(self: *Layout, id: usize) usize {
        const index = self.group(id);
        const n = &self.nodes[index];
        n.discard(id);
        if (n.mask != 0) return n.front;
        var parent = index;
        var subtrees: usize = 0;
        while (parent != 0) {
            parent -= 1;
            if (self.nodes[parent].mask != 0) {
                subtrees += 1;
            } else {
                if (subtrees < 2) break;
                subtrees -= 1;
            }
        }
        self.erase(index);
        self.erase(parent);
        for (self.nodes[parent..self.count]) |sibling| if (sibling.mask != 0) return sibling.front;
        unreachable;
    }

    pub fn close(self: *Layout, id: usize) usize {
        const next = self.detach(id);
        self.pruneLinks();
        const low = bit(id) - 1;
        for (self.nodes[0..self.count]) |*n| {
            n.mask = (n.mask & low) | ((n.mask & ~low) >> 1);
            if (n.front > id) n.front -= 1;
        }
        return next - @as(usize, @intFromBool(next > id));
    }

    pub fn reorder(self: *Layout, from: usize, to: usize) void {
        for (self.nodes[0..self.count]) |*n| {
            if (n.mask == 0) continue;
            var mask = n.mask;
            n.mask = 0;
            while (mask != 0) : (mask &= mask - 1) n.mask |= bit(moved(@ctz(mask), from, to));
            n.front = moved(n.front, from, to);
        }
    }

    pub fn place(self: *Layout, from: usize, target: usize, zone: Zone) void {
        const others = self.nodes[self.group(target)].mask & ~bit(from);
        if (others == 0) return;
        const anchor: usize = @ctz(others);
        const src = self.nodes[self.group(from)];
        if (zone == .center and src.contains(target)) return self.focus(from);
        _ = self.detach(from);
        if (zone == .center) {
            self.add(anchor, from);
            self.pruneLinks();
            return;
        }
        const index = self.group(anchor);
        const old = self.nodes[index];
        std.mem.copyBackwards(Node, self.nodes[index + 3 .. self.count + 2], self.nodes[index + 1 .. self.count]);
        self.count += 2;
        const first = zone == .left or zone == .top;
        self.nodes[index] = .{ .stacked = zone == .top or zone == .bottom };
        // 移动整个窗格保留原组；新拆出的窗格继承落点的组。
        const leaf: Node = .{ .mask = bit(from), .front = from, .link = if (src.mask == bit(from)) src.link else old.link };
        self.nodes[index + 1] = if (first) leaf else old;
        self.nodes[index + 2] = if (first) old else leaf;
    }
};
