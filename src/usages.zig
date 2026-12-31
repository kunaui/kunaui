const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const Snapshot = @import("kuna.zig").Snapshot;
const pseudo = @import("pseudocode.zig");
const access = @import("access.zig");
const v = @import("style.zig");

pub const Hit = struct {
    function: u64,
    generation: usize,
    token: usize,
    line: usize,
    address: ?u64,
    mode: access.Kind = .unknown,

    fn before(_: void, lhs: Hit, rhs: Hit) bool {
        return if (lhs.function == rhs.function) lhs.token < rhs.token else lhs.function < rhs.function;
    }

    pub fn page(h: Hit, w: *const W) ?*const Snapshot {
        const p = w.pages.get(.{ .kind = .pseudocode, .address = h.function }) orelse return null;
        return if (p.generation == h.generation) p else null;
    }
};

// 同一行可能有多处使用。只记录可核对的指令，不把数据地址当作指令。
pub fn collect(a: std.mem.Allocator, w: *const W, addr: u64, hits: *std.ArrayList(Hit), filter: *access.Filter) !void {
    hits.clearRetainingCapacity();
    filter.reset();
    var it = w.pages.ofKind(.pseudocode);
    while (it.next()) |entry| {
        const p = entry.*;
        for (p.index.globals) |pos| {
            const t = p.index.tokens[pos.token];
            if (t.data() != addr) continue;
            const mode = access.classify(p.index.tokens, pos.token);
            if (!filter.include(mode)) continue;
            const sites = p.sourceAddresses(pos.line);
            const site = if (t.address) |ip| (if (p.sourceSlot(pos.line, ip) != null) ip else null) else if (sites.len == 1) sites[0] else null;
            try hits.append(a, .{ .function = p.request.address, .generation = p.generation, .token = pos.token, .line = pos.line, .address = site, .mode = mode });
        }
    }
    std.mem.sortUnstable(Hit, hits.items, {}, Hit.before);
}

pub const State = struct {
    global: ?u64 = null,
    filter: access.Filter = .{},
    functions: usize = 0,
    hits: std.ArrayList(Hit) = .empty,
    cursor: usize = 0,
    reveal: bool = true,

    pub fn deinit(s: *State, a: std.mem.Allocator) void {
        s.hits.deinit(a);
        s.* = .{};
    }
};

fn update(w: *W, addr: u64) void {
    const s = &w.usages;
    collect(w.engine.gpa, w, addr, &s.hits, &s.filter) catch @panic("OOM");
    s.cursor = 0;
    s.reveal = true;
    s.functions = 0;
    for (s.hits.items, 0..) |h, i| {
        if (i == 0 or s.hits.items[i - 1].function != h.function) s.functions += 1;
        if (w.current.kind == .pseudocode and h.function == w.current.address and h.token == w.source.token) s.cursor = i;
    }
}

pub fn open(w: *W) void {
    const s = &w.usages;
    s.filter = .{};
    s.global = @import("globals.zig").addressOf(w);
    if (s.global) |addr| return update(w, addr);
    s.hits.clearRetainingCapacity();
    s.cursor = 0;
    s.reveal = true;
    if (w.current.kind != .pseudocode or w.show_list) return;
    const p = w.page() orelse return;
    const selected = w.source.selected(p) orelse return;
    if (!selected.local()) return;

    // 同一行的多次使用也要分别保留，字段和字符串不参与匹配。
    for (0..p.lines.len) |line| {
        for (p.index.row(line), p.index.starts[line]..) |t, token| {
            if (t.local() and selected.same(t)) {
                if (token == w.source.token) s.cursor = s.hits.items.len;
                s.hits.append(w.engine.gpa, .{
                    .function = p.request.address,
                    .generation = p.generation,
                    .token = token,
                    .line = line,
                    .address = pseudo.mapping(p, line, t.address),
                }) catch @panic("OOM");
            }
        }
    }
}

fn visit(w: *W, c: *ui.Context, p: *const Snapshot, h: Hit) void {
    w.dismiss(c);
    if (w.usages.global != null) {
        const symbol = for (w.functions(), 0..) |f, i| {
            if (f.address == h.function) break i;
        } else null;
        w.navigate(.{ .address = h.function, .symbol = symbol, .kind = .pseudocode, .focus = h.address });
        w.panels.last_code = w.selected_address;
        w.panels.code_line = h.line;
        w.source = .{ .token = h.token, .reveal = h.line };
    } else pseudo.jumpToken(w, p, h.line, h.token);
}

pub fn view(w: *W, c: *ui.Context) void {
    const s = &w.usages;
    if (s.global) |addr| {
        if (s.filter.total != 0 and s.filter.draw(c)) update(w, addr);
    }
    const hits = s.hits.items;
    if (hits.len == 0) {
        const empty = ui.div(c).column().wFull().grow().center().gap(12).rounded(8).bg(v.bg);
        defer empty.end();
        ui.icon(c, "magnifyingglass", .{ .size = 24, .color = v.mint });
        if (s.global) |addr| {
            v.mono(c, c.print("0x{x}", .{addr}), 13, v.gold);
            if (s.filter.total != 0) return v.text(c, "没有此类访问，选择「全部」查看其余位置。", 13, v.muted);
            v.text(c, "缓存的伪代码中没有匹配的全局地址。", 13, v.muted);
            v.text(c, c.print("关闭后按 {s} 查看交叉引用。", .{w.keys.hint(.refs)}), 12, v.faint);
            return;
        }
        v.text(c, "请先在伪代码中选择局部变量或参数。", 13, v.muted);
        v.text(c, c.print("选中后按 {s} 查看使用位置", .{w.keys.hint(.refs)}), 12, v.faint);
        return;
    }
    const up = c.shortcut(.{ .key = ui.Shortcut.up }) or c.input.key == .up;
    const down = c.shortcut(.{ .key = ui.Shortcut.down }) or c.input.key == .down;
    if (up or down) {
        c.input.key = null;
        s.cursor = if (up) s.cursor -| 1 else @min(s.cursor + 1, hits.len - 1);
        s.reveal = true;
        c.changed = true;
    }
    const p = hits[s.cursor].page(w) orelse return w.dismiss(c);
    if (c.shortcut(.{ .key = ui.Shortcut.enter }) or c.input.key == .enter) {
        c.input.key = null;
        return visit(w, c, p, hits[s.cursor]);
    }
    const token = p.index.tokens[hits[s.cursor].token];
    const head = ui.div(c).row().wFull().itemsCenter().gap(9);
    v.text(c, if (s.global != null) "全局变量" else if (token.is("parameter")) "参数" else "局部变量", 13, v.muted);
    const label = ui.div(c).row().w(0).grow().itemsCenter().gap(10).clip();
    v.mono(c, pseudo.display(w, token), 14, v.gold);
    if (s.global) |addr| {
        v.mono(c, c.print("0x{x}", .{addr}), 12, v.blue);
    } else if (w.symbol()) |f| v.mono(c, w.book.name(f), 12, v.blue);
    label.end();
    v.text(c, c.print("{d} 处", .{hits.len}), 13, v.muted);
    head.end();
    if (s.global != null) v.text(c, c.print("来自 {d} 个函数的缓存伪代码", .{s.functions}), 12, v.muted);

    const body = ui.div(c).column().wFull().h(90).grow().bg(v.bg).rounded(8).clip();
    {
        defer body.end();
        var scroll_to: ?f32 = null;
        if (s.reveal) {
            if (body.interaction().rect) |r| {
                const y = @as(f32, @floatFromInt(s.cursor)) * row_height;
                scroll_to = @max(0, y - @max(0, r.h - row_height) * 0.4);
                s.reveal = false;
            } else c.frameIn(0);
        }
        var rows = ui.list(c, .{ .count = hits.len, .row_height = row_height, .scroll_to = scroll_to });
        defer rows.end();
        while (rows.next()) |i| {
            const h = hits[i];
            const target = h.page(w) orelse return w.dismiss(c);
            if (result(w, c, target, h, i == s.cursor)) return visit(w, c, target, h);
        }
    }
    const footer = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer footer.end();
    v.text(c, "↑ ↓ 选择    Enter 跳转", 12, v.muted);
    v.space(c);
    if (v.button(c, "", "跳转", "", true)) visit(w, c, p, hits[s.cursor]);
}

const row_height = 62;

fn result(w: *const W, c: *ui.Context, p: *const Snapshot, h: Hit, active: bool) bool {
    const spans = c.alloc().alloc(ui.Span, p.index.row(h.line).len) catch @panic("OOM");
    const code = pseudo.lineText(w, c, p, h.line, spans);
    const t = p.index.tokens[h.token];
    const row = ui.div(c).column().wFull().h(row_height).px(10).py(8).gap(5).bg(if (active) v.selected else v.bg).hover(v.hover).control().tooltip(code, .{});
    defer row.end();
    const head = ui.div(c).row().wFull().itemsCenter().gap(9);
    v.mono(c, c.print("L{d}", .{h.line + 1}), 12, v.blue);
    if (w.usages.global != null) {
        h.mode.draw(c);
        const label = ui.div(c).row().w(0).grow().clip();
        const f = w.map.function(w, h.function);
        v.mono(c, if (f != null and f.?.address == h.function) w.book.name(f.?) else c.print("0x{x}", .{h.function}), 13, v.ink);
        label.end();
    } else {
        v.text(c, if (t.decl != null) "声明" else "使用", 12, if (t.decl != null) v.gold else v.muted);
        v.space(c);
    }
    if (h.address) |addr| v.mono(c, c.print("0x{x}", .{addr}), 12, v.mint) else v.text(c, "无映射地址", 12, v.faint);
    head.end();
    const snippet = ui.div(c).row().wFull().clip();
    const selected = spans[h.token - p.index.starts[h.line]];
    // 长行从命中位置附近开始，悬停仍显示整行。
    const style: ui.TextStyle = .{ .size = 13, .color = v.ink, .mono = true, .truncate = .ellipsis };
    var first: usize = 0;
    const available = @min(760, c.size.w - 30) - 80;
    if (selected.start > 0 and ui.measureText(c, code[0..selected.end], style, null).w > available) {
        first = selected.start;
        while (first > 0 and selected.start - first < 10 and std.ascii.isAscii(code[first - 1])) {
            if (ui.measureText(c, code[first - 1 .. selected.end], style, null).w + 20 > available) break;
            first -= 1;
        }
        if (first > 0) v.mono(c, "… ", 13, v.muted);
    }
    const span: ui.Span = .{ .start = @intCast(selected.start - first), .end = @intCast(selected.end - first), .color = v.gold, .background = v.gold.alpha(0.18), .underline = true };
    ui.richText(c, code[first..], &.{span}, style);
    snippet.end();
    return row.clicked();
}
