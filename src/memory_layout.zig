const std = @import("std");
const ui = @import("nanoui").ui;
const C = ui.Context;
const Key = std.meta.Child(@FieldType(@FieldType(C, "input"), "key"));
const W = @import("workspace.zig").Workspace;
const kuna = @import("kuna.zig");
const Item = kuna.Item;
const Category = @import("address_bar.zig").Category;
const v = @import("style.zig");
const Allocator = std.mem.Allocator;

// 右端也包含在区间内，最高地址仍可选中。
const Span = struct {
    first: u64,
    last: u64,

    fn width(r: Span) f64 {
        return @floatFromInt(@as(u128, r.last - r.first) + 1);
    }

    fn position(r: Span, addr: u64, width_px: f32) f32 {
        return @floatCast(@as(f64, @floatFromInt(addr - r.first)) * width_px / r.width());
    }

    fn address(r: Span, x: f32, width_px: f32) u64 {
        if (x >= width_px) return r.last;
        const delta: u64 = @intFromFloat(@as(f64, @max(0, x)) / width_px * r.width());
        return r.first + @min(delta, r.last - r.first);
    }
};

const Row = struct {
    index: ?usize,
    span: ?Span,
    high: u64 = 0,

    fn from(item: Item, i: usize) Row {
        const invalid: Row = .{ .index = i, .span = null };
        const start = item.address orelse return invalid;
        if (item.size == 0 or item.size - 1 > std.math.maxInt(u64) - start) return invalid;
        return .{ .index = i, .span = .{ .first = start, .last = start + (item.size - 1) } };
    }

    fn before(_: void, a: Row, b: Row) bool {
        if (a.span) |r| {
            const other = b.span orelse return true;
            if (r.first != other.first) return r.first < other.first;
        } else if (b.span != null) return false;
        return a.index.? < b.index.?;
    }

    fn name(row: Row, items: []const Item) []const u8 {
        const i = row.index orelse return "节区空隙";
        return if (items[i].name.len != 0) items[i].name else "未命名节区";
    }

    fn color(row: Row, items: []const Item) ui.Color {
        if (row.span == null) return v.faint;
        const i = row.index orelse return v.gold;
        return Category.of(items[i]).color();
    }

    fn bytes(row: Row, items: []const Item) u64 {
        if (row.index) |i| return items[i].size;
        return row.span.?.last - row.span.?.first + 1;
    }

    fn reason(row: Row, items: []const Item) ?[]const u8 {
        const i = row.index orelse return "节区之间的空隙，不能跳转";
        if (row.span != null) return null;
        if (items[i].size == 0) return "空节区";
        return if (items[i].address == null) "无虚拟地址" else "地址范围溢出";
    }
};

pub const State = struct {
    rows: std.ArrayList(Row) = .empty,
    page: ?*const kuna.Snapshot = null,
    count: usize = 0,
    valid: usize = 0,
    gaps: usize = 0,
    cursor: usize = 0,
    address: u64 = 0,
    zoom: bool = false,
    reveal: bool = false,
    invalid: bool = false,
    message: ?[]const u8 = null,
    bounds: ?ui.Rect = null,

    pub fn deinit(s: *State, a: Allocator) void {
        s.rows.deinit(a);
    }

    fn selected(s: *const State) Row {
        return s.rows.items[s.cursor];
    }

    fn full(s: *const State) Span {
        return .{ .first = s.rows.items[0].span.?.first, .last = s.rows.items[s.valid - 1].high };
    }

    fn build(s: *State, a: Allocator, items: []const Item) void {
        var sorted: std.ArrayList(Row) = .empty;
        sorted.resize(a, items.len) catch @panic("OOM");
        for (items, 0..) |item, i| sorted.items[i] = Row.from(item, i);
        std.mem.sortUnstable(Row, sorted.items, {}, Row.before);
        var valid: usize = 0;
        while (valid < sorted.items.len and sorted.items[valid].span != null) : (valid += 1) {}

        var built: std.ArrayList(Row) = .empty;
        var high: u64 = 0;
        var gaps: usize = 0;
        for (sorted.items[0..valid]) |source| {
            var row = source;
            if (valid > 0 and built.items.len > 0 and row.span.?.first > high +| 1) {
                built.append(a, .{ .index = null, .span = .{ .first = high + 1, .last = row.span.?.first - 1 }, .high = row.span.?.first - 1 }) catch @panic("OOM");
                gaps += 1;
            }
            high = @max(high, row.span.?.last);
            row.high = high;
            built.append(a, row) catch @panic("OOM");
        }
        for (sorted.items[valid..]) |row| built.append(a, row) catch @panic("OOM");
        sorted.deinit(a);
        s.rows.deinit(a);
        s.rows = built;
        s.valid = valid + gaps;
        s.count = s.rows.items.len;
        s.gaps = gaps;
        s.cursor = 0;
    }

    fn locate(s: *const State, addr: u64) usize {
        var lo: usize = 0;
        var hi = s.valid;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (s.rows.items[mid].high < addr) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    fn pick(s: *State, w: *W, c: *C, i: usize, offset: u64) void {
        s.cursor = i;
        s.reveal = true;
        s.invalid = false;
        s.message = null;
        const row = s.selected();
        if (row.span) |r| {
            const delta = @min(offset, r.last - r.first);
            s.address = r.first + delta;
            w.input.set(c.print("0x{x}", .{delta}));
        } else {
            s.zoom = false;
            w.input.clear();
        }
        w.input.want_focus = false;
        c.focusId(0);
        c.changed = true;
    }
};

pub fn open(w: *W) void {
    const s = &w.memory;
    s.* = .{ .rows = s.rows, .address = w.panels.byte orelse w.selected_address };
}

pub fn cached(w: *W, kind: kuna.Kind, addr: u64) ?u64 {
    if (kind == .references) return if (w.pages.contains(.{ .kind = kind, .address = addr })) addr else null;
    var it = w.pages.ofKind(kind);
    while (it.next()) |entry| {
        const p = entry.*;
        if (kind == .hex) {
            if (addr < p.start or addr - p.start >= p.count()) continue;
        } else if (p.instructionAt(addr) == null) continue;
        return p.request.address;
    }
    return null;
}

fn visit(w: *W, c: *C, items: []const Item, requested: ?kuna.Kind) void {
    const s = &w.memory;
    const row = s.selected();
    if (s.invalid or row.span == null) return;
    const item = items[row.index orelse return];
    const kind = requested orelse if (Category.of(item) == .code) kuna.Kind.assembly else kuna.Kind.hex;
    const addr = s.address;
    if (w.offline) {
        const base = cached(w, kind, addr) orelse {
            s.message = "离线 · 此地址的目标视图未缓存";
            c.changed = true;
            return;
        };
        w.dismiss(c);
        if (kind == .references) return w.openAt(addr, kind);
        const symbol = for (w.functions(), 0..) |f, i| {
            if (f.address == base) break i;
        } else null;
        return w.navigate(.{ .kind = kind, .address = base, .symbol = symbol, .focus = addr, .byte = addr, .data_only = kind == .hex and symbol == null });
    }
    w.dismiss(c);
    if (kind == .hex and Category.of(item) != .code) return w.navigate(.{ .address = addr, .kind = .hex, .byte = addr, .data_only = true });
    w.openAt(addr, kind);
}

fn key(c: *C, comptime k: Key) bool {
    if (c.shortcut(.{ .key = @field(ui.Shortcut, @tagName(k)) }) or c.input.key == k) {
        c.input.key = null;
        return true;
    }
    return false;
}

fn letter(c: *C, comptime ch: u8) bool {
    if (c.shortcut(.{ .key = ch })) return true;
    if (c.input.ctrl or c.input.alt or c.input.cmd or !std.ascii.eqlIgnoreCase(c.input.chars, &.{ch})) return false;
    c.input.chars = "";
    return true;
}

fn keyboard(w: *W, c: *C, items: []const Item) void {
    const s = &w.memory;
    if (key(c, .up)) return s.pick(w, c, s.cursor -| 1, 0);
    if (key(c, .down)) return s.pick(w, c, @min(s.cursor + 1, s.rows.items.len - 1), 0);
    if (key(c, .page_up)) return s.pick(w, c, s.cursor -| 6, 0);
    if (key(c, .page_down)) return s.pick(w, c, @min(s.cursor + 6, s.rows.items.len - 1), 0);
    const row = s.selected();
    const r = row.span orelse return;
    if (c.shortcut(.{ .ctrl = true, .key = ui.Shortcut.enter }) or (c.input.ctrl and c.input.key == .enter)) {
        c.input.key = null;
        return visit(w, c, items, .hex);
    }
    if (c.focus != 0 and c.focus == w.input.last_id) return;
    if (key(c, .left)) return s.pick(w, c, s.cursor, (s.address - r.first) -| 1);
    if (key(c, .right)) return s.pick(w, c, s.cursor, (s.address - r.first) +| 1);
    if (key(c, .home)) return s.pick(w, c, s.cursor, 0);
    if (key(c, .end)) return s.pick(w, c, s.cursor, r.last - r.first);
    if (letter(c, 'z')) {
        s.zoom = !s.zoom;
        c.changed = true;
    }
    if (row.index == null) return;
    if (letter(c, 'g')) w.input.focus();
    if (letter(c, 'x')) return visit(w, c, items, .references);
    if (key(c, .enter)) return visit(w, c, items, null);
}

fn legend(c: *C, text: []const u8, color: ui.Color) void {
    const legend_box = ui.div(c).row().itemsCenter().gap(5);
    defer legend_box.end();
    ui.div(c).size(8, 8).rounded(2).bg(color).end();
    v.text(c, text, 12, v.muted);
}

fn scale(w: *W, c: *C, items: []const Item, small: bool) void {
    const s = &w.memory;
    const card = ui.div(c).column().wFull().rounded(9).bg(v.bg).px(12).py(8).gap(3);
    defer card.end();
    if (s.count == 0 or s.valid == 0) return v.text(c, "没有可绘制的虚拟地址范围", 13, v.gold);
    if (s.zoom and s.selected().span == null) s.zoom = false;
    const bar = ui.div(c).row().wFull().itemsCenter().h(26).gap(if (small) 9 else 16);
    legend(c, "代码", v.blue);
    legend(c, "可写", v.mint);
    legend(c, "只读", v.purple);
    legend(c, "空隙", v.gold);
    v.space(c);
    if (!small) v.text(c, c.print("{d} 个映射节区  ·  {d} 处空隙", .{ s.valid - s.gaps, s.gaps }), 12, v.faint);
    if (s.selected().span != null) {
        const zoom = ui.div(c).row().h(26).px(8).rounded(5).itemsCenter().bg(v.elevated).hover(v.hover).control().tooltip("切换全景和所选范围  Z", .{});
        v.text(c, if (s.zoom) "显示全景" else "放大选区", 12, v.mint);
        if (zoom.clicked()) s.zoom = !s.zoom;
        zoom.end();
    }
    bar.end();
    const range = if (s.zoom) s.selected().span.? else s.full();
    const track = ui.div(c).row().wFull().h(50).clip().control();
    const hit = track.interaction();
    const cv = ui.canvas(c, .{ .width = .fill, .height = .fill });
    s.bounds = hit.rect;
    if (hit.rect) |rect| if (rect.w > 0) {
        const width = rect.w;
        // 按像素跳过重叠或极小的节区，列表仍可精确选中每个节区。
        var x: f32 = 0;
        while (x < width) {
            const i = if (s.zoom) s.cursor else s.locate(range.address(x, width));
            const row = s.rows.items[i];
            const last = row.span.?.last;
            const end = if (last == range.last) width else @min(width, @max(x + 1, range.position(last + 1, width)));
            const tint = row.color(items);
            const gap = row.index == null;
            cv.rect(.{ .x = x, .y = 9, .w = end - x, .h = 28 }, tint.alpha(if (gap) 0.08 else if (i == s.cursor) 0.94 else 0.60), 0);
            if (gap) {
                var k = x + 2;
                while (k + 9 < end) : (k += 8) cv.line(.{ .x = k, .y = 35 }, .{ .x = k + 9, .y = 11 }, .{ .width = 1, .color = tint.alpha(0.28) });
            } else if (end - x > 3) cv.rect(.{ .x = x, .y = 9, .w = 1, .h = 28 }, v.bg, 0);
            x = end;
        }
        for (0..21) |i| {
            const px = width * @as(f32, @floatFromInt(i)) / 20;
            cv.rect(.{ .x = px, .y = 40, .w = 1, .h = if (i % 5 == 0) 7 else 3 }, v.faint.alpha(0.65), 0);
        }
        if (s.selected().span) |span| {
            const left = range.position(span.first, width);
            const right = if (span.last == range.last) width else range.position(span.last + 1, width);
            cv.rect(.{ .x = @min(width - 2, left), .y = 37, .w = @max(2, right - left), .h = 2 }, s.selected().color(items), 0);
            const px = range.position(s.address, width);
            cv.rect(.{ .x = @min(width - 2, @max(0, px - 1)), .y = 6, .w = 2, .h = 35 }, v.ink, 1);
            cv.triangle(.{ .x = px - 5, .y = 0 }, .{ .x = px + 5, .y = 0 }, .{ .x = px, .y = 8 }, v.ink, 0);
        }
        if (hit.hovered or hit.clicked) {
            const px = c.input.mouse.x - rect.x;
            const addr = range.address(px, width);
            const i = if (s.zoom) s.cursor else s.locate(addr);
            const row = s.rows.items[i];
            const offset = addr - row.span.?.first;
            cv.rect(.{ .x = px, .y = 5, .w = 1, .h = 36 }, v.ink, 0);
            _ = track.tooltip(c.print("{s} +0x{x}  ·  0x{x}", .{ row.name(items), offset, addr }), .{});
            if (hit.clicked) s.pick(w, c, i, offset);
        }
    };
    track.end();
    const ends = ui.div(c).row().wFull().itemsCenter();
    v.mono(c, c.print("0x{x}", .{range.first}), 11, v.muted);
    v.space(c);
    if (!small) {
        v.text(c, if (s.zoom) "选区比例尺" else "虚拟地址 · 等比例", 11, v.faint);
        v.space(c);
    }
    v.mono(c, c.print("0x{x}", .{range.last}), 11, v.muted);
    ends.end();
}

fn cell(c: *C, width: f32, text: []const u8, tint: ui.Color, mono: bool) void {
    const box = ui.div(c).row().w(width).clip();
    if (width == 0) _ = box.grow();
    defer box.end();
    ui.text(c, text, .{ .mono = mono, .size = 12, .color = tint, .truncate = .ellipsis });
}

fn table(w: *W, c: *C, items: []const Item, small: bool) bool {
    const s = &w.memory;
    const row_h = 32;
    const outer = ui.div(c).column().wFull().h(65).grow().bg(v.bg).rounded(8).clip();
    defer outer.end();
    const head = ui.div(c).row().wFull().h(28).px(10).gap(8).itemsCenter().bg(v.elevated);
    cell(c, 0, c.print("节区  ·  {d}", .{items.len}), v.muted, false);
    cell(c, 40, "权限", v.muted, false);
    cell(c, 140, "起始地址", v.muted, false);
    if (!small) {
        cell(c, 140, "末地址", v.muted, false);
        cell(c, 100, "大小 (B)", v.muted, false);
    }
    head.end();
    const body = ui.div(c).column().wFull().grow().clip();
    defer body.end();
    const height = if (body.interaction().rect) |r| r.h else 0;
    const scroll = @as(f32, @floatFromInt(s.cursor)) * row_h - height * 0.4;
    var list = ui.list(c, .{ .count = s.rows.items.len, .row_height = row_h, .scroll_to = if (s.reveal) @max(0, scroll) else null });
    defer list.end();
    s.reveal = height == 0;
    while (list.next()) |i| {
        const row = s.rows.items[i];
        const active = i == s.cursor;
        const color = row.color(items);
        const detail = if (row.index) |index| items[index].detail else "节区间未覆盖的地址";
        const line = ui.div(c).row().wFull().h(row_h).px(10).gap(8).itemsCenter().bg(if (active) v.selected else v.bg).hover(v.hover).control().tooltip(c.print("{s}  ·  {s}", .{ row.name(items), detail }), .{});
        defer line.end();
        const label = ui.div(c).row().w(0).grow().itemsCenter().clip().gap(7);
        ui.div(c).size(3, 14).rounded(1).bg(color).end();
        cell(c, 0, row.name(items), if (active) v.ink else color, row.index != null);
        label.end();
        const perm = if (row.index != null and detail.len >= 3 and std.ascii.isAscii(detail[0]) and std.ascii.isAscii(detail[1]) and std.ascii.isAscii(detail[2])) detail[0..3] else "—";
        cell(c, 40, perm, color, true);
        cell(c, 140, if (row.span) |r| c.print("0x{x}", .{r.first}) else row.reason(items).?, if (active) v.ink else v.muted, row.span != null);
        if (!small) {
            cell(c, 140, if (row.span) |r| c.print("0x{x}", .{r.last}) else "—", v.muted, true);
            cell(c, 100, c.print("{d}", .{row.bytes(items)}), v.muted, true);
        }
        if (line.clicked()) {
            s.pick(w, c, i, 0);
            s.reveal = false;
            if (c.input.click_count == 2) return true;
        }
    }
    return false;
}

fn offsetOf(text: []const u8, size: u64) ?u64 {
    const value = std.mem.trim(u8, text, " \t");
    const digits = if (std.ascii.startsWithIgnoreCase(value, "0x")) value[2..] else value;
    const offset = std.fmt.parseInt(u64, digits, 16) catch return null;
    return if (offset < size) offset else null;
}

fn details(w: *W, c: *C, items: []const Item, small: bool) void {
    const s = &w.memory;
    const row = s.selected();
    const info = ui.div(c).column().wFull().gap(6);
    defer info.end();
    const title = ui.div(c).row().wFull().gap(8).itemsCenter();
    cell(c, 0, row.name(items), row.color(items), row.index != null);
    if (w.offline) v.text(c, "离线缓存", 12, v.gold);
    v.mono(c, c.print("{d} B", .{row.bytes(items)}), 12, v.ink);
    title.end();
    if (row.span) |r| {
        const bounds = ui.div(c).row().wFull().itemsCenter().gap(12);
        v.mono(c, c.print("0x{x} – 0x{x}", .{ r.first, r.last }), 12, v.muted);
        if (!small and row.index != null) cell(c, 0, items[row.index.?].detail, v.faint, false);
        bounds.end();
    }
    if (row.index != null and (small or row.span == null)) v.text(c, items[row.index.?].detail, 12, v.muted);
    if (row.reason(items)) |reason| {
        const status = ui.div(c).row().h(38).itemsCenter();
        v.text(c, reason, 13, v.gold);
        status.end();
        return;
    }
    const item = items[row.index.?];
    const code = Category.of(item) == .code;
    const edit = ui.div(c).row().wFull().itemsCenter().gap(8);
    v.text(c, "偏移", 12, v.muted);
    const field = ui.textField(c, &w.input, .{ .width = .{ .px = if (small) 114 else 160 }, .size = 12, .mono = true, .label = "节区内十六进制偏移", .select_all_on_focus = true });
    if (field.changed) {
        s.message = null;
        const offset = offsetOf(w.input.text(), item.size);
        s.invalid = offset == null;
        if (offset) |n| s.address = row.span.?.first + n;
        c.changed = true;
    }
    if (field.submitted and !s.invalid) c.focusId(0);
    if (s.invalid) {
        v.text(c, "偏移无效或越界", 12, v.red);
    } else {
        const va = c.print("0x{x}", .{s.address});
        const copy = ui.div(c).row().h(28).rounded(5).itemsCenter().gap(5).hover(v.hover).control().tooltip("复制虚拟地址", .{});
        v.mono(c, va, 12, v.mint);
        ui.icon(c, "doc.on.doc", .{ .size = 14, .color = v.muted });
        if (copy.clicked()) c.clipboard.write(c.clipboard.ctx, va);
        copy.end();
    }
    if (small) edit.end() else v.space(c);
    const actions = ui.div(c).row().itemsCenter().gap(7);
    if (!s.invalid) {
        if (v.tool(c, "arrow.triangle.branch", "交叉引用  X", true)) visit(w, c, items, .references);
        if (code and v.button(c, "", "十六进制", if (small or c.size.w < 850) "" else "Ctrl+Enter", false)) visit(w, c, items, .hex);
        if (v.button(c, "", if (code) "反汇编" else "查看字节", "Enter", true)) visit(w, c, items, null);
    }
    actions.end();
    if (!small) edit.end();
    if (s.message) |message| v.text(c, message, 12, v.gold) else if (!small and c.size.h >= 530) v.text(c, "↑ ↓ 选择范围    ← → 移动一字节    Home / End 首尾    G 编辑偏移    Z 切换比例尺", 12, v.faint);
}

fn unavailable(w: *W, c: *C, text: []const u8) void {
    const box = ui.div(c).column().wFull().grow().center().gap(10);
    defer box.end();
    ui.icon(c, "square.grid.2x2", .{ .size = 26, .color = v.faint });
    v.text(c, text, 14, v.muted);
    if (w.offline) {
        if (v.button(c, "", "重新关联", "", false)) w.openDialog(.relink);
    } else if (w.error_message.text().len != 0) v.text(c, w.error_message.text(), 12, v.red);
}

pub fn view(w: *W, c: *C) void {
    const page = w.cached(.object) orelse return unavailable(w, c, if (w.offline) "离线 · 数据库未缓存节区" else if (w.loading != null) "正在读取文件节区…" else "无法读取文件节区");
    const object = page.object orelse return unavailable(w, c, "文件结构数据无效");
    const items = object.sections;
    if (items.len == 0) return unavailable(w, c, "文件没有节区信息");
    const s = &w.memory;
    if (s.page != page) {
        s.build(w.engine.gpa, items);
        s.page = page;
        if (s.valid > 0 and s.address >= s.full().first and s.address <= s.full().last) {
            const i = s.locate(s.address);
            s.pick(w, c, i, s.address - s.rows.items[i].span.?.first);
        } else s.pick(w, c, 0, 0);
    }
    const small = c.size.w < 760;
    keyboard(w, c, items);
    if (w.dialog != .memory) return;
    scale(w, c, items, small);
    if (table(w, c, items, small)) visit(w, c, items, null);
    if (w.dialog == .memory) details(w, c, items, small);
}
