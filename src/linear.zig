const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const W = @import("workspace.zig").Workspace;
const v = @import("style.zig");
const adrl = @import("adrl.zig");
const assembly = @import("assembly.zig");
const gaps = @import("gaps.zig");

fn cached(w: *const W, addr: u64) ?*kuna.Snapshot {
    return w.pages.get(.{ .address = addr, .kind = .assembly });
}

pub fn toggle(w: *W) void {
    if (w.current.kind != .assembly or w.current.symbol == null) return;
    const s = &w.linear;
    s.enabled = !s.enabled;
    if (!s.enabled) s.stop();
    s.origin = 0;
    s.last_id = null;
    s.failed.clearRetainingCapacity();
    w.panels.scroll = .{};
    w.tabs.clearViewports();
    w.reveal_instruction = true;
    w.saved = false;
}

pub const State = struct {
    enabled: bool = false,
    loader: ?kuna.Engine = null,
    failed: std.AutoHashMapUnmanaged(u64, void) = .empty,
    starts: []usize = &.{},
    gaps: gaps.Index = .{},
    merged: bool = false,
    revision: usize = 0,
    dirty: bool = true,
    pending_pages: usize = 0,
    origin: usize = 0,
    last_id: ?u64 = null,
    tail: ?u64 = null,

    pub fn deinit(s: *State, a: std.mem.Allocator) void {
        s.stop();
        s.failed.deinit(a);
        s.gaps.ranges.deinit(a);
        a.free(s.starts);
    }

    pub fn stop(s: *State) void {
        if (s.loader) |*worker| worker.cancel();
        s.loader = null;
    }

    fn fail(s: *State, w: *W, addr: u64) void {
        s.failed.put(w.engine.gpa, addr, {}) catch @panic("OOM");
    }

    fn request(s: *State, w: *W, f: kuna.Function) void {
        if (s.loader != null or w.database != null or w.dialog != null or w.loading != null or w.offline) return;
        const info = w.inventory.?.request;
        s.loader = .{ .gpa = w.engine.gpa, .io = w.engine.io };
        s.loader.?.start(.{ .kind = .assembly, .address = f.address, .size = f.size, .path = info.path, .stamp = info.stamp }, .{}) catch {
            s.loader = null;
            s.fail(w, f.address);
        };
    }

    pub fn sync(s: *State, w: *W) void {
        if (s.loader) |*worker| {
            const page = worker.take() orelse return;
            s.loader = null;
            const addr = page.request.address;
            if (cached(w, addr) != null or (w.loading == .assembly and addr == w.current.address)) return page.destroy();
            if (page.problem != null) {
                s.fail(w, addr);
                return page.destroy();
            }
            w.pages.put(w.engine.gpa, .{ .kind = .assembly, .address = addr }, page) catch @panic("OOM");
            s.dirty = true;
            w.saved = false;
        }
    }

    // 地址顺序独立于侧栏的过滤与排序。未加载的函数只占标题和一行提示。
    pub fn prepare(s: *State, w: *W, c: *ui.Context, id: u64, height: f32) ?f32 {
        s.origin = 0;
        if (!s.enabled or w.current.symbol == null) return null;
        w.map.prepare(w);
        const order = w.map.indices;
        const object = w.cached(.object);
        if (s.starts.len != order.len + 1) {
            const a = w.engine.gpa;
            a.free(s.starts);
            s.starts = a.alloc(usize, order.len + 1) catch @panic("OOM");
            s.last_id = null;
            s.dirty = true;
        }
        var top: ?f32 = null;
        const pending = if (w.pages.store) |store| store.remaining else 0;
        if (s.dirty or s.pending_pages != pending or s.merged != w.layouts.adrl or s.gaps.object != object or (w.layouts.adrl and s.revision != w.data_defs.revision)) {
            s.pending_pages = pending;
            const offset = @max(0, ui.scrollOffset(c, id, .y));
            const row: usize = @intFromFloat(offset / height);
            var anchor: usize = 0;
            if (s.last_id == id and row >= s.starts[0]) {
                anchor = s.index(row);
                // 空隙紧靠下一函数，前一函数加载后保持当前页的位置。
                if (s.gaps.pageAt(row) != null) anchor += 1;
            }
            const before = if (s.last_id == id) s.starts[anchor] else 0;
            var sweep = gaps.Sweep.begin(w, object);
            for (order, 0..) |idx, i| {
                const f = w.functions()[idx];
                sweep.until(w, f);
                s.starts[i] = sweep.row;
                const p = w.pages.resident(.{ .kind = .assembly, .address = f.address });
                const length = if (p) |page| page.instructions.len - adrl.index(w, page).pairs.len else 0;
                sweep.row += 1 + @max(1, length);
            }
            sweep.until(w, null);
            s.starts[order.len] = sweep.row;
            if (s.last_id == id and before != s.starts[anchor]) top = @max(0, offset + height * (@as(f32, @floatFromInt(s.starts[anchor])) - @as(f32, @floatFromInt(before))));
            s.merged = w.layouts.adrl;
            s.revision = w.data_defs.revision;
            s.dirty = false;
        }
        s.last_id = id;
        s.origin = s.starts[rank(w)] + 1;
        return top;
    }

    fn index(s: *const State, row: usize) usize {
        var lo: usize = 0;
        var hi = s.starts.len - 1;
        while (lo + 1 < hi) {
            const mid = (lo + hi) / 2;
            if (s.starts[mid] <= row) lo = mid else hi = mid;
        }
        return lo;
    }

    pub fn count(s: *const State, single: usize) usize {
        return if (s.origin == 0) single else s.starts[s.starts.len - 1];
    }

    pub fn neighbor(s: *State, w: *W, c: *ui.Context, row: usize, height: f32, width: f32, bytes: bool, advance: f32, refs: *@import("data_lines.zig").Neighbors) ?@import("workspace.zig").Location {
        if (s.gaps.pageAt(row)) |gap| return gap.draw(w, c, height, width);
        const pos = s.index(row);
        const idx = w.map.indices[pos];
        const f = w.functions()[idx];
        const header = row == s.starts[pos];
        const box = ui.div(c).row().w(width).h(height).px(if (header) 12 else 0).gap(if (header) 12 else 0).itemsCenter().bg(if (header) v.panel else v.bg).hover(v.hover).control();
        defer box.end();
        const hit = box.clicked();
        var loc: @import("workspace.zig").Location = .{ .address = f.address, .symbol = idx };
        if (header) {
            v.mono(c, c.print("0x{x}", .{f.address}), 12, v.faint);
            v.mono(c, w.book.name(f), 13, if (idx == w.current.symbol) v.accent else v.ink);
            v.mono(c, c.print("{d} B", .{f.size}), 11, v.faint);
        } else if (cached(w, f.address)) |page| {
            // 首次显示磁盘页后重算行高，保留当前滚动锚点。
            if (w.pages.store) |store| if (s.pending_pages != store.remaining) {
                c.changed = true;
            };
            if (page.instructions.len == 0) {
                v.text(c, "未识别出指令", 12, v.faint);
                return null;
            }
            const pairs = adrl.index(w, page);
            const i = pairs.original(row - s.starts[pos] - 1);
            const displayed = @import("data_listing.zig").row(w, c, pairs.instruction(page, i));
            const ins = displayed.ins;
            loc.focus = ins.address;
            ui.div(c).w(3).end();
            const target = refs.row(w, c, page, pairs, s.starts[pos] + 1, row, ins.address, !bytes, height);
            var arrows = page.arrows.visible(i, i + 1);
            arrows.lanes = 5;
            arrows.row(c, i, std.math.maxInt(usize), !bytes, height);
            @import("analysis.zig").instructionLabel(c, ins, bytes, advance, w.fonts.active.assembly.style(), v.muted, if (w.arm_edit.patches.find(ins.address) != null) v.gold else v.faint, null, null);
            const style = w.fonts.active.assembly.style();
            if (displayed.data) displayed.operands(c, style, null) else assembly.draw(w, c, ins, style, null);
            displayed.caption(c);
            if (!displayed.data) @import("switches.zig").caption(w, c, ins.address);
            if (pairs.pair(i)) |pair| {
                adrl.caption(w, c, pair);
                const second = w.book.at(ins.address + 4).comment;
                if (second.len > 0) v.mono(c, c.print("  +4 · {s}", .{second}), 12, v.mint);
            }
            const note = w.book.at(ins.address);
            @import("local_label.zig").caption(c, note);
            if (note.comment.len > 0) v.mono(c, c.print("  ; {s}", .{note.comment}), 12, v.mint);
            if (target) |dest| {
                w.pending_target = dest;
                return null;
            }
        } else {
            const failed = s.failed.contains(f.address);
            if (!failed) s.request(w, f);
            v.text(c, if (w.offline) "离线 · 未缓存反汇编" else if (failed) "分析失败，点击重试" else "正在加载反汇编…", 12, v.faint);
        }
        if (!hit or (w.offline and cached(w, f.address) == null)) return null;
        c.focusId(0);
        return loc;
    }
};

fn rank(w: *const W) usize {
    const order = w.map.indices;
    var lo: usize = 0;
    var hi = order.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (w.functions()[order[mid]].address < w.current.address) lo = mid + 1 else hi = mid;
    }
    while (lo < order.len and order[lo] != w.current.symbol.?) lo += 1;
    return lo;
}

pub fn cross(w: *W, forward: bool) void {
    if (!w.linear.enabled or w.current.symbol == null) return;
    w.map.prepare(w);
    const order = w.map.indices;
    var pos = rank(w);
    while (true) {
        if (if (forward) pos + 1 >= order.len else pos == 0) return;
        pos = if (forward) pos + 1 else pos - 1;
        const idx = order[pos];
        const addr = w.functions()[idx].address;
        if (addr == w.current.address) continue;
        var focus: ?u64 = null;
        if (cached(w, addr)) |page| {
            if (page.instructions.len == 0) continue;
            if (!forward) focus = last(w, page);
        } else if (w.offline) continue;
        w.navigate(.{ .address = addr, .symbol = idx, .focus = focus });
        if (!forward and focus == null) w.linear.tail = addr;
        return;
    }
}

pub fn last(w: *const W, page: *const kuna.Snapshot) u64 {
    const pairs = adrl.index(w, page);
    return page.instructions[pairs.original(page.instructions.len - pairs.pairs.len - 1)].address;
}
