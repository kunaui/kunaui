const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const W = @import("workspace.zig").Workspace;
const v = @import("style.zig");
const A = std.mem.Allocator;
const C = ui.Context;

pub const Table = struct {
    dispatch: u64,
    table: ?u64 = null,
    cases: ?usize = null,
    truncated: bool = false,
    targets: []const u64,

    fn before(_: void, a: Table, b: Table) bool {
        return a.dispatch < b.dispatch;
    }
    fn order(addr: u64, row: Table) std.math.Order {
        return std.math.order(addr, row.dispatch);
    }
};

pub fn decode(page: *kuna.Snapshot, bytes: []const u8) !void {
    const a = page.arena.allocator();
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };
    // 老库只有调用点数组，空数组也需要补建。
    if (std.mem.startsWith(u8, std.mem.trimStart(u8, bytes, " \n\r\t"), "[")) {
        page.calls = try std.json.parseFromSliceLeaky([]kuna.Call, a, bytes, options);
        return;
    }
    const Doc = struct { calls: []const kuna.Call, switches: ?[]Table };
    const doc = try std.json.parseFromSliceLeaky(Doc, a, bytes, options);
    page.calls = doc.calls;
    if (doc.switches) |items| {
        std.mem.sortUnstable(Table, items, {}, Table.before);
        page.switches = items;
    }
}

pub fn at(w: *const W, addr: u64) ?Table {
    const rows = (w.cached(.calls) orelse return null).switches orelse return null;
    return rows[std.sort.binarySearch(Table, rows, addr, Table.order) orelse return null];
}

pub fn caption(w: *const W, c: *C, addr: u64) void {
    const t = at(w, addr) orelse return;
    v.mono(c, c.print("  switch · {d} 槽{s}", .{ t.targets.len, if (t.truncated) "（截断）" else "" }), 12, v.accent);
}

pub const State = struct {
    hits: std.ArrayList(usize) = .empty,
    counts: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    current: usize = 0,
    slot: usize = 0,
    fresh: bool = true,
    reveal: bool = false,
    reveal_table: bool = false,

    pub fn deinit(s: *State, a: A) void {
        s.hits.deinit(a);
        s.counts.deinit(a);
    }

    fn select(s: *State, a: A, t: Table, i: usize, target: ?u64) void {
        s.current = i;
        s.slot = 0;
        s.reveal = true;
        s.counts.clearRetainingCapacity();
        for (t.targets, 0..) |addr, j| {
            const item = s.counts.getOrPutValue(a, addr, 0) catch @panic("OOM");
            if (target == addr and item.value_ptr.* == 0) s.slot = j;
            item.value_ptr.* += 1;
        }
    }

    fn filter(s: *State, w: *W, rows: []const Table) void {
        const a = w.engine.gpa;
        const query = std.mem.trim(u8, w.input.text(), " \t");
        const digits = if (std.ascii.startsWithIgnoreCase(query, "0x")) query[2..] else query;
        const addr = std.fmt.parseInt(u64, digits, 16) catch null;
        s.hits.clearRetainingCapacity();
        s.fresh = false;
        s.reveal_table = true;
        var best: usize = 0;
        var rank: u8 = 0;
        for (rows, 0..) |t, i| {
            const f = w.map.function(w, t.dispatch);
            const exact = if (addr) |n| n == t.dispatch or n == t.table or (f != null and n == f.?.address) else false;
            if (query.len > 0 and !exact) {
                const by_name = if (f) |func| contains(func.name, query) or contains(w.book.name(func), query) else false;
                if (!by_name and (addr == null or std.mem.findScalar(u64, t.targets, addr.?) == null)) continue;
            }
            const score: u8 = if (exact) 4 else if (t.dispatch == w.selected_address) 3 else if (f != null and f.?.address == w.current.address) 2 else 1;
            if (score > rank) {
                rank = score;
                best = s.hits.items.len;
            }
            s.hits.append(a, i) catch @panic("OOM");
        }
        if (s.hits.items.len > 0) s.select(a, rows[s.hits.items[best]], best, addr orelse w.selected_address);
    }
};

fn contains(text: []const u8, q: []const u8) bool {
    return std.ascii.findIgnoreCase(text, q) != null;
}

pub fn open(w: *W) void {
    w.switches.fresh = true;
    w.input.clear();
    w.input.focus();
}

fn jump(w: *W, c: *C, addr: u64, kind: kuna.Kind) void {
    const owner = w.map.function(w, addr);
    const start = if (owner) |f| f.address else addr;
    if (w.offline and !w.pages.contains(.{ .kind = kind, .address = start })) {
        w.error_message.set("离线数据库没有缓存目标页面，请重新关联原文件。");
        c.changed = true;
        return;
    }
    w.dismiss(c);
    w.openAt(addr, kind);
}

fn tableList(w: *W, c: *C, rows: []const Table, compact: bool) void {
    const s = &w.switches;
    ui.key(c, "dispatch-list");
    const box = ui.div(c).column().clip().rounded(6).border(v.border).bg(v.bg);
    const panel = if (compact) box.wFull().h(if (s.hits.items.len == 1) 54 else 108) else box.w(270).hFull();
    defer panel.end();
    var list = ui.list(c, .{ .count = s.hits.items.len, .row_height = 52, .scroll_to = if (s.reveal_table) @as(f32, @floatFromInt(s.current)) * 52 else null });
    defer list.end();
    s.reveal_table = false;
    while (list.next()) |i| {
        ui.keyInt(c, i);
        const t = rows[s.hits.items[i]];
        const chosen = s.current == i;
        const name = if (w.map.function(w, t.dispatch)) |f| w.book.name(f) else "未知函数";
        const row = ui.div(c).column().wFull().h(52).px(10).py(7).gap(4).clip().bg(if (chosen) v.selected else v.bg).hover(v.hover).control().tooltip(name, .{});
        defer row.end();
        v.text(c, name, 14, if (chosen) v.accent else v.ink);
        const detail = ui.div(c).row().itemsCenter().wFull().gap(6);
        v.mono(c, c.print("0x{x}", .{t.dispatch}), 12, v.muted);
        v.space(c);
        v.text(c, c.print("{d} 槽", .{t.targets.len}), 12, v.muted);
        detail.end();
        if (row.clicked()) {
            s.select(w.engine.gpa, t, i, null);
            w.error_message.clear();
            c.changed = true;
        }
    }
}

fn destinations(w: *W, c: *C, t: Table, compact: bool) void {
    const s = &w.switches;
    const area = ui.div(c).column().gap(9).grow().clip();
    const panel = if (compact) area.wFull().h(0) else area.hFull().w(0);
    defer panel.end();
    const head = ui.div(c).row().wFull().gap(8).itemsCenter().clip();
    const dispatch = v.button(c, "", c.print("分派 0x{x}", .{t.dispatch}), "", false);
    const base = if (t.table) |addr| v.button(c, "", c.print("表址 0x{x}", .{addr}), "", false) else false;
    head.end();
    if (dispatch) return jump(w, c, t.dispatch, .assembly);
    if (base) return jump(w, c, t.table.?, .hex);
    const stats = ui.div(c).row().wFull().itemsCenter().gap(10).clip();
    v.text(c, c.print("{d} 个槽位  ·  {d} 个目标", .{ t.targets.len, s.counts.count() }), 13, v.ink);
    if (t.truncated) v.text(c, "已截断", 12, v.gold);
    if (t.cases) |n| v.text(c, c.print("边界检查 {d} 项", .{n}), 12, v.muted);
    stats.end();
    if (t.targets.len == 0) return v.text(c, "没有可读取的目标地址", 13, v.muted);
    const header = ui.div(c).row().wFull().itemsCenter().px(10).gap(10);
    const first = ui.div(c).w(56);
    v.text(c, "槽位", 12, v.muted);
    first.end();
    v.text(c, "目标地址", 12, v.muted);
    v.space(c);
    v.text(c, "共用槽数", 12, v.muted);
    header.end();
    ui.key(c, "switch-targets");
    const body = ui.div(c).column().wFull().grow().h(0).rounded(6).border(v.border).bg(v.bg).clip();
    const height = if (body.interaction().rect) |rect| rect.h else 0;
    const y = @as(f32, @floatFromInt(s.slot)) * 36 - height * 0.4;
    var list = ui.list(c, .{ .count = t.targets.len, .row_height = 36, .scroll_to = if (s.reveal) @max(0, y) else null });
    s.reveal = false;
    var clicked: ?u64 = null;
    while (list.next()) |i| {
        ui.keyInt(c, i);
        const addr = t.targets[i];
        const count = s.counts.get(addr).?;
        const selected = s.slot == i;
        const related = addr == t.targets[s.slot];
        const row = ui.div(c).row().wFull().h(36).px(10).gap(10).itemsCenter().clip().bg(if (selected) v.selected else if (related) v.accent.alpha(0.06) else v.bg).hover(v.hover).control();
        defer row.end();
        const num = ui.div(c).w(56);
        v.mono(c, c.print("#{d}", .{i}), 12, if (related) v.accent else v.muted);
        num.end();
        v.mono(c, c.print("0x{x}", .{addr}), 13, if (selected) v.accent else v.ink);
        const label = ui.div(c).w(0).grow().clip();
        const note = w.book.at(addr);
        if (!compact) v.text(c, if (note.alias.len > 0) note.alias else note.comment, 12, v.muted);
        label.end();
        v.mono(c, c.print("{d}", .{count}), 12, if (count > 1) v.accent else v.faint);
        if (row.clicked()) {
            s.slot = i;
            clicked = addr;
        }
    }
    list.end();
    body.end();
    if (clicked) |addr| return jump(w, c, addr, .assembly);
    v.text(c, "槽位从 0 开始，源码 case 值可能不同。", 12, v.muted);
}

pub fn view(w: *W, c: *C) void {
    const s = &w.switches;
    const page = w.cached(.calls);
    const rows = (if (page) |p| p.switches else null) orelse {
        if (w.loading != null) return v.text(c, "正在分析跳转表…", 14, v.muted);
        if (w.offline) return v.text(c, "离线数据库缺少跳转表，请重新关联原文件。", 13, v.muted);
        v.text(c, w.error_message.text(), 13, v.muted);
        if (v.button(c, "", "重新加载", "", false)) w.openDialog(.switches);
        return;
    };
    if (rows.len == 0) return v.text(c, "当前文件没有识别到跳转表", 14, v.muted);
    const compact = c.size.w < 710;
    const up = c.shortcut(.{ .key = ui.Shortcut.up }) or c.input.key == .up;
    const down = c.shortcut(.{ .key = ui.Shortcut.down }) or c.input.key == .down;
    if (up or down) c.input.key = null;
    const bar = ui.div(c).row().wFull().itemsCenter().gap(10);
    const input = ui.textField(c, &w.input, .{ .width = .fill, .placeholder = if (compact) "函数名或地址" else "搜索函数名、分派地址、表址或目标地址" });
    if (s.fresh or input.changed) {
        w.map.prepare(w);
        s.filter(w, rows);
        w.error_message.clear();
    }
    v.text(c, c.print("{d}/{d} 张表", .{ s.hits.items.len, rows.len }), 12, v.muted);
    bar.end();
    if (s.hits.items.len == 0) return v.text(c, "没有匹配的跳转表", 14, v.muted);
    const body = ui.div(c).grow().wFull().h(0).gap(12).clip();
    const layout = if (compact) body.column() else body.row();
    tableList(w, c, rows, compact);
    const t = rows[s.hits.items[s.current]];
    if ((up or down) and t.targets.len > 0) {
        s.slot = if (down) @min(t.targets.len - 1, s.slot + 1) else s.slot -| 1;
        s.reveal = true;
        c.changed = true;
    }
    destinations(w, c, t, compact);
    layout.end();
    if (w.dialog != .switches) return;
    if (w.error_message.text().len > 0) v.text(c, w.error_message.text(), 12, v.gold);
    const foot = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer foot.end();
    if (!compact) v.text(c, "↑ ↓ 选择槽位    Enter 跳转到目标    点击表址查看原始字节", 12, v.muted);
    v.space(c);
    if (t.targets.len != 0) {
        const addr = t.targets[s.slot];
        if (v.button(c, "doc.on.doc", "复制地址", "", false)) c.clipboard.write(c.clipboard.ctx, c.print("0x{x}", .{addr}));
        if (v.button(c, "", "跳转到目标", "", true) or input.submitted or c.input.key == .enter) jump(w, c, addr, .assembly);
    }
}
