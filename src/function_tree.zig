const std = @import("std");
const W = @import("workspace.zig").Workspace;
const Allocator = std.mem.Allocator;
const Order = std.math.Order;
const max_depth = 3;
const max_prefix = 192;

pub fn enabled(w: *const W) bool {
    return w.groups.tree.active;
}

pub fn toggle(w: *W) void {
    w.groups.tree.active = !enabled(w);
    w.show_notes = false;
    w.filter();
    if (w.current.symbol) |i| w.highlight = std.mem.findScalar(usize, w.matches.items, i) orelse 0;
    w.saved = false;
}

pub fn indent(w: *const W, idx: usize) f32 {
    if (!enabled(w)) return 0;
    return padding(w, w.groups.tree.paths.items[idx].depth);
}

pub fn padding(w: *const W, depth: u8) f32 {
    const levels = depth + @as(u8, @intFromBool(w.groups.members.len != 0));
    return @as(f32, @floatFromInt(levels)) * 12;
}

// 路径只借用当前符号名。保存折叠状态时复制完整前缀，包含分隔符。
const Path = struct {
    prefix: []const u8 = "",
    ends: [max_depth]u8 = @splat(0),
    depth: u8 = 0,

    fn parse(name: []const u8, terminal: bool) Path {
        var result: Path = .{};
        const text = name[0..@min(name.len, max_prefix)];
        const stop = std.mem.findAny(u8, text, "(<\x00\t\r\n") orelse text.len;
        const scoped = std.mem.find(u8, text[0..stop], "::") != null or std.mem.findScalar(u8, text[0..stop], '.') != null;
        var i: usize = 0;
        while (i < stop and result.depth < max_depth) : (i += 1) {
            const len: usize = if (std.mem.startsWith(u8, text[i..stop], "::")) 2 else if (text[i] == '.' or (!scoped and text[i] == '_')) 1 else continue;
            if (i == result.prefix.len) continue;
            const end = i + len;
            if (!terminal and end == name.len) break;
            result.prefix = name[0..end];
            result.ends[result.depth] = @intCast(end);
            result.depth += 1;
            i = end - 1;
        }
        // 普通全局符号共用一个节点。
        if (result.depth == 0) result.depth = 1;
        return result;
    }

    fn key(p: Path, depth: u8) []const u8 {
        return p.prefix[0..p.ends[depth - 1]];
    }

    fn order(a: Path, b: Path) Order {
        for (1..(@min(a.depth, b.depth) + 1)) |i| {
            const cmp = std.mem.order(u8, a.key(@intCast(i)), b.key(@intCast(i)));
            if (cmp != .eq) return cmp;
        }
        return std.math.order(a.depth, b.depth);
    }
};

pub const Fold = struct {
    group: u8,
    prefix: []const u8,

    fn order(a: Fold, b: Fold) Order {
        if (a.group != b.group) return std.math.order(a.group, b.group);
        return std.mem.order(u8, a.prefix, b.prefix);
    }

    fn clone(f: Fold, a: Allocator) !Fold {
        return .{ .group = f.group, .prefix = try a.dupe(u8, f.prefix) };
    }
};

const Entry = struct { fold: Fold, seen: bool = false };

pub const State = struct {
    active: bool = false,
    paths: std.ArrayList(Path) = .empty,
    closed: std.ArrayList(Entry) = .empty,

    pub fn deinit(s: *State, a: Allocator) void {
        s.paths.deinit(a);
        for (s.closed.items) |e| a.free(e.fold.prefix);
        s.closed.deinit(a);
    }

    pub fn save(s: *const State, a: Allocator) ![]const Fold {
        const result = try a.alloc(Fold, s.closed.items.len);
        for (result, s.closed.items) |*out, e| out.* = try e.fold.clone(a);
        return result;
    }

    pub fn restore(s: *State, a: Allocator, folds: []const Fold, groups: usize, n: usize) !void {
        if (folds.len > n *| max_depth) return error.InvalidDatabase;
        try s.closed.ensureTotalCapacity(a, folds.len);
        for (folds, 0..) |f, i| {
            if (f.group > groups or f.prefix.len > max_prefix or Path.parse(f.prefix, true).prefix.len != f.prefix.len) return error.InvalidDatabase;
            if (i > 0 and folds[i - 1].order(f) != .lt) return error.InvalidDatabase;
            s.closed.appendAssumeCapacity(.{ .fold = try f.clone(a) });
        }
    }

    fn index(s: *const State, f: Fold) usize {
        var lo: usize = 0;
        var hi = s.closed.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (s.closed.items[mid].fold.order(f) == .lt) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    fn find(s: *const State, f: Fold) ?usize {
        const i = s.index(f);
        if (i == s.closed.items.len or s.closed.items[i].fold.order(f) != .eq) return null;
        return i;
    }

    // 改名或移动后清掉空分支。按完整清单判断，筛选不会丢失折叠状态。
    pub fn prepare(s: *State, w: *const W) void {
        if (!s.active) return;
        const a = w.engine.gpa;
        s.paths.resize(a, w.functions().len) catch @panic("OOM");
        for (s.paths.items, w.functions(), 0..) |*p, f, i| {
            p.* = Path.parse(w.book.name(f), false);
            if (s.closed.items.len == 0) continue;
            const group = if (w.groups.members.len == 0) 0 else w.groups.members[i];
            for (1..(p.depth + 1)) |depth| {
                if (s.find(.{ .group = group, .prefix = p.key(@intCast(depth)) })) |j| s.closed.items[j].seen = true;
            }
        }
        s.compact(a, null);
    }

    pub fn compact(s: *State, a: Allocator, removed: ?u8) void {
        var n: usize = 0;
        for (s.closed.items) |entry| {
            var f = entry.fold;
            if (if (removed) |id| f.group == id else !entry.seen) {
                a.free(f.prefix);
                continue;
            }
            if (removed) |id| {
                if (f.group > id) f.group -= 1;
            }
            s.closed.items[n] = .{ .fold = f };
            n += 1;
        }
        s.closed.shrinkRetainingCapacity(n);
    }

    pub fn order(s: *const State, lhs: usize, rhs: usize) Order {
        return s.paths.items[lhs].order(s.paths.items[rhs]);
    }

    pub fn label(s: *const State, idx: usize, depth: u8) []const u8 {
        const p = s.paths.items[idx];
        const key = p.key(depth);
        if (key.len == 0) return "全局函数";
        const start = if (depth == 1) 0 else p.ends[depth - 2];
        const len: usize = if (std.mem.endsWith(u8, key, "::")) 2 else 1;
        return key[start .. key.len - len];
    }

    pub fn endOf(s: *const State, rows: []const usize, start: usize, end: usize, depth: u8) usize {
        const key = s.paths.items[rows[start]].key(depth);
        var i = start + 1;
        while (i < end) : (i += 1) {
            const p = s.paths.items[rows[i]];
            if (p.depth < depth or !std.mem.eql(u8, key, p.key(depth))) break;
        }
        return i;
    }

    pub fn folded(s: *const State, group: u8, idx: usize, depth: u8) bool {
        return s.find(.{ .group = group, .prefix = s.paths.items[idx].key(depth) }) != null;
    }

    pub fn hidden(s: *const State, group: u8, idx: usize) bool {
        if (!s.active or s.closed.items.len == 0) return false;
        for (1..(s.paths.items[idx].depth + 1)) |depth| {
            if (s.folded(group, idx, @intCast(depth))) return true;
        }
        return false;
    }

    pub fn flip(s: *State, a: Allocator, group: u8, idx: usize, depth: u8) void {
        const f: Fold = .{ .group = group, .prefix = s.paths.items[idx].key(depth) };
        if (s.find(f)) |i| {
            a.free(s.closed.orderedRemove(i).fold.prefix);
        } else {
            s.closed.insert(a, s.index(f), .{ .fold = f.clone(a) catch @panic("OOM") }) catch @panic("OOM");
        }
    }

    pub fn expand(s: *State, a: Allocator, group: u8, idx: usize) bool {
        if (!s.active or s.closed.items.len == 0) return false;
        var changed = false;
        const p = s.paths.items[idx];
        for (1..(p.depth + 1)) |depth| {
            if (s.find(.{ .group = group, .prefix = p.key(@intCast(depth)) })) |i| {
                a.free(s.closed.orderedRemove(i).fold.prefix);
                changed = true;
            }
        }
        return changed;
    }
};
