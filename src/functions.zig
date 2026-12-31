const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const v = @import("style.zig");
const filters = @import("function_filters.zig");
const nav = @import("function_nav.zig");

const Key = enum { address, name, size };

pub const Order = struct {
    key: Key = .address,
    descending: bool = false,
};

fn less(w: *const W, lhs: usize, rhs: usize) bool {
    if (w.groups.members.len != 0 and w.groups.members[lhs] != w.groups.members[rhs]) return w.groups.rank(lhs) < w.groups.rank(rhs);
    if (w.groups.tree.active) {
        const branch = w.groups.tree.order(lhs, rhs);
        if (branch != .eq) return branch == .lt;
    }
    const a = w.functions()[lhs];
    const b = w.functions()[rhs];
    const order = switch (w.order.key) {
        .address => std.math.order(a.address, b.address),
        .name => std.ascii.orderIgnoreCase(w.book.name(a), w.book.name(b)),
        .size => std.math.order(a.size, b.size),
    };
    if (order == .eq) return if (a.address == b.address) lhs < rhs else a.address < b.address;
    return order == (if (w.order.descending) std.math.Order.gt else .lt);
}

pub const Query = struct {
    text: []const u8,
    address: bool,

    pub fn init(text: []const u8) Query {
        const tail = if (std.ascii.startsWithIgnoreCase(text, "0x")) text[2..] else if (std.ascii.startsWithIgnoreCase(text, "x")) text[1..] else text;
        const address = tail.len <= 16 and for (tail) |ch| {
            if (!std.ascii.isHex(ch)) break false;
        } else true;
        return .{ .text = text, .address = address };
    }

    fn matches(q: Query, w: *const W, i: usize) bool {
        const f = w.functions()[i];
        if (q.text.len == 0 or std.ascii.findIgnoreCase(f.name, q.text) != null) return true;
        const book = &w.book;
        if (book.hasLabels() or book.objc != null or book.cpp != null) {
            const name = book.name(f);
            if (name.ptr != f.name.ptr and std.ascii.findIgnoreCase(name, q.text) != null) return true;
            if (book.managed.methods.len != 0 and book.managed.matching(f.address, q.text) != null) return true;
        }
        if (!q.address) return false;
        var buf: [18]u8 = undefined;
        const hex = std.fmt.bufPrint(&buf, "0x{x}", .{f.address}) catch unreachable;
        return std.ascii.findIgnoreCase(hex, q.text) != null;
    }

    pub fn matchesBase(q: Query, w: *const W, idx: usize) bool {
        return w.review.includes(idx) and w.colors.includes(idx) and q.matches(w, idx);
    }
};

// 只保存编号。改名、换组或切换筛选条件时重建候选集。
pub const Search = struct {
    base: std.ArrayList(usize) = .empty,
    previous: std.ArrayList(u8) = .empty,

    pub fn deinit(s: *Search, a: std.mem.Allocator) void {
        s.base.deinit(a);
        s.previous.deinit(a);
    }
};

pub fn refine(w: *W) void {
    const s = &w.function_search;
    const a = w.engine.gpa;
    const q = Query.init(std.mem.trim(u8, w.query.text(), " \t"));
    if (q.text.len == 0) {
        if (s.previous.items.len != 0) std.mem.swap(std.ArrayList(usize), &s.base, &w.matches);
        s.base.clearRetainingCapacity();
    } else {
        // 加字时原地压缩。删字或替换时复用已排序的完整集合。
        const narrow = s.previous.items.len != 0 and std.ascii.findIgnoreCase(q.text, s.previous.items) != null;
        if (s.previous.items.len == 0) std.mem.swap(std.ArrayList(usize), &s.base, &w.matches);
        const candidates = if (narrow) w.matches.items else s.base.items;
        w.matches.items.len = 0;
        for (candidates) |i| {
            if (!q.matches(w, i)) {
                w.multi.exclude(i);
                continue;
            }
            w.matches.append(a, i) catch @panic("OOM");
        }
    }
    s.previous.clearRetainingCapacity();
    s.previous.appendSlice(a, q.text) catch @panic("OOM");
    w.highlight = 0;
    w.reveal = true;
    w.groups.arrange(w);
}

pub fn rebuild(w: *W) void {
    const s = &w.function_search;
    if (s.previous.items.len != 0) std.mem.swap(std.ArrayList(usize), &s.base, &w.matches);
    s.previous.clearRetainingCapacity();
    w.matches.clearRetainingCapacity();
    const active = w.criteria.active.count() != 0;
    if (w.matches.capacity == 0 and !active and w.review.filter == null and w.colors.filter == null) w.matches.ensureTotalCapacityPrecise(w.engine.gpa, w.functions().len) catch @panic("OOM");
    var matcher = filters.Matcher.init(w, &w.criteria.active);
    defer matcher.deinit(w.engine.gpa);
    for (0..w.functions().len) |i| {
        if (!w.review.includes(i) or !w.colors.includes(i) or (active and !matcher.includes(w, i))) {
            w.multi.exclude(i);
            continue;
        }
        w.matches.append(w.engine.gpa, i) catch @panic("OOM");
    }
    w.groups.tree.prepare(w);
    const rows = w.matches.items;
    if (!std.sort.isSorted(usize, rows, w, less)) std.mem.sortUnstable(usize, rows, w, less);
    refine(w);
}

fn position(w: *const W, idx: usize) ?usize {
    const rows = w.matches.items;
    // 新建函数还没有树路径，先让调用方重建索引。
    if (w.groups.tree.active and idx >= w.groups.tree.paths.items.len) return null;
    var lo: usize = 0;
    var hi = rows.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (rows[mid] == idx) return mid;
        if (less(w, rows[mid], idx)) lo = mid + 1 else hi = mid;
    }
    return null;
}

pub fn reveal(w: *W, idx: usize) void {
    // 跳转时只取消挡住目标的筛选条件。
    w.highlight = position(w, idx) orelse blk: {
        if (!w.review.includes(idx)) w.review.filter = null;
        if (!w.colors.includes(idx)) w.colors.filter = null;
        filters.reveal(w, idx);
        if (!Query.init(std.mem.trim(u8, w.query.text(), " \t")).matches(w, idx)) w.query.clear();
        w.filter();
        break :blk position(w, idx).?;
    };
    w.groups.expand(w, idx);
    w.reveal = true;
}

pub fn controls(w: *W, c: *ui.Context) void {
    const bar = ui.div(c).row().wFull().h(34).px(6).itemsCenter().gap(2);
    defer bar.end();
    for ([_]Key{ .address, .name, .size }, [_][]const u8{ "地址", "名称", "大小" }) |key, label| {
        const active = w.order.key == key;
        ui.key(c, label);
        const item = ui.div(c).row().w(if (active) 10 else 0).grow().h(28).center().gap(1).rounded(4).hover(v.hover).control();
        defer item.end();
        v.text(c, label, 12, if (active) v.ink else v.muted);
        if (active) ui.icon(c, if (w.order.descending) "chevron.down" else "chevron.up", .{ .size = 10, .color = v.accent });
        if (item.clicked()) {
            const focused = w.listing.sidebar and w.matches.items.len != 0;
            const target = if (focused) w.matches.items[w.highlight] else w.current.symbol;
            c.focusId(if (focused) w.listing.functions.list_id else 0);
            w.order = .{ .key = key, .descending = if (active) !w.order.descending else key == .size };
            rebuild(w);
            if (target) |i| w.highlight = position(w, i) orelse 0;
            w.saved = false;
        }
    }
    @import("review.zig").control(w, c);
    {
        const n = w.criteria.active.count();
        const button = ui.div(c).row().w(40).h(25).center().rounded(5).bg(if (n != 0) v.selected else v.elevated).hover(v.hover).control().tooltip(w.keys.tip(c, "函数筛选", .function_filters), .{});
        defer button.end();
        v.text(c, if (n != 0) c.print("筛选 {d}", .{n}) else "筛选", 12, if (n != 0) v.mint else v.muted);
        if (button.clicked()) w.openDialog(.function_filters);
    }
    const enabled = w.groups.height > w.groups.spans.items.len;
    const all = ui.div(c).row().w(34).h(28).center().rounded(4).hover(if (enabled) v.hover else v.panel).control().tooltip(w.keys.tip(c, "全选可见函数 · Ctrl 单击切换 · Shift 连选 · 复制", .copy), .{});
    defer all.end();
    v.text(c, "全选", 12, if (enabled) v.muted else v.faint);
    if (enabled and all.clicked()) nav.selectAll(w, c);
}
