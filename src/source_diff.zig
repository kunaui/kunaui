const std = @import("std");
const ui = @import("nanoui").ui;
const C = ui.Context;
const W = @import("workspace.zig").Workspace;
const v = @import("style.zig");
const diff = @import("instruction_diff.zig");
const Allocator = std.mem.Allocator;

const max_bytes = 512 * 1024;
const max_lines = 16 * 1024;

fn lineCount(text: []const u8) usize {
    if (text.len == 0) return 0;
    return 1 + std.mem.countScalar(u8, text[0 .. text.len - 1], '\n');
}

fn unchanged(before: []const u8, after: []const u8, count: usize) bool {
    var left = std.mem.splitScalar(u8, before, '\n');
    var right = std.mem.splitScalar(u8, after, '\n');
    for (0..count) |_| {
        const l = std.mem.trimEnd(u8, left.next().?, "\r");
        const r = std.mem.trimEnd(u8, right.next().?, "\r");
        if (!std.mem.eql(u8, l, r)) return false;
    }
    return true;
}

const Snapshot = struct {
    address: u64,
    data: []const u8,
    split: usize,
    counts: [2]usize,

    fn code(self: Snapshot, side: usize) []const u8 {
        return if (side == 0) self.data[0..self.split] else self.data[self.split..];
    }
};

const Alignment = struct {
    address: u64,
    lines: []const []const u8,
    split: usize,
    result: diff.Result,
    changes: []const u32,

    fn init(a: Allocator, snap: Snapshot) !Alignment {
        const lines = try a.alloc([]const u8, snap.counts[0] + snap.counts[1]);
        errdefer a.free(lines);
        const split = snap.counts[0];
        for ([_][][]const u8{ lines[0..split], lines[split..] }, 0..) |side, i| {
            var it = std.mem.splitScalar(u8, snap.code(i), '\n');
            for (side) |*line| line.* = std.mem.trimEnd(u8, it.next().?, "\r");
        }
        var result = try diff.compareLines(a, lines[0..split], lines[split..]);
        errdefer result.deinit(a);
        const changes = try a.alloc(u32, result.rows.items.len - result.counts.get(.equal));
        var n: usize = 0;
        for (result.rows.items, 0..) |row, i| {
            if (row.kind == .equal) continue;
            changes[n] = @intCast(i);
            n += 1;
        }
        return .{ .address = snap.address, .lines = lines, .split = split, .result = result, .changes = changes };
    }

    fn deinit(self: *Alignment, a: Allocator) void {
        self.result.deinit(a);
        a.free(self.changes);
        a.free(self.lines);
    }

    fn text(self: *const Alignment, row: diff.Row, side: usize) ?[]const u8 {
        if (side == 0) return if (row.kind == .added) null else self.lines[row.left];
        return if (row.kind == .removed) null else self.lines[self.split + row.right];
    }

    // 连续修改合并为一段，先列旧行，再列新行。
    fn writeChanges(self: *const Alignment, out: *std.Io.Writer) !void {
        try out.print("--- 0x{x} 修改前\n+++ 0x{x} 修改后\n", .{ self.address, self.address });
        var i: usize = 0;
        while (i < self.changes.len) {
            const start = self.changes[i];
            var end = start;
            while (i < self.changes.len and self.changes[i] == end) : (i += 1) end += 1;
            const rows = self.result.rows.items[start..end];
            const first = rows[0];
            const last = rows[rows.len - 1];
            const old = last.left - first.left + @as(u32, @intFromBool(last.kind != .added));
            const new = last.right - first.right + @as(u32, @intFromBool(last.kind != .removed));
            try out.print("@@ -{d},{d} +{d},{d} @@\n", .{ first.left + @as(u32, @intFromBool(old != 0)), old, first.right + @as(u32, @intFromBool(new != 0)), new });
            for (rows) |row| if (self.text(row, 0)) |line| try out.print("-{s}\n", .{line});
            for (rows) |row| if (self.text(row, 1)) |line| try out.print("+{s}\n", .{line});
        }
    }
};

pub const State = struct {
    history: [8]Snapshot = undefined,
    count: usize = 0,
    address: u64 = 0,
    aligned: ?Alignment = null,
    cursor: usize = 0,
    only_changes: bool = false,
    reveal: bool = true,
    compact: bool = false,

    pub fn deinit(s: *State, a: Allocator) void {
        if (s.aligned) |*r| r.deinit(a);
        for (s.history[0..s.count]) |snap| a.free(snap.data);
        s.* = .{};
    }

    fn index(s: *const State, address: u64) ?usize {
        for (s.history[0..s.count], 0..) |snap, i| if (snap.address == address) return i;
        return null;
    }

    pub fn available(s: *const State, address: u64) bool {
        return s.index(address) != null;
    }

    fn remove(s: *State, a: Allocator, i: usize) void {
        const snap = s.history[i];
        if (s.aligned) |*r| if (r.address == snap.address) {
            r.deinit(a);
            s.aligned = null;
        };
        a.free(snap.data);
        std.mem.copyForwards(Snapshot, s.history[i .. s.count - 1], s.history[i + 1 .. s.count]);
        s.count -= 1;
    }

    // 只留最近八个函数的完整快照，超限时撤掉过期记录。
    pub fn record(s: *State, a: Allocator, address: u64, before: []const u8, after: []const u8) void {
        const previous = s.index(address);
        if (before.len > max_bytes or after.len > max_bytes) {
            if (previous) |i| s.remove(a, i);
            return;
        }
        if (std.mem.eql(u8, before, after)) return;
        const counts = [2]usize{ lineCount(before), lineCount(after) };
        if (counts[0] > max_lines or counts[1] > max_lines) {
            if (previous) |i| s.remove(a, i);
            return;
        }
        if (counts[0] == counts[1] and unchanged(before, after, counts[0])) return;
        const data = std.mem.concat(a, u8, &.{ before, after }) catch {
            if (previous) |i| s.remove(a, i);
            return;
        };
        if (previous) |i| s.remove(a, i);
        if (s.count == s.history.len) s.remove(a, 0);
        s.history[s.count] = .{ .address = address, .data = data, .split = before.len, .counts = counts };
        s.count += 1;
        if (s.address == address) s.open(address);
    }

    pub fn open(s: *State, address: u64) void {
        s.address = address;
        s.only_changes = false;
        s.cursor = 0;
        s.reveal = true;
    }

    // 打开时才对齐，仅缓存当前函数的行索引。
    pub fn comparison(s: *State, a: Allocator) !?*const Alignment {
        const i = s.index(s.address) orelse return null;
        if (s.aligned) |*r| {
            if (r.address == s.address) return r;
            r.deinit(a);
            s.aligned = null;
        }
        s.aligned = try Alignment.init(a, s.history[i]);
        return &s.aligned.?;
    }
};

fn summary(c: *C, r: *const Alignment, compact: bool) void {
    const row = ui.div(c).row().itemsCenter().wFull().gap(if (compact) 6 else 12);
    defer row.end();
    const addr = ui.div(c).row().w(0).grow().clip();
    v.mono(c, c.print("0x{x}", .{r.address}), 13, v.blue);
    addr.end();
    if (r.result.approximate) v.text(c, "近似对齐", 12, v.gold);
    for ([_]diff.Kind{ .changed, .removed, .added }, [_][]const u8{ "修改", "删除", "新增" }, [_][]const u8{ "~", "−", "+" }, [_]ui.Color{ v.gold, v.red, v.mint }) |kind, label, sign, color| {
        const chip = ui.div(c).row().h(24).px(if (compact) 4 else 9).rounded(5).bg(color.alpha(0.1)).center();
        defer chip.end();
        v.text(c, c.print("{s} {d}", .{ if (compact) sign else label, r.result.counts.get(kind) }), 12, color);
    }
}

fn navigation(s: *State, c: *C, r: *const Alignment, compact: bool) void {
    const bar = ui.div(c).row().itemsCenter().wFull().gap(if (compact) 4 else 8);
    defer bar.end();
    const up = v.button(c, "", "上一处", if (compact) "" else "↑", false) or c.shortcut(.{ .key = ui.Shortcut.up }) or c.input.key == .up;
    const down = v.button(c, "", "下一处", if (compact) "" else "↓", false) or c.shortcut(.{ .key = ui.Shortcut.down }) or c.input.key == .down;
    if (up or down) {
        c.input.key = null;
        s.cursor = (s.cursor + (if (up) r.changes.len - 1 else @as(usize, 1))) % r.changes.len;
        s.reveal = true;
        c.changed = true;
    }
    v.mono(c, c.print("{d}/{d}", .{ s.cursor + 1, r.changes.len }), 12, v.muted);
    v.space(c);
    if (r.result.counts.get(.equal) > 0 and v.button(c, "", if (s.only_changes) "全部行" else "仅看差异", "", false)) {
        s.only_changes = !s.only_changes;
        s.reveal = true;
        c.changed = true;
    }
}

fn copyChanges(c: *C, r: *const Alignment, compact: bool) void {
    if (!v.button(c, if (compact) "" else "doc.on.doc", "复制差异", "", false)) return;
    var buf: std.Io.Writer.Allocating = .init(c.alloc());
    r.writeChanges(&buf.writer) catch @panic("OOM");
    c.clipboard.write(c.clipboard.ctx, buf.written());
}

fn copyBar(c: *C, snap: Snapshot, r: *const Alignment, compact: bool) void {
    const bar = ui.div(c).row().itemsCenter().wFull().gap(4);
    defer bar.end();
    for ([_][]const u8{ "修改前", "修改后" }, 0..) |title, side| {
        ui.key(c, title);
        const area = ui.div(c).row().w(0).grow().itemsCenter().gap(9).clip();
        defer area.end();
        if (v.button(c, "doc.on.doc", title, "", false)) c.clipboard.write(c.clipboard.ctx, snap.code(side));
        if (compact) continue;
        v.text(c, c.print("{d} 行", .{snap.counts[side]}), 12, v.muted);
        if (side == 1) {
            v.space(c);
            copyChanges(c, r, false);
        }
    }
    if (compact) copyChanges(c, r, true);
}

// 极长单行仅限制预览，复制仍使用原文。
fn preview(c: *C, text: []const u8) []const u8 {
    if (text.len <= 1024) return text;
    var end: usize = 1024;
    while (end > 0 and text[end] & 0xc0 == 0x80) end -= 1;
    return c.print("{s}…", .{text[0..end]});
}

fn cell(c: *C, r: *const Alignment, row: diff.Row, side: usize, active: bool, compact: bool) void {
    const area = if (compact) ui.div(c).row().wFull().h(25) else ui.div(c).row().w(0).grow().hFull();
    defer area.end();
    const changed = row.kind != .equal;
    const color = if (side == 0) v.red else v.mint;
    _ = area.itemsCenter().gap(6).clip();
    const text = r.text(row, side) orelse return;
    if (changed) _ = area.bg(color.alpha(if (active) 0.18 else 0.07));
    const gutter = ui.div(c).row().itemsCenter().px(5).w(58).hFull().gap(4).bg(v.elevated);
    const sign: []const u8 = if (side == 0) "−" else "+";
    const label: []const u8 = if (side == 0) "前" else "后";
    const number = if (side == 0) row.left else row.right;
    v.mono(c, if (compact) label else if (changed) sign else " ", 11, if (changed) color else v.faint);
    v.mono(c, c.print("{d}", .{number + 1}), 11, if (changed) color else v.faint);
    gutter.end();
    if (text.len == 0) return;
    const visible = preview(c, text);
    _ = area.tooltip(visible, .{});
    ui.text(c, visible, .{ .mono = true, .size = 13, .color = if (changed) v.ink else v.muted, .truncate = .ellipsis });
}

fn listing(s: *State, c: *C, r: *const Alignment, compact: bool) void {
    const body = ui.div(c).column().wFull().h(70).grow().rounded(8).bg(v.bg).clip();
    defer body.end();
    const height: f32 = if (compact) 51 else 26;
    const target = if (s.only_changes) s.cursor else r.changes[s.cursor];
    const rect = body.interaction().rect;
    const y = @as(f32, @floatFromInt(target)) * height - if (rect) |bounds| bounds.h * 0.4 else 0;
    var rows = ui.list(c, .{
        .count = if (s.only_changes) r.changes.len else r.result.rows.items.len,
        .row_height = height,
        .scroll_to = if (s.reveal or s.compact != compact) @max(0, y) else null,
    });
    defer rows.end();
    s.compact = compact;
    s.reveal = rect == null;
    if (s.reveal) c.changed = true;
    while (rows.next()) |i| {
        const index = if (s.only_changes) r.changes[i] else i;
        const row = r.result.rows.items[index];
        const active = index == r.changes[s.cursor];
        ui.keyInt(c, index);
        const line = ui.div(c).row().wFull().h(height).bg(if (active) v.selected else v.bg).clip();
        defer line.end();
        if (row.kind != .equal) {
            _ = line.hover(v.hover).control();
            if (line.clicked()) {
                s.cursor = if (s.only_changes) i else std.mem.findScalar(u32, r.changes, @intCast(index)).?;
                c.changed = true;
            }
        }
        ui.div(c).w(3).hFull().bg(if (active) v.accent else v.bg).end();
        const pair = ui.div(c).w(0).grow().hFull();
        _ = if (compact) pair.column() else pair.row();
        defer pair.end();
        cell(c, r, row, 0, active, compact);
        if (!compact) ui.div(c).w(1).hFull().bg(v.border).end();
        cell(c, r, row, 1, active, compact);
    }
}

pub fn view(w: *W, c: *C) void {
    const s = &w.source_diff;
    const result = s.comparison(w.engine.gpa) catch return v.text(c, "内存不足，无法比较伪代码。", 13, v.red);
    const r = result orelse return v.text(c, "当前函数没有可用的修改记录。", 13, v.muted);
    const compact = c.size.w < 760;
    summary(c, r, compact);
    navigation(s, c, r, compact);
    copyBar(c, s.history[s.index(r.address).?], r, compact);
    listing(s, c, r, compact);
}
