const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const kuna = @import("kuna.zig");
const v = @import("style.zig");
const Allocator = std.mem.Allocator;

pub const Category = enum {
    code,
    data,
    readonly,

    pub fn of(item: kuna.Item) Category {
        const perm = item.detail;
        if (item.code or (perm.len >= 3 and perm[2] == 'x') or std.mem.find(u8, perm, "· Text ·") != null or std.mem.endsWith(u8, perm, "· Text")) return .code;
        return if (perm.len >= 2 and perm[1] == 'w') .data else .readonly;
    }

    pub fn color(self: Category) ui.Color {
        return switch (self) {
            .code => v.blue,
            .readonly => v.purple,
            .data => v.mint,
        };
    }
};

const Region = struct {
    start: u64,
    size: u64,
    name: []const u8,
    category: Category,
    left: f64 = 0,
    right: f64 = 0,

    fn before(_: void, a: Region, b: Region) bool {
        return a.start < b.start or (a.start == b.start and a.size < b.size);
    }

    fn fraction(r: Region, addr: u64) f64 {
        return r.left + (r.right - r.left) * number(addr - r.start) / number(r.size);
    }
};

fn number(x: u64) f64 {
    return @floatFromInt(x);
}

fn byAddress(funcs: []const kuna.Function, a: usize, b: usize) bool {
    if (funcs[a].address == funcs[b].address) return a < b;
    return funcs[a].address < funcs[b].address;
}

pub const Map = struct {
    regions: std.ArrayList(Region) = .empty,
    indices: []usize = &.{},
    imports: std.AutoHashMapUnmanaged(u64, []const u8) = .empty,
    indexed: bool = false,
    dragging: bool = false,
    bounds: ?ui.Rect = null,

    pub fn deinit(m: *Map, a: Allocator) void {
        m.regions.deinit(a);
        m.imports.deinit(a);
        a.free(m.indices);
        m.* = .{};
    }

    // 函数索引与侧栏排序无关。节区可用后只重建一次比例尺。
    pub fn prepare(m: *Map, w: *const W) void {
        const funcs = w.functions();
        if (funcs.len == 0) return;
        const a = w.engine.gpa;
        const object = w.cached(.object);
        if (m.indices.len > 0 and (m.indexed or object == null)) return;
        if (m.indices.len == 0) {
            m.indices = a.alloc(usize, funcs.len) catch @panic("OOM");
            for (m.indices, 0..) |*idx, i| idx.* = i;
            if (!std.sort.isSorted(usize, m.indices, funcs, byAddress)) std.mem.sortUnstable(usize, m.indices, funcs, byAddress);
        }
        m.regions.clearRetainingCapacity();
        if (object) |page| {
            m.indexed = true;
            for (page.object.?.imports) |item| {
                if (item.address) |slot| m.imports.put(a, slot, item.name) catch @panic("OOM");
            }
            for (page.object.?.sections) |item| {
                const start = item.address orelse continue;
                if (item.size == 0 or item.size - 1 > std.math.maxInt(u64) - start) continue;
                m.regions.append(a, .{ .start = start, .size = item.size, .name = item.name, .category = .of(item) }) catch @panic("OOM");
            }
            std.mem.sortUnstable(Region, m.regions.items, {}, Region.before);
        }
        if (m.regions.items.len == 0) {
            const first = funcs[m.indices[0]].address;
            const last = funcs[m.indices[m.indices.len - 1]];
            m.regions.append(a, .{ .start = first, .size = (last.address - first) +| @max(1, last.size), .name = "代码", .category = .code }) catch @panic("OOM");
        }
        // 折叠未映射空洞，保留小节区的点击范围。
        var total: f64 = 0;
        for (m.regions.items) |*r| {
            r.left = total;
            total += @sqrt(number(r.size)) + 2;
            r.right = total;
        }
        for (m.regions.items) |*r| {
            r.left /= total;
            r.right /= total;
        }
    }

    fn region(m: *const Map, addr: u64) ?Region {
        var lo: usize = 0;
        var hi = m.regions.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (m.regions.items[mid].start <= addr) lo = mid + 1 else hi = mid;
        }
        if (lo == 0) return null;
        const r = m.regions.items[lo - 1];
        return if (addr - r.start < r.size) r else null;
    }

    pub fn function(m: *const Map, w: *const W, addr: u64) ?kuna.Function {
        const funcs = w.functions();
        var lo: usize = 0;
        var hi = m.indices.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (funcs[m.indices[mid]].address <= addr) lo = mid + 1 else hi = mid;
        }
        if (lo == 0) return null;
        const f = funcs[m.indices[lo - 1]];
        return if (addr - f.address < @max(1, f.size)) f else null;
    }

    pub fn mapped(m: *const Map, addr: u64) bool {
        return m.imports.contains(addr) or (m.indexed and m.region(addr) != null);
    }

    pub fn seek(m: *const Map, w: *W, addr: u64) void {
        const r = m.region(addr);
        if (m.function(w, addr) != null or (r != null and r.?.category == .code)) {
            w.openAt(addr, .assembly);
        } else {
            w.navigate(.{ .kind = .hex, .address = addr, .data_only = true });
        }
    }

    fn locate(m: *const Map, fraction: f64) u64 {
        for (m.regions.items) |r| {
            if (fraction >= r.right) continue;
            const f = @max(0, (fraction - r.left) / (r.right - r.left));
            const offset: u64 = @intFromFloat(@min(0.9999999999999999, f) * number(r.size));
            return r.start + @min(r.size - 1, offset);
        }
        const last = m.regions.items[m.regions.items.len - 1];
        return last.start + (last.size - 1);
    }

    pub fn pixel(m: *const Map, addr: u64) ?f32 {
        const rect = m.bounds orelse return null;
        const r = m.region(addr) orelse return null;
        return rect.x + rect.w * @as(f32, @floatCast(r.fraction(addr)));
    }
};

pub fn view(w: *W, c: *ui.Context) void {
    const m = &w.map;
    m.prepare(w);
    if (m.regions.items.len == 0) return;
    const addr = w.panels.byte orelse w.selected_address;
    const current = m.region(addr);
    const compact = c.size.w < 740;
    const bar = ui.div(c).row().h(32).wFull().px(if (compact) 8 else 14).itemsCenter().gap(if (compact) 6 else 12).bg(v.panel);
    defer bar.end();
    const label = ui.div(c).row().w(if (compact) 80 else 106).h(28).gap(6).px(4).itemsCenter().clip().rounded(4).hover(v.hover).control().tooltip(w.keys.tip(c, "内存布局", .memory), .{});
    c.addA11y(label.index, .button, "内存布局", if (current) |r| r.name else "", false, true);
    ui.icon(c, "square.grid.2x2", .{ .size = 14, .color = v.muted });
    const name_box = ui.div(c).row().w(0).grow().clip();
    ui.text(c, if (current) |r| r.name else "内存布局", .{ .size = 12, .mono = true, .color = v.muted, .truncate = .ellipsis });
    name_box.end();
    if (label.clicked()) w.openDialog(.memory);
    label.end();
    const track = ui.div(c).row().w(0).grow().h(24).control();
    const hit = track.interaction();
    const cv = ui.canvas(c, .{ .width = .fill, .height = .fill });
    if (hit.rect) |rect| {
        m.bounds = rect;
        for (m.regions.items) |r| {
            const left: f32 = @floatCast(r.left * rect.w);
            const right: f32 = @floatCast(r.right * rect.w);
            const active = current != null and current.?.start == r.start;
            const tint = if (active) v.accent else v.panel.mix(r.category.color(), 0.43);
            cv.rect(.{ .x = left, .y = if (active) 6 else 8, .w = @max(1, right - left - 1), .h = if (active) 12 else 8 }, tint, 1);
        }
        for (w.book.rows.items) |note| {
            if (!note.marked) continue;
            const x = (m.pixel(note.address) orelse continue) - rect.x;
            cv.triangle(.{ .x = x - 4, .y = 1 }, .{ .x = x + 4, .y = 1 }, .{ .x = x, .y = 8 }, v.gold, 0);
        }
        if (m.pixel(addr)) |x| {
            const local = x - rect.x;
            cv.rect(.{ .x = local - 2, .y = 1, .w = 4, .h = 22 }, v.bg, 2);
            cv.rect(.{ .x = local - 1, .y = 2, .w = 2, .h = 20 }, v.ink, 1);
        }
        if (hit.pressed) m.dragging = true;
        if (c.input.pointer_cancelled or !c.input.window_active or w.dialog != null or w.menu != null) m.dragging = false;
        if (rect.w > 0 and (hit.hovered or m.dragging)) {
            const x = std.math.clamp(c.input.mouse.x - rect.x, 0, rect.w);
            const target = m.locate(x / rect.w);
            cv.rect(.{ .x = x - 0.5, .y = 3, .w = 1, .h = 18 }, v.ink, 0);
            const name = if (m.function(w, target)) |f| w.book.name(f) else if (m.region(target)) |r| r.name else "";
            _ = track.tooltip(c.print("{s}  ·  0x{x}", .{ name, target }), .{});
            if (hit.clicked or (m.dragging and c.input.released)) {
                c.focusId(0);
                m.seek(w, target);
            }
        }
        if (!c.input.down) m.dragging = false;
    }
    track.end();
    const last = m.regions.items[m.regions.items.len - 1];
    const wide = last.start + (last.size - 1) > 0xffffffff;
    const button = ui.div(c).row().w(if (wide) 150 else 96).h(28).px(4).itemsCenter().rounded(4).hover(v.hover).control().tooltip(w.keys.tip(c, "跳转到地址或函数", .jump), .{});
    const value = c.print("VA {x:0>8}", .{addr});
    c.addA11y(button.index, .button, "跳转到地址或函数", value, false, true);
    v.space(c);
    v.mono(c, value, 12, v.ink);
    if (button.clicked()) w.openDialog(.jump);
    button.end();
}
