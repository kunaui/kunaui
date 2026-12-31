const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const diff = @import("instruction_diff.zig");
const W = @import("workspace.zig").Workspace;
const v = @import("style.zig");
const C = ui.Context;
const Allocator = std.mem.Allocator;

const Slot = struct {
    index: ?usize = null,
    owned: ?*kuna.Snapshot = null,

    fn clear(slot: *Slot) void {
        if (slot.owned) |page| page.destroy();
        slot.* = .{};
    }
};

pub const State = struct {
    slots: [2]Slot = @splat(.{}),
    editing: ?usize = null,
    query: std.ArrayList(u8) = .empty,
    hits: std.ArrayList(usize) = .empty,
    cursor: usize = 0,
    reveal: bool = true,
    loader: ?kuna.Engine = null,
    loading: ?usize = null,
    failure: ?[]const u8 = null,
    sources: [2]?*const kuna.Snapshot = @splat(null),
    result: diff.Result = .{},
    changes: std.ArrayList(usize) = .empty,
    only_changes: bool = false,

    pub fn deinit(s: *State, a: Allocator) void {
        s.cancel();
        for (&s.slots) |*slot| slot.clear();
        s.result.deinit(a);
        s.changes.deinit(a);
        s.query.deinit(a);
        s.hits.deinit(a);
        s.* = .{};
    }

    fn cancel(s: *State) void {
        if (s.loader) |*loader| loader.cancel();
        s.loading = null;
        s.failure = null;
    }

    fn begin(s: *State, w: *W, side: usize) void {
        s.cancel();
        s.editing = side;
        s.query.clearRetainingCapacity();
        w.input.clear();
        w.input.focus();
        s.reveal = true;
        s.cursor = s.slots[side].index orelse 0;
        if (s.slots[side].index == null and s.slots[1 - side].index != null) {
            const next = s.slots[1 - side].index.? + 1;
            s.cursor = if (next < w.functions().len) next else 0;
        }
    }

    fn choose(s: *State, w: *W, c: *C, index: usize) void {
        const side = s.editing.?;
        const slot = &s.slots[side];
        if (slot.index != index) {
            slot.clear();
            slot.index = index;
            s.sources = @splat(null);
        }
        c.changed = true;
        if (s.slots[1 - side].index == null) return s.begin(w, 1 - side);
        s.editing = null;
        s.reveal = true;
        c.focusId(0);
    }

    fn filter(s: *State, w: *W, text: []const u8) void {
        if (std.mem.eql(u8, text, s.query.items)) return;
        const a = w.engine.gpa;
        s.query.clearRetainingCapacity();
        s.query.appendSlice(a, text) catch @panic("OOM");
        s.hits.clearRetainingCapacity();
        s.cursor = 0;
        s.reveal = true;
        if (text.len == 0) return;
        const digits = if (std.ascii.startsWithIgnoreCase(text, "0x")) text[2..] else text;
        const address = std.fmt.parseInt(u64, digits, 16) catch null;
        var exact: ?usize = null;
        for (w.functions(), 0..) |f, i| {
            const alias = w.book.at(f.address).alias;
            if (address != f.address and std.ascii.findIgnoreCase(f.name, text) == null and std.ascii.findIgnoreCase(alias, text) == null) {
                if (address == null and digits.len != 0) continue;
                var buf: [18]u8 = undefined;
                const hex = std.fmt.bufPrint(&buf, "0x{x}", .{f.address}) catch unreachable;
                if (std.ascii.findIgnoreCase(hex, text) == null) continue;
            }
            if (address == f.address or (exact == null and (std.ascii.eqlIgnoreCase(f.name, text) or std.ascii.eqlIgnoreCase(alias, text)))) exact = s.hits.items.len;
            s.hits.append(a, i) catch @panic("OOM");
        }
        if (exact) |i| std.mem.swap(usize, &s.hits.items[0], &s.hits.items[i]);
    }

    // 缓存由工作区持有，临时反汇编只在对话框内共享。
    fn page(s: *const State, w: *const W, address: u64) ?*const kuna.Snapshot {
        if (w.pages.get(.{ .kind = .assembly, .address = address })) |p| return p;
        for (s.slots) |slot| {
            if (slot.owned) |p| if (p.request.address == address) return p;
        }
        return null;
    }

    fn load(s: *State, w: *W, c: *C, side: usize) ?*const kuna.Snapshot {
        const f = w.functions()[s.slots[side].index.?];
        const label = if (side == 0) "基准" else "目标";
        if (s.page(w, f.address)) |p| {
            if (p.problem) |reason| {
                message(c, c.print("{s}函数反汇编失败", .{label}), reason);
                if (!w.offline and v.button(c, "", "重试", "", false)) {
                    for (&s.slots) |*slot| {
                        if (slot.owned == p) {
                            slot.owned.?.destroy();
                            slot.owned = null;
                        }
                    }
                    c.changed = true;
                }
                return null;
            }
            return p;
        }
        if (w.offline) {
            message(c, c.print("{s}函数没有缓存的反汇编", .{label}), "离线时请选择已缓存的函数，或重新关联原文件");
            return null;
        }
        if (s.loading == null and s.failure == null) {
            const req = w.inventory.?.request;
            s.loader.?.start(.{ .kind = .assembly, .path = req.path, .stamp = req.stamp, .address = f.address, .size = f.size }, .{}) catch |err| {
                s.failure = @errorName(err);
            };
            if (s.failure == null) s.loading = side;
        }
        if (s.failure) |reason| {
            message(c, "无法开始反汇编", reason);
            if (v.button(c, "", "重试", "", false)) {
                s.failure = null;
                c.changed = true;
            }
        } else {
            message(c, c.print("正在反汇编{s}函数…", .{label}), w.book.name(f));
            c.frameIn(0.05);
        }
        return null;
    }
};

pub fn open(w: *W) void {
    const s = &w.compare;
    s.deinit(w.engine.gpa);
    s.loader = .{ .gpa = w.engine.gpa, .io = w.engine.io };
    if (w.current.symbol) |i| return setBase(w, i);
    s.begin(w, 0);
}

pub fn setBase(w: *W, index: usize) void {
    w.compare.slots[0].index = index;
    w.compare.begin(w, 1);
}

fn message(c: *C, title: []const u8, detail: []const u8) void {
    const box = ui.div(c).column().wFull().h(96).grow().px(10).center().gap(9).clip().rounded(9).bg(v.bg).tooltip(detail, .{});
    defer box.end();
    v.text(c, title, 15, v.ink);
    v.text(c, std.mem.sliceTo(detail, '\n'), 12, v.muted);
}

fn endpoint(w: *W, c: *C, side: usize) void {
    const s = &w.compare;
    const f = if (s.slots[side].index) |i| w.functions()[i] else null;
    const label = if (side == 0) "基准" else "目标";
    const name = if (f) |func| w.book.name(func) else "选择函数";
    const active = s.editing == side;
    const side_color = if (side == 0) v.mint else v.blue;
    ui.key(c, label);
    const box = ui.div(c).column().w(0).grow().h(66).px(9).py(8).gap(6).rounded(9).bg(if (active) side_color.alpha(0.09) else v.bg).border(if (active) side_color else v.border).hover(v.hover).clip().control().tooltip(name, .{});
    defer box.end();
    const top = ui.div(c).row().wFull().itemsCenter().gap(5).clip();
    v.text(c, if (side == 0) "A" else "B", 12, side_color);
    v.text(c, label, 12, side_color);
    if (f) |func| {
        v.text(c, c.print("0x{x}", .{func.address}), 11, v.muted);
        if (c.size.w >= 760) {
            v.space(c);
            if (s.page(w, func.address)) |p| {
                if (p.problem == null) v.text(c, c.print("{d} 条指令", .{p.instructions.len}), 12, v.muted);
            }
        }
    }
    top.end();
    v.text(c, name, 14, if (f == null) v.faint else v.ink);
    if (box.clicked()) {
        s.begin(w, side);
        c.changed = true;
    }
}

fn picker(w: *W, c: *C) void {
    const s = &w.compare;
    const up = c.shortcut(.{ .key = ui.Shortcut.up }) or c.input.key == .up;
    const down = c.shortcut(.{ .key = ui.Shortcut.down }) or c.input.key == .down;
    if (up or down) c.input.key = null;
    const field = ui.textField(c, &w.input, .{ .width = .fill, .placeholder = "搜索函数名、别名或十六进制地址" });
    s.filter(w, std.mem.trim(u8, w.input.text(), " \t\r\n"));
    const all = s.query.items.len == 0;
    const count = if (all) w.functions().len else s.hits.items.len;
    if (count == 0) return message(c, "没有匹配的函数", "试试原始函数名、别名或函数入口地址");
    if (up or down) {
        s.cursor = if (up) s.cursor -| 1 else @min(s.cursor + 1, count - 1);
        s.reveal = true;
        c.changed = true;
    }
    if (field.submitted) return s.choose(w, c, if (all) s.cursor else s.hits.items[s.cursor]);
    ui.key(c, "compare-picker");
    const body = ui.div(c).column().wFull().h(100).grow().clip().rounded(9).bg(v.bg);
    var scroll: ?f32 = null;
    if (s.reveal) {
        if (body.interaction().rect) |rect| {
            const y = @as(f32, @floatFromInt(s.cursor)) * 40;
            scroll = @max(0, y - rect.h * 0.4);
            s.reveal = false;
        } else c.frameIn(0);
    }
    var selected: ?usize = null;
    var rows = ui.list(c, .{ .count = count, .row_height = 40, .scroll_to = scroll });
    while (rows.next()) |i| {
        const index = if (all) i else s.hits.items[i];
        const f = w.functions()[index];
        const alias = w.book.at(f.address).alias;
        const title = if (alias.len == 0) f.name else c.print("{s}   ·   {s}", .{ alias, f.name });
        ui.keyInt(c, index);
        const row = ui.div(c).row().wFull().h(40).px(10).gap(9).itemsCenter().bg(if (s.cursor == i) v.selected else v.bg).hover(v.hover).control().tooltip(title, .{});
        defer row.end();
        const text = ui.div(c).row().w(0).grow().clip();
        v.text(c, title, 13, if (s.cursor == i) v.mint else v.ink);
        text.end();
        if (s.page(w, f.address)) |p| {
            if (p.problem == null) v.text(c, "已载入", 11, v.mint);
        }
        v.mono(c, c.print("0x{x}", .{f.address}), 12, v.muted);
        if (row.clicked()) selected = index;
    }
    rows.end();
    body.end();
    if (selected) |index| return s.choose(w, c, index);
    const footer = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer footer.end();
    v.text(c, if (s.editing == 0) "选择基准函数" else "选择目标函数", 12, v.mint);
    v.text(c, c.print("{d} 个函数", .{count}), 12, v.muted);
    v.space(c);
    if (c.size.w >= 500) v.text(c, "↑ ↓ 选择", 12, v.faint);
    v.keycap(c, "Enter");
    v.text(c, "确认", 12, v.muted);
}

fn tint(kind: diff.Kind) ui.Color {
    return switch (kind) {
        .equal => v.muted,
        .added => v.mint,
        .removed => v.red,
        .changed => v.gold,
    };
}

fn summary(s: *State, c: *C, truncated: bool, a: Allocator) void {
    const r = &s.result;
    const percent = r.tenths();
    const narrow = c.size.w < 760;
    {
        const bar = ui.div(c).row().wFull().itemsCenter().gap(9);
        defer bar.end();
        v.text(c, c.print("相似度 {d}.{d}%", .{ percent / 10, percent % 10 }), 16, v.mint);
        if (truncated) v.text(c, "已截断", 12, v.gold);
        if (r.approximate) v.text(c, "近似对齐", 12, v.gold);
        v.space(c);
        if (!narrow) v.text(c, "助记符和操作数相同即匹配，忽略指令地址与机器码", 12, v.muted);
        if (r.counts.get(.equal) > 0 and r.counts.get(.equal) < r.rows.items.len) {
            if (v.button(c, "", if (s.only_changes) "全部指令" else "仅看差异", "", false)) {
                s.only_changes = !s.only_changes;
                if (s.only_changes and s.changes.items.len == 0) {
                    s.changes.ensureTotalCapacity(a, r.rows.items.len - r.counts.get(.equal)) catch @panic("OOM");
                    for (r.rows.items, 0..) |row, i| {
                        if (row.kind != .equal) s.changes.appendAssumeCapacity(i);
                    }
                }
                s.reveal = true;
                c.changed = true;
            }
        }
    }
    const strip = ui.div(c).row().wFull().itemsCenter().gap(if (narrow) 4 else 12);
    defer strip.end();
    for ([_]diff.Kind{ .equal, .changed, .removed, .added }, [_][]const u8{ "相同", "修改", "删除", "新增" }) |kind, label| {
        const color = tint(kind);
        const chip = ui.div(c).row().h(25).px(if (narrow) 4 else 9).rounded(6).bg(color.alpha(0.1)).center();
        defer chip.end();
        v.text(c, c.print("{s} {d}", .{ label, r.counts.get(kind) }), 12, color);
    }
    if (!narrow) {
        v.space(c);
        v.text(c, "点击指令跳转到反汇编", 12, v.faint);
    }
}

fn cell(c: *C, item: ?kuna.Instruction, side: usize, narrow: bool) bool {
    ui.key(c, if (side == 0) "left" else "right");
    const box = if (narrow) ui.div(c).row().wFull().h(39) else ui.div(c).row().w(0).grow().hFull();
    defer box.end();
    _ = box.px(8).itemsCenter().gap(if (narrow) 6 else 8).clip();
    if (item) |ins| {
        _ = box.hover(v.hover).control().tooltip(c.print("0x{x}   {s} {s}", .{ ins.address, ins.mnemonic, ins.operands }), .{});
    }
    const color = if (side == 0) v.mint else v.blue;
    if (narrow) v.mono(c, if (side == 0) "A" else "B", 11, color);
    const ins = item orelse {
        v.mono(c, "—", 12, v.faint);
        return false;
    };
    const text = if (narrow) ui.div(c).column().w(0).grow().gap(2).clip() else ui.div(c).row().w(0).grow().itemsCenter().gap(8).clip();
    defer text.end();
    const head = ui.div(c).row().itemsCenter().gap(8);
    v.mono(c, c.print("0x{x:0>8}", .{ins.address}), 12, color);
    v.mono(c, ins.mnemonic, 12, @import("assembly.zig").opcode(ins.mnemonic));
    head.end();
    if (ins.operands.len != 0) ui.text(c, ins.operands, .{ .size = 12, .mono = true, .color = v.ink, .truncate = .ellipsis });
    return box.clicked();
}

fn instructions(w: *W, c: *C, left: *const kuna.Snapshot, right: *const kuna.Snapshot) void {
    const s = &w.compare;
    const a = w.engine.gpa;
    if (left.instructions.len == 0 and right.instructions.len == 0) return message(c, "没有可比较的指令", "两个函数的反汇编结果均为空");
    if (s.sources[0] != left or s.sources[1] != right) {
        s.result.deinit(a);
        s.result = diff.compare(a, left.instructions, right.instructions) catch return message(c, "无法比较函数", "内存不足，请选择较小的函数");
        s.sources = .{ left, right };
        s.changes.clearRetainingCapacity();
        s.only_changes = false;
        s.reveal = true;
    }
    summary(s, c, left.truncated or right.truncated, a);
    const narrow = c.size.w < 760;
    const height: f32 = if (narrow) 80 else 30;
    const count = if (s.only_changes) s.changes.items.len else s.result.rows.items.len;
    {
        ui.key(c, "compare-rows");
        const body = ui.div(c).column().wFull().h(100).grow().rounded(9).bg(v.bg).clip();
        defer body.end();
        var rows = ui.list(c, .{ .count = count, .row_height = height, .scroll_to = if (s.reveal) 0 else null });
        defer rows.end();
        s.reveal = false;
        while (rows.next()) |i| {
            const index = if (s.only_changes) s.changes.items[i] else i;
            const row = s.result.rows.items[index];
            const color = tint(row.kind);
            const marker: []const u8 = switch (row.kind) {
                .equal => "=",
                .added => "+",
                .removed => "−",
                .changed => "~",
            };
            ui.keyInt(c, index);
            const line = ui.div(c).row().wFull().h(height).itemsCenter().bg(if (row.kind == .equal) v.bg else color.alpha(0.07));
            defer line.end();
            const rail = ui.div(c).w(22).hFull().center().bg(color.alpha(0.09));
            v.mono(c, marker, 13, color);
            rail.end();
            const pair = if (narrow) ui.div(c).column().w(0).grow().center() else ui.div(c).row().w(0).grow().hFull();
            defer pair.end();
            const l = if (row.kind == .added) null else left.instructions[row.left];
            const r = if (row.kind == .removed) null else right.instructions[row.right];
            if (cell(c, l, 0, narrow)) return jump(w, c, 0, l.?.address);
            if (!narrow) ui.div(c).w(1).hFull().bg(v.border).end();
            if (cell(c, r, 1, narrow)) return jump(w, c, 1, r.?.address);
        }
    }
    const footer = ui.div(c).row().wFull().itemsCenter().gap(6).clip();
    defer footer.end();
    v.text(c, "相似度 = 2 × 相同行数 ÷ 两侧指令总数", 12, v.muted);
    if (!narrow) {
        v.space(c);
        if (left.truncated or right.truncated) v.text(c, "仅比较已载入的指令", 12, v.gold);
    }
    if (narrow and c.size.w > 430) v.text(c, "按助记符与操作数", 11, v.faint);
}

fn jump(w: *W, c: *C, side: usize, address: u64) void {
    const i = w.compare.slots[side].index.?;
    const entry = w.functions()[i].address;
    w.dismiss(c);
    w.navigate(.{ .address = entry, .symbol = i, .kind = .assembly, .focus = address, .byte = address });
}

pub fn view(w: *W, c: *C) void {
    const s = &w.compare;
    {
        const row = ui.div(c).row().wFull().h(66).itemsCenter().gap(if (c.size.w < 500) 5 else 10);
        defer row.end();
        endpoint(w, c, 0);
        if (s.slots[0].index != null and s.slots[1].index != null) {
            if (v.button(c, "", "交换", "", false)) {
                std.mem.swap(Slot, &s.slots[0], &s.slots[1]);
                std.mem.swap(?*const kuna.Snapshot, &s.sources[0], &s.sources[1]);
                s.result.swap();
                if (s.loading) |side| s.loading = 1 - side;
                s.editing = null;
                c.focusId(0);
                c.changed = true;
            }
        }
        endpoint(w, c, 1);
    }
    if (s.editing != null) return picker(w, c);
    if (s.loading) |side| {
        const address = w.functions()[s.slots[side].index.?].address;
        if (w.offline or s.page(w, address) != null) {
            s.cancel();
        } else if (s.loader.?.take()) |page| {
            s.slots[side].owned = page;
            s.loading = null;
        }
    }
    const left = s.load(w, c, 0) orelse return;
    const right = s.load(w, c, 1) orelse return;
    instructions(w, c, left, right);
}
