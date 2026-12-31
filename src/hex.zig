const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const Page = @import("kuna.zig").Snapshot;
const keys = @import("commands.zig");
const inspector = @import("hex_inspector.zig");
const defs = @import("data_defs.zig");
const v = @import("style.zig");
const pitch = 26;

pub const Selection = struct {
    anchor: ?u64 = null,
    head: u64 = 0,
    dragging: bool = false,
    next_scroll: f64 = 0,
    columns: usize = 16,
    viewport: f32 = 0,
    inspect: bool = false,
    endian: std.builtin.Endian = .little,

    /// 导航只清理选区，保留检查器偏好。
    pub fn clear(s: *Selection) void {
        s.anchor = null;
        s.dragging = false;
    }
};

const Range = struct {
    start: usize,
    len: usize,

    fn contains(r: Range, index: usize) bool {
        return index >= r.start and index - r.start < r.len;
    }
};

fn offset(page: *const Page, address: u64) ?usize {
    if (address < page.start or address - page.start >= page.count()) return null;
    return @intCast(address - page.start);
}

fn caret(w: *const W) u64 {
    return w.panels.byte orelse w.selected_address;
}

fn range(w: *const W, page: *const Page) ?Range {
    const s = &w.hex_selection;
    const a = offset(page, s.anchor orelse return null) orelse return null;
    if (w.panels.byte != s.head) return null;
    const b = offset(page, s.head) orelse return null;
    return .{ .start = @min(a, b), .len = @max(a, b) - @min(a, b) + 1 };
}

pub fn dataTarget(w: *const W, page: *const Page) ?struct { address: u64, selected: usize } {
    if (w.current.kind == .hex) {
        if (range(w, page)) |r| return .{ .address = page.start + r.start, .selected = r.len };
    }
    const addr = if (w.current.kind == .hex) caret(w) else w.selected_address;
    if (offset(page, addr) == null) return null;
    return .{ .address = addr, .selected = 0 };
}

/// 直接借用缓存中的十六进制文本。
pub fn selected(w: *const W, page: *const Page) ?[]const u8 {
    const r = range(w, page) orelse return null;
    return page.hex[r.start * 2 ..][0 .. r.len * 2];
}

pub fn copy(w: *const W, c: *ui.Context, page: *const Page) void {
    c.clipboard.write(c.clipboard.ctx, selected(w, page) orelse page.hex);
}

/// 与右侧 ASCII 栏一致，不可显示的字节用点代替。
pub fn copyAscii(c: *ui.Context, hex: []const u8) void {
    const bytes = c.alloc().alloc(u8, hex.len / 2) catch return;
    _ = std.fmt.hexToBytes(bytes, hex) catch unreachable;
    for (bytes) |*ch| {
        if (!std.ascii.isPrint(ch.*)) ch.* = '.';
    }
    c.clipboard.write(c.clipboard.ctx, bytes);
}

pub fn toggle(w: *W) void {
    const show = w.current.kind != .hex or w.show_list;
    if (show) w.switchTo(.hex);
    w.hex_selection.inspect = show or !w.hex_selection.inspect;
    w.panels.last_hex = null;
}

fn move(w: *W, c: *ui.Context, page: *const Page, index: usize, extend: bool, pointer: bool) void {
    const s = &w.hex_selection;
    const addr = page.start + index;
    if (extend) {
        if (range(w, page) == null) s.anchor = if (offset(page, caret(w)) != null) caret(w) else page.start;
        s.head = addr;
    } else s.clear();
    c.focusId(0);
    w.panels.pick(w, .hex, addr);
    // 鼠标选取不能让所在行跳到视口中央。
    if (pointer) w.panels.last_hex = addr;
    c.changed = true;
}

pub fn handle(w: *W, c: *ui.Context) bool {
    const page = w.page() orelse return false;
    if (page.count() == 0) return false;
    const s = &w.hex_selection;
    if ((s.dragging or range(w, page) != null) and keys.pressed(c, keys.binding(.back))) {
        s.clear();
        return true;
    }
    const last = page.count() - 1;
    const raw_all = c.input.ctrl and !c.input.alt and !c.input.shift and std.ascii.eqlIgnoreCase(c.input.chars, "a");
    if (c.shortcut(.{ .key = 'a', .ctrl = true }) or raw_all) {
        c.input.chars = "";
        move(w, c, page, last, false, false);
        s.anchor = page.start;
        s.head = page.start + last;
        return true;
    }
    const pos = offset(page, caret(w)) orelse 0;
    inline for (.{ .left, .right, .up, .down }) |dir| {
        const key = @field(ui.Shortcut, @tagName(dir));
        const raw = c.input.key == dir and !c.input.ctrl and !c.input.alt and !c.input.cmd;
        const extend = c.shortcut(.{ .key = key, .shift = true }) or (raw and c.input.shift);
        if (extend or raw or c.shortcut(.{ .key = key })) {
            c.input.key = null;
            const target = switch (dir) {
                .left => pos -| 1,
                .right => @min(last, pos + 1),
                .up => pos -| s.columns,
                .down => @min(last, pos + s.columns),
                else => unreachable,
            };
            move(w, c, page, target, extend, false);
            return true;
        }
    }
    return false;
}

const Grid = struct {
    address: f32,
    columns: usize,
    ascii: bool,

    fn init(width: f32, end: u64) Grid {
        const address: f32 = if (end > 0xffffffff) 138 else 82;
        const room = width - address - 10;
        const columns: usize = if (room >= 392) 16 else if (room >= 192) 8 else if (room >= 96) 4 else if (room >= 48) 2 else 1;
        const ascii = room >= @as(f32, @floatFromInt(columns)) * 33 + 12 + @as(f32, if (columns == 16) 8 else 0);
        return .{ .address = address, .columns = columns, .ascii = ascii };
    }

    fn column(g: Grid, x: f32) usize {
        const n: f32 = @floatFromInt(g.columns);
        const ascii_x = g.address + n * 24 + 12 + @as(f32, if (g.columns == 16) 8 else 0);
        const hex_x = x - g.address;
        const pad: f32 = if (g.columns == 16 and hex_x >= 196) 8 else 0;
        const col = if (g.ascii and x >= ascii_x - 6) (x - ascii_x) / 9 else (hex_x - pad) / 24;
        return @intFromFloat(std.math.clamp(col, 0, n - 1));
    }

    fn header(g: Grid, c: *ui.Context, cursor: ?usize) void {
        const head = ui.div(c).row().h(23).wFull().itemsCenter().bg(v.panel);
        defer head.end();
        const label = ui.div(c).row().w(g.address).pl(9);
        v.mono(c, "VA", 11, v.faint);
        label.end();
        for (0..g.columns) |j| {
            if (j == 8) ui.div(c).w(8).end();
            const col = ui.div(c).w(24).center();
            v.mono(c, c.print("{X:0>2}", .{j}), 11, if (cursor != null and cursor.? % g.columns == j) v.mint else v.faint);
            col.end();
        }
        if (g.ascii) {
            ui.div(c).w(12).end();
            v.mono(c, "ASCII", 11, v.faint);
        }
    }

    // 直接从视口映射到字节，起点滚出虚拟列表后仍可继续拖动。
    fn drag(g: Grid, w: *W, c: *ui.Context, page: *const Page, rect: ui.Rect, id: u64) ?f32 {
        const s = &w.hex_selection;
        if (!s.dragging) return null;
        if (!c.input.down) s.dragging = false;
        if ((!c.input.down and !c.input.released) or c.input.pointer_cancelled or rect.h <= 0) return null;
        const y = c.input.mouse.y - rect.y;
        const limit = ui.scrollMax(c, id);
        var top = std.math.clamp(ui.scrollOffset(c, id, .y), 0, limit);
        const above = y < 0 and top > 0;
        const below = y >= rect.h and top < limit;
        if (s.dragging and (above or below)) {
            if (c.time >= s.next_scroll) {
                top = std.math.clamp(if (above) top - pitch else top + pitch, 0, limit);
                s.next_scroll = c.time + 0.055;
            }
            c.frameIn(@floatCast(s.next_scroll - c.time));
        }
        const row: usize = @intFromFloat((top + std.math.clamp(y, 0, @max(0, rect.h - 1))) / pitch);
        const col = g.column(c.input.mouse.x - rect.x);
        const dest = @min(row * g.columns + col, page.count() - 1);
        if (page.start + dest != caret(w)) move(w, c, page, dest, true, true);
        return top;
    }
};

fn bar(w: *W, c: *ui.Context, page: *const Page, width: f32) void {
    const line = ui.div(c).row().wFull().h(30).itemsCenter().px(6).gap(7).bg(v.panel).clip();
    defer line.end();
    const on = w.hex_selection.inspect;
    const button = ui.div(c).row().h(23).itemsCenter().px(7).rounded(4).bg(if (on) v.selected else v.elevated).hover(v.hover).control().tooltip(w.keys.tip(c, "数据解释器", .inspect_bytes), .{});
    v.text(c, if (width >= 340) "数据解释器" else "解释器", 12, if (on) v.mint else v.ink);
    if (button.clicked()) {
        c.focusId(0);
        if (w.current.kind != .hex) w.panels.pick(w, .hex, caret(w));
        toggle(w);
    }
    button.end();
    const r = range(w, page);
    const pos = if (r) |selection| selection.start else offset(page, caret(w));
    if (pos) |index| {
        const address = page.start + index;
        const defined = w.data_defs.at(address);
        const code = w.definitions.at(address);
        if (width >= 240) {
            const tip = if (code != null) w.keys.tip(c, "取消代码定义", .undefine) else w.keys.tip(c, "定义数据", .define_data);
            const action = ui.div(c).row().h(23).px(7).itemsCenter().rounded(4).bg(v.elevated).hover(v.hover).control().tooltip(tip, .{});
            const text = if (code) |row| c.print("代码 {d} B", .{row.size}) else if (defined) |d| d.label(c) else if (width < 420) "定义" else "定义数据";
            v.text(c, text, 12, if (code != null) v.accent else if (defined != null) v.purple else v.ink);
            c.addA11y(action.index, .button, if (code != null) "取消代码定义" else if (defined != null) "编辑数据定义" else "定义数据", text, false, true);
            if (action.clicked()) {
                if (w.current.kind != .hex) w.panels.pick(w, .hex, caret(w));
                w.openDialog(if (code != null) .undefine else .define_data);
            }
            action.end();
        }
        const addr = ui.div(c).row().grow().w(0).clip();
        v.mono(c, c.print("0x{x}", .{address}), 12, v.mint);
        if (width >= 520) v.mono(c, c.print("   +0x{x}", .{index}), 11, v.faint);
        addr.end();
    } else v.space(c);
    if (r) |selection| {
        const bytes = ui.div(c).row().h(23).itemsCenter().px(6).gap(5).rounded(4).bg(v.selected).hover(v.hover).control().tooltip(w.keys.tip(c, "复制选区字节", .copy), .{});
        v.text(c, c.print("已选 {d} B", .{selection.len}), 12, v.mint);
        if (width >= 330) ui.icon(c, "doc.on.doc", .{ .size = 12, .color = v.mint });
        if (bytes.clicked()) copy(w, c, page);
        bytes.end();
    } else if (width >= 680) v.text(c, "拖动选择 · Shift + 方向键扩选", 11, v.faint);
    if (width >= 290 and v.tool(c, "magnifyingglass", w.keys.tip(c, "搜索字节序列", .byte_search), true)) w.openDialog(.byte_search);
}

pub fn view(w: *W, c: *ui.Context, page: *const Page, width: f32, height: f32) void {
    if (page.count() == 0) {
        v.text(c, "没有可读取的字节", 14, v.muted);
        return;
    }
    const s = &w.hex_selection;
    if (s.anchor != null and range(w, page) == null) s.clear();
    const box = ui.div(c).column().grow().wFull().clip();
    defer box.end();
    bar(w, c, page, width);
    const h = if (c.rects.get(box.id())) |rect| rect.h else height;
    const side = s.inspect and (width >= 660 or (h < 215 and width >= 470));
    const body = if (side) ui.div(c).row().wFull().grow().clip() else ui.div(c).column().wFull().grow().clip();
    defer body.end();
    const grid_width = if (side) width - inspector.width else width;
    const grid = Grid.init(grid_width, page.start + (page.count() - 1));
    {
        const panel = if (side) ui.div(c).column().w(0).grow().hFull().clip() else ui.div(c).column().wFull().grow().clip();
        defer panel.end();
        drawGrid(w, c, page, grid);
    }
    if (s.inspect) {
        const r = range(w, page);
        const index = if (r) |selection| selection.start else offset(page, caret(w));
        const data = if (r) |selection| page.hex[selection.start * 2 ..][0 .. selection.len * 2] else if (index) |i| page.hex[i * 2 ..] else "";
        inspector.view(c, &s.endian, data, r != null, side, width, h);
    }
}

fn drawGrid(w: *W, c: *ui.Context, page: *const Page, grid: Grid) void {
    const s = &w.hex_selection;
    const columns = grid.columns;
    const cursor = offset(page, caret(w));
    grid.header(c, cursor);
    ui.key(c, c.print("hex-{x}", .{page.start}));
    const id = c.peekId(null);
    const viewport = c.rects.get(id);
    var scroll: ?f32 = null;
    if (viewport) |rect| {
        scroll = grid.drag(w, c, page, rect, id);
        if (scroll == null and cursor != null and (w.panels.last_hex != caret(w) or columns != s.columns or rect.h != s.viewport)) {
            const y = @as(f32, @floatFromInt(cursor.? / columns)) * pitch;
            const top = ui.scrollOffset(c, id, .y);
            if (columns != s.columns or y < top or y + pitch > top + rect.h) {
                scroll = @max(0, y - @max(0, rect.h - pitch) * 0.45);
            }
        }
        s.viewport = rect.h;
        w.panels.last_hex = caret(w);
    } else {
        w.panels.last_hex = null;
        c.frameIn(0);
    }
    s.columns = columns;
    const r = range(w, page);
    const current = caret(w);
    const owner = if (w.cached(.assembly)) |p| if (p.instructionAt(w.selected_address)) |i| p.instructions[i] else null else null;
    var rows = ui.list(c, .{ .count = (page.count() + columns - 1) / columns, .row_height = pitch, .scroll_to = scroll });
    @import("tab_sync.zig").remember(w, c, w.tabs.active, .hex, id, pitch, columns);
    defer rows.end();
    while (rows.next()) |i| {
        const start = i * columns;
        const len = @min(columns, page.count() - start);
        const active = cursor != null and i == cursor.? / columns;
        const row = ui.div(c).row().wFull().h(pitch).itemsCenter().bg(if (active) v.panel else v.bg);
        defer row.end();
        const address = ui.div(c).row().w(grid.address).pl(9);
        v.mono(c, c.print("{x:0>8}", .{page.start + start}), 12, if (active) v.mint else v.muted);
        address.end();
        var annotations: [16]?*const defs.Saved = undefined;
        w.data_defs.cover(page.start + start, annotations[0..len]);
        var chars: [16]u8 = undefined;
        _ = std.fmt.hexToBytes(chars[0..len], page.hex[start * 2 ..][0 .. len * 2]) catch unreachable;
        for (0..columns) |j| {
            if (j == 8) ui.div(c).w(8).end();
            if (j >= len) {
                ui.div(c).w(24).end();
                continue;
            }
            const index = start + j;
            const addr = page.start + index;
            const member = if (owner) |ins| addr >= ins.address and addr - ins.address < ins.bytes.len / 2 else false;
            const color = if (member) v.mint else if (chars[j] == 0) v.faint else if (std.ascii.isPrint(chars[j])) v.blue else v.ink;
            cell(w, c, page, index, page.hex[index * 2 ..][0..2], 24, color, member, current, r, annotations[j]);
        }
        if (grid.ascii) {
            ui.div(c).w(12).end();
            for (chars[0..len], 0..) |ch, j| {
                const char = if (std.ascii.isPrint(ch)) c.print("{c}", .{ch}) else ".";
                cell(w, c, page, start + j, char, 9, if (std.ascii.isPrint(ch)) v.blue else v.faint, false, current, r, annotations[j]);
            }
        }
    }
}

fn cell(w: *W, c: *ui.Context, page: *const Page, index: usize, label: []const u8, width: f32, color: ui.Color, member: bool, current: u64, r: ?Range, definition: ?*const defs.Saved) void {
    const addr = page.start + index;
    const active = current == addr;
    const marked = r != null and r.?.contains(index);
    const match = w.bytes.contains(addr, current) or (if (w.hex_selection.anchor) |anchor| w.bytes.contains(addr, anchor) else false);
    const code = w.definitions.at(addr);
    const bg = if (active) v.mint else if (marked) v.blue.alpha(0.36) else if (match) v.gold.alpha(0.22) else if (definition != null) v.purple.alpha(0.16) else if (code != null) v.accent.alpha(0.16) else if (member) v.selected else v.bg.alpha(0);
    const col = ui.div(c).w(width).h(23).center().rounded(if (marked) 0 else 3).bg(bg).hover(if (active or marked) bg else v.hover).control();
    defer col.end();
    if (definition) |d| {
        if (width == 24 and addr == d.address) _ = col.border(v.purple);
        if (col.hovered()) _ = col.tooltip(c.print("0x{x} · {s}", .{ d.address, d.label(c) }), .{});
    }
    if (code) |row| {
        if (width == 24 and addr == row.address) _ = col.border(v.accent);
        if (col.hovered()) _ = col.tooltip(c.print("0x{x} · 代码 {d} B", .{ row.address, row.size }), .{});
    }
    v.mono(c, label, 13, if (active) v.bg else if (match) v.gold else if (definition != null) v.purple else if (marked) v.ink else color);
    if (!c.input.pressed and !c.input.secondary and c.input.a11y_press == 0) return;
    const it = col.interaction();
    if ((c.input.pressed and it.pressed) or it.clicked) {
        move(w, c, page, index, c.input.shift, true);
        w.hex_selection.dragging = it.pressed;
        w.hex_selection.next_scroll = 0;
    } else if ((it.right_pressed or it.secondary_clicked) and @import("context_menu.zig").open(w, c, col, .hex, index)) {
        if (!marked) {
            move(w, c, page, index, false, true);
        } else if (w.current.kind != .hex) w.panels.pick(w, .hex, current);
    }
}
