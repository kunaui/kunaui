const std = @import("std");
const ui = @import("nanoui").ui;
const C = ui.Context;
const W = @import("workspace.zig").Workspace;
const Loader = @import("xref_dock.zig").State;
const kuna = @import("kuna.zig");
const v = @import("style.zig");
const strings = @import("strings.zig");
const assembly = @import("assembly.zig");
const A = std.mem.Allocator;
const Ref = kuna.Reference;
const Step = struct { root: u64, site: ?usize = null };
const Group = struct { first: usize, end: usize };

pub const State = struct {
    loader: Loader = .{},
    path: std.ArrayList(Step) = .empty,
    sites: std.ArrayList(usize) = .empty,
    groups: std.ArrayList(Group) = .empty,
    group: usize = 0,
    cursor: usize = 0,
    fresh: bool = true,
    unavailable: bool = false,

    pub fn deinit(s: *State, a: A) void {
        s.loader.deinit(a);
        s.path.deinit(a);
        s.sites.deinit(a);
        s.groups.deinit(a);
    }

    pub fn close(s: *State) void {
        s.loader.stop();
        s.loader.target = null;
        s.path.clearRetainingCapacity();
    }

    fn current(s: *State) *Step {
        return &s.path.items[s.path.items.len - 1];
    }

    // 递归引用回到已有层级，避免无限增长。
    fn center(s: *State, w: *W, addr: u64) void {
        for (s.path.items, 0..) |step, i| {
            if (step.root != addr) continue;
            s.path.shrinkRetainingCapacity(i + 1);
            break;
        } else s.path.append(w.engine.gpa, .{ .root = addr }) catch @panic("OOM");
        if (w.xrefs.target == addr) w.xrefs.stop();
        s.loader.stop();
        s.sites.clearRetainingCapacity();
        s.groups.clearRetainingCapacity();
        s.fresh = true;
        s.unavailable = false;
        w.input.clear();
    }

    fn select(s: *State, group: usize, i: usize) void {
        s.group = group;
        s.cursor = i;
        s.unavailable = false;
    }

    fn move(s: *State, forward: bool, source: bool) void {
        if (s.groups.items.len == 0) return;
        const rows = s.groups.items;
        const g = s.group;
        if (forward) {
            if (!source and s.cursor + 1 < rows[g].end) return s.select(g, s.cursor + 1);
            if (g + 1 < rows.len) s.select(g + 1, rows[g + 1].first);
        } else {
            if (!source and s.cursor > rows[g].first) return s.select(g, s.cursor - 1);
            if (g != 0) s.select(g - 1, if (source) rows[g - 1].first else rows[g - 1].end - 1);
        }
    }

    fn owner(ref: Ref) ?u64 {
        return if (ref.from_function) |f| f.address else null;
    }

    fn less(refs: []const Ref, i: usize, j: usize) bool {
        const a = owner(refs[i]);
        const b = owner(refs[j]);
        if (a != b) return if (a == null) false else b == null or a.? < b.?;
        return refs[i].address < refs[j].address;
    }

    fn filter(s: *State, w: *W, refs: []const Ref) void {
        const a = w.engine.gpa;
        s.fresh = false;
        s.sites.clearRetainingCapacity();
        s.groups.clearRetainingCapacity();
        s.select(0, 0);
        const q = std.mem.trim(u8, w.input.text(), " \t");
        const address = std.fmt.parseInt(u64, q, 16) catch null;
        for (refs, 0..) |r, i| {
            if (q.len != 0 and address != r.address and (address == null or address != owner(r)) and !contains(r.kind, q) and !contains(r.instruction, q)) {
                const f = r.from_function orelse continue;
                if (!contains(f.name, q) and !contains(w.book.name(f), q)) continue;
            }
            s.sites.append(a, i) catch @panic("OOM");
        }
        std.mem.sort(usize, s.sites.items, refs, less);
        const preferred = s.current().site;
        for (s.sites.items, 0..) |id, pos| {
            if (pos == 0 or owner(refs[id]) != owner(refs[s.sites.items[pos - 1]])) {
                s.groups.append(a, .{ .first = pos, .end = pos + 1 }) catch @panic("OOM");
            } else s.groups.items[s.groups.items.len - 1].end = pos + 1;
            if (preferred == id) s.select(s.groups.items.len - 1, pos);
        }
    }
};

fn contains(t: []const u8, q: []const u8) bool {
    return std.ascii.findIgnoreCase(t, q) != null;
}

pub fn selection(w: *const W) ?u64 {
    if (assembly.selected(w)) |n| if (assembly.renameTarget(w, n)) |t| return t.addr;
    return Loader.selection(w);
}

pub fn open(w: *W) void {
    const s = &w.xref_graph;
    s.close();
    s.center(w, selection(w).?);
    w.map.prepare(w);
}

pub fn show(w: *W, addr: u64) void {
    w.openDialog(.xref_graph);
    if (w.dialog != .xref_graph) return;
    const s = &w.xref_graph;
    if (s.current().root != addr) {
        s.close();
        s.center(w, addr);
    }
}

fn title(w: *W, addr: u64) []const u8 {
    const label = w.book.codeLabel(addr, "");
    if (label.len != 0) return label;
    if (w.map.function(w, addr)) |f| if (f.address == addr) return w.book.name(f);
    if (w.cached(.strings)) |p| if (strings.lookup(p, addr)) |str| return str.text;
    return w.map.imports.get(addr) orelse @import("globals.zig").original(w, addr) orelse "目标地址";
}

fn visit(w: *W, c: *C, addr: u64) void {
    const base = if (w.book.managed.name(addr) != null) addr else if (w.map.function(w, addr)) |f| f.address else addr;
    if (w.offline and !w.pages.contains(.{ .kind = .assembly, .address = base })) {
        w.xref_graph.unavailable = true;
        c.changed = true;
        return;
    }
    w.dismiss(c);
    w.openAt(addr, .assembly);
}

fn short(c: *C, text: []const u8, color: ui.Color) void {
    ui.text(c, text, .{ .size = 13, .mono = true, .color = color, .truncate = .ellipsis });
}

fn node(c: *C, r: ui.Rect, top: []const u8, bottom: []const u8, color: ui.Color, selected: bool) bool {
    const tile = ui.div(c).absolute().offset(r.x, r.y).size(r.w, r.h).column().gap(5).justifyCenter().px(11).rounded(7).bg(if (selected) color.alpha(0.13) else v.panel).border(if (selected) color else v.border).hover(v.hover).clip().control().tooltip(c.print("{s}\n{s}", .{ top, bottom }), .{});
    defer tile.end();
    short(c, top, if (selected) color else v.ink);
    short(c, bottom, if (selected) v.ink else v.muted);
    return tile.clicked();
}

fn arrow(cv: *ui.Canvas, a: ui.Rect, b: ui.Rect, color: ui.Color, down: bool) void {
    if (down) {
        const x = a.x + a.w / 2;
        cv.line(.{ .x = x, .y = a.y + a.h }, .{ .x = x, .y = b.y - 5 }, .{ .color = color, .width = 1.6 });
        cv.triangle(.{ .x = x, .y = b.y }, .{ .x = x - 4, .y = b.y - 7 }, .{ .x = x + 4, .y = b.y - 7 }, color, 7);
        return;
    }
    const x = a.x + a.w;
    const y = a.y + a.h / 2;
    const end = b.y + b.h / 2;
    const mid = (b.x + x) / 2;
    cv.polyline(&.{ .{ .x = x, .y = y }, .{ .x = mid, .y = y }, .{ .x = mid, .y = end }, .{ .x = b.x - 5, .y = end } }, .{ .color = color, .width = 1.6 });
    cv.triangle(.{ .x = b.x, .y = end }, .{ .x = b.x - 7, .y = end - 4 }, .{ .x = b.x - 7, .y = end + 4 }, color, 7);
}

const Grid = struct {
    w: f32,
    h: f32,
    compact: bool,
    capacity: usize,

    fn cell(g: Grid, col: usize, i: usize, count: usize) ui.Rect {
        const column: f32 = @floatFromInt(col);
        if (g.compact) {
            const height = @min(68, (g.h - 52) / 3);
            return .{ .x = 14, .y = (g.h - height) / 2 + (column - 1) * (height + 18), .w = g.w - 28, .h = height };
        }
        const width = (g.w - 128) / 3;
        const offset = @as(f32, @floatFromInt(i)) - @as(f32, @floatFromInt(count - 1)) / 2;
        return .{ .x = 16 + column * (width + 48), .y = g.h / 2 - 30 + offset * 72, .w = width, .h = 60 };
    }
};

fn diagram(w: *W, c: *C, refs: []const Ref) void {
    const s = &w.xref_graph;
    const box = ui.div(c).column().wFull().grow().h(0).bg(v.bg).rounded(8).border(v.border).clip();
    defer box.end();
    const r = c.rects.get(c.node(box.index).id) orelse return;
    if (r.h < 64 or r.w < 100) return;
    const small = r.w < 585;
    if (small and r.h < 211) return;
    const g = Grid{ .w = r.w, .h = r.h, .compact = small, .capacity = if (small) 1 else @max(1, @as(usize, @intFromFloat(r.h / 72))) };
    const cv = ui.canvas(c, .{ .width = .fill, .height = .fill });
    const root = s.current().root;
    const target = g.cell(2, 0, 1);
    const group = s.groups.items[s.group];
    const left = s.group / g.capacity * g.capacity;
    const n = @min(g.capacity, s.groups.items.len - left);
    const first = group.first + (s.cursor - group.first) / g.capacity * g.capacity;
    const m = @min(g.capacity, group.end - first);
    const src = g.cell(0, s.group - left, n);
    var activate: ?usize = null;
    for (0..n) |i| {
        const entry = s.groups.items[left + i];
        const f = refs[s.sites.items[entry.first]].from_function;
        const name = if (f) |func| w.book.name(func) else "来源函数未知";
        const caption = if (f) |func| c.print("0x{x} · {d} 处", .{ func.address, entry.end - entry.first }) else c.print("{d} 处引用", .{entry.end - entry.first});
        ui.keyInt(c, left + i);
        if (node(c, g.cell(0, i, n), name, caption, v.blue, left + i == s.group)) activate = left + i;
    }
    for (0..m) |i| {
        const ref = refs[s.sites.items[first + i]];
        const site = g.cell(1, i, m);
        const active = first + i == s.cursor;
        arrow(cv, src, site, if (active) v.blue else v.border, small);
        arrow(cv, site, target, if (active) v.mint else v.border, small);
        ui.keyInt(c, s.groups.items.len + first + i);
        if (node(c, site, c.print("0x{x} · {s}", .{ ref.address, ref.kind }), ref.instruction, v.gold, active)) {
            s.select(s.group, first + i);
            c.focusId(0);
            c.changed = true;
            if (c.input.click_count == 2) return visit(w, c, ref.address);
        }
    }
    ui.key(c, "target");
    if (node(c, target, title(w, root), c.print("0x{x}", .{root}), v.mint, true)) {
        w.dismiss(c);
        return w.openAt(root, .references);
    }
    if (activate) |idx| {
        s.select(idx, s.groups.items[idx].first);
        c.focusId(0);
        c.changed = true;
    }
}

fn pager(c: *C, s: *State, source: bool) void {
    ui.key(c, if (source) "source" else "site");
    const pos = if (source) s.group else s.cursor;
    const len = if (source) s.groups.items.len else s.sites.items.len;
    if (v.tool(c, "chevron.left", if (source) "上一来源" else "上一引用点", pos > 0)) s.move(false, source);
    v.text(c, c.print("{s} {d}/{d}", .{ if (source) "来源" else "引用", pos + 1, len }), 12, if (source) v.blue else v.gold);
    if (v.tool(c, "chevron.right", if (source) "下一来源" else "下一引用点", pos + 1 < len)) s.move(true, source);
}

pub fn view(w: *W, c: *C) void {
    const s = &w.xref_graph;
    const compact = c.size.w < 670;
    const root = s.current().root;
    const page = s.loader.resolve(w, c, root, true);
    {
        const bar = ui.div(c).row().wFull().gap(8).itemsCenter();
        defer bar.end();
        if (v.tool(c, "chevron.left", "返回上一层 · Alt+←", s.path.items.len > 1) or (s.path.items.len > 1 and c.shortcut(.{ .key = ui.Shortcut.left, .alt = true }))) {
            s.center(w, s.path.items[s.path.items.len - 2].root);
            c.changed = true;
            return;
        }
        v.mono(c, c.print("0x{x}", .{root}), 14, v.mint);
        const label = ui.div(c).row().grow().w(0).clip();
        short(c, title(w, root), v.ink);
        label.end();
        if (page != null and v.button(c, "", "引用列表", "", false)) {
            w.dismiss(c);
            return w.openAt(root, .references);
        }
    }
    if (page) |snapshot| {
        const refs = snapshot.references;
        if (refs.len == 0) return v.text(c, "没有指向该地址的引用", 14, v.muted);
        const up = c.shortcut(.{ .key = ui.Shortcut.up }) or c.input.key == .up;
        const down = c.shortcut(.{ .key = ui.Shortcut.down }) or c.input.key == .down;
        if (up or down) c.input.key = null;
        const field = ui.textField(c, &w.input, .{ .width = .fill, .placeholder = "筛选来源函数、地址、引用类型或指令" });
        if (s.fresh or field.changed) s.filter(w, refs);
        if (s.sites.items.len == 0) return v.text(c, "没有匹配的引用", 14, v.muted);
        if (up or down) {
            s.move(down, false);
            c.changed = true;
        }
        {
            const bar = ui.div(c).row().wFull().itemsCenter().gap(3);
            defer bar.end();
            pager(c, s, true);
            v.space(c);
            if (!compact) v.text(c, "来源函数  →  引用点  →  目标", 12, v.muted);
            v.space(c);
            pager(c, s, false);
        }
        diagram(w, c, refs);
        if (w.dialog != .xref_graph) return;
        const ref = refs[s.sites.items[s.cursor]];
        s.current().site = s.sites.items[s.cursor];
        if (s.unavailable) v.text(c, "离线数据库未缓存该处反汇编", 12, v.gold);
        const foot = ui.div(c).row().wFull().itemsCenter().gap(6);
        defer foot.end();
        if (!compact) v.text(c, "↑ ↓ 切换引用点    双击或 Enter 跳转", 12, v.muted);
        v.space(c);
        if (ref.from_function) |f| {
            if (f.address != root and v.button(c, "", "追溯来源", "", false)) {
                s.center(w, f.address);
                c.changed = true;
                return;
            }
        }
        if (v.tool(c, "doc.on.doc", "复制引用地址", true)) c.clipboard.write(c.clipboard.ctx, c.print("0x{x}", .{ref.address}));
        if (v.button(c, "", "跳到引用点", "", true) or field.submitted or c.input.key == .enter) visit(w, c, ref.address);
    } else if (w.offline) {
        v.text(c, "离线数据库未缓存该地址的引用", 14, v.muted);
    } else if (s.loader.failed.text().len != 0) {
        v.text(c, s.loader.failed.text(), 13, v.red);
        if (v.button(c, "arrow.clockwise", "重新查询", "", false)) s.loader.failed.clear();
    } else v.text(c, "正在查询引用…", 14, v.muted);
}
