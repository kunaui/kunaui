const std = @import("std");
const ui = @import("nanoui").ui;
const v = @import("style.zig");
const members = @import("class_members.zig");
const Table = @import("kuna.zig").VTable;
const W = @import("workspace.zig").Workspace;
const C = ui.Context;
const Row = members.Row;

// 空隙没有证据。只有起点的基类、偏移未知的访问仍可选，但不占据字节。
const Item = struct {
    index: ?usize,
    start: u64 = 0,
    end: u64 = 0,

    fn from(row: Row, i: usize) Item {
        const marker = Item{ .index = i };
        const start = row.offset orelse return marker;
        const width = row.width orelse return marker;
        if (width == 0 or width > std.math.maxInt(u64) - start) return marker;
        return .{ .index = i, .start = start, .end = start + width };
    }

    fn color(item: Item, rows: []const Row) ui.Color {
        const row = rows[item.index orelse return v.faint];
        if (row.overlap) return v.gold;
        return switch (row.kind) {
            .vptr, .base => v.purple,
            .read => v.blue,
            .write => v.mint,
            .field => v.accent,
        };
    }
};

pub const Map = struct {
    visible: bool = false,
    rows: std.ArrayList(Item) = .empty,
    cursor: usize = 0,
    reveal: bool = true,
    height: f32 = 0,
    extent: u64 = 0,
    covered: u64 = 0,
    gaps: usize = 0,
    bounds: ?ui.Rect = null,

    pub fn reset(m: *Map, visible: bool) void {
        m.rows.clearRetainingCapacity();
        m.* = .{ .rows = m.rows, .visible = visible };
    }

    // 按证据的起点顺序取区间并集。相同范围保留每个来源，只统计一次。
    pub fn prepare(m: *Map, a: std.mem.Allocator, rows: []const Row, selected: usize) !void {
        if (m.rows.items.len != 0) return;
        errdefer m.reset(m.visible);
        var gap_at: usize = 0;
        for (rows, 0..) |row, i| {
            const item = Item.from(row, i);
            if (item.end > m.extent) {
                if (item.start > m.extent) {
                    try m.rows.insert(a, gap_at, .{ .index = null, .start = m.extent, .end = item.start });
                    m.gaps += 1;
                }
                m.covered += item.end - @max(item.start, m.extent);
                m.extent = item.end;
            }
            try m.rows.append(a, item);
            if (row.offset != null and row.offset.? < m.extent) gap_at = m.rows.items.len;
        }
        for (m.rows.items, 0..) |item, i| {
            if (item.index == selected) {
                m.cursor = i;
                break;
            }
        }
    }

    // 重叠和重复访问可以在同一个字节上循环选择。
    pub fn locate(m: *const Map, offset: u64) ?usize {
        var first: ?usize = null;
        for (m.rows.items, 0..) |item, i| {
            if (item.start > offset) break;
            if (item.end <= offset) continue;
            if (i > m.cursor) return i;
            if (first == null) first = i;
        }
        return first;
    }

    fn position(m: *const Map, offset: u64, width: f32) f32 {
        return width * @as(f32, @floatFromInt(offset)) / @as(f32, @floatFromInt(m.extent));
    }

    fn offsetAt(m: *const Map, x: f32, width: f32) u64 {
        if (x >= width) return m.extent - 1;
        return @min(m.extent - 1, @as(u64, @intFromFloat(@as(f64, @max(0, x)) / width * @as(f64, @floatFromInt(m.extent)))));
    }

    fn pick(m: *Map, w: *W, c: *C, index: usize, reveal: bool) void {
        m.cursor = index;
        m.reveal = reveal;
        w.vtables.message = null;
        c.focusId(0);
        c.changed = true;
    }
};

fn stripe(cv: anytype, x: f32, width: f32, y: f32, h: f32) void {
    cv.rect(.{ .x = x, .y = y, .w = width, .h = h }, v.faint.alpha(0.12), 0);
    var pos = x + 1;
    while (pos + 5 < x + width) : (pos += 7) {
        cv.line(.{ .x = pos, .y = y + h }, .{ .x = pos + 5, .y = y }, .{ .width = 1, .color = v.faint.alpha(0.6) });
    }
}

fn owner(w: *const W, c: *C, tables: []const Table, row: Row) []const u8 {
    const t = tables[row.table];
    if (row.kind == .base) return w.vtables.aliases.baseName(t.bases[row.slot]);
    const origin = if (t.offset == 0) "主表" else if (t.offset != null and t.offset.? < 0)
        c.print("次表 +0x{x}", .{@abs(t.offset.?)})
    else
        c.print("表 0x{x}", .{t.address});
    const name = w.vtables.aliases.name(t);
    if (row.kind == .vptr) return c.print("{s} · {s}", .{ origin, name });
    return c.print("{s} #{d} · {s}", .{ origin, row.slot, name });
}

fn title(c: *C, tables: []const Table, row: Row) []const u8 {
    return switch (row.kind) {
        .base => if (tables[row.table].bases[row.slot].virtual) "虚基类" else "基类",
        .vptr => "vptr",
        .read => "读 this?",
        .write => "写 this?",
        .field => blk: {
            const idx = row.page.?.index;
            break :blk c.print("字段 {s}", .{idx.tokens[idx.members[row.index].token].text});
        },
    };
}

fn overview(w: *W, c: *C, tables: []const Table) void {
    const s = &w.vtables.members;
    const m = &s.map;
    if (m.extent == 0) return v.text(c, "缺少完整范围，仅列出证据", 12, v.muted);
    const card = ui.div(c).column().wFull().px(8).py(4).bg(v.bg).rounded(6);
    defer card.end();
    const info = ui.div(c).row().wFull().itemsCenter().gap(5).clip();
    v.mono(c, "+0", 11, v.faint);
    v.space(c);
    v.text(c, c.print("覆盖 {d} B · {d} 处空隙", .{ m.covered, m.gaps }), 12, v.muted);
    v.space(c);
    v.mono(c, c.print("+0x{x} …", .{m.extent}), 11, v.faint);
    info.end();
    const track = ui.div(c).row().wFull().h(30).clip().control();
    defer track.end();
    const hit = track.interaction();
    m.bounds = hit.rect;
    const cv = ui.canvas(c, .{ .width = .fill, .height = .fill });
    const rect = hit.rect orelse return;
    if (rect.w < 2) return;
    if (hit.hovered or hit.clicked) {
        const offset = m.offsetAt(c.input.mouse.x - rect.x, rect.w);
        if (m.locate(offset)) |i| {
            const item = m.rows.items[i];
            const label = if (item.index) |idx| members.describe(c, w, tables, s.rows.items[idx]) else "未知空隙";
            _ = track.tooltip(c.print("+0x{x} · {s}", .{ offset, label }), .{});
            if (hit.clicked) m.pick(w, c, i, true);
        }
    }
    // 密集区每个像素只画一次，细小或重合的范围仍可逐行选择。
    var x: f32 = 0;
    for (m.rows.items) |item| {
        if (item.end == 0) continue;
        const right = m.position(item.end, rect.w);
        if (right <= x) continue;
        const end = @min(rect.w, @max(x + 1, right));
        if (item.index == null) {
            stripe(cv, x, end - x, 4, 19);
        } else {
            cv.rect(.{ .x = x, .y = 4, .w = end - x, .h = 19 }, item.color(s.rows.items).alpha(0.77), 0);
            if (end - x > 3) cv.rect(.{ .x = x, .y = 4, .w = 1, .h = 19 }, v.bg, 0);
        }
        x = end;
    }
    const sel = m.rows.items[m.cursor];
    if (sel.end != 0) {
        const left = @min(rect.w - 2, m.position(sel.start, rect.w));
        const right = m.position(sel.end, rect.w);
        cv.rect(.{ .x = left, .y = 25, .w = @max(2, right - left), .h = 3 }, v.ink, 1);
    } else if (s.rows.items[sel.index.?].offset) |off| {
        if (off <= m.extent) cv.rect(.{ .x = @min(rect.w - 2, m.position(off, rect.w)), .y = 1, .w = 2, .h = 26 }, v.ink, 1);
    }
}

fn bar(c: *C, m: *const Map, item: Item, color: ui.Color) void {
    if (item.end == 0) return;
    const line = ui.div(c).wFull().h(5).clip().bg(v.border.alpha(0.42)).rounded(2);
    defer line.end();
    const cv = ui.canvas(c, .{ .width = .fill, .height = .fill });
    const rect = line.interaction().rect orelse return;
    if (rect.w < 2) return;
    const x = @min(rect.w - 2, m.position(item.start, rect.w));
    const width = @max(2, m.position(item.end, rect.w) - x);
    if (item.index == null) return stripe(cv, x, width, 0, 5);
    cv.rect(.{ .x = x, .y = 0, .w = width, .h = 5 }, color, 2);
}

fn list(w: *W, c: *C, tables: []const Table) void {
    const s = &w.vtables.members;
    const m = &s.map;
    const height = 38;
    const body = ui.div(c).column().wFull().grow().h(height).clip().rounded(8).bg(v.bg);
    defer body.end();
    const h = if (body.interaction().rect) |r| r.h else 0;
    if (h != m.height) m.reveal = true;
    m.height = h;
    var lines = ui.list(c, .{ .row_height = height, .count = m.rows.items.len, .scroll_to = if (m.reveal) @max(0, @as(f32, @floatFromInt(m.cursor)) * height - (h - height) / 2) else null });
    defer lines.end();
    m.reveal = h == 0;
    while (lines.next()) |i| {
        const item = m.rows.items[i];
        const active = i == m.cursor;
        const tint = item.color(s.rows.items);
        const evidence = if (item.index) |idx| s.rows.items[idx] else null;
        const offset = if (evidence) |r| r.offset else item.start;
        const off = if (offset) |value| c.print("+0x{x}", .{value}) else "偏移未知";
        const size = if (item.end != 0) c.print("{d} B", .{item.end - item.start}) else "宽度未知";
        const name = if (evidence) |r| title(c, tables, r) else "未知空隙";
        const origin = if (evidence) |r| owner(w, c, tables, r) else "";
        const desc = if (evidence) |r| members.describe(c, w, tables, r) else "没有覆盖此范围的证据";
        ui.keyInt(c, i);
        const row = ui.div(c).column().wFull().h(height).px(8).py(5).gap(4).clip().bg(if (active) v.selected else v.bg).hover(v.hover).control().tooltip(desc, .{});
        defer row.end();
        const meta = ui.div(c).row().wFull().h(18).itemsCenter().gap(7).clip();
        v.mono(c, off, 12, if (active) v.ink else v.muted);
        v.text(c, size, 12, v.muted);
        if (evidence) |r| {
            if (r.overlap) v.text(c, "重叠", 11, v.gold);
            if (r.shared) v.text(c, "共享", 11, v.gold);
        }
        v.text(c, name, 12, tint);
        if (origin.len != 0) v.text(c, origin, 12, v.muted);
        meta.end();
        bar(c, m, item, tint);
        c.addA11y(row.index, .button, c.print("{s} {s} {s} {s}", .{ off, size, name, origin }), desc, active, true);
        if (row.clicked()) m.pick(w, c, i, false);
    }
}

pub fn view(w: *W, c: *C, tables: []const Table, enter: bool) bool {
    const s = &w.vtables.members;
    const m = &s.map;
    if (c.size.h >= 520) overview(w, c, tables);
    list(w, c, tables);
    const footer = ui.div(c).row().wFull().h(32).itemsCenter().gap(6).clip();
    defer footer.end();
    const item = m.rows.items[m.cursor];
    const index = item.index orelse {
        v.text(c, c.print("+0x{x} 至 +0x{x} · 未知字节，无可跳转证据", .{ item.start, item.end - 1 }), 12, v.muted);
        return false;
    };
    s.cursor = index;
    const desc = members.describe(c, w, tables, s.rows.items[index]);
    const detail = ui.div(c).row().grow().w(0).clip().tooltip(desc, .{});
    v.text(c, desc, 12, v.muted);
    detail.end();
    return v.button(c, "", "查看证据", "", false) or enter;
}
