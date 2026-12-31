const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const kuna = @import("kuna.zig");
const v = @import("style.zig");
const tree = @import("call_tree.zig");
const C = ui.Context;
const Allocator = std.mem.Allocator;
const relation_minimap = @import("relation_minimap.zig");

pub const Span = struct {
    start: usize = 0,
    len: usize = 0,

    fn append(self: *Span, links: []Span, sites: Span) void {
        links[self.start + self.len] = sites;
        self.len += 1;
    }
};

const Node = struct {
    symbol: ?usize = null,
    callers: Span = .{},
    callees: Span = .{},
    recursive: Span = .{},
};

// 同一对函数的调用点在快照中连续存放。
fn group(calls: []const kuna.Call, first: usize) Span {
    const a = calls[first];
    var end = first + 1;
    while (end < calls.len and calls[end].from == a.from and calls[end].to == a.to) end += 1;
    return .{ .start = first, .len = end - first };
}

pub const State = struct {
    nodes: std.AutoHashMapUnmanaged(u64, Node) = .empty,
    links: []Span = &.{},
    source: []const kuna.Call = &.{},
    center: ?u64 = null,
    picker: ?Span = null,
    show_tree: bool = false,
    tree_state: tree.State = .{},
    filter: @import("call_filter.zig").Filter = .{},

    pub fn editing(self: *const State, c: *C) bool {
        return c.focus != 0 and c.focus == self.filter.input.last_id;
    }

    pub fn focusFilter(self: *State) void {
        self.picker = null;
        self.filter.input.focus();
        self.filter.input.want_selection = .{ 0, self.filter.input.text().len };
    }

    pub fn invalidateFilter(self: *State) void {
        self.filter.dirty = true;
    }

    // 旧库补建索引时清理借用的调用记录。
    pub fn invalidate(w: *@import("workspace.zig").Workspace) void {
        const tree_mode = w.calls.show_tree;
        w.calls.reset(w.engine.gpa);
        w.calls.show_tree = tree_mode;
        w.paths.deinit(w.engine.gpa);
        w.paths = .{};
    }

    pub fn deinit(self: *State, gpa: Allocator) void {
        self.filter.deinit(gpa);
        self.tree_state.deinit(gpa);
        self.nodes.deinit(gpa);
        gpa.free(self.links);
    }

    pub fn reset(self: *State, gpa: Allocator) void {
        self.deinit(gpa);
        self.* = .{};
    }

    fn node(self: *State, gpa: Allocator, address: u64) !*Node {
        const entry = try self.nodes.getOrPut(gpa, address);
        if (!entry.found_existing) entry.value_ptr.* = .{};
        return entry.value_ptr;
    }

    // 一次统计、一次填表，切换中心时复用双向索引。
    pub fn prepare(self: *State, gpa: Allocator, calls: []const kuna.Call, functions: []const kuna.Function) !void {
        if (self.source.ptr == calls.ptr and self.source.len == calls.len) return;
        // 加载快照时保留用户在等待期间选定的视图。
        const show_tree = self.show_tree;
        const focus = self.filter.input.want_focus;
        self.reset(gpa);
        self.show_tree = show_tree;
        if (focus) self.focusFilter();
        errdefer {
            self.reset(gpa);
            self.show_tree = show_tree;
        }
        var i: usize = 0;
        while (i < calls.len) {
            const call = calls[i];
            const sites = group(calls, i);
            const from = try self.node(gpa, call.from);
            if (call.from == call.to) {
                from.recursive = sites;
            } else {
                from.callees.len += 1;
                (try self.node(gpa, call.to)).callers.len += 1;
            }
            i += sites.len;
        }
        for (functions, 0..) |f, index| {
            const n = self.nodes.getPtr(f.address) orelse continue;
            if (n.symbol == null) n.symbol = index;
        }
        var total: usize = 0;
        var it = self.nodes.valueIterator();
        while (it.next()) |n| {
            n.callers.start = total;
            total += n.callers.len;
            n.callers.len = 0;
            n.callees.start = total;
            total += n.callees.len;
            n.callees.len = 0;
        }
        self.links = try gpa.alloc(Span, total);
        i = 0;
        while (i < calls.len) {
            const call = calls[i];
            const sites = group(calls, i);
            if (call.from != call.to) {
                self.nodes.getPtr(call.from).?.callees.append(self.links, sites);
                self.nodes.getPtr(call.to).?.callers.append(self.links, sites);
            }
            i += sites.len;
        }
        self.source = calls;
    }
};

pub fn showTree(w: *W) void {
    w.calls.show_tree = true;
    w.calls.picker = null;
    w.switchTo(.calls);
}

pub fn showGraph(w: *W) void {
    w.calls.show_tree = false;
    w.calls.picker = null;
    w.switchTo(.calls);
}

pub fn name(w: *const W, c: *C, address: u64) []const u8 {
    if (w.calls.nodes.getPtr(address).?.symbol) |i| return w.book.name(w.functions()[i]);
    const alias = w.book.codeLabel(address, "");
    return if (alias.len != 0) alias else c.print("sub_{x}", .{address});
}

fn label(c: *C, text: []const u8, size: f32, color: ui.Color) void {
    ui.text(c, text, .{ .size = size, .weight = .semibold, .mono = true, .color = color, .truncate = .ellipsis });
}

fn pt(x: f32, y: f32) ui.Point {
    return .{ .x = x, .y = y };
}

fn arrow(cv: *ui.Canvas, tip: ui.Point, dx: f32, dy: f32, color: ui.Color) void {
    const a = pt(tip.x - 8 * dx, tip.y - 8 * dy);
    cv.triangle(tip, pt(a.x - 4.5 * dy, a.y + 4.5 * dx), pt(a.x + 4.5 * dy, a.y - 4.5 * dx), color, 7);
}

const pitch = 66;
const gutter = 38;
const Direction = enum { incoming, outgoing };
const Action = union(enum) { center: u64, sites: Span };

const Diagram = struct {
    w: *W,
    c: *C,
    cv: *ui.Canvas,
    hub: ui.Rect,
    compact: bool,
    recentered: bool,
    action: ?Action = null,

    fn siteButton(d: *Diagram, sites: Span, color: ui.Color) void {
        const c = d.c;
        const first = d.w.calls.source[sites.start].site;
        const hint = if (sites.len == 1) c.print("跳转到调用点 0x{x}", .{first}) else "选择调用点";
        const button = ui.div(c).row().h(34).minW(76).px(8).center().gap(4).rounded(6).bg(v.elevated).hover(v.hover).control().tooltip(hint, .{});
        defer button.end();
        v.text(c, if (sites.len == 1) "调用点" else c.print("{d} 处", .{sites.len}), 12, color);
        ui.icon(c, if (sites.len == 1) "arrow.right" else "chevron.right", .{ .size = 12, .color = color });
        if (button.clicked()) d.action = .{ .sites = sites };
    }

    fn current(d: *Diagram, recursive: Span, show_loop: bool) void {
        const c = d.c;
        const r = d.hub;
        const address = d.w.current.address;
        const title = name(d.w, c, address);
        const box = ui.div(c).absolute().offset(r.x, r.y).size(r.w, r.h).column().justifyCenter().gap(4).px(13).rounded(10).bg(v.selected).border(v.mint).clip().tooltip(title, .{});
        defer box.end();
        v.text(c, "当前函数", 12, v.mint);
        label(c, title, 15, v.ink);
        v.mono(c, c.print("0x{x}", .{address}), 12, v.mint);
        if (recursive.len == 0) return;
        if (!show_loop) return v.text(c, "没有匹配的递归调用", 12, v.faint);
        const row = ui.div(c).row().wFull().itemsCenter();
        defer row.end();
        v.text(c, "递归调用", 12, v.gold);
        v.space(c);
        d.siteButton(recursive, v.gold);
        const stroke = ui.Stroke{ .color = v.gold, .width = 1.8 };
        const x = r.x + r.w;
        const y = r.y + r.h;
        if (d.compact) {
            d.cv.polyline(&.{ pt(x, y - 23), pt(x + 16, y - 23), pt(x + 16, y - 56), pt(x + 6, y - 56) }, stroke);
            arrow(d.cv, pt(x, y - 56), -1, 0, v.gold);
        } else {
            const mid = r.x + r.w / 2;
            d.cv.polyline(&.{ pt(mid + 24, y), pt(mid + 24, y + 17), pt(mid - 24, y + 17), pt(mid - 24, y + 6) }, stroke);
            arrow(d.cv, pt(mid - 24, y), 0, -1, v.gold);
        }
    }

    fn card(d: *Diagram, sites: Span, incoming: bool, color: ui.Color) bool {
        const c = d.c;
        const call = d.w.calls.source[sites.start];
        const address = if (incoming) call.from else call.to;
        const title = name(d.w, c, address);
        const box = ui.div(c).row().grow().h(56).itemsCenter().pr(7).rounded(9).border(v.border.mix(color, 0.28)).bg(v.panel).clip();
        defer box.end();
        const caption = c.print("{s} · 0x{x}", .{ title, address });
        const button = ui.div(c).column().w(0).grow().hFull().justifyCenter().gap(4).px(10).rounded(8).hover(v.hover).clip().control().tooltip(caption, .{});
        label(c, title, 13, v.ink);
        ui.text(c, c.print("0x{x}", .{address}), .{ .size = 11.5, .color = color, .mono = true, .truncate = .ellipsis });
        if (button.clicked() or box.clicked()) d.action = .{ .center = address };
        button.end();
        d.siteButton(sites, color);
        return box.hovered();
    }

    // 分支随虚拟行一起滚动，主干始终对齐中心节点。
    fn branch(d: *Diagram, cv: *ui.Canvas, incoming: bool, i: usize, count: usize, color: ui.Color, hot: bool) void {
        const left = !incoming or d.compact;
        const x: f32 = if (left) 10 else gutter - 10;
        const end: f32 = if (left) gutter else 0;
        const mid = pitch / 2;
        const top: f32 = if (i == 0 and !(d.compact and !incoming)) mid else 0;
        const bottom: f32 = if (i + 1 == count and !(d.compact and incoming)) mid else pitch;
        const tint = color.alpha(if (hot) 1 else 0.73);
        if (top < bottom) cv.line(pt(x, top), pt(x, bottom), .{ .width = 1.6, .color = color.alpha(0.73) });
        cv.line(pt(x, mid), pt(if (incoming) end else end - 6, mid), .{ .width = if (hot) 2.4 else 1.6, .color = tint });
        if (!incoming) arrow(cv, pt(end, mid), 1, 0, tint);
        if (incoming) cv.circle(pt(if (left) end - 2 else 2, mid), 2.5, tint);
        if (count > 1) cv.circle(pt(x, mid), 2.6, tint);
    }

    fn lane(d: *Diagram, direction: Direction, span: Span, filtered: ?[]const usize, width: f32, height: f32) void {
        const c = d.c;
        const count = if (filtered) |indices| indices.len else span.len;
        const r = d.hub;
        const incoming = direction == .incoming;
        const color = if (incoming) v.blue else v.purple;
        const left = !incoming or d.compact;
        const wide_gap = @min(84, width * 0.078);
        const card_w = if (d.compact) width - 62 else @min(330, r.x - wide_gap - 16);
        const lane_w = card_w + gutter;
        const x = if (d.compact) 10 else if (incoming) r.x - wide_gap - card_w else r.x + r.w + wide_gap - gutter;
        const available = if (d.compact) r.y - 46 else height - 92;
        const content: f32 = @as(f32, @floatFromInt(@max(1, count))) * pitch;
        const h = @min(available, content);
        const y = if (!d.compact) (height - h) / 2 else if (incoming) r.y - h - 10 else r.y + r.h + 36;
        const card_x = if (left) x + gutter else x;
        const rail = if (left) x + 10 else x + lane_w - 10;
        ui.key(c, @tagName(direction));
        const area = ui.div(c).absolute().offset(x, y - 30).size(lane_w, h + 30).column();
        defer area.end();
        {
            const title = ui.div(c).row().wFull().h(30).pl(card_x - x + 2).gap(7).itemsCenter();
            defer title.end();
            ui.div(c).size(7, 7).roundedFull().bg(color).end();
            v.text(c, if (incoming) "调用者" else "被调用者", 13, color);
            const caption = if (filtered != null) c.print("{d}/{d}", .{ count, span.len }) else c.print("{d}", .{count});
            v.mono(c, caption, 12, v.muted);
            if (content > h and card_w > 230) {
                v.space(c);
                v.text(c, "滚动查看更多", 11, v.faint);
            }
        }
        if (count == 0) {
            const empty = ui.div(c).absolute().offset(card_x - x, 35).size(card_w, 56).center().rounded(9).dashed().border(v.border);
            defer empty.end();
            v.text(c, if (span.len != 0) "没有匹配的调用关系" else if (incoming) "暂无调用者" else "未调用其他函数", 13, v.faint);
            return;
        }
        const cy = height / 2;
        const stroke = ui.Stroke{ .width = 1.8, .color = color.alpha(0.85) };
        if (incoming) {
            const tip = if (d.compact) cy - 15 else cy;
            if (d.compact) d.cv.line(pt(rail, y + h), pt(rail, tip), stroke);
            d.cv.line(pt(rail, tip), pt(r.x - 6, tip), stroke);
            arrow(d.cv, pt(r.x, tip), 1, 0, color);
        } else {
            const start = if (d.compact) pt(r.x, cy + 15) else pt(r.x + r.w, cy);
            d.cv.line(start, pt(rail, start.y), stroke);
            if (d.compact) d.cv.line(pt(rail, start.y), pt(rail, y), stroke);
            d.cv.circle(start, 3.2, color);
        }
        var rows = ui.list(c, .{ .count = count, .row_height = pitch, .height = .{ .px = h }, .overscan = 1, .scroll_to = if (d.recentered) 0 else null });
        defer rows.end();
        while (rows.next()) |i| {
            const index = span.start + if (filtered) |indices| indices[i] else i;
            ui.keyInt(c, index);
            const row = ui.div(c).row().wFull().h(pitch).itemsCenter();
            defer row.end();
            const style: ui.Style = .{ .width = .{ .px = gutter }, .height = .{ .px = pitch } };
            const before = if (left) ui.canvas(c, style) else null;
            const hot = d.card(d.w.calls.links[index], incoming, color);
            d.branch(before orelse ui.canvas(c, style), incoming, i, count, color, hot);
        }
    }
};

// 从调用边确定所属函数，避免符号大小缺失或范围重叠时选错反汇编页。
fn jumpSite(w: *W, call: kuna.Call) void {
    w.navigate(.{
        .kind = .assembly,
        .address = call.from,
        .symbol = w.calls.nodes.getPtr(call.from).?.symbol,
        .focus = call.site,
        .byte = call.site,
    });
}

pub fn openSites(w: *W, sites: Span) void {
    if (sites.len == 1) jumpSite(w, w.calls.source[sites.start]) else w.calls.picker = sites;
}

fn choose(w: *W, c: *C, sites: Span) void {
    const calls = w.calls.source[sites.start..][0..sites.len];
    {
        const bar = ui.div(c).row().wFull().h(48).px(12).itemsCenter().gap(9).bg(v.panel);
        defer bar.end();
        if (v.button(c, "", if (w.calls.show_tree) "返回引用树" else "返回调用图", "", false)) w.calls.picker = null;
        v.space(c);
        v.text(c, c.print("{d} 个调用点", .{sites.len}), 13, v.muted);
    }
    {
        const pair = ui.div(c).row().wFull().h(46).px(16).gap(10).itemsCenter().clip();
        defer pair.end();
        const from = ui.div(c).row().grow().clip();
        label(c, name(w, c, calls[0].from), 13, v.blue);
        from.end();
        ui.icon(c, "arrow.right", .{ .size = 15, .color = v.faint });
        const to = ui.div(c).row().grow().clip();
        label(c, name(w, c, calls[0].to), 13, v.purple);
        to.end();
    }
    v.rule(c);
    ui.keyInt(c, sites.start);
    var rows = ui.list(c, .{ .count = calls.len, .row_height = 42 });
    defer rows.end();
    while (rows.next()) |i| {
        const row = ui.div(c).row().wFull().h(42).itemsCenter().px(16).gap(12).hover(v.hover).control();
        defer row.end();
        v.mono(c, c.print("{d}", .{i + 1}), 12, v.faint);
        v.mono(c, c.print("0x{x}", .{calls[i].site}), 13, v.mint);
        v.space(c);
        v.text(c, "跳转", 12, v.muted);
        ui.icon(c, "arrow.right", .{ .size = 14, .color = v.muted });
        if (row.clicked()) {
            c.focusId(0);
            w.calls.picker = null;
            jumpSite(w, calls[i]);
            return;
        }
    }
}

fn message(c: *C, title: []const u8, detail: []const u8) void {
    const empty = ui.div(c).column().wFull().grow().center().gap(9);
    defer empty.end();
    ui.icon(c, "arrow.triangle.branch", .{ .size = 25, .color = v.faint });
    v.text(c, title, 15, v.muted);
    v.text(c, detail, 12, v.faint);
}

pub fn view(w: *W, c: *C, page: *const kuna.Snapshot) void {
    ui.key(c, "calls");
    const root = ui.div(c).column().wFull().grow().clip().bg(v.bg);
    defer root.end();
    const state = &w.calls;
    state.prepare(w.engine.gpa, page.calls, w.functions()) catch return message(c, "无法显示调用关系", "内存不足，无法建立调用索引");
    const address = w.current.address;
    const changed = state.center != address;
    if (changed) {
        state.picker = null;
        state.invalidateFilter();
    }
    if (state.picker) |sites| return choose(w, c, sites);
    c.node(root.index).layout_dependent = true;
    const width = if (c.rects.get(root.id())) |rect| rect.w else c.size.w;
    const wide = width >= 650;
    const filter = &state.filter;
    {
        const bar = ui.div(c).row().wFull().h(46).px(10).itemsCenter().gap(9).bg(v.panel).clip();
        defer bar.end();
        if (state.show_tree) {
            if (v.button(c, "", "返回调用图", if (width >= 800) w.keys.hint(.calls) else "", false)) showGraph(w);
            v.text(c, "跨函数引用树", 13, v.mint);
        } else if (v.button(c, "arrow.triangle.branch", "跨函数引用树", if (width >= 800) w.keys.hint(.tree) else "", false)) showTree(w);
        if (width >= 1010) v.text(c, if (state.show_tree) "点击函数或调用点跳转到反汇编" else "点击函数切换中心，点击调用点跳转", 12, v.muted);
        if (wide) filter.field(w, c, true) else v.space(c);
        if (width >= 360 and (!wide or width >= 800)) {
            v.keycap(c, "Esc");
            v.text(c, "返回", 12, v.faint);
        }
    }
    v.rule(c);
    if (!wide) {
        const bar = ui.div(c).row().wFull().h(44).px(8).itemsCenter().gap(6).clip();
        filter.field(w, c, false);
        bar.end();
        v.rule(c);
    }
    if (page.calls.len == 0) return message(c, "未找到直接调用关系", "文件中没有已解析的直接调用");
    const n = state.nodes.getPtr(address) orelse return message(c, "未找到直接调用关系", "当前函数没有已解析的调用者或被调用者");
    if (wide) {
        if (relation_minimap.view(w, c, page.calls, address)) |target| {
            c.focusId(0);
            w.openCalls(target);
            return;
        }
        v.rule(c);
    }
    if (state.show_tree) {
        state.center = address;
        return tree.view(w, c);
    }
    const body = ui.div(c).column().grow().wFull().clip();
    defer body.end();
    c.node(body.index).layout_dependent = true;
    const bounds = c.rects.get(body.id()) orelse return;
    if (bounds.w <= 0 or bounds.h <= 0) return;
    state.center = address;
    const query = filter.query();
    const refresh = filter.dirty;
    if (refresh) {
        if (query) |q| {
            filter.scan(w, q, n.callers, true);
            filter.scan(w, q, n.callees, false);
            filter.recursive = n.recursive.len != 0 and q.matches(w, n.recursive, false);
        }
        filter.dirty = false;
    }
    const compact = bounds.w < 700;
    const loop = n.recursive.len != 0 and (query == null or filter.recursive);
    const hub_h: f32 = if (loop) 118 else if (n.recursive.len != 0) 100 else 80;
    const hub_w = if (compact) bounds.w - (if (loop) @as(f32, 78) else 62) else @min(264, bounds.w * 0.258);
    const height = @max(bounds.h, if (compact) hub_h + 224 else 182);
    if (height > bounds.h) _ = body.scrollY();
    const plane = ui.div(c).wFull().h(height);
    defer plane.end();
    var diagram = Diagram{
        .w = w,
        .c = c,
        .cv = ui.canvas(c, .{ .width = .fill, .height = .fill }),
        .hub = .{ .x = if (compact) 48 else (bounds.w - hub_w) / 2, .y = (height - hub_h) / 2, .w = hub_w, .h = hub_h },
        .compact = compact,
        .recentered = refresh,
    };
    diagram.lane(.incoming, n.callers, if (query != null) filter.callers.items else null, bounds.w, height);
    diagram.lane(.outgoing, n.callees, if (query != null) filter.callees.items else null, bounds.w, height);
    diagram.current(n.recursive, loop);
    if (diagram.action) |action| {
        c.focusId(0);
        switch (action) {
            .center => |target| w.openCalls(target),
            .sites => |sites| openSites(w, sites),
        }
    }
}
