const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const W = @import("workspace.zig").Workspace;
const v = @import("style.zig");
const C = ui.Context;
const Allocator = std.mem.Allocator;

const Node = struct {
    symbol: ?usize = null,
    first: usize,
    via: ?usize = null,
};

const Graph = struct {
    nodes: std.array_hash_map.Auto(u64, Node) = .empty,
    calls: []const kuna.Call = &.{},
    queue: std.ArrayList(u64) = .empty,
    path: std.ArrayList(usize) = .empty,

    fn deinit(g: *Graph, a: Allocator) void {
        g.nodes.deinit(a);
        g.queue.deinit(a);
        g.path.deinit(a);
    }

    // 快照按调用者、被调用者、调用点排序，只存每个函数的首条出边。
    fn prepare(g: *Graph, a: Allocator, functions: []const kuna.Function, calls: []const kuna.Call) !void {
        g.nodes.clearRetainingCapacity();
        g.calls = calls;
        try g.nodes.ensureTotalCapacity(a, functions.len);
        for (functions, 0..) |f, i| {
            _ = try g.nodes.getOrPutValue(a, f.address, .{ .symbol = i, .first = calls.len });
        }
        for (calls, 0..) |edge, i| {
            if (i == 0 or calls[i - 1].from != edge.from) {
                const entry = try g.nodes.getOrPutValue(a, edge.from, .{ .first = i });
                entry.value_ptr.first = i;
            }
            _ = try g.nodes.getOrPutValue(a, edge.to, .{ .first = calls.len });
        }
    }

    // 入队即标记，保留首次到达的调用点。回溯结果按终点到起点存放。
    fn shortest(g: *Graph, a: Allocator, from: u64, to: u64) !bool {
        g.path.clearRetainingCapacity();
        if (from == to) return true;
        defer {
            for (g.queue.items) |addr| g.nodes.getPtr(addr).?.via = null;
            g.queue.clearRetainingCapacity();
        }
        try g.queue.append(a, from);
        var head: usize = 0;
        while (head < g.queue.items.len) : (head += 1) {
            const addr = g.queue.items[head];
            const first = g.nodes.getPtr(addr).?.first;
            for (g.calls[first..], first..) |edge, i| {
                if (edge.from != addr) break;
                if (edge.to == from) continue;
                const next = g.nodes.getPtr(edge.to).?;
                if (next.via != null) continue;
                try g.queue.append(a, edge.to);
                next.via = i;
                if (edge.to != to) continue;
                var cur = to;
                while (cur != from) {
                    const incoming = g.nodes.getPtr(cur).?.via.?;
                    try g.path.append(a, incoming);
                    cur = g.calls[incoming].from;
                }
                return true;
            }
        }
        return false;
    }

    fn step(g: *const Graph, index: usize) kuna.Call {
        return g.calls[g.path.items[g.path.items.len - 1 - index]];
    }
};

const End = enum { start, target };

pub const State = struct {
    graph: Graph = .{},
    page: ?*const kuna.Snapshot = null,
    start: ?u64 = null,
    target: ?u64 = null,
    editing: ?End = null,
    found: bool = false,
    hits: std.ArrayList(u64) = .empty,
    cursor: usize = 0,
    reveal: bool = true,
    fresh: bool = true,
    failed: bool = false,

    pub fn deinit(s: *State, a: Allocator) void {
        s.graph.deinit(a);
        s.hits.deinit(a);
    }

    fn begin(s: *State, w: *W, end: End) void {
        s.editing = end;
        w.input.clear();
        w.input.focus();
        s.cursor = 0;
        s.reveal = true;
        // 空查询直接展示函数表，优先定位到一个直接调用的函数。
        if (end == .target) {
            const start = s.start orelse return;
            const first = s.graph.nodes.getPtr(start).?.first;
            if (first < s.graph.calls.len) s.cursor = s.graph.nodes.getIndex(s.graph.calls[first].to).?;
        }
    }

    fn filter(s: *State, w: *W, q: []const u8) !void {
        s.cursor = 0;
        s.reveal = true;
        s.hits.clearRetainingCapacity();
        if (q.len == 0) return;
        const digits = if (std.ascii.startsWithIgnoreCase(q, "0x")) q[2..] else q;
        const address = std.fmt.parseInt(u64, digits, 16) catch null;
        var exact: ?usize = null;
        for (s.graph.nodes.keys(), s.graph.nodes.values()) |addr, node| {
            var buf: [20]u8 = undefined;
            const raw = if (node.symbol) |i| w.functions()[i].name else std.fmt.bufPrint(&buf, "sub_{x}", .{addr}) catch unreachable;
            const alias = w.book.codeLabel(addr, "");
            if (address != addr and std.ascii.findIgnoreCase(raw, q) == null and std.ascii.findIgnoreCase(alias, q) == null and w.book.managed.matching(addr, q) == null) {
                if (address == null and digits.len != 0) continue;
                var hex_buf: [18]u8 = undefined;
                const hex = std.fmt.bufPrint(&hex_buf, "0x{x}", .{addr}) catch unreachable;
                if (std.ascii.findIgnoreCase(hex, q) == null) continue;
            }
            if (address == addr or (exact == null and (std.ascii.eqlIgnoreCase(raw, q) or std.ascii.eqlIgnoreCase(alias, q)))) exact = s.hits.items.len;
            try s.hits.append(w.engine.gpa, addr);
        }
        if (exact) |i| std.mem.swap(u64, &s.hits.items[0], &s.hits.items[i]);
    }

    fn resolve(s: *State, w: *W, c: *C) void {
        c.changed = true;
        if (s.start == null) return s.begin(w, .start);
        if (s.target == null) return s.begin(w, .target);
        s.editing = null;
        c.focusId(0);
        s.reveal = true;
        s.found = s.graph.shortest(w.engine.gpa, s.start.?, s.target.?) catch {
            s.failed = true;
            return;
        };
    }

    fn choose(s: *State, w: *W, c: *C, address: u64) void {
        switch (s.editing.?) {
            .start => s.start = address,
            .target => s.target = address,
        }
        s.resolve(w, c);
    }
};

pub fn open(w: *W) void {
    w.paths.fresh = true;
    w.paths.failed = false;
}

fn original(w: *const W, c: *C, addr: u64) []const u8 {
    const node = w.paths.graph.nodes.getPtr(addr).?;
    return if (node.symbol) |i| w.functions()[i].name else c.print("sub_{x}", .{addr});
}

fn name(w: *const W, c: *C, addr: u64) []const u8 {
    const alias = w.book.codeLabel(addr, "");
    return if (alias.len > 0) alias else original(w, c, addr);
}

fn endpoint(w: *W, c: *C, end: End) void {
    const s = &w.paths;
    const address = if (end == .start) s.start else s.target;
    const label = if (end == .start) "起点" else "终点";
    const color = if (end == .start) v.mint else v.blue;
    const active = s.editing == end;
    const title = if (address) |addr| name(w, c, addr) else "选择函数";
    ui.key(c, label);
    const box = ui.div(c).column().w(0).grow().h(68).px(10).py(9).gap(7).clip().rounded(9).bg(if (active) color.alpha(0.09) else v.bg).border(if (active) color else v.border).hover(v.hover).control().tooltip(title, .{});
    defer box.end();
    const top = ui.div(c).row().wFull().itemsCenter().gap(7).clip();
    v.text(c, label, 12, color);
    if (address) |addr| v.text(c, c.print("0x{x}", .{addr}), 11, v.faint);
    top.end();
    v.text(c, title, 14, if (address == null) v.faint else v.ink);
    if (box.clicked()) {
        s.begin(w, end);
        c.changed = true;
    }
}

fn message(c: *C, title: []const u8, detail: []const u8) void {
    const box = ui.div(c).column().wFull().h(110).grow().center().px(12).gap(9).rounded(9).bg(v.bg).clip();
    defer box.end();
    ui.icon(c, "arrow.triangle.branch", .{ .size = 24, .color = v.faint });
    v.text(c, title, 15, v.ink);
    v.text(c, detail, 12, v.muted);
}

fn suggestions(w: *W, c: *C) void {
    const s = &w.paths;
    const up = c.shortcut(.{ .key = ui.Shortcut.up }) or c.input.key == .up;
    const down = c.shortcut(.{ .key = ui.Shortcut.down }) or c.input.key == .down;
    if (up or down) c.input.key = null;
    const field = ui.textField(c, &w.input, .{ .width = .fill, .placeholder = "搜索函数名、别名或十六进制地址" });
    const q = std.mem.trim(u8, w.input.text(), " \t");
    if (field.changed) s.filter(w, q) catch {
        s.failed = true;
        c.changed = true;
        return;
    };
    const hits = if (q.len == 0) s.graph.nodes.keys() else s.hits.items;
    if (hits.len == 0) return message(c, "没有匹配的函数", "试试原始函数名、别名或函数入口地址");
    if (up or down) {
        s.cursor = if (up) s.cursor -| 1 else @min(s.cursor + 1, hits.len - 1);
        s.reveal = true;
        c.changed = true;
    }
    if (field.submitted) return s.choose(w, c, hits[s.cursor]);
    const body = ui.div(c).column().wFull().h(96).grow().rounded(8).clip().bg(v.bg);
    const height = if (body.interaction().rect) |rect| rect.h else 0;
    const scroll = @as(f32, @floatFromInt(s.cursor)) * 42 - height * 0.4;
    var rows = ui.list(c, .{ .count = hits.len, .row_height = 42, .scroll_to = if (s.reveal) @max(0, scroll) else null });
    s.reveal = false;
    var selected: ?u64 = null;
    while (rows.next()) |i| {
        const addr = hits[i];
        const raw = original(w, c, addr);
        const alias = w.book.codeLabel(addr, "");
        const title = if (alias.len == 0 or std.mem.eql(u8, alias, raw)) raw else c.print("{s}   ·   {s}", .{ alias, raw });
        ui.keyInt(c, i);
        const row = ui.div(c).row().wFull().h(42).px(10).gap(9).itemsCenter().bg(if (s.cursor == i) v.selected else v.bg).hover(v.hover).control().tooltip(title, .{});
        defer row.end();
        const text = ui.div(c).row().w(0).grow().clip();
        v.text(c, title, 13, if (s.cursor == i) v.mint else v.ink);
        text.end();
        v.mono(c, c.print("0x{x}", .{addr}), 12, v.muted);
        if (row.clicked()) selected = addr;
    }
    rows.end();
    body.end();
    if (selected) |addr| return s.choose(w, c, addr);
    const footer = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer footer.end();
    v.text(c, if (s.editing == .start) "选择起点" else "选择终点", 12, v.mint);
    v.text(c, c.print("{d} 个函数", .{hits.len}), 12, v.muted);
    v.space(c);
    if (c.size.w >= 500) v.text(c, "↑ ↓ 选择", 12, v.faint);
    v.keycap(c, "Enter");
    v.text(c, "确认", 12, v.muted);
}

fn jump(w: *W, c: *C, address: u64, site: ?u64) void {
    const symbol = w.paths.graph.nodes.getPtr(address).?.symbol;
    w.dismiss(c);
    w.navigate(.{ .kind = .assembly, .symbol = symbol, .address = address, .focus = site, .byte = site });
}

fn copyPath(w: *W, c: *C) void {
    const s = &w.paths;
    var text = std.ArrayList(u8).empty;
    for (0..s.graph.path.items.len + 1) |i| {
        const address = if (i < s.graph.path.items.len) s.graph.step(i).from else s.target.?;
        if (i != 0) text.appendSlice(c.alloc(), " -> ") catch return;
        var buf: [32]u8 = undefined;
        const part = std.fmt.bufPrint(&buf, "0x{x}", .{address}) catch return;
        text.appendSlice(c.alloc(), part) catch return;
    }
    c.clipboard.write(c.clipboard.ctx, text.items);
}

fn sendPath(w: *W, c: *C) void {
    const targets = @import("chat_targets.zig");
    const graph = &w.paths.graph;
    var set: targets.Set = .{};
    var sites: [targets.limit - 1]u64 = undefined;
    for (0..graph.path.items.len) |i| {
        const edge = graph.step(i);
        set.add(edge.from) catch unreachable;
        sites[i] = edge.site;
    }
    set.add(w.paths.target.?) catch unreachable;
    if (set.len > 1) set.sites = sites;
    w.dismiss(c);
    const editor = &w.chat.target_editor;
    editor.open(w, c, false);
    editor.staged = set;
    if (!set.valid(w)) editor.problem = "路径包含外部或未知入口，请移除后再确认。";
}

fn result(w: *W, c: *C) void {
    const s = &w.paths;
    if (!s.found) return message(c, "没有可达路径", "已知调用中无法从起点到达终点，可交换方向");
    const count = s.graph.path.items.len;
    const header = ui.div(c).row().wFull().itemsCenter().gap(6);
    if (c.size.w >= 480) v.text(c, "最短路径", 14, v.mint);
    v.text(c, c.print("{d} 次调用", .{count}), 13, v.muted);
    v.space(c);
    if (v.button(c, "doc.on.doc", "复制路径", "", false)) copyPath(w, c);
    const s_chat = &w.chat;
    const blocked = s_chat.job != null or s_chat.rewinding or s_chat.confirm_rewind or s_chat.archive.pending != null;
    const too_long = count >= @import("chat_targets.zig").limit;
    const send = if (too_long or blocked) disabled: {
        v.text(c, if (too_long) "AI 限 8 个函数" else "AI 忙碌中", 12, v.faint);
        break :disabled false;
    } else v.button(c, "", "交给 AI", "", false);
    if (c.size.w >= 680) v.text(c, "点击函数或调用点跳转到反汇编", 12, v.faint);
    header.end();
    if (send) return sendPath(w, c);
    ui.key(c, "path-results");
    const body = ui.div(c).column().wFull().h(110).grow().rounded(9).clip().bg(v.bg);
    defer body.end();
    var rows = ui.list(c, .{ .count = count + 1, .row_height = 68, .scroll_to = if (s.reveal) 0 else null });
    defer rows.end();
    s.reveal = false;
    while (rows.next()) |i| {
        const edge = if (i < count) s.graph.step(i) else null;
        const address = if (edge) |call| call.from else s.target.?;
        const title = name(w, c, address);
        const color = if (i == count) v.blue else if (i == 0) v.mint else v.purple;
        ui.keyInt(c, i);
        const row = ui.div(c).row().wFull().h(68).gap(8).px(9).itemsCenter();
        defer row.end();
        const rail = ui.div(c).column().w(26).hFull().itemsCenter();
        ui.div(c).w(2).h(21).bg(if (i == 0) v.bg else v.border).end();
        const badge = ui.div(c).size(26, 26).rounded(13).bg(color.alpha(0.13)).center();
        v.text(c, c.print("{d}", .{i + 1}), 12, color);
        badge.end();
        ui.div(c).w(2).h(21).bg(if (i == count) v.bg else v.border).end();
        rail.end();
        const entry = ui.div(c).column().w(0).grow().h(56).px(6).py(7).gap(5).rounded(7).hover(v.hover).clip().control().tooltip(title, .{});
        v.text(c, title, 14, v.ink);
        v.text(c, c.print("入口 0x{x}", .{address}), 12, color);
        const clicked = entry.clicked();
        entry.end();
        if (clicked) return jump(w, c, address, null);
        if (edge) |call| {
            const label = c.print("调用点 0x{x}", .{call.site});
            const site = ui.div(c).row().h(32).px(9).gap(6).itemsCenter().rounded(7).bg(v.elevated).hover(v.hover).control().tooltip("定位到调用指令", .{});
            defer site.end();
            v.text(c, label, 12, v.gold);
            ui.icon(c, "chevron.down", .{ .size = 12, .color = v.gold });
            if (site.clicked()) return jump(w, c, call.from, call.site);
        }
    }
}

pub fn view(w: *W, c: *C) void {
    const s = &w.paths;
    const page = w.cached(.calls) orelse {
        if (w.loading == .calls or (w.loading != null and !w.panels.failed.get(.calls))) return message(c, "正在分析调用关系…", "分析完成后可选择起点和终点");
        const reason = w.error_message.text();
        message(c, "无法加载调用关系", if (reason.len > 0) reason else if (w.offline) "请重新关联原文件后再试" else "未取得调用数据，请重试");
        if (!w.offline and v.button(c, "", "重新加载", "", false)) w.openDialog(.paths);
        return;
    };
    if (page.calls.len == 0) return message(c, "未发现函数调用", "当前文件没有已知的函数调用记录");
    if (!s.failed and s.page != page) {
        s.graph.prepare(w.engine.gpa, w.functions(), page.calls) catch {
            s.failed = true;
            return message(c, "无法查询调用路径", "内存不足，请关闭对话框后重试");
        };
        s.page = page;
        s.fresh = true;
    }
    if (s.failed) return message(c, "无法查询调用路径", "内存不足，请关闭对话框后重试");
    if (s.fresh) {
        s.fresh = false;
        s.start = if (s.graph.nodes.contains(w.current.address)) w.current.address else null;
        s.target = null;
        s.begin(w, if (s.start == null) .start else .target);
    }
    {
        const ends = ui.div(c).row().wFull().h(68).itemsCenter().gap(if (c.size.w < 500) 5 else 10);
        defer ends.end();
        endpoint(w, c, .start);
        if (v.button(c, "", "交换", "", false)) {
            std.mem.swap(?u64, &s.start, &s.target);
            s.resolve(w, c);
        }
        endpoint(w, c, .target);
    }
    if (s.editing != null) suggestions(w, c) else result(w, c);
}

test "调用路径按最少调用次数选择，跳过自递归、环和重复调用点" {
    const a = std.testing.allocator;
    var graph: Graph = .{};
    defer graph.deinit(a);
    try graph.prepare(a, &.{.{ .address = 6, .name = "isolated" }}, &.{
        .{ .from = 1, .to = 1, .site = 10 },
        .{ .from = 1, .to = 2, .site = 11 },
        .{ .from = 1, .to = 3, .site = 12 },
        .{ .from = 1, .to = 3, .site = 13 },
        .{ .from = 2, .to = 4, .site = 20 },
        .{ .from = 3, .to = 1, .site = 30 },
        .{ .from = 3, .to = 5, .site = 31 },
        .{ .from = 4, .to = 5, .site = 40 },
    });
    const expect = std.testing.expect;
    try expect(try graph.shortest(a, 1, 5));
    try expect(graph.path.items.len == 2 and graph.step(0).site == 12 and graph.step(1).site == 31);
    try expect(!try graph.shortest(a, 5, 1));
    try expect(!try graph.shortest(a, 1, 6));
    try expect(try graph.shortest(a, 3, 4));
    try expect(graph.path.items.len == 3 and graph.step(0).site == 30 and graph.step(2).site == 20);
    try expect(try graph.shortest(a, 1, 1));
    try expect(graph.path.items.len == 0);
}
