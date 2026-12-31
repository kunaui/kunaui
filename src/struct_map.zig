const ui = @import("nanoui").ui;
const v = @import("style.zig");
const layout = @import("type_layout.zig");
const Field = @import("struct_editor.zig").Field;

pub fn fieldColor(i: usize) ui.Color {
    const palette = [_]ui.Color{ v.mint, v.blue, v.purple };
    return palette[i % palette.len];
}

pub fn details(c: *ui.Context, i: usize, slot: layout.Slot) []const u8 {
    return c.print("第 {d} 行 · +0x{x} · 大小 {d} B · 对齐 {d} B · 前置填充 {d} B", .{ i + 1, slot.offset, slot.size.bytes, slot.size.alignment, slot.padding });
}

const Span = struct {
    kind: enum { field, padding, tail },
    index: usize,
    start: u64,
    end: u64,

    fn color(s: Span) ui.Color {
        return if (s.kind == .field) fieldColor(s.index) else v.gold;
    }
};

// 只保留已知前缀。数组无论多大，每帧只展开可见的一行字节。
pub const Map = struct {
    fields: []const Field,
    total: u64,

    pub fn at(m: Map, byte: u64) ?Span {
        if (byte >= m.total) return null;
        var lo: usize = 0;
        var hi = m.fields.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const s = m.fields[mid].slot.?;
            if (byte < s.offset + s.size.bytes) hi = mid else lo = mid + 1;
        }
        if (lo == m.fields.len) {
            const last = m.fields[lo - 1].slot.?;
            return .{ .kind = .tail, .index = lo, .start = last.offset + last.size.bytes, .end = m.total };
        }
        const s = m.fields[lo].slot.?;
        if (byte < s.offset) return .{ .kind = .padding, .index = lo, .start = s.offset - s.padding, .end = s.offset };
        return .{ .kind = .field, .index = lo, .start = s.offset, .end = s.offset + s.size.bytes };
    }

    fn tooltip(m: Map, c: *ui.Context, span: Span, byte: u64) []const u8 {
        if (span.kind != .field) return c.print("+0x{x} · {s} · {d} B", .{ byte, if (span.kind == .tail) "尾部填充" else "字段间填充", span.end - span.start });
        const f = &m.fields[span.index];
        return c.print("+0x{x} · {s} {s}\n{s}", .{ byte, f.kind.text(), f.name.text(), details(c, span.index, f.slot.?) });
    }

    pub fn draw(m: Map, c: *ui.Context, selected: ?u64) ?u64 {
        const picked = if (c.size.h >= 480) m.page(c, selected) else null;
        const overview = m.bar(c, selected);
        return picked orelse overview;
    }

    fn page(m: Map, c: *ui.Context, selected: ?u64) ?u64 {
        const names = c.size.h >= 540;
        const strip = ui.div(c).row().h(if (names) 40 else 24).wFull().gap(4).itemsCenter().clip();
        defer strip.end();
        const width = if (strip.interaction().rect) |rect| rect.w else c.size.w - 100;
        const columns: u64 = if (width >= 500 and m.total > 8) 16 else if (width >= 280 and m.total > 4) 8 else 4;
        const anchor = @min(selected orelse 0, m.total - 1);
        const base = anchor - anchor % columns;
        const end = @min(base +| columns, m.total);
        var picked: ?u64 = null;
        if (step(c, true, base != 0)) picked = base - columns;
        const address = ui.div(c).row().w(if (width < 500) 49 else 85).clip();
        const label = c.print("+0x{x:0>2}", .{base});
        ui.text(c, label, .{ .size = 12, .color = v.muted, .mono = true, .truncate = .ellipsis });
        _ = address.tooltip(label, .{});
        address.end();
        const grid = ui.div(c).row().w(0).grow().hFull().clip();
        var pos = base;
        while (pos < end) {
            const span = m.at(pos).?;
            const stop = @min(end, span.end);
            const color = span.color();
            const title = switch (span.kind) {
                .field => blk: {
                    const name = layout.fieldName(m.fields[span.index].name.text());
                    break :blk if (name.len == 0) c.print("#{d}", .{span.index + 1}) else name;
                },
                .padding => if (span.end - span.start == 1) "填" else "填充",
                .tail => if (span.end - span.start == 1) "尾" else "尾填充",
            };
            const active = if (selected) |byte| byte >= span.start and byte < span.end else false;
            ui.keyInt(c, pos);
            const group = ui.div(c).column().w(0).hFull().pr(1).clip();
            defer group.end();
            c.node(group.index).style.grow = @floatFromInt(stop - pos);
            const line = ui.div(c).row().wFull().h(if (names) 20 else 24).gap(1);
            while (pos < stop) : (pos += 1) {
                const exact = selected == pos;
                const cell = ui.div(c).w(0).grow().hFull().center().rounded(2).bg(if (exact) color else color.alpha(if (active) 0.30 else 0.13)).control();
                defer cell.end();
                if (cell.hovered()) _ = cell.border(color).tooltip(m.tooltip(c, span, pos), .{});
                v.mono(c, c.print("+{X}", .{pos - base}), 11, if (exact) v.bg else color);
                c.addA11y(cell.index, .button, c.print("偏移 0x{x}", .{pos}), title, exact, true);
                if (cell.clicked()) picked = pos;
            }
            line.end();
            if (names) {
                const caption = ui.div(c).row().wFull().h(20).center().clip().rounded(2).bg(color.alpha(if (active) 0.22 else 0.07)).control();
                defer caption.end();
                if (caption.hovered()) _ = caption.border(color).tooltip(m.tooltip(c, span, span.start), .{});
                ui.text(c, title, .{ .size = 11, .mono = span.kind == .field, .color = color, .truncate = .ellipsis });
                c.addA11y(caption.index, .button, title, c.print("+0x{x} · {d} B", .{ span.start, span.end - span.start }), active, true);
                if (caption.clicked()) picked = span.start;
            }
        }
        const unused = columns - (end - base);
        if (unused > 0) {
            const spacer = ui.div(c).w(0);
            c.node(spacer.index).style.grow = @floatFromInt(unused);
            spacer.end();
        }
        grid.end();
        if (step(c, false, end < m.total)) picked = end;
        return picked;
    }

    fn bar(m: Map, c: *ui.Context, selected: ?u64) ?u64 {
        const strip = ui.div(c).row().wFull().h(15).rounded(3).clip().control();
        defer strip.end();
        const cv = ui.canvas(c, .{ .width = .fill, .height = .fill });
        const width = cv.size.w;
        if (width <= 0) return null;
        const scale = width / @as(f32, @floatFromInt(m.total));
        const hit = strip.interaction();
        const mouse = if (hit.hovered and hit.rect != null) c.input.mouse.x - hit.rect.?.x else -1;
        const hovered: ?u64 = if (mouse >= 0 and mouse < width) @intFromFloat(@as(f64, mouse) / width * @as(f64, @floatFromInt(m.total))) else null;
        if (hovered) |byte| _ = strip.tooltip(m.tooltip(c, m.at(byte).?, byte), .{});
        var left: f32 = 0;
        for (m.fields, 0..) |*f, i| {
            const slot = f.slot.?;
            const start = @as(f32, @floatFromInt(slot.offset)) * scale;
            const end = @as(f32, @floatFromInt(slot.offset + slot.size.bytes)) * scale;
            if (slot.padding != 0) drawGap(cv, left, start);
            const hot = hovered != null and slot.contains(hovered.?);
            const active = selected != null and slot.contains(selected.?);
            const span = end - start;
            if (span > 0) cv.rect(.{ .x = start, .y = 0, .w = if (span > 3) span - 1 else span, .h = 15 }, fieldColor(i).alpha(if (hot or active) 1 else 0.78), 2);
            left = end;
        }
        const last = m.fields[m.fields.len - 1].slot.?;
        if (last.offset + last.size.bytes < m.total) drawGap(cv, left, width);
        if (selected) |byte| {
            if (byte < m.total) {
                const x = (@as(f32, @floatFromInt(byte)) + 0.5) * scale;
                cv.line(.{ .x = x, .y = 0 }, .{ .x = x, .y = 15 }, .{ .color = v.ink, .width = 2 });
            }
        }
        return if (strip.clicked()) hovered else null;
    }
};

fn step(c: *ui.Context, previous: bool, enabled: bool) bool {
    const title = if (previous) "上一组字节" else "下一组字节";
    ui.key(c, title);
    const box = ui.div(c).size(24, 24).center().rounded(4).control().tooltip(title, .{});
    defer box.end();
    if (enabled) _ = box.bg(v.elevated).hover(v.hover);
    ui.icon(c, if (previous) "chevron.left" else "chevron.right", .{ .size = 12, .color = if (enabled) v.ink else v.border });
    c.addA11y(box.index, .button, title, "", false, enabled);
    return enabled and box.clicked();
}

fn drawGap(cv: *ui.Canvas, start: f32, end: f32) void {
    if (end <= start) return;
    cv.rect(.{ .x = start, .y = 0, .w = end - start, .h = 15 }, v.gold.alpha(0.25), 1);
    var x = start + 1;
    while (x + 6 < end) : (x += 6) cv.line(.{ .x = x, .y = 14 }, .{ .x = x + 5, .y = 1 }, .{ .color = v.gold.alpha(0.75), .width = 1 });
}
