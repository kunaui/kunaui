const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const calls = @import("calls.zig");
const v = @import("style.zig");
const C = ui.Context;
const Allocator = std.mem.Allocator;
const Span = calls.Span;
const Query = @import("call_filter.zig").Query;

const Direction = enum { incoming, outgoing };

// 直接递归在双向索引里单独存放，在树中作为最后一个子节点。
const Children = struct {
    links: []const Span,
    recursive: Span,

    fn of(w: *const W, address: u64, direction: Direction) Children {
        const n = w.calls.nodes.getPtr(address).?;
        const span = if (direction == .incoming) n.callers else n.callees;
        return .{ .links = w.calls.links[span.start..][0..span.len], .recursive = n.recursive };
    }

    fn count(self: Children) usize {
        return self.links.len + @intFromBool(self.recursive.len != 0);
    }

    fn at(self: Children, i: usize) Span {
        return if (i < self.links.len) self.links[i] else self.recursive;
    }
};

const Row = struct {
    index: usize,
    address: u64,
    sites: Span,
    depth: usize,
    guides: u16,
    children: usize,
    expanded: bool,
    cycle: bool,
    last: bool,
};

const Visible = struct {
    index: usize,
    matched: bool,
    depth: u4,
    guides: u16 = 0,
    last: bool = false,
};

const Cursor = struct {
    children: Children,
    next: usize = 0,
    start: usize = 0,
};
// 只保存展开分支覆盖的行区间。高扇出函数的子节点直接从索引按需读取。
const Branch = struct { first: usize, last: usize, address: u64, last_sibling: bool };
const Tree = struct {
    branches: std.ArrayList(Branch) = .empty,
    visible: std.ArrayList(Visible) = .empty,
    hits: usize = 0,
    length: usize = 0,
    reset_scroll: bool = true,

    fn deinit(self: *Tree, a: Allocator) void {
        self.branches.deinit(a);
        self.visible.deinit(a);
    }

    // 只遍历已展开的行，退出分支时剔除没有命中后代的祖先。
    fn scan(self: *Tree, w: *const W, c: *C, direction: Direction, query: Query) void {
        const rows = &self.visible;
        rows.clearRetainingCapacity();
        self.hits = 0;
        var parents: std.ArrayList(Cursor) = .empty;
        var cursor = Cursor{ .children = Children.of(w, w.current.address, direction) };
        var branch: usize = 0;
        var index: usize = 0;
        while (true) {
            if (cursor.next == cursor.children.count()) {
                if (parents.items.len == 0) break;
                if (rows.items.len == cursor.start and !rows.items[cursor.start - 1].matched) _ = rows.pop();
                cursor = parents.pop().?;
                continue;
            }
            const sites = cursor.children.at(cursor.next);
            cursor.next += 1;
            const matched = query.matches(w, sites, direction == .incoming);
            const expanded = branch < self.branches.items.len and self.branches.items[branch].first == index;
            if (matched) self.hits += 1;
            if (matched or expanded) {
                rows.append(w.engine.gpa, .{ .index = index, .matched = matched, .depth = @intCast(@min(15, parents.items.len + 1)) }) catch @panic("OOM");
            }
            if (expanded) {
                const address = self.branches.items[branch].address;
                parents.append(c.alloc(), cursor) catch @panic("OOM");
                cursor = .{ .children = Children.of(w, address, direction), .start = rows.items.len };
                branch += 1;
            }
            index += 1;
        }
        // 从末行向上重算可见兄弟的连线，折叠仍使用原始行号。
        var levels: u16 = 0;
        var i = rows.items.len;
        while (i > 0) {
            i -= 1;
            const row = &rows.items[i];
            const level = @as(u16, 1) << row.depth;
            row.last = levels & level == 0;
            row.guides = levels & (level - 1);
            levels = row.guides | level;
        }
    }
    fn reset(self: *Tree, count: usize) void {
        self.branches.clearRetainingCapacity();
        self.length = count;
        self.reset_scroll = true;
    }

    fn resolve(self: *const Tree, w: *const W, direction: Direction, index: usize) Row {
        var parent = w.current.address;
        var depth: usize = 1;
        var rails: u16 = 0;
        var child = index;
        var skip: usize = 0;
        var expanded = false;
        for (self.branches.items) |b| {
            if (b.first >= index) {
                expanded = b.first == index;
                break;
            }
            if (b.first < skip) continue;
            if (b.last < index) {
                // 跳过前面兄弟节点的整个子树。
                child -= b.last - b.first;
                skip = b.last + 1;
            } else {
                parent = b.address;
                if (!b.last_sibling and depth < @bitSizeOf(u16)) rails |= @as(u16, 1) << @intCast(depth);
                depth += 1;
                child = index - b.first - 1;
            }
        }
        const siblings = Children.of(w, parent, direction);
        const sites = siblings.at(child);
        const call = w.calls.source[sites.start];
        const address = if (direction == .incoming) call.from else call.to;
        // 仅祖先构成循环，同一函数可在不同路径上独立展开。
        var cycle = address == w.current.address;
        for (self.branches.items) |b| {
            if (b.first >= index or cycle) break;
            if (b.last >= index and b.address == address) cycle = true;
        }
        return .{
            .index = index,
            .address = address,
            .sites = sites,
            .depth = depth,
            .guides = rails,
            .children = if (cycle) 0 else Children.of(w, address, direction).count(),
            .expanded = expanded,
            .cycle = cycle,
            .last = child + 1 == siblings.count(),
        };
    }

    fn toggle(self: *Tree, a: Allocator, row: Row) !void {
        const list = &self.branches;
        const index = row.index;
        var pos: usize = 0;
        while (pos < list.items.len and list.items[pos].first < index) pos += 1;
        if (row.expanded) {
            const last = list.items[pos].last;
            const removed = last - index;
            var end = pos + 1;
            while (end < list.items.len and list.items[end].first <= last) end += 1;
            std.mem.copyForwards(Branch, list.items[pos..], list.items[end..]);
            list.items.len -= end - pos;
            for (list.items) |*b| {
                if (b.first > index) b.first -= removed;
                if (b.last >= index) b.last -= removed;
            }
            self.length -= removed;
        } else {
            try list.insert(a, pos, .{ .first = index, .last = index + row.children, .address = row.address, .last_sibling = row.last });
            for (list.items, 0..) |*b, i| {
                if (i == pos) continue;
                if (b.first > index) b.first += row.children;
                if (b.last >= index) b.last += row.children;
            }
            self.length += row.children;
        }
    }
};

pub const State = struct {
    root: ?u64 = null,
    direction: Direction = .outgoing,
    incoming: Tree = .{},
    outgoing: Tree = .{},
    failed: bool = false,

    pub fn deinit(self: *State, a: Allocator) void {
        self.incoming.deinit(a);
        self.outgoing.deinit(a);
    }
};

const Action = union(enum) { toggle: Row, jump: u64, root: u64, sites: Span };
const pitch = 56;

fn tab(c: *C, title: []const u8, count: usize, filtered: ?*const Tree, color: ui.Color, active: bool) bool {
    ui.key(c, title);
    const box = ui.div(c).row().h(32).px(9).gap(6).itemsCenter().rounded(7).bg(if (active) color.alpha(0.13) else v.panel).hover(v.hover).control();
    defer box.end();
    v.text(c, title, 13, if (active) color else v.muted);
    const caption = if (filtered) |t| c.print("{d}/{d}", .{ t.hits, t.length }) else c.print("{d}", .{count});
    v.mono(c, caption, 12, if (active) color else v.faint);
    return box.clicked();
}

fn function(w: *W, c: *C, address: u64, color: ui.Color) bool {
    const title = calls.name(w, c, address);
    const caption = c.print("跳转到 {s} · 0x{x}", .{ title, address });
    const box = ui.div(c).column().w(0).grow().h(47).px(6).justifyCenter().gap(3).rounded(6).hover(v.hover).clip().control().tooltip(caption, .{});
    defer box.end();
    ui.text(c, title, .{ .mono = true, .size = 13, .weight = .semibold, .color = v.ink, .truncate = .ellipsis });
    ui.text(c, c.print("0x{x}", .{address}), .{ .mono = true, .size = 12, .color = color, .truncate = .ellipsis });
    return box.clicked();
}

fn guides(c: *C, row: Row, visible: ?Visible, compact: bool, color: ui.Color) void {
    const levels: usize = if (compact) 3 else 10;
    const step: f32 = if (compact) 10 else 18;
    const width = @as(f32, @floatFromInt(@min(row.depth, levels))) * step;
    const cv = ui.canvas(c, .{ .width = .{ .px = width }, .height = .{ .px = pitch } });
    const x = width - step * 0.62;
    const mid = pitch / 2;
    const stroke = ui.Stroke{ .color = color.alpha(0.5), .width = 1.4 };
    const rails = if (visible) |item| item.guides else row.guides;
    const last = if (visible) |item| item.last else row.last;
    for (1..@min(row.depth, levels)) |level| {
        if (rails & (@as(u16, 1) << @intCast(level)) == 0) continue;
        const rail = (@as(f32, @floatFromInt(level)) - 0.62) * step;
        cv.line(.{ .x = rail, .y = 0 }, .{ .x = rail, .y = pitch }, stroke);
    }
    cv.line(.{ .x = x, .y = 0 }, .{ .x = x, .y = if (last) mid else pitch }, stroke);
    cv.line(.{ .x = x, .y = mid }, .{ .x = width, .y = mid }, stroke);
    if (row.depth > levels) v.mono(c, c.print("{d}", .{row.depth}), 11, v.faint);
}

fn drawRow(w: *W, c: *C, row: Row, visible: ?Visible, compact: bool, color: ui.Color) ?Action {
    const call = w.calls.source[row.sites.start];
    const highlight = visible != null and visible.?.matched;
    ui.keyInt(c, row.index);
    const box = ui.div(c).row().wFull().h(pitch).itemsCenter().pl(if (compact) 4 else 12).pr(8).gap(3).clip().bg(if (highlight) color.alpha(0.1) else if (row.expanded) v.panel else v.bg);
    defer box.end();
    guides(c, row, visible, compact, color);
    var action: ?Action = null;
    if (row.children > 0) {
        const hint = c.print("{s} · {d} 个函数", .{ if (row.expanded) "收起" else "展开", row.children });
        const button = ui.div(c).row().h(34).px(6).gap(4).itemsCenter().rounded(6).bg(v.elevated).hover(v.hover).control().tooltip(hint, .{});
        defer button.end();
        ui.icon(c, if (row.expanded) "chevron.down" else "chevron.right", .{ .size = 12, .color = color });
        v.text(c, if (row.expanded) "收起" else "展开", 12, color);
        if (!compact) v.mono(c, c.print("{d}", .{row.children}), 11, v.muted);
        if (button.clicked()) action = .{ .toggle = row };
    } else {
        const tag = ui.div(c).w(52).h(32).center();
        defer tag.end();
        if (row.cycle) v.text(c, if (call.from == call.to) "递归" else "循环", 12, v.gold) else v.text(c, "末端", 12, v.faint);
    }
    if (function(w, c, row.address, color)) action = .{ .jump = row.address };
    if (row.address != w.current.address) {
        if (v.tool(c, "arrow.triangle.branch", "设为根函数", true)) action = .{ .root = row.address };
    }
    const single = row.sites.len == 1;
    const hint = if (single) c.print("跳转到调用点 0x{x}", .{call.site}) else "选择调用点";
    const sites = ui.div(c).row().h(34).px(8).minW(72).center().gap(5).rounded(6).bg(v.elevated).hover(v.hover).control().tooltip(hint, .{});
    defer sites.end();
    if (single) {
        if (!compact) v.text(c, "调用点", 12, v.muted);
        v.mono(c, c.print("0x{x}", .{call.site}), 12, v.mint);
    } else {
        v.text(c, c.print("{d} 处", .{row.sites.len}), 12, v.mint);
        ui.icon(c, "chevron.right", .{ .size = 12, .color = v.mint });
    }
    if (sites.clicked()) action = .{ .sites = row.sites };
    return action;
}

pub fn view(w: *W, c: *C) void {
    const s = &w.calls.tree_state;
    const root = w.current.address;
    const incoming = Children.of(w, root, .incoming).count();
    const outgoing = Children.of(w, root, .outgoing).count();
    if (s.root != root) {
        s.root = root;
        s.direction = if (outgoing != 0) .outgoing else .incoming;
        s.incoming.reset(incoming);
        s.outgoing.reset(outgoing);
        s.failed = false;
    }
    const filter = &w.calls.filter;
    const query = filter.query();
    if (filter.dirty) {
        if (query) |q| {
            s.incoming.scan(w, c, .incoming, q);
            s.outgoing.scan(w, c, .outgoing, q);
        }
        s.incoming.reset_scroll = true;
        s.outgoing.reset_scroll = true;
        filter.dirty = false;
    }
    ui.key(c, "call_tree");
    const body = ui.div(c).column().wFull().grow().clip();
    defer body.end();
    c.node(body.index).layout_dependent = true;
    const width = if (c.rects.get(body.id())) |rect| rect.w else c.size.w;
    const compact = width < 560;
    {
        const current = if (s.direction == .incoming) &s.incoming else &s.outgoing;
        const header = ui.div(c).row().wFull().h(54).px(12).gap(7).itemsCenter();
        defer header.end();
        v.text(c, "根函数", 12, v.mint);
        if (function(w, c, root, v.mint)) {
            c.focusId(0);
            return w.jumpAddress(root);
        }
        if (current.branches.items.len != 0 and v.button(c, "", "全部收起", "", false)) {
            current.reset(if (s.direction == .incoming) incoming else outgoing);
            if (query) |q| current.scan(w, c, s.direction, q);
        }
    }
    const bar = ui.div(c).row().wFull().h(42).px(8).gap(4).itemsCenter().bg(v.panel).clip();
    if (tab(c, "调用者", incoming, if (query != null) &s.incoming else null, v.blue, s.direction == .incoming)) s.direction = .incoming;
    if (tab(c, "被调用者", outgoing, if (query != null) &s.outgoing else null, v.purple, s.direction == .outgoing)) s.direction = .outgoing;
    const callers = s.direction == .incoming;
    const tree = if (callers) &s.incoming else &s.outgoing;
    bar.end();
    v.rule(c);
    if (s.failed) v.text(c, "内存不足，无法展开分支", 12, v.red);
    const count = if (query != null) tree.visible.items.len else tree.length;
    if (count == 0) {
        const empty = ui.div(c).column().wFull().grow().center();
        defer empty.end();
        return v.text(c, if (tree.length != 0) "没有匹配的调用关系" else if (callers) "暂无调用者" else "未调用其他函数", 13, v.faint);
    }
    ui.key(c, @tagName(s.direction));
    var list = ui.list(c, .{ .count = count, .row_height = pitch, .scroll_to = if (tree.reset_scroll) 0 else null });
    defer list.end();
    tree.reset_scroll = false;
    while (list.next()) |index| {
        const visible = if (query != null) tree.visible.items[index] else null;
        const row = tree.resolve(w, s.direction, if (visible) |item| item.index else index);
        const action = drawRow(w, c, row, visible, compact, if (callers) v.blue else v.purple) orelse continue;
        c.focusId(0);
        s.failed = false;
        switch (action) {
            .toggle => |item| {
                tree.toggle(w.engine.gpa, item) catch {
                    s.failed = true;
                };
                if (query) |q| tree.scan(w, c, s.direction, q);
            },
            .sites => |sites| calls.openSites(w, sites),
            .jump => |address| w.jumpAddress(address),
            .root => |address| w.navigate(.{ .kind = .calls, .address = address, .symbol = w.calls.nodes.getPtr(address).?.symbol }),
        }
        break;
    }
}
