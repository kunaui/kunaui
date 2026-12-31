const std = @import("std");
const ui = @import("nanoui").ui;
const C = ui.Context;
const W = @import("workspace.zig").Workspace;
const Snapshot = @import("kuna.zig").Snapshot;
const access = @import("access.zig");
const pseudo = @import("pseudocode.zig");
const variables = @import("variables.zig");
const v = @import("style.zig");

const live = @import("liveness.zig");
const Event = live.Event;

fn label(e: Event, p: *const Snapshot, c: *C) void {
    if (p.index.tokens[e.token].decl != null) {
        v.text(c, if (e.kind == .write) "声明并写入" else "声明", 12, v.mint);
    } else e.kind.?.draw(c);
}

const Track = struct {
    start: usize,
    len: usize = 0,
    writes: usize = 0,
    reads: usize = 0,
};

pub const State = struct {
    generation: ?usize = null,
    tracks: std.ArrayList(Track) = .empty,
    events: std.ArrayList(Event) = .empty,
    variable: usize = 0,
    cursor: usize = 0,
    reveal_variable: bool = false,
    reveal_event: bool = false,
    flow: live.Flow = .{},
    blocks: bool = false,
    block: usize = 0,
    reveal_block: bool = false,
    follow_event: bool = false,

    pub fn deinit(s: *State, a: std.mem.Allocator) void {
        s.tracks.deinit(a);
        s.events.deinit(a);
        s.flow.deinit(a);
    }

    fn sequence(s: *const State, id: usize) []const Event {
        const track = s.tracks.items[id];
        return s.events.items[track.start..][0..track.len];
    }

    pub fn select(s: *State, id: usize) void {
        s.variable = id;
        s.cursor = 0;
        s.reveal_variable = true;
        s.reveal_event = true;
        s.block = 0;
        s.reveal_block = true;
        s.follow_event = true;
    }

    // 复用索引的计数分段，按源码顺序填入，保留同行、同地址的多次出现。
    fn collect(s: *State, a: std.mem.Allocator, p: *const Snapshot) !void {
        const index = &p.index;
        try s.tracks.resize(a, index.locals.len);
        var total: usize = 0;
        for (index.locals, s.tracks.items) |local, *track| {
            track.* = .{ .start = total };
            total += local.uses + 1;
        }
        try s.events.resize(a, total);
        var next_decl: usize = 0;
        for (0..p.lines.len) |line| {
            for (index.row(line), index.starts[line]..) |t, token| {
                const id = if (t.decl != null) decl: {
                    if (!t.local()) continue;
                    next_decl += 1;
                    break :decl next_decl - 1;
                } else index.localId(t) orelse continue;
                const track = &s.tracks.items[id];
                const mode = access.classify(index.tokens, token);
                // 声明后的分号、逗号或右括号不能算作读取。
                const kind: ?access.Kind = if (t.decl != null and mode != .write) null else mode;
                s.events.items[track.start + track.len] = .{ .line = line, .token = token, .kind = kind };
                track.len += 1;
                if (kind == .write or kind == .read_write) track.writes += 1;
                if (kind == .read or kind == .read_write) track.reads += 1;
            }
        }
        s.generation = p.generation;
    }
};

pub fn available(w: *const W) bool {
    if (w.inventory == null or w.database != null or w.loading == .functions or !@import("tab_sync.zig").code(w.current)) return false;
    const p = w.cached(.pseudocode) orelse return false;
    return p.index.locals.len != 0;
}

pub fn open(w: *W) void {
    const p = w.cached(.pseudocode) orelse return;
    const s = &w.lifetime;
    if (s.generation != p.generation) s.collect(w.engine.gpa, p) catch @panic("OOM");
    w.panels.syncCode(w);
    s.blocks = false;
    s.flow.source = null;
    s.select(0);
    const selected = w.source.selected(p) orelse return;
    const id = p.index.localId(selected) orelse {
        // 编号有歧义时仍能定位选中的声明，不能据此推断使用位置。
        if (selected.decl != null and selected.local()) {
            for (p.index.locals, 0..) |item, i| {
                if (item.token == w.source.token) return s.select(i);
            }
        }
        return;
    };
    s.select(id);
    for (s.sequence(id), 0..) |event, i| {
        if (event.token == w.source.token) {
            s.cursor = i;
            return;
        }
    }
}

fn visit(w: *W, c: *C, p: *const Snapshot, e: Event) void {
    w.dismiss(c);
    variables.State.jumpToken(w, c, p, e.line, e.token);
}

fn key(c: *C, comptime name: @TypeOf(c.input.key.?)) bool {
    if (!c.shortcut(.{ .key = @field(ui.Shortcut, @tagName(name)) }) and c.input.key != name) return false;
    c.input.key = null;
    c.changed = true;
    return true;
}

fn keyboard(s: *State, c: *C, count: usize) void {
    if (key(c, .left)) {
        if (s.variable > 0) s.select(s.variable - 1);
        return;
    }
    if (key(c, .right)) {
        if (s.variable + 1 < s.tracks.items.len) s.select(s.variable + 1);
        return;
    }
    if (count == 0) return;
    const cursor = if (s.blocks) &s.block else &s.cursor;
    if (key(c, .up)) {
        cursor.* -|= 1;
    } else if (key(c, .down)) {
        cursor.* = @min(cursor.* + 1, count - 1);
    } else if (key(c, .home)) {
        cursor.* = 0;
    } else if (key(c, .end)) {
        cursor.* = count - 1;
    } else return;
    if (s.blocks) {
        s.reveal_block = true;
        s.follow_event = false;
    } else s.reveal_event = true;
}

fn scroll(c: *C, rect: ?ui.Rect, reveal: *bool, cursor: usize, height: f32) ?f32 {
    if (!reveal.*) return null;
    const r = rect orelse {
        c.frameIn(0);
        return null;
    };
    reveal.* = false;
    return @max(0, @as(f32, @floatFromInt(cursor)) * height - @max(0, r.h - height) * 0.5);
}

// 所有变量使用相同的行号刻度，单行变量只画一个点。
fn extent(c: *C, events: []const Event, lines: usize, focus: ?usize) void {
    const cv = ui.canvas(c, .{ .width = .fill, .height = .{ .px = 12 } });
    if (cv.size.w <= 12) return;
    const step = (cv.size.w - 12) / @as(f32, @floatFromInt(@max(1, lines - 1)));
    const x1 = 6 + step * @as(f32, @floatFromInt(events[0].line));
    const x2 = 6 + step * @as(f32, @floatFromInt(events[events.len - 1].line));
    const color = if (focus != null) v.mint else v.blue;
    cv.line(.{ .x = 6, .y = 6 }, .{ .x = cv.size.w - 6, .y = 6 }, .{ .width = 2, .color = v.border });
    if (x2 > x1) {
        cv.line(.{ .x = x1, .y = 6 }, .{ .x = x2, .y = 6 }, .{ .width = 4, .color = color.alpha(0.55) });
        cv.circle(.{ .x = x2, .y = 6 }, 3, color);
    }
    cv.circle(.{ .x = x1, .y = 6 }, 3, color);
    if (focus) |i| cv.ring(.{ .x = 6 + step * @as(f32, @floatFromInt(events[i].line)), .y = 6 }, 5.5, 1.5, v.gold);
}

const variable_h = 52;
const event_h = 58;

fn chooser(s: *State, c: *C, p: *const Snapshot, compact: bool) void {
    const pane = ui.div(c).column().bg(v.bg).rounded(8).clip();
    defer pane.end();
    if (compact) {
        const visible: usize = if (c.size.h < 510) 1 else 2;
        _ = pane.wFull().h(@floatFromInt(@min(visible, p.index.locals.len) * variable_h));
    } else _ = pane.w(if (c.size.w < 800) 205 else 244).hFull();
    const top = scroll(c, pane.interaction().rect, &s.reveal_variable, s.variable, variable_h);
    var rows = ui.list(c, .{ .count = p.index.locals.len, .row_height = variable_h, .scroll_to = top });
    defer rows.end();
    while (rows.next()) |i| {
        const item = p.index.locals[i];
        const t = p.index.tokens[item.token];
        const events = s.sequence(i);
        const active = i == s.variable;
        const range = c.print("L{d}–{d}", .{ events[0].line + 1, events[events.len - 1].line + 1 });
        const tip = c.print("{s} {s} · {s} · {d} 处使用", .{ item.type_name, t.text, range, item.uses });
        const box = ui.div(c).column().h(variable_h).wFull().px(10).gap(4).justifyCenter().bg(if (active) v.selected else v.bg).hover(v.hover).control().tooltip(tip, .{});
        defer box.end();
        const heading = ui.div(c).row().wFull().itemsCenter().gap(6);
        v.text(c, if (t.is("parameter")) "参数" else "局部", 11, if (t.is("parameter")) v.purple else v.muted);
        const name = ui.div(c).row().w(0).grow().clip();
        ui.text(c, t.text, .{ .size = 13, .mono = true, .color = if (active) v.mint else v.ink, .truncate = .ellipsis });
        name.end();
        v.mono(c, range, 11, v.muted);
        heading.end();
        if (s.blocks) {
            const track = s.tracks.items[i];
            v.text(c, c.print("读 {d} · 写 {d}", .{ track.reads, track.writes }), 11, v.muted);
        } else extent(c, events, p.lines.len, if (active) s.cursor else null);
        c.addA11y(box.index, .button, tip, if (active) "已选择" else "", false, true);
        if (box.clicked() and !active) {
            s.select(i);
            c.changed = true;
        }
    }
}

fn summary(s: *const State, c: *C, p: *const Snapshot) void {
    const track = s.tracks.items[s.variable];
    const item = p.index.locals[s.variable];
    const row = ui.div(c).row().wFull().gap(8).itemsCenter();
    defer row.end();
    const title = ui.div(c).row().w(0).grow().clip();
    ui.text(c, c.print("{s} {s}", .{ item.type_name, p.index.tokens[item.token].text }), .{ .size = 14, .mono = true, .color = v.ink, .truncate = .ellipsis });
    title.end();
    if (item.uses == 0) {
        v.text(c, "未见使用", 12, v.muted);
    } else {
        v.text(c, c.print("读 {d}", .{track.reads}), 12, v.blue);
        v.text(c, c.print("写 {d}", .{track.writes}), 12, v.gold);
    }
    if (s.blocks) {
        if (s.flow.source != null) v.text(c, c.print("块 {d}/{d}", .{ s.block + 1, s.flow.rows.items.len }), 12, v.muted);
    } else v.mono(c, c.print("{d}/{d}", .{ s.cursor + 1, track.len }), 12, v.muted);
}

// 顺序条按出现次数排布，同行的两次访问也能单独选择。
fn sequenceBar(s: *State, c: *C, p: *const Snapshot, events: []const Event) void {
    const bar = ui.div(c).row().wFull().h(46).itemsCenter().gap(4);
    defer bar.end();
    const width = if (bar.interaction().rect) |r| r.w else 0;
    const slots = @max(1, @as(usize, @intFromFloat(@max(0, width - 68) / 68)));
    const count = @min(events.len, slots);
    const start = @min(s.cursor -| (count / 2), events.len - count);
    var chosen: ?usize = null;
    if (events.len > count and v.tool(c, "chevron.left", "上一处", s.cursor > 0)) chosen = s.cursor - 1;
    for (events[start..][0..count], start..) |e, i| {
        const active = i == s.cursor;
        const tip = c.print("第 {d} 处 · L{d} · 选中位置", .{ i + 1, e.line + 1 });
        ui.keyInt(c, e.token);
        const cell = ui.div(c).column().w(0).grow().hFull().center().gap(1).rounded(6).bg(if (active) v.selected else v.elevated).border(if (active) v.mint else v.border).hover(v.hover).clip().control().tooltip(tip, .{});
        defer cell.end();
        v.mono(c, c.print("L{d}", .{e.line + 1}), 11, if (active) v.ink else v.muted);
        label(e, p, c);
        c.addA11y(cell.index, .button, tip, if (active) "已选择" else "", false, true);
        if (cell.clicked()) chosen = i;
    }
    if (events.len > count and v.tool(c, "chevron.right", "下一处", s.cursor + 1 < events.len)) chosen = s.cursor + 1;
    if (chosen) |i| {
        s.cursor = i;
        s.reveal_event = true;
        c.changed = true;
    }
}

fn result(w: *const W, c: *C, p: *const Snapshot, e: Event, i: usize, width: f32) bool {
    const parts = c.alloc().alloc(ui.Span, p.index.row(e.line).len) catch @panic("OOM");
    const code = pseudo.lineText(w, c, p, e.line, parts);
    const hit = parts[e.token - p.index.starts[e.line]];
    const active = i == w.lifetime.cursor;
    const box = ui.div(c).column().wFull().h(event_h).px(10).justifyCenter().gap(4).bg(if (active) v.selected else v.bg).hover(v.hover).control().tooltip(code, .{});
    defer box.end();
    const heading = ui.div(c).row().wFull().itemsCenter().gap(8);
    const name = c.print("第 {d} 处 · L{d}", .{ i + 1, e.line + 1 });
    v.text(c, name, 12, if (active) v.mint else v.muted);
    label(e, p, c);
    v.space(c);
    const addr = p.index.tokens[e.token].address;
    if (pseudo.mapping(p, e.line, addr)) |mapped| {
        v.mono(c, c.print("{s}0x{x}", .{ if (mapped == addr) "" else "行 ", mapped }), 11, v.muted);
    } else v.text(c, "无映射地址", 11, v.faint);
    heading.end();
    const line = ui.div(c).row().wFull().clip();
    const style: ui.TextStyle = .{ .size = 13, .mono = true, .color = v.ink, .truncate = .ellipsis };
    var first: usize = 0;
    if (hit.start > 0 and ui.measureText(c, code[0..hit.end], style, null).w > width - 30) {
        first = hit.start;
        while (first > 0 and hit.start - first < 8 and std.ascii.isAscii(code[first - 1])) first -= 1;
        if (first > 0) v.mono(c, "…", 13, v.muted);
    }
    const mark: ui.Span = .{ .start = @intCast(hit.start - first), .end = @intCast(hit.end - first), .color = v.gold, .background = v.gold.alpha(0.18), .underline = true };
    ui.richText(c, code[first..], &.{mark}, style);
    line.end();
    c.addA11y(box.index, .button, name, code, false, true);
    return box.clicked();
}

fn jumpBlock(w: *W, c: *C, address: u64) void {
    w.dismiss(c);
    w.navigate(.{ .kind = .graph, .address = w.current.address, .symbol = w.current.symbol, .focus = address });
    w.diagram.locateSelection();
}

fn evidence(c: *C, row: live.Row) []const u8 {
    const read = if (row.read) |r| c.print("{s} L{d}", .{ if (row.use()) "USE" else "写后读", r.line + 1 }) else "";
    const write = if (row.write) |r| c.print("DEF L{d}", .{r.line + 1}) else "";
    if (row.read == null) return if (row.write == null) "无直接读写" else write;
    if (row.write == null) return read;
    return if (row.use()) c.print("{s} · {s}", .{ read, write }) else c.print("{s} · {s}", .{ write, read });
}

fn successor(c: *C, graph: *const Snapshot, i: usize) []const u8 {
    const block = graph.blocks[i];
    const edges = block.successors;
    if (edges.len == 0) return if (graph.truncated) "无已知后继" else "出口";
    for (edges) |edge| {
        if (edge.target == block.start) return if (edges.len == 1) "自环" else "分支 · 自环";
    }
    if (edges.len > 1) return c.print("分支 {d}", .{edges.len});
    return if (edges[0].target) |addr| c.print("→ 0x{x}", .{addr}) else "后继未知";
}

fn blockRow(s: *const State, c: *C, graph: *const Snapshot, i: usize) bool {
    const row = s.flow.rows.items[i];
    const active = i == s.block;
    const addr = c.print("0x{x}", .{graph.blocks[i].start});
    const absent = if (s.flow.partial()) "?" else "否";
    const entry = c.print("活入 {s}", .{if (row.live_in) "是" else absent});
    const exit = c.print("活出 {s}", .{if (row.live_out) "是" else absent});
    const proof = evidence(c, row);
    const edges = successor(c, graph, i);
    const tip = c.print("基本块 {s} · {s} · {s}\n{s} · {s}", .{ addr, entry, exit, proof, edges });
    const box = ui.div(c).column().wFull().h(event_h).px(10).justifyCenter().gap(4).bg(if (active) v.selected else v.bg).hover(v.hover).control().tooltip(tip, .{});
    defer box.end();
    const top = ui.div(c).row().wFull().itemsCenter().gap(12);
    const title = ui.div(c).row().w(0).grow().clip();
    v.mono(c, addr, 13, if (active) v.mint else v.ink);
    title.end();
    v.text(c, entry, 12, if (row.live_in) v.blue else v.muted);
    v.text(c, exit, 12, if (row.live_out) v.mint else v.muted);
    top.end();
    const bottom = ui.div(c).row().wFull().itemsCenter().gap(8);
    v.text(c, proof, 12, if (row.write != null) v.gold else if (row.read != null) v.blue else v.muted);
    v.space(c);
    v.text(c, edges, 12, v.muted);
    bottom.end();
    c.addA11y(box.index, .button, tip, if (active) "已选择" else "", false, true);
    return box.clicked();
}

fn blockDetails(w: *W, c: *C, p: *const Snapshot, events: []const Event) void {
    const s = &w.lifetime;
    const graph = w.cached(.graph) orelse {
        s.flow.source = null;
        summary(s, c, p);
        v.text(c, if (w.offline) "离线库未保存控制流图" else if (w.loading != null) "正在加载控制流图…" else "控制流图不可用", 13, v.muted);
        return;
    };
    const flow = &s.flow;
    flow.analyze(w.engine.gpa, graph, p, s.variable, events) catch @panic("OOM");
    if (s.follow_event) {
        s.block = flow.blockFor(p, events[s.cursor]) orelse 0;
        s.follow_event = false;
    }
    summary(s, c, p);
    if (flow.partial()) {
        const reason = c.print("结果不完整{s}{s}{s}{s}", .{
            if (flow.incomplete) " · 控制流图不全" else "",
            if (flow.ambiguous) " · 编号歧义" else "",
            if (flow.unmapped != 0) c.print(" · 未映射 {d}", .{flow.unmapped}) else "",
            if (flow.uncertain != 0) c.print(" · 取址或未知 {d}", .{flow.uncertain}) else "",
        });
        v.text(c, reason, 12, v.gold);
        v.text(c, "仅按已知读写和边推算，? 表示未证实", 12, v.muted);
    } else v.text(c, "USE 先读 · DEF 写入 · 任一路径活跃即计入", 12, v.muted);
    const body = ui.div(c).column().wFull().grow().bg(v.bg).rounded(8).clip();
    defer body.end();
    const top = scroll(c, body.interaction().rect, &s.reveal_block, s.block, event_h);
    var rows = ui.list(c, .{ .count = graph.blocks.len, .row_height = event_h, .scroll_to = top });
    defer rows.end();
    while (rows.next()) |i| {
        if (blockRow(s, c, graph, i)) return jumpBlock(w, c, graph.blocks[i].start);
    }
}

fn details(w: *W, c: *C, p: *const Snapshot, compact: bool) void {
    const s = &w.lifetime;
    const events = s.sequence(s.variable);
    const pane = ui.div(c).column().gap(8).grow();
    defer pane.end();
    _ = if (compact) pane.wFull().h(0) else pane.w(0).hFull();
    if (s.blocks) return blockDetails(w, c, p, events);
    summary(s, c, p);
    sequenceBar(s, c, p, events);
    const body = ui.div(c).column().wFull().grow().bg(v.bg).rounded(8).clip();
    defer body.end();
    const rect = body.interaction().rect;
    const top = scroll(c, rect, &s.reveal_event, s.cursor, event_h);
    var rows = ui.list(c, .{ .count = events.len, .row_height = event_h, .scroll_to = top });
    defer rows.end();
    while (rows.next()) |i| {
        if (result(w, c, p, events[i], i, if (rect) |r| r.w else c.size.w)) return visit(w, c, p, events[i]);
    }
}

pub fn view(w: *W, c: *C) void {
    const s = &w.lifetime;
    const p = w.cached(.pseudocode) orelse return w.dismiss(c);
    if (s.generation != p.generation or !available(w)) return w.dismiss(c);
    const enter = key(c, .enter);
    const compact = c.size.w < 710;
    const head = ui.div(c).row().wFull().itemsCenter().gap(10);
    const tabs = ui.div(c).row().w(if (compact) 0 else 182).gap(3).p(3).rounded(7).bg(v.elevated);
    if (compact) _ = tabs.grow();
    const sequence = v.segment(c, "出现顺序", !s.blocks);
    const blocks = v.segment(c, "控制流", s.blocks);
    tabs.end();
    if ((blocks and !s.blocks) or (sequence and s.blocks)) {
        s.blocks = blocks;
        s.follow_event = true;
        s.reveal_block = true;
        s.reveal_event = true;
        c.changed = true;
    }
    if (!compact) {
        const title = ui.div(c).row().w(0).grow().clip();
        if (w.symbol()) |f| ui.text(c, w.book.name(f), .{ .size = 13, .mono = true, .color = v.blue, .truncate = .ellipsis });
        title.end();
        v.text(c, c.print("{d} 个变量 · {d} 行", .{ p.index.locals.len, p.lines.len }), 12, v.muted);
    }
    head.end();
    if (!s.blocks) v.text(c, "范围仅示伪代码首末位置，不代表控制流活跃区间", 12, v.muted);
    const graph = if (s.blocks) w.cached(.graph) else null;
    keyboard(s, c, if (s.blocks) (if (graph) |g| g.blocks.len else 0) else s.tracks.items[s.variable].len);
    const body = ui.div(c).wFull().h(140).grow().gap(10);
    _ = if (compact) body.column() else body.row();
    chooser(s, c, p, compact);
    details(w, c, p, compact);
    body.end();
    if (w.dialog != .lifetime) return;
    const footer = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer footer.end();
    if (s.blocks and graph == null) {
        v.text(c, "可在出现顺序中查看伪代码位置", 12, v.muted);
        return;
    }
    const unit = if (s.blocks) "基本块" else "位置";
    const hint = if (compact) c.print("← → 变量   ↑ ↓ {s}   Enter 跳转", .{unit}) else c.print("← → 切换变量    ↑ ↓ 选择{s}    Home / End 首末位置    Enter 跳转", .{unit});
    v.text(c, hint, 12, v.muted);
    v.space(c);
    if (enter or v.button(c, "", "跳转", "", true)) {
        if (graph) |g| return jumpBlock(w, c, g.blocks[s.block].start);
        visit(w, c, p, s.sequence(s.variable)[s.cursor]);
    }
}
