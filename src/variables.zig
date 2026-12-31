const std = @import("std");
const ui = @import("nanoui").ui;
const C = ui.Context;
const W = @import("workspace.zig").Workspace;
const Snapshot = @import("kuna.zig").Snapshot;
const source = @import("source.zig");
const pseudo = @import("pseudocode.zig");
const propagation = @import("type_propagation.zig");
const v = @import("style.zig");

pub fn eligible(w: *const W) bool {
    return w.current.symbol != null and !w.current.data_only and switch (w.current.kind) {
        .assembly, .pseudocode, .graph, .hex => true,
        else => false,
    };
}

const Hit = struct { token: usize, line: usize };

// 标签页只保留快照标识和下标，重编译后不再套用旧的标记。
pub const Cursor = struct {
    page_id: ?usize = null,
    address: u64 = 0,
    line: ?usize = null,
    token: ?usize = null,
    ambiguous: bool = false,

    pub fn capture(w: *const W) Cursor {
        if (!@import("tab_sync.zig").code(w.current)) return .{};
        if (w.panels.code_line == null and w.source.token == null) return .{};
        const p = w.cached(.pseudocode) orelse return .{};
        return .{ .page_id = p.generation, .address = w.selected_address, .line = w.panels.code_line, .token = w.source.token, .ambiguous = w.source.ambiguous };
    }

    pub fn restore(self: Cursor, w: *W) void {
        if (!@import("tab_sync.zig").code(w.current) or self.address != w.selected_address) return;
        const p = w.cached(.pseudocode) orelse return;
        if (self.page_id != p.generation) return;
        w.panels.last_code = self.address;
        w.panels.code_line = self.line;
        w.source = .{ .token = self.token, .reveal = self.line, .ambiguous = self.ambiguous };
    }

    // 只接受同时有行映射和精确地址的使用。同一变量的重复读写只算一个候选。
    pub fn resolve(p: *const Snapshot, address: u64) Cursor {
        const links = p.sourceLinks(address);
        var result = Cursor{ .page_id = p.generation, .address = address, .line = if (links.len > 0) links[0].line else null };
        if (p.index.tokens.len == 0) return result;
        for (links) |link| {
            for (p.index.row(link.line), p.index.starts[link.line]..) |t, i| {
                if (t.address != address or !t.local() or t.decl != null) continue;
                if (result.token) |prev| {
                    if (p.index.tokens[prev].same(t)) continue;
                    result.token = null;
                    result.ambiguous = true;
                    return result;
                }
                result.token = i;
                result.line = link.line;
            }
        }
        return result;
    }
};

pub fn atAddress(p: *const Snapshot, address: u64) ?Hit {
    const cursor = Cursor.resolve(p, address);
    return .{ .token = cursor.token orelse return null, .line = cursor.line.? };
}

// 只在绘制期间借用快照，主图和对照窗格共用同一套映射。
pub const Highlight = struct {
    local: ?source.Local = null,
    page: ?*const Snapshot = null,
    line: ?usize = null,

    pub fn init(p: ?*const Snapshot, cursor: Cursor) Highlight {
        const page = p orelse return .{};
        if (cursor.page_id != page.generation) return .{};
        const token = (pseudo.Selection{ .token = cursor.token }).selected(page);
        const local = if (token) |t| page.index.localFor(t) else null;
        const line = cursor.line orelse return .{ .local = local };
        if (page.sourceSlot(line, cursor.address) == null) return .{ .local = local };
        return .{ .local = local, .page = page, .line = line };
    }

    pub fn occurrence(self: Highlight, address: u64) bool {
        return marks(self.local orelse return false, address);
    }

    pub fn related(self: Highlight, address: u64) bool {
        return if (self.page) |p| p.sourceSlot(self.line.?, address) != null else false;
    }
};

pub fn badge(w: *W, c: *C, width: f32) void {
    if (w.current.kind != .assembly and w.current.kind != .graph) return;
    const page = w.cached(.pseudocode) orelse return;
    w.panels.syncCode(w);
    const token = w.source.selected(page);
    const name = if (w.source.ambiguous) "多个变量" else if (token != null and token.?.local()) c.print("变量 {s}", .{token.?.text}) else return;
    const tip = if (w.source.ambiguous) "同一指令对应多个变量，点击伪代码中的变量可单独高亮" else c.print("{s} · 金色标记为变量使用位置", .{token.?.text});
    const box = ui.div(c).row().h(24).px(6).maxW(if (width < 600) 90 else 144).itemsCenter().bg(v.gold.alpha(0.12)).rounded(5).clip().tooltip(tip, .{});
    defer box.end();
    ui.text(c, name, .{ .size = 12, .mono = true, .color = v.gold, .truncate = .ellipsis });
}

pub fn selected(w: *const W, p: *const Snapshot) ?source.Local {
    return p.index.localFor(w.source.selected(p) orelse return null);
}

pub fn marks(local: source.Local, address: u64) bool {
    return std.sort.binarySearch(u64, local.addresses, address, struct {
        fn order(a: u64, b: u64) std.math.Order {
            return std.math.order(a, b);
        }
    }.order) != null;
}

pub fn explain(c: *C, p: *const Snapshot, result: propagation.Result) []const u8 {
    const site = result.site orelse return "";
    const status: []const u8 = switch (result.confidence) {
        .conflict => "类型冲突",
        .inferred => "推断",
        .declared => "依据",
    };
    if (site.reason == .stack) return c.print("{s} · 栈槽类型", .{status});
    const origin = if (result.origin_line) |line| if (line != site.line) c.print(" · 来源 L{d}", .{line + 1}) else "" else "";
    return c.print("{s} · L{d} {s} {s}{s}", .{ status, site.line + 1, site.label(), p.index.tokens[site.operand].text, origin });
}

// 点击依据选中发生赋值的位置；变量名仍跳到声明。
pub fn evidence(w: *W, c: *C, p: *const Snapshot, result: propagation.Result) bool {
    const site = result.site orelse return false;
    const conflict = result.confidence == .conflict;
    const title: []const u8 = if (site.reason == .stack) if (conflict) "栈槽冲突" else "栈槽" else c.print("{s} L{d}", .{ if (conflict) "类型冲突" else site.label(), site.line + 1 });
    const tip = explain(c, p, result);
    const btn = ui.div(c).row().itemsCenter().rounded(3).px(3).hover(v.hover).control().tooltip(tip, .{});
    v.text(c, title, 11, if (conflict) v.red else v.gold);
    c.addA11y(btn.index, .button, "跳到类型依据", tip, false, true);
    const clicked = btn.clicked();
    btn.end();
    if (!clicked) return false;
    if (w.dialog == .frame) w.dismiss(c);
    State.jumpToken(w, c, p, site.line, site.token);
    return true;
}

pub const State = struct {
    query: ui.TextBuffer = .{},
    inference: propagation.Cache = .{},
    filtered: std.ArrayList(usize) = .empty,
    filtered_page: ?usize = null,
    last_query: std.ArrayList(u8) = .empty,
    last: ?usize = null,
    address: ?u64 = null,
    cursor: usize = 0,
    reveal: bool = false,

    pub fn deinit(s: *State, a: std.mem.Allocator) void {
        s.query.deinit();
        s.inference.deinit(a);
        s.filtered.deinit(a);
        s.last_query.deinit(a);
        s.* = .{};
    }

    pub fn typeHint(s: *State, w: *W, c: *C, p: *const Snapshot, id: usize) propagation.Result {
        return s.inference.get(w.engine.gpa, c.alloc(), p, id);
    }

    fn filter(s: *State, w: *W, c: *C, p: *const Snapshot, q: []const u8) void {
        if (s.filtered_page == p.generation and std.mem.eql(u8, q, s.last_query.items)) return;
        s.filtered_page = p.generation;
        s.last_query.clearRetainingCapacity();
        s.last_query.appendSlice(w.engine.gpa, q) catch @panic("OOM");
        s.filtered.clearRetainingCapacity();
        const contains = std.ascii.findIgnoreCase;
        for (p.index.locals, 0..) |item, i| {
            const name = p.index.tokens[item.token].text;
            if (contains(name, q) == null and contains(item.type_name, q) == null and contains(s.typeHint(w, c, p, i).type_name, q) == null) continue;
            s.filtered.append(w.engine.gpa, i) catch @panic("OOM");
        }
    }

    pub fn toggle(s: *State, w: *W) void {
        const d = &w.layouts.variables;
        w.layouts.aux = .{};
        d.visible = !d.visible;
        if (d.visible) {
            w.layouts.variables_front = true;
            s.address = null;
        }
        w.saved = false;
    }

    pub fn page(_: *State, w: *W) ?*Snapshot {
        return if (eligible(w)) w.cached(.pseudocode) else null;
    }

    pub fn editing(s: *const State, w: *const W, c: *C) bool {
        return w.layouts.variables.visible and c.focus != 0 and c.focus == s.query.last_id;
    }

    pub fn jumpToken(w: *W, c: *C, p: *const Snapshot, line: usize, token: usize) void {
        c.focusId(0);
        if (!w.panels.split(w.current) and w.current.kind != .pseudocode) {
            if (@import("tab_sync.zig").sourcePeer(w)) |index| w.tabs.activate(w, index) else w.switchTo(.pseudocode);
        }
        w.show_list = false;
        // 未映射的声明也要激活被合并的伪代码标签。
        if (w.panels.split(w.current)) w.panels.tree.focus(1);
        pseudo.jumpToken(w, p, line, token);
        c.changed = true;
    }

    fn go(w: *W, c: *C, p: *const Snapshot, item: source.Local, uses: bool) void {
        jumpToken(w, c, p, item.line, item.token);
        if (uses) w.openDialog(.usages);
    }

    fn empty(w: *W, c: *C) void {
        const box = ui.div(c).column().wFull().grow().center().gap(6).px(10);
        defer box.end();
        const retry = w.panels.failed.get(.pseudocode);
        const msg = if (!eligible(w)) "请选择要分析的函数" else if (w.offline) "离线 · 未缓存此函数的伪代码" else if (retry) "无法载入变量" else "正在分析变量…";
        v.text(c, msg, 12, v.muted);
        if (eligible(w) and !w.offline and retry and v.tool(c, "arrow.clockwise", "重新分析变量", !w.busy())) {
            w.panels.failed.set(.pseudocode, false);
            w.load();
        }
    }

    pub fn view(s: *State, w: *W, c: *C, snap: ?*Snapshot) void {
        if (s.address != w.current.address) {
            s.address = w.current.address;
            s.last = null;
            s.query.clear();
            s.cursor = 0;
            s.reveal = true;
        }
        const p = snap orelse return empty(w, c);
        const locals = p.index.locals;
        if (locals.len == 0) {
            const blank = ui.div(c).column().wFull().grow().center();
            defer blank.end();
            v.text(c, if (p.index.tokens.len == 0) "该函数没有变量标记" else "没有参数或局部变量", 12, v.muted);
            return;
        }
        const bar = ui.div(c).row().h(44).wFull().px(9).gap(7).itemsCenter();
        const field = ui.div(c).row().grow().w(0);
        const input = ui.textField(c, &s.query, .{ .placeholder = "筛选变量名或类型", .width = .fill, .size = 12, .select_all_on_focus = true });
        field.end();
        const clear = s.query.text().len != 0 and v.tool(c, "xmark", "清除变量筛选", true);
        if (clear) s.query.clear();
        if (clear or input.changed) {
            s.cursor = 0;
            s.reveal = true;
            s.last = null;
        }
        const q = std.mem.trim(u8, s.query.text(), " \t");
        if (q.len != 0) s.filter(w, c, p, q);
        const filtered = &s.filtered;
        const n = if (q.len == 0) locals.len else filtered.items.len;
        v.mono(c, c.print("{d}/{d}", .{ n, locals.len }), 11, v.muted);
        bar.end();
        v.rule(c);
        if (n == 0) {
            const blank = ui.div(c).column().wFull().grow().center();
            defer blank.end();
            v.text(c, "没有匹配的变量", 12, v.muted);
            return;
        }
        const editing_now = s.editing(w, c);
        const current = selected(w, p);
        if (!editing_now and current != null and s.last != current.?.token) {
            const idx = p.index.localId(p.index.tokens[current.?.token]).?;
            const pos = if (q.len == 0) idx else std.mem.findScalar(usize, filtered.items, idx);
            if (pos) |i| {
                s.cursor = i;
                s.reveal = true;
            }
        }
        s.last = if (current) |item| item.token else null;
        s.cursor = @min(s.cursor, n - 1);
        if (editing_now and w.dialog == null) {
            const up = c.shortcut(.{ .key = ui.Shortcut.up }) or c.input.key == .up;
            const down = c.shortcut(.{ .key = ui.Shortcut.down }) or c.input.key == .down;
            if (up or down) {
                c.input.key = null;
                s.cursor = if (up) s.cursor -| 1 else @min(s.cursor + 1, n - 1);
                s.reveal = true;
            }
        }
        if (input.submitted) return go(w, c, p, locals[if (q.len == 0) s.cursor else filtered.items[s.cursor]], false);
        const area = ui.div(c).column().wFull().grow().clip();
        defer area.end();
        const h = if (area.interaction().rect) |r| r.h else 0;
        const top = @as(f32, @floatFromInt(s.cursor)) * 50;
        ui.keyInt(c, w.current.address);
        var rows = ui.list(c, .{ .count = n, .row_height = 50, .scroll_to = if (s.reveal) @max(0, top - (h - 50) / 2) else null });
        defer rows.end();
        s.reveal = h == 0;
        while (rows.next()) |i| {
            const id = if (q.len == 0) i else filtered.items[i];
            const item = locals[id];
            const token = p.index.tokens[item.token];
            const active = if (editing_now) i == s.cursor else s.last == item.token;
            const candidate = w.source.ambiguous and marks(item, w.selected_address);
            ui.keyInt(c, item.token);
            const row = ui.div(c).row().wFull().h(50).itemsCenter().gap(8).pr(10).bg(if (active) v.selected else v.panel);
            defer row.end();
            ui.div(c).size(3, 50).bg(if (active) v.mint else if (candidate) v.gold else v.panel).end();
            const hint = s.typeHint(w, c, p, id);
            const ty = if (hint.type_name.len != 0) hint.type_name else item.type_name;
            const summary = if (hint.confidence == .inferred and ty.len != 0) c.print("推断 {s}", .{ty}) else ty;
            const decl = ui.div(c).column().w(0).grow().hFull().gap(3).justifyCenter().clip().hover(v.hover).control().tooltip(c.print("{s} {s} · 跳到声明 L{d}", .{ summary, token.text, item.line + 1 }), .{});
            const title = ui.div(c).row().gap(8).itemsCenter().wFull();
            const param = token.is("parameter");
            if (candidate) v.text(c, "候选", 11, v.gold) else v.text(c, if (param) "参数" else "局部", 11, if (param) v.purple else v.blue);
            ui.text(c, token.text, .{ .size = 13, .mono = true, .color = if (active) v.mint else v.ink, .truncate = .ellipsis });
            title.end();
            const detail = ui.div(c).row().wFull().itemsCenter().gap(4).clip();
            const followed = evidence(w, c, p, hint);
            if (!followed) v.text(c, if (hint.site == null) c.print("L{d}  {s}", .{ item.line + 1, summary }) else summary, 11, v.muted);
            detail.end();
            const click = decl.clicked();
            decl.end();
            if (followed) return;
            const refs = ui.div(c).row().px(8).h(26).center().rounded(6).bg(v.elevated).hover(v.hover).control().tooltip(w.keys.tip(c, "变量使用位置", .usages), .{});
            v.text(c, c.print("{d} 处", .{item.uses}), 12, if (item.uses == 0) v.faint else v.mint);
            const uses = refs.clicked();
            refs.end();
            if (click or uses) return go(w, c, p, item, uses);
            const life = ui.div(c).row().px(6).h(26).center().rounded(6).bg(v.elevated).hover(v.hover).control().tooltip(w.keys.tip(c, "变量生命周期", .lifetime), .{});
            v.text(c, "生命周期", 12, v.blue);
            c.addA11y(life.index, .button, "变量生命周期", token.text, false, true);
            const inspect = life.clicked();
            life.end();
            if (inspect) {
                c.focusId(0);
                w.openDialog(.lifetime);
                if (w.dialog == .lifetime and w.lifetime.variable != id) w.lifetime.select(id);
                c.changed = true;
                return;
            }
        }
    }
};
