const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const Page = @import("kuna.zig").Snapshot;
const adrl = @import("adrl.zig");
const assembly = @import("assembly.zig");
const listing = @import("data_listing.zig");
const arrows = @import("jump_arrows.zig");
const v = @import("style.zig");

const Span = struct {
    addr: u64,
    first: usize,
    last: usize,
    count: usize = 1,
};

const Cell = struct {
    target: ?assembly.Target,
    count: usize = 0,
    lines: [2]?*const Span = .{ null, null },
};

fn resolve(w: *const W, page: *const Page, pairs: adrl.Index, visual: usize) ?assembly.Target {
    const ins = pairs.instruction(page, pairs.original(visual));
    if (w.data_defs.entries.items.len != 0 and listing.isData(w, ins)) return null;
    return assembly.resolve(w, ins);
}

pub fn visible(w: *const W, c: *ui.Context, page: *const Page, pairs: adrl.Index, first: usize, last: usize, selected: usize) Lines {
    if (page.request.kind != .assembly or !w.listing.data_lines) return .{};
    const cursor = if (selected < page.instructions.len) pairs.visual(selected) else null;
    return prepare(w, c, page, pairs, first, last, cursor, null);
}

// 只解析可见行与光标行。以合并后的行号连线，数值相同的普通立即数不参与分组。
fn prepare(w: *const W, c: *ui.Context, page: *const Page, pairs: adrl.Index, first: usize, last: usize, cursor: ?usize, focus: ?u64) Lines {
    const end = @min(last, page.instructions.len - pairs.pairs.len);
    const cells = c.alloc().alloc(Cell, end -| first) catch @panic("OOM");
    var groups: std.AutoHashMapUnmanaged(u64, Span) = .empty;
    for (cells, 0..) |*cell, i| {
        cell.* = .{ .target = resolve(w, page, pairs, first + i) };
        const target = cell.target orelse continue;
        if (!target.data) continue;
        const entry = groups.getOrPut(c.alloc(), target.addr) catch @panic("OOM");
        if (entry.found_existing) {
            entry.value_ptr.last = i;
            entry.value_ptr.count += 1;
        } else entry.value_ptr.* = .{ .addr = target.addr, .first = i, .last = i };
    }
    var active = focus;
    if (cursor) |at| {
        const dest = if (at >= first and at < end) cells[at - first].target else resolve(w, page, pairs, at);
        if (dest) |target| {
            if (target.data and target.matches(assembly.selected(w))) active = target.addr;
        }
    }
    // 两条线共用地址左侧的留白。优先给当前目标留位，拥挤时其余目标仍可点选。
    const selected = if (active) |addr| groups.getPtr(addr) else null;
    var free = [2]usize{ 0, 0 };
    for (cells, 0..) |*cell, i| {
        const target = cell.target orelse continue;
        if (!target.data) continue;
        const span = groups.getPtr(target.addr).?;
        cell.count = span.count;
        if (span.first != i or span.count == 1) continue;
        const reserved = if (selected) |s| s != span and s.count > 1 and span.last >= s.first and i <= s.last else false;
        const lane: usize = if (!reserved and free[0] <= i) 0 else if (free[1] <= i) 1 else continue;
        free[lane] = span.last + 1;
        for (cells[i .. span.last + 1]) |*part| part.lines[lane] = span;
    }
    return .{ .cells = cells, .first = first, .active = active, .lanes = if (w.linear.enabled and w.current.symbol != null) 5 else page.arrows.lanes };
}

const Lines = struct {
    first: usize = 0,
    cells: []const Cell = &.{},
    active: ?u64 = null,
    lanes: usize = 0,

    pub fn row(lines: Lines, w: *W, c: *ui.Context, visual: usize, index: usize, displayed: listing.Row, compact: bool, height: f32, secondary: bool) ?assembly.Target {
        if (lines.cells.len == 0) return if (displayed.data) null else assembly.resolve(w, displayed.ins);
        const cell = &lines.cells[visual - lines.first];
        if (lines.draw(c, cell, visual - lines.first, displayed.ins.address, compact, height) and !secondary and !w.listing.released_drag) {
            w.listing.clear();
            w.selected_line = index;
            w.panels.pick(w, .assembly, displayed.ins.address);
            w.pending_target = cell.target;
        }
        return cell.target;
    }

    fn draw(lines: Lines, c: *ui.Context, cell: *const Cell, index: usize, source: u64, compact: bool, height: f32) bool {
        if (cell.count == 0 and cell.lines[0] == null and cell.lines[1] == null) return false;
        const mid = height / 2;
        const point: ui.Point = .{ .x = 8.5, .y = mid };
        // 复用地址列的 12 像素内边距，切换显示时文本和拖选起点不移动。
        ui.key(c, "data-lines");
        const box = ui.div(c).absolute().offset(3 + arrows.gutterWidth(lines.lanes, compact), 0).size(12, height);
        defer box.end();
        const cv = ui.canvas(c, .{ .width = .{ .px = 12 }, .height = .{ .px = height } });
        for (cell.lines, 0..) |maybe, lane| {
            const span = maybe orelse continue;
            const x: f32 = if (lane == 0) 2 else 5;
            const active = lines.active == span.addr;
            const ink = if (active) v.mint else v.mint.alpha(0.48);
            const stroke: f32 = if (active) 2 else 1;
            const top: f32 = if (span.first == index) mid else 0;
            const bottom = if (span.last == index) mid else height;
            cv.line(.{ .x = x, .y = top }, .{ .x = x, .y = bottom }, .{ .width = stroke, .color = ink });
            if (cell.count > 0 and cell.target.?.addr == span.addr)
                cv.line(.{ .x = x, .y = mid }, point, .{ .width = stroke, .color = ink });
        }
        if (cell.count == 0) return false;
        const addr = cell.target.?.addr;
        const active = lines.active == addr;
        const hint = c.print("0x{x} → 0x{x} · 可见 {d} 处 · 点击查看数据", .{ source, addr, cell.count });
        _ = box.control().tooltip(hint, .{});
        c.addA11y(box.index, .button, c.print("查看数据 0x{x}", .{addr}), c.print("来自 0x{x} · 可见 {d} 处", .{ source, cell.count }), active, true);
        const hit = box.interaction();
        const ink = if (hit.hovered) v.ink else if (active) v.mint else v.mint.alpha(0.76);
        if (active or hit.hovered) cv.circle(point, 2.75, ink) else cv.ring(point, 2, 1.3, ink);
        if (!hit.clicked or c.input.shift) return false;
        c.focusId(0);
        c.changed = true;
        return true;
    }
};

// 连续视图按函数计算可见区间，标题和数据空隙截断连线。
pub const Neighbors = struct {
    last: usize,
    active: ?u64,
    origin: ?usize = null,
    lines: Lines = .{},

    pub fn row(n: *Neighbors, w: *const W, c: *ui.Context, page: *const Page, pairs: adrl.Index, base: usize, absolute: usize, source: u64, compact: bool, height: f32) ?assembly.Target {
        if (!w.listing.data_lines) return null;
        if (n.origin != base) {
            n.origin = base;
            n.lines = prepare(w, c, page, pairs, absolute - base, n.last - base, null, n.active);
        }
        const index = absolute - base - n.lines.first;
        const cell = &n.lines.cells[index];
        if (n.lines.draw(c, cell, index, source, compact, height)) return cell.target;
        return null;
    }
};
