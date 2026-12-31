const std = @import("std");
const ui = @import("nanoui").ui;
const C = ui.Context;
const W = @import("workspace.zig").Workspace;
const Snapshot = @import("kuna.zig").Snapshot;
const source = @import("source.zig");
const Slot = source.StackSlot;
const pseudo = @import("pseudocode.zig");
const commands = @import("commands.zig");
const variables = @import("variables.zig");
const v = @import("style.zig");
const eql = std.mem.eql;
const row_height = 54;

const Row = struct {
    id: usize,
    local: ?usize,
    gap: u64 = 0,
    overlap: bool = false,

    fn before(slots: []const Slot, a: Row, b: Row) bool {
        const x = slots[a.id].stack_offset;
        const y = slots[b.id].stack_offset;
        if (x == y) return a.id < b.id;
        return y == null or (x != null and x.? < y.?);
    }

    fn declaration(r: Row, p: *const Snapshot) ?*const source.Local {
        return &p.index.locals[r.local orelse return null];
    }

    // 引擎按名称接收修改。编号必须唯一，名称也不能指向另一条声明。
    fn editProblem(r: Row, p: *const Snapshot, rows: []const Row) ?[]const u8 {
        const slot = &p.stack.?[r.id];
        if (eql(u8, slot.kind, "object")) return "只读 · 栈对象";
        const local = r.declaration(p) orelse return "只读 · 无唯一声明";
        const token = p.index.tokens[local.token];
        if (!source.identifier(token.text)) return "只读 · 名称无效";
        if (token.is("parameter") != (slot.arg_index != null or eql(u8, slot.kind, "arg"))) return "只读 · 声明不匹配";
        if (slot.arg_index != null and slot.arg_index != r.local) return "只读 · 参数序号不匹配";
        for (p.index.locals) |other| {
            if (other.token != local.token and eql(u8, p.index.tokens[other.token].text, token.text)) return "只读 · 存在同名声明";
        }
        for (rows) |other| {
            if (other.id == r.id) continue;
            const peer = &p.stack.?[other.id];
            if (eql(u8, peer.kind, "object")) continue;
            if (other.local == r.local or (slot.arg_index != null and slot.arg_index == peer.arg_index)) return "只读 · 多个栈槽对应同一声明";
            if (eql(u8, peer.name, token.text)) return "只读 · 存在同名栈变量";
        }
        return null;
    }

    fn name(r: Row, p: *const Snapshot) []const u8 {
        if (r.declaration(p)) |local| return p.index.tokens[local.token].text;
        const slot = &p.stack.?[r.id];
        return if (slot.name.len != 0) slot.name else slot.id orelse "未命名";
    }

    fn typeName(r: Row, p: *const Snapshot) []const u8 {
        const slot = &p.stack.?[r.id];
        if (slot.type) |ty| if (ty.len != 0) return ty;
        if (r.declaration(p)) |local| if (local.type_name.len != 0) return local.type_name;
        if (slot.uses) |uses| if (uses.len != 0) {
            const first = uses[0].type;
            for (uses[1..]) |use| if (!eql(u8, use.type, first)) return "多种引用类型";
            if (first.len != 0) return first;
        };
        return "类型未知";
    }

    fn role(r: Row, p: *const Snapshot) []const u8 {
        const slot = &p.stack.?[r.id];
        if (eql(u8, slot.kind, "object")) return "栈对象";
        if (slot.arg_index != null or eql(u8, slot.kind, "arg")) return "参数";
        return "栈变量";
    }

    fn addresses(r: Row, p: *const Snapshot) []const u64 {
        if (p.stack.?[r.id].addresses) |items| return items;
        return if (r.declaration(p)) |local| local.addresses else &.{};
    }

    fn count(r: Row, p: *const Snapshot) usize {
        if (p.stack.?[r.id].uses) |uses| return uses.len;
        return r.addresses(p).len;
    }

    fn address(r: Row, p: *const Snapshot, i: usize) u64 {
        if (p.stack.?[r.id].uses) |uses| return uses[i].address;
        return r.addresses(p)[i];
    }

    fn matches(r: Row, p: *const Snapshot, q: []const u8, number: ?i64, addr: ?u64) bool {
        const slot = &p.stack.?[r.id];
        if (number != null and number == slot.stack_offset) return true;
        const contains = std.ascii.findIgnoreCase;
        if (contains(r.name(p), q) != null or contains(slot.name, q) != null or contains(r.typeName(p), q) != null or
            contains(r.role(p), q) != null or contains(slot.id orelse "", q) != null) return true;
        if (r.overlap and contains("重叠", q) != null) return true;
        if (r.gap != 0 and contains("间隔", q) != null) return true;
        if (slot.uses) |uses| for (uses) |use| {
            if (contains(use.type, q) != null) return true;
        };
        if (addr) |target| for (0..r.count(p)) |i| {
            if (r.address(p, i) == target) return true;
        };
        return false;
    }
};

// 在完整列表上计算已知区间。未知边界不推断空隙。
fn intervals(rows: []Row, slots: []const Slot) void {
    if (rows.len == 0) return;
    var gaps = slots[rows[rows.len - 1].id].stack_offset != null;
    var owner: ?usize = null;
    var end: i128 = 0;
    for (rows, 0..) |*row, i| {
        const slot = slots[row.id];
        const start: i128 = slot.stack_offset orelse break;
        if (gaps and owner != null and start > end) row.gap = @intCast(start - end);
        const size = slot.size orelse 0;
        if (size == 0) {
            gaps = false;
            continue;
        }
        if (owner) |prev| if (start < end) {
            row.overlap = true;
            rows[prev].overlap = true;
        };
        if (owner == null or start + size > end) {
            owner = i;
            end = start + size;
        }
    }
}

pub const State = struct {
    page: ?*const Snapshot = null,
    rows: std.ArrayList(Row) = .empty,
    hits: std.ArrayList(usize) = .empty,
    query: ui.TextBuffer = .{},
    list_id: u64 = 0,
    cursor: usize = 0,
    site: usize = 0,
    reveal: bool = true,
    edit_problem: ?[]const u8 = null,

    pub fn deinit(s: *State, a: std.mem.Allocator) void {
        s.rows.deinit(a);
        s.hits.deinit(a);
        s.query.deinit();
        s.* = .{};
    }

    fn collect(s: *State, w: *W, p: *const Snapshot) void {
        s.page = p;
        const slots = p.stack.?;
        s.rows.clearRetainingCapacity();
        s.rows.ensureTotalCapacity(w.engine.gpa, slots.len) catch @panic("OOM");
        for (slots, 0..) |*slot, i| s.rows.appendAssumeCapacity(.{ .id = i, .local = slot.localId(&p.index) });
        std.mem.sortUnstable(Row, s.rows.items, slots, Row.before);
        intervals(s.rows.items, slots);
        s.filter(w, p);
        const token = w.source.selected(p);
        const selected = if (token) |t| p.index.localId(t) else null;
        var first: ?usize = null;
        for (s.hits.items, 0..) |index, i| {
            const local = s.rows.items[index].local orelse continue;
            if (first == null) first = i;
            if (selected == null or selected == local) return s.select(p, i, w.selected_address);
        }
        if (first) |i| s.select(p, i, w.selected_address);
    }

    pub fn filter(s: *State, w: *W, p: *const Snapshot) void {
        const q = std.mem.trim(u8, s.query.text(), " \t");
        const offset = std.fmt.parseInt(i64, q, 0) catch null;
        const digits = if (std.ascii.startsWithIgnoreCase(q, "0x")) q[2..] else q;
        const addr = std.fmt.parseInt(u64, digits, 16) catch null;
        s.hits.clearRetainingCapacity();
        var scratch = std.heap.ArenaAllocator.init(w.engine.gpa);
        defer scratch.deinit();
        for (s.rows.items, 0..) |row, i| {
            if (q.len != 0 and !row.matches(p, q, offset, addr)) {
                const id = row.local orelse continue;
                const hint = w.variables.inference.get(w.engine.gpa, scratch.allocator(), p, id);
                if (std.ascii.findIgnoreCase(hint.type_name, q) == null) continue;
            }
            s.hits.append(w.engine.gpa, i) catch @panic("OOM");
        }
        s.select(p, 0, addr);
    }

    fn select(s: *State, p: *const Snapshot, i: usize, address: ?u64) void {
        s.cursor = i;
        s.site = 0;
        s.reveal = true;
        if (s.hits.items.len == 0) return;
        const row = s.current();
        s.edit_problem = row.editProblem(p, s.rows.items);
        if (address == null) return;
        for (0..row.count(p)) |j| if (row.address(p, j) == address) {
            s.site = j;
            break;
        };
    }

    fn current(s: *const State) Row {
        return s.rows.items[s.hits.items[s.cursor]];
    }
};

pub fn open(w: *W) void {
    w.frame.page = null;
    if (w.cached(.pseudocode) == null and !w.offline) w.switchTo(.pseudocode);
}

fn jump(w: *W, c: *C, p: *const Snapshot, local: *const source.Local, usages: bool) void {
    w.dismiss(c);
    if (w.current.kind != .pseudocode) w.switchTo(.pseudocode);
    w.show_list = false;
    if (w.panels.split(w.current)) w.panels.tree.focus(1);
    pseudo.jumpToken(w, p, local.line, local.token);
    if (usages) w.openDialog(.usages);
}

fn visit(w: *W, c: *C, p: *const Snapshot, addr: u64) void {
    if (w.offline and w.cached(.assembly) == null) {
        const line = p.sourceLine(addr) orelse return;
        w.dismiss(c);
        if (w.current.kind != .pseudocode) w.switchTo(.pseudocode);
        w.panels.pick(w, .pseudocode, addr);
        w.panels.last_code = addr;
        w.panels.code_line = line;
        w.source = .{ .reveal = line };
        return;
    }
    w.dismiss(c);
    w.openAt(addr, .assembly);
}

fn openVariables(w: *W, c: *C, p: *const Snapshot, local: *const source.Local) void {
    w.dismiss(c);
    if (w.current.kind != .pseudocode) w.switchTo(.pseudocode);
    w.show_list = false;
    w.layouts.variables.visible = true;
    w.layouts.variables_front = true;
    w.variables.last = local.token;
    pseudo.jumpToken(w, p, local.line, local.token);
    c.changed = true;
}

fn offsetText(c: *C, slot: *const Slot) []const u8 {
    const offset = slot.stack_offset orelse return "偏移未知";
    const sign: []const u8 = if (offset < 0) "-" else if (offset > 0) "+" else "";
    return c.print("{s}0x{x}", .{ sign, @abs(offset) });
}

fn chip(c: *C, text: []const u8, tip: []const u8, color: ui.Color) bool {
    ui.key(c, text);
    const btn = ui.div(c).row().h(28).px(8).center().rounded(6).bg(v.elevated).hover(v.hover).control().tooltip(tip, .{});
    defer btn.end();
    v.text(c, text, 12, color);
    return btn.clicked();
}

fn writeCell(out: *std.Io.Writer, value: []const u8) !void {
    for (value) |ch| try out.writeByte(switch (ch) {
        '\t', '\r', '\n' => ' ',
        else => ch,
    });
    try out.writeByte('\t');
}

fn writeSummary(out: *std.Io.Writer, p: *const Snapshot, item: Row) !void {
    const slot = &p.stack.?[item.id];
    try writeCell(out, item.name(p));
    try writeCell(out, item.typeName(p));
    if (slot.stack_offset) |offset| {
        const sign: []const u8 = if (offset < 0) "-" else if (offset > 0) "+" else "";
        try out.print("{s}0x{x}\t", .{ sign, @abs(offset) });
    } else try out.writeAll("偏移未知\t");
    if ((slot.size orelse 0) > 0) try out.print("{d} B\t", .{slot.size.?}) else try out.writeAll("大小未知\t");
    try out.print("引用 {d} 处", .{item.count(p)});
}

fn copy(s: *const State, p: *const Snapshot, c: *C, all: bool) void {
    const hits = if (all) s.hits.items else s.hits.items[s.cursor..][0..1];
    if (hits.len == 0) return;
    var out: std.Io.Writer.Allocating = .init(c.alloc());
    for (hits, 0..) |index, i| {
        if (i != 0) out.writer.writeByte('\n') catch @panic("OOM");
        writeSummary(&out.writer, p, s.rows.items[index]) catch @panic("OOM");
    }
    c.clipboard.write(c.clipboard.ctx, out.written());
}

fn result(w: *W, c: *C, p: *const Snapshot, i: usize, small: bool) void {
    const s = &w.frame;
    const item = s.rows.items[s.hits.items[i]];
    const slot = &p.stack.?[item.id];
    const active = s.cursor == i;
    const name = item.name(p);
    const ty = item.typeName(p);
    const offset = offsetText(c, slot);
    const size = if ((slot.size orelse 0) > 0) c.print("{d} B", .{slot.size.?}) else "大小未知";
    const alias = if (slot.name.len != 0 and !eql(u8, name, slot.name)) slot.name else "";
    const label = c.print("{s} {s}  {s}  {s}  {s}  {s}", .{ ty, name, alias, offset, size, slot.id orelse "" });
    const status = if (item.overlap) "重叠" else if (item.gap != 0) c.print("间隔 {d} B", .{item.gap}) else "";
    ui.keyInt(c, item.id);
    const bar = ui.div(c).row().wFull().h(row_height).itemsCenter().gap(6).pr(9).bg(if (active) v.selected else v.bg);
    defer bar.end();
    const body = ui.div(c).row().w(0).grow().hFull().gap(8).itemsCenter().clip().hover(v.hover).control().tooltip(label, .{});
    ui.div(c).size(3, row_height).bg(if (active) v.mint else v.border).end();
    const left = ui.div(c).column().w(if (small) 65 else 98).clip().gap(3);
    const offset_clicked = if (slot.stack_offset != null) chip(c, offset, "按此栈偏移筛选", v.blue) else false;
    v.text(c, size, 11, v.muted);
    left.end();
    if (offset_clicked) {
        s.query.set(offset);
        s.filter(w, p);
        s.reveal = true;
        c.changed = true;
    }
    const title = ui.div(c).column().w(0).grow().clip().gap(3);
    const line = ui.div(c).row().wFull().itemsCenter().gap(8).clip();
    ui.text(c, name, .{ .mono = true, .size = 14, .color = if (active) v.mint else v.ink, .truncate = .ellipsis });
    if (!small and alias.len > 0) v.mono(c, alias, 11, v.faint);
    line.end();
    const detail = ui.div(c).row().wFull().itemsCenter().gap(5).clip();
    const hint = if (item.local) |id| w.variables.typeHint(w, c, p, id) else null;
    const followed = if (hint) |h| variables.evidence(w, c, p, h) else false;
    const inferred = if (hint) |h| h.confidence == .inferred and h.type_name.len != 0 else false;
    ui.text(c, if (inferred) c.print("推断 {s}", .{hint.?.type_name}) else ty, .{ .mono = true, .size = 12, .color = if (inferred) v.gold else v.purple, .truncate = .ellipsis });
    detail.end();
    title.end();
    if (followed) {
        body.end();
        return;
    }
    if (!small) {
        const kind = ui.div(c).column().w(94).gap(3).clip();
        v.text(c, item.role(p), 12, v.muted);
        if (status.len != 0) v.text(c, status, 11, v.gold);
        kind.end();
    }
    const clicked = body.clicked();
    body.end();
    if (offset_clicked) return;
    if (clicked) {
        s.select(p, i, null);
        s.reveal = false;
        c.focusId(s.list_id);
        c.changed = true;
    }
    if (item.declaration(p)) |local| {
        if (chip(c, c.print("L{d}", .{local.line + 1}), "跳到声明", v.blue)) return jump(w, c, p, local, false);
        if (chip(c, c.print("{d} 处", .{local.uses}), "查看使用位置", v.mint)) return jump(w, c, p, local, true);
        if (chip(c, "变量", "打开变量面板", v.purple)) return openVariables(w, c, p, local);
    } else if (!small) {
        v.text(c, if (slot.uses) |uses| c.print("{d} 处引用", .{uses.len}) else "无声明标记", 12, v.faint);
    }
}

fn editControls(w: *W, c: *C, p: *const Snapshot, item: Row, small: bool) void {
    const s = &w.frame;
    const problem: ?[]const u8 = if (w.offline) "离线只读 · 请关联原文件" else if (w.busy() or w.database != null) "处理中 · 暂时只读" else s.edit_problem;
    if (problem) |message| return v.text(c, message, 12, v.muted);
    const keys = !c.input.repeat and (c.focus == 0 or c.focus == s.list_id);
    const rename = v.button(c, "", "重命名", if (small) "" else w.keys.hint(.rename), false) or (keys and commands.pressed(c, w.keys.get(.rename)));
    const retype = v.button(c, "", "修改类型", if (small) "" else w.keys.hint(.retype), false) or (keys and commands.pressed(c, w.keys.get(.retype)));
    if (!rename and !retype) return;
    jump(w, c, p, item.declaration(p).?, false);
    pseudo.begin(w, rename);
}

fn details(w: *W, c: *C, p: *const Snapshot, small: bool) void {
    const s = &w.frame;
    const item = s.current();
    const slot = &p.stack.?[item.id];
    const n = item.count(p);
    const header = ui.div(c).row().wFull().h(32).itemsCenter().gap(8);
    const info = ui.div(c).row().w(0).grow().itemsCenter().gap(8).clip();
    v.text(c, item.role(p), 12, v.muted);
    v.mono(c, item.name(p), 13, v.ink);
    if (small and item.overlap) v.text(c, "重叠", 11, v.gold);
    if (item.gap != 0) v.text(c, c.print("前方间隔 {d} B", .{item.gap}), 11, v.gold);
    if (slot.defined) |defined| v.text(c, if (defined) "已定义" else "未定义", 11, v.muted);
    if (slot.uses) |uses| if (n != 0) {
        const use = uses[s.site];
        v.text(c, c.print("输入 {d} · {s}", .{ use.slot, use.type }), 12, v.purple);
    };
    info.end();
    editControls(w, c, p, item, small);
    header.end();
    if (w.dialog != .frame) return;
    const footer = ui.div(c).row().wFull().h(32).gap(6).itemsCenter();
    defer footer.end();
    if (n != 0) {
        const addr = item.address(p, s.site);
        const missing = w.offline and w.cached(.assembly) == null;
        const label = c.print("0x{x}", .{addr});
        if (missing and p.sourceLine(addr) == null) {
            v.mono(c, label, 12, v.faint);
            v.text(c, "未缓存指令", 11, v.faint);
        } else if (chip(c, label, if (missing) "跳到伪代码" else "跳到反汇编", v.mint)) return visit(w, c, p, addr);
        if (n > 1) {
            if (v.tool(c, "chevron.left", "上一个关联地址", s.site > 0)) {
                s.site -= 1;
                c.changed = true;
            }
            v.mono(c, c.print("{d}/{d}", .{ s.site + 1, n }), 11, v.muted);
            if (v.tool(c, "chevron.right", "下一个关联地址", s.site + 1 < n)) {
                s.site += 1;
                c.changed = true;
            }
        }
    } else v.text(c, "无关联地址", 12, v.faint);
    if (v.button(c, "doc.on.doc", "复制摘要", "", false)) copy(s, p, c, false);
    if (!small) {
        v.space(c);
        v.text(c, "↑ ↓ 选择    Enter 跳转", 12, v.muted);
    }
}

fn empty(c: *C, text: []const u8) void {
    const box = ui.div(c).column().wFull().grow().center().gap(8).rounded(8).bg(v.bg);
    defer box.end();
    ui.icon(c, "magnifyingglass", .{ .size = 22, .color = v.mint });
    v.text(c, text, 13, v.muted);
}

pub fn view(w: *W, c: *C) void {
    const s = &w.frame;
    const p = w.cached(.pseudocode) orelse {
        if (w.offline) return empty(c, "离线 · 未缓存此函数的伪代码");
        if (w.panels.failed.get(.pseudocode) or (!w.busy() and w.error_message.text().len != 0)) {
            empty(c, "无法载入函数栈帧");
            if (v.button(c, "arrow.clockwise", "重新分析", "", false)) w.switchTo(.pseudocode);
            return;
        }
        return empty(c, "正在分析函数栈帧…");
    };
    const slots = p.stack orelse return empty(c, "该伪代码快照没有栈帧信息");
    if (slots.len == 0) return empty(c, "未发现栈变量或栈对象");
    const opening = s.page != p;
    if (opening) s.collect(w, p);
    const small = c.size.w < 570;
    const up = c.shortcut(.{ .key = ui.Shortcut.up }) or c.input.key == .up;
    const down = c.shortcut(.{ .key = ui.Shortcut.down }) or c.input.key == .down;
    if (up or down) {
        c.input.key = null;
        s.select(p, if (up) s.cursor -| 1 else @min(s.cursor + 1, s.hits.items.len -| 1), null);
        c.changed = true;
    }
    const search = ui.div(c).row().wFull().itemsCenter().gap(6);
    const field = ui.div(c).row().w(0).grow();
    const input = ui.textField(c, &s.query, .{ .width = .fill, .placeholder = "筛选名称、类型、栈偏移或地址" });
    field.end();
    if (input.changed) s.filter(w, p);
    if (s.query.text().len > 0 and chip(c, "清除", "清除栈帧筛选", v.mint)) {
        s.query.clear();
        s.filter(w, p);
        s.query.focus();
        c.changed = true;
    }
    search.end();
    const hits = s.hits.items;
    const top = ui.div(c).row().wFull().itemsCenter().gap(8);
    const fn_name = ui.div(c).row().grow().w(0).clip();
    if (w.symbol()) |f| v.mono(c, w.book.name(f), 13, v.blue);
    fn_name.end();
    if (!small) v.text(c, if (w.offline and w.cached(.assembly) == null) "离线 · 地址跳到伪代码" else "按栈偏移升序 · 仅显示已恢复的条目", 12, v.muted);
    v.text(c, c.print("{d}/{d} 项", .{ hits.len, slots.len }), 12, v.mint);
    const copy_visible = if (small)
        v.tool(c, "doc.on.doc", "复制筛选结果", hits.len != 0)
    else
        v.button(c, "doc.on.doc", "复制筛选结果", "TSV", false);
    if (copy_visible) copy(s, p, c, true);
    top.end();
    if (hits.len == 0) return empty(c, "没有匹配的栈帧条目");
    if (input.submitted or c.shortcut(.{ .key = ui.Shortcut.enter }) or c.input.key == .enter) {
        c.input.key = null;
        const row = s.current();
        if (row.declaration(p)) |local| return jump(w, c, p, local, false);
        if (row.count(p) != 0) return visit(w, c, p, row.address(p, s.site));
    }
    const area = ui.div(c).column().wFull().h(90).grow().bg(v.bg).rounded(8).clip();
    {
        defer area.end();
        s.list_id = c.interact(area.index, .{ .focusable = true }).id;
        if (opening or up or down) c.focusId(s.list_id);
        if (c.focus == 0 or c.focus == s.list_id) {
            if (commands.pressed(c, w.keys.get(.copy))) copy(s, p, c, false);
            if (!(c.input.ctrl or c.input.alt or c.input.shift)) {
                const page_up = c.shortcut(.{ .key = ui.Shortcut.page_up }) or c.input.key == .page_up;
                const page_down = c.shortcut(.{ .key = ui.Shortcut.page_down }) or c.input.key == .page_down;
                const home = c.shortcut(.{ .key = ui.Shortcut.home }) or c.input.key == .home;
                const end = c.shortcut(.{ .key = ui.Shortcut.end }) or c.input.key == .end;
                if (page_up or page_down) {
                    s.select(p, if (page_down) @min(s.cursor +| 8, s.hits.items.len -| 1) else s.cursor -| 8, null);
                } else if (home or end) {
                    s.select(p, if (home) 0 else s.hits.items.len -| 1, null);
                }
                if (page_up or page_down or home or end) {
                    c.input.key = null;
                    c.focusId(s.list_id);
                    c.changed = true;
                }
            }
        }
        const h = if (area.interaction().rect) |r| r.h else 0;
        const y = @as(f32, @floatFromInt(s.cursor)) * row_height;
        const target = @max(0, y - (h - row_height) * 0.5);
        var list = ui.list(c, .{ .count = hits.len, .row_height = row_height, .scroll_to = if (s.reveal) target else null });
        defer list.end();
        s.reveal = h == 0;
        while (list.next()) |i| {
            result(w, c, p, i, small);
            if (w.dialog != .frame or hits.len != s.hits.items.len) return;
        }
    }
    details(w, c, p, small);
}
