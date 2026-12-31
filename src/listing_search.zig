const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const kuna = @import("kuna.zig");
const assembly = @import("assembly.zig");
const v = @import("style.zig");

// 只记地址，切换标签、替换快照后不借用旧指令或标注。
const Hit = struct {
    owner: u64,
    address: u64,

    fn less(_: void, a: Hit, b: Hit) bool {
        return if (a.address == b.address) a.owner < b.owner else a.address < b.address;
    }

    fn instruction(h: Hit, w: *const W) ?kuna.Instruction {
        const p = w.pages.get(.{ .kind = .assembly, .address = h.owner }) orelse return null;
        const ins = @import("adrl.zig").index(w, p).instruction(p, p.instructionAt(h.address) orelse return null);
        return if (ins.address == h.address) ins else null;
    }

    fn visit(h: Hit, w: *W) void {
        var symbol: ?usize = null;
        for (w.functions(), 0..) |f, i| {
            if (f.address != h.owner) continue;
            symbol = i;
            break;
        }
        w.navigate(.{ .address = h.owner, .symbol = symbol, .focus = h.address, .kind = .assembly });
        w.reveal_instruction = true;
    }
};

fn addressText(buf: *[18]u8, address: u64, padded: bool) []const u8 {
    if (padded) return std.fmt.bufPrint(buf, "0x{x:0>8}", .{address}) catch unreachable;
    return std.fmt.bufPrint(buf, "0x{x}", .{address}) catch unreachable;
}

fn targetLabel(w: *const W, ins: kuna.Instruction, buf: *[21]u8) []const u8 {
    const dest = assembly.resolve(w, ins) orelse return "";
    if (dest.symbol(w)) |label| return label;
    if (dest.data) return std.fmt.bufPrint(buf, "data_{x}", .{dest.addr}) catch unreachable;
    return std.fmt.bufPrint(buf, "loc_{x}", .{dest.addr}) catch unreachable;
}

const Query = struct {
    text: []const u8,
    sensitive: bool,
    hex: bool,
    prefixed: bool,

    fn init(text: []const u8, sensitive: bool) Query {
        const prefixed = std.ascii.startsWithIgnoreCase(text, "0x");
        const digits = if (prefixed) text[2..] else text;
        const hex = for (digits) |ch| {
            if (!std.ascii.isHex(ch)) break false;
        } else true;
        return .{ .text = text, .sensitive = sensitive, .hex = hex, .prefixed = prefixed };
    }

    fn find(q: Query, text: []const u8) ?usize {
        return if (q.sensitive) std.mem.find(u8, text, q.text) else std.ascii.findIgnoreCase(text, q.text);
    }

    fn address(q: Query, buf: *[18]u8, addr: u64) []const u8 {
        const padded = addressText(buf, addr, true);
        if (!q.prefixed or q.find(padded) != null) return padded;
        return addressText(buf, addr, false);
    }

    fn matches(q: Query, w: *const W, ins: kuna.Instruction) bool {
        if (q.find(ins.mnemonic) != null or q.find(ins.operands) != null) return true;
        // 跨列搜索如 mov ecx，无需为每条指令拼接文本。
        for (q.text, 0..) |ch, i| {
            if (i > ins.mnemonic.len) break;
            if (ch != ' ' or q.text.len - i - 1 > ins.operands.len) continue;
            const op = ins.mnemonic[ins.mnemonic.len - i ..];
            const args = ins.operands[0 .. q.text.len - i - 1];
            if (q.sensitive) {
                if (std.mem.eql(u8, op, q.text[0..i]) and std.mem.eql(u8, args, q.text[i + 1 ..])) return true;
            } else if (std.ascii.eqlIgnoreCase(op, q.text[0..i]) and std.ascii.eqlIgnoreCase(args, q.text[i + 1 ..])) return true;
        }
        if (q.hex) {
            var buf: [18]u8 = undefined;
            if (q.find(q.address(&buf, ins.address)) != null or q.find(ins.bytes) != null) return true;
        }
        const n = w.book.at(ins.address);
        if (q.find(n.comment) != null or q.find(n.alias) != null or q.find(n.label) != null or (n.marked and q.find("书签") != null)) return true;
        var label: [21]u8 = undefined;
        return q.find(targetLabel(w, ins, &label)) != null;
    }

    fn highlight(q: Query, c: *ui.Context, raw: []const u8, size: f32, color: ui.Color, found: ?usize) void {
        // 长文本保留命中附近的上下文，避开 UTF-8 续字节。
        const limit: usize = if (c.size.w < 520) 12 else 48;
        const first = found orelse {
            ui.text(c, raw, .{ .size = size, .mono = true, .color = color, .truncate = .ellipsis });
            return;
        };
        var from = if (first > limit and raw.len > 18) first - 8 else 0;
        while (from > 0 and raw[from] & 0xc0 == 0x80) from -= 1;
        const text = if (from == 0) raw else c.print("…{s}", .{raw[from..]});
        var spans: std.ArrayList(ui.Span) = .empty;
        var pos = first - from + (text.len - (raw.len - from));
        while (true) {
            const end = pos + q.text.len;
            spans.append(c.alloc(), .{ .start = @intCast(pos), .end = @intCast(end), .color = v.gold, .background = v.gold.alpha(0.2) }) catch @panic("OOM");
            pos = end + (q.find(text[end..]) orelse break);
        }
        ui.richText(c, text, spans.items, .{ .size = size, .mono = true, .color = color, .truncate = .ellipsis });
    }
};

fn hasCurrent(w: *const W) bool {
    return !w.current.data_only and (w.current.symbol != null or switch (w.current.kind) {
        .assembly, .graph, .pseudocode, .hex => true,
        else => false,
    });
}

pub const State = struct {
    pseudo: @import("pseudo_search.zig").State = .{},
    hits: std.ArrayList(Hit) = .empty,
    query: std.ArrayList(u8) = .empty,
    cached: bool = false,
    sensitive: bool = false,
    cursor: usize = 0,
    reveal: bool = true,
    pages: usize = 0,
    functions: usize = 0,
    instructions: usize = 0,
    truncated: bool = false,

    pub fn deinit(s: *State, a: std.mem.Allocator) void {
        s.pseudo.deinit(a);
        s.hits.deinit(a);
        s.query.deinit(a);
    }

    fn rebuild(s: *State, w: *W) void {
        s.cursor = 0;
        s.reveal = true;
        s.pages = w.pages.count();
        s.hits.clearRetainingCapacity();
        s.functions = 0;
        s.instructions = 0;
        s.truncated = false;
        const q = Query.init(s.query.items, s.sensitive);
        if (s.cached) {
            var it = w.pages.ofKind(.assembly);
            while (it.next()) |page| s.scan(w, page.*, q);
            if (s.functions > 1) std.mem.sortUnstable(Hit, s.hits.items, {}, Hit.less);
        } else if (hasCurrent(w)) {
            if (w.cached(.assembly)) |page| s.scan(w, page, q);
        }
    }

    fn scan(s: *State, w: *W, page: *const kuna.Snapshot, q: Query) void {
        s.functions += 1;
        s.instructions += page.instructions.len;
        s.truncated = s.truncated or page.truncated;
        if (q.text.len == 0) return;
        const pairs = @import("adrl.zig").index(w, page);
        for (0..page.instructions.len - pairs.pairs.len) |row| {
            const i = pairs.original(row);
            const ins = pairs.instruction(page, i);
            if (!q.matches(w, ins)) {
                const pair = pairs.pair(i) orelse continue;
                if (q.find(@import("adrl.zig").string(w, pair.addr) orelse "") == null and !q.matches(w, page.instructions[i + 1])) continue;
            }
            s.hits.append(w.engine.gpa, .{ .owner = page.request.address, .address = ins.address }) catch @panic("OOM");
        }
    }
};

pub fn open(w: *W) void {
    const s = &w.listing_search;
    if (!hasCurrent(w)) s.cached = true;
    if (s.query.items.len > 0) {
        w.input.set(s.query.items);
        w.input.want_selection = .{ 0, s.query.items.len };
    }
    s.rebuild(w);
}

pub fn repeat(w: *W, forward: bool) void {
    const s = &w.listing_search;
    if (s.query.items.len == 0) return w.openDialog(.listing_search);
    // 关闭期间标注和反汇编缓存都可能改变。
    s.rebuild(w);
    const hits = s.hits.items;
    if (hits.len == 0) return w.openDialog(.listing_search);
    const pos = Hit{ .owner = w.current.address, .address = w.selected_address };
    var lo: usize = 0;
    var hi = hits.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const before = if (forward) !Hit.less({}, pos, hits[mid]) else Hit.less({}, hits[mid], pos);
        if (before) lo = mid + 1 else hi = mid;
    }
    s.cursor = if (forward) lo % hits.len else if (lo == 0) hits.len - 1 else lo - 1;
    hits[s.cursor].visit(w);
}

fn option(c: *ui.Context, label: []const u8, active: bool, check: bool) bool {
    ui.key(c, label);
    const b = ui.div(c).row().hFull().w(0).grow().gap(4).center().rounded(6).bg(if (active) v.selected else v.elevated).hover(v.hover).control();
    defer b.end();
    if (check and active) ui.icon(c, "checkmark", .{ .size = 12, .color = v.mint });
    v.text(c, label, if (c.size.w < 470) 12 else 13, if (active) v.mint else v.muted);
    return b.clicked();
}

fn options(w: *W, c: *ui.Context) bool {
    const s = &w.listing_search;
    const bar = ui.div(c).row().wFull().h(30).gap(if (c.size.w < 470) 3 else 7);
    defer bar.end();
    const current = hasCurrent(w) and option(c, if (w.current.symbol == null) "当前地址" else "当前函数", !s.cached, false);
    const cached = option(c, "已缓存函数", s.cached, false);
    const sensitive = option(c, "区分大小写", s.sensitive, true);
    if (current or cached) s.cached = cached;
    if (sensitive) s.sensitive = !s.sensitive;
    return current or cached or sensitive;
}

fn empty(w: *W, c: *ui.Context, submitted: bool) void {
    const s = &w.listing_search;
    const pane = ui.div(c).column().wFull().grow().center().gap(12);
    defer pane.end();
    ui.icon(c, "magnifyingglass", .{ .size = 24, .color = v.mint });
    if (s.functions == 0) {
        if (w.loading == .assembly) return v.text(c, "正在载入反汇编…", 14, v.muted);
        v.text(c, if (s.cached) "暂无已缓存的反汇编" else "当前函数尚未载入反汇编", 14, v.muted);
        if (w.offline) return v.text(c, "请重新关联原文件后载入", 12, v.faint);
        if (w.error_message.text().len > 0) v.text(c, w.error_message.text(), 12, v.red);
        const current = hasCurrent(w);
        if (!current and w.functions().len == 0) return;
        if (v.button(c, "", if (current) "载入当前反汇编" else "载入入口函数", "Enter", false) or submitted) {
            if (current) {
                w.switchTo(.assembly);
            } else {
                const i = w.auto.entry;
                w.navigate(.{ .address = w.functions()[i].address, .symbol = i });
            }
            w.input.focus();
        }
    } else if (s.instructions == 0) {
        v.text(c, "反汇编中没有指令", 14, v.muted);
    } else if (s.query.items.len == 0) {
        v.text(c, "输入文本查找反汇编指令", 14, v.muted);
    } else {
        v.text(c, "没有匹配的指令", 14, v.muted);
    }
}

const row_height = 50;

fn result(w: *W, c: *ui.Context, q: Query, hit: Hit, active: bool) bool {
    const ins = hit.instruction(w) orelse return false;
    const n = w.book.at(ins.address);
    var addr_buf: [18]u8 = undefined;
    var label_buf: [21]u8 = undefined;
    const addr = q.address(&addr_buf, ins.address);
    const target = targetLabel(w, ins, &label_buf);
    const code = if (ins.operands.len == 0) ins.mnemonic else c.print("{s} {s}", .{ ins.mnemonic, ins.operands });
    const owner = if (w.map.function(w, hit.owner)) |f| w.book.name(f) else c.print("0x{x}", .{hit.owner});
    const row = ui.div(c).row().wFull().h(row_height).px(10).gap(10).itemsCenter().bg(if (active) v.selected else v.bg).hover(v.hover).control().tooltip(if (n.comment.len > 0) n.comment else code, .{});
    defer row.end();
    {
        const left = ui.div(c).column().w(if (addr.len > 10) 134 else 94).gap(3).clip();
        defer left.end();
        q.highlight(c, addr, 12, if (active) v.mint else v.muted, q.find(addr));
        v.text(c, owner, 11, v.faint);
    }
    const body = ui.div(c).column().w(0).grow().gap(3).clip();
    defer body.end();
    q.highlight(c, code, 13, v.ink, q.find(code));
    const meta = ui.div(c).row().wFull().gap(10).itemsCenter().clip();
    defer meta.end();
    // 窄屏先展示命中项，其余标注排在后面。
    const details = [_]struct { []const u8, ui.Color }{
        .{ if (n.marked) "书签" else "", v.gold },
        .{ n.label, v.gold },
        .{ n.alias, v.mint },
        .{ target, v.blue },
        .{ n.comment, v.gold },
        .{ ins.bytes, v.faint },
    };
    var offsets: [details.len]?usize = undefined;
    for (details, &offsets) |detail, *offset| offset.* = q.find(detail[0]);
    for ([_]bool{ true, false }) |matched| {
        for (details, offsets) |detail, offset| {
            const text, const color = detail;
            if (text.len > 0 and (offset != null) == matched) q.highlight(c, text, 12, color, offset);
        }
    }
    return row.clicked();
}

pub fn view(w: *W, c: *ui.Context) void {
    const s = &w.listing_search;
    const up = c.shortcut(.{ .key = ui.Shortcut.up }) or c.input.key == .up;
    const down = c.shortcut(.{ .key = ui.Shortcut.down }) or c.input.key == .down;
    if (up or down) c.input.key = null;
    const field = ui.textField(c, &w.input, .{ .width = .fill, .placeholder = "地址、字节、助记符、操作数或标注" });
    const toggled = options(w, c);
    if (toggled) w.input.focus();
    const text = std.mem.trim(u8, w.input.text(), " \t\r\n");
    const changed = !std.mem.eql(u8, s.query.items, text);
    if (changed) {
        s.query.clearRetainingCapacity();
        s.query.appendSlice(w.engine.gpa, text) catch @panic("OOM");
    }
    if (changed or toggled or s.pages != w.pages.count()) {
        const prev = if (!changed and !toggled and s.hits.items.len > 0) s.hits.items[s.cursor] else null;
        s.rebuild(w);
        if (prev) |h| {
            for (s.hits.items, 0..) |item, i| {
                if (item.owner != h.owner or item.address != h.address) continue;
                s.cursor = i;
                break;
            }
        }
    }
    const hits = s.hits.items;
    if (up or down) {
        s.reveal = true;
        s.cursor = if (up) s.cursor -| 1 else @min(s.cursor + 1, hits.len -| 1);
        c.changed = true;
    }
    if (field.submitted and hits.len > 0) {
        w.dismiss(c);
        return hits[s.cursor].visit(w);
    }
    const body = ui.div(c).column().wFull().h(110).grow().bg(v.bg).rounded(8).clip();
    if (hits.len == 0) {
        empty(w, c, field.submitted);
    } else {
        var scroll: ?f32 = null;
        if (s.reveal) {
            if (body.interaction().rect) |rect| {
                const y = @as(f32, @floatFromInt(s.cursor)) * row_height;
                const top = ui.scrollOffset(c, c.peekId(null), .y);
                if (y < top or y + row_height > top + rect.h) scroll = @max(0, y - @max(0, rect.h - row_height) * 0.4);
                s.reveal = false;
            } else c.frameIn(0);
        }
        const q = Query.init(s.query.items, s.sensitive);
        var rows = ui.list(c, .{ .count = hits.len, .row_height = row_height, .scroll_to = scroll });
        defer rows.end();
        while (rows.next()) |i| {
            ui.keyInt(c, i);
            if (result(w, c, q, hits[i], i == s.cursor)) {
                w.dismiss(c);
                hits[i].visit(w);
                break;
            }
        }
    }
    body.end();
    const footer = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer footer.end();
    v.mono(c, c.print("{d}/{d}", .{ if (hits.len > 0) s.cursor + 1 else 0, hits.len }), 12, v.mint);
    const scope = if (s.cached) c.print("{d} 份反汇编", .{s.functions}) else if (w.symbol()) |f| w.book.name(f) else c.print("0x{x}", .{w.current.address});
    const summary = ui.div(c).row().w(0).grow().clip();
    v.text(c, c.print("{s} · {d} 条指令{s}", .{ scope, s.instructions, if (s.truncated) " · 已截断" else "" }), 12, v.muted);
    summary.end();
    if (c.size.w >= 560) {
        v.text(c, "上下键选择", 12, v.faint);
        v.keycap(c, "Enter");
        v.text(c, "跳转", 12, v.faint);
    }
}
