const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const v = @import("style.zig");
const Allocator = std.mem.Allocator;
const Batch = @import("multi_select.zig").Batch;

pub const Status = enum(u8) {
    unreviewed,
    in_progress,
    reviewed,
    revisit,

    pub fn label(self: Status) []const u8 {
        return switch (self) {
            .unreviewed => "未审阅",
            .in_progress => "进行中",
            .reviewed => "已审阅",
            .revisit => "待复查",
        };
    }

    fn color(self: Status) ui.Color {
        return switch (self) {
            .unreviewed => v.faint,
            .in_progress => v.blue,
            .reviewed => v.mint,
            .revisit => v.gold,
        };
    }
};

const statuses = std.enums.values(Status);
const Counts = [statuses.len]usize;

// 按原函数索引存放 ASCII 数字，避免 JSON 对控制字符逐个转义。
pub const Saved = struct { marks: []const u8 = "", filter: ?u8 = null };

pub const State = struct {
    marks: []u8 = &.{},
    reserve: @import("function_append.zig").Reserve = .{},
    filter: ?Status = null,
    target: ?usize = null,
    batch: bool = false,
    pending: ?Status = null,
    totals: Counts = @splat(0),
    scope: Batch = .matches,
    matched: ?Counts = null,

    pub fn deinit(self: *State, a: Allocator) void {
        self.reserve.clear(a, &self.marks);
    }

    pub fn save(self: *const State, a: Allocator) !Saved {
        return .{
            .marks = try a.dupe(u8, self.marks),
            .filter = if (self.filter) |status| @backingInt(status) else null,
        };
    }

    pub fn restore(self: *State, a: Allocator, data: Saved, n: usize) !void {
        if (data.marks.len != 0 and data.marks.len != n) return error.InvalidDatabase;
        if (data.filter) |id| if (id >= statuses.len) return error.InvalidDatabase;
        for (data.marks) |ch| if (ch < '0' or ch >= '0' + statuses.len) return error.InvalidDatabase;
        self.marks = try a.dupe(u8, data.marks);
        self.filter = if (data.filter) |id| @fromBackingInt(@intCast(id)) else null;
    }

    pub fn at(self: *const State, idx: usize) Status {
        return if (self.marks.len == 0) .unreviewed else @fromBackingInt(@intCast(self.marks[idx] - '0'));
    }

    pub fn includes(self: *const State, idx: usize) bool {
        return self.filter == null or self.filter.? == self.at(idx);
    }

    fn changes(self: *State, w: *const W) usize {
        const status = self.pending orelse return 0;
        if (!self.batch) return @intFromBool(self.at(self.target.?) != status);
        const rows = self.scope.rows(w);
        if (self.matched == null) {
            var counts: Counts = @splat(0);
            if (self.marks.len == 0) {
                counts[0] = rows.len;
            } else if (rows.len == self.marks.len) {
                counts = self.totals;
            } else {
                for (rows) |i| counts[@backingInt(self.at(i))] += 1;
            }
            self.matched = counts;
        }
        return rows.len - self.matched.?[@backingInt(status)];
    }
};

pub fn open(w: *W) void {
    const s = &w.review;
    s.target = w.current.symbol;
    s.batch = s.target == null;
    s.pending = null;
    s.totals = @splat(0);
    s.scope = .matches;
    s.matched = null;
    if (s.marks.len == 0) {
        s.totals[0] = w.functions().len;
    } else {
        for (s.marks) |mark| s.totals[mark - '0'] += 1;
    }
}

fn refresh(w: *W) void {
    w.filter();
    if (w.current.symbol) |idx| w.highlight = std.mem.findScalar(usize, w.matches.items, idx) orelse 0;
}

fn filterBy(w: *W, c: *ui.Context, status: ?Status) void {
    if (w.review.filter != status) {
        w.review.filter = status;
        w.saved = false;
        refresh(w);
    }
    w.show_notes = false;
    w.show_list = c.size.w < 740;
    w.dismiss(c);
}

fn apply(w: *W, c: *ui.Context, count: usize) void {
    const s = &w.review;
    const status = s.pending.?;
    const a = w.engine.gpa;
    if (s.marks.len == 0) {
        s.marks = a.alloc(u8, w.functions().len) catch @panic("OOM");
        @memset(s.marks, '0');
    }
    const value = '0' + @backingInt(status);
    // 先写完原匹配集合，再按新进度重建列表。
    if (s.batch) {
        for (s.scope.rows(w)) |i| s.marks[i] = value;
    } else s.marks[s.target.?] = value;
    if (status == .unreviewed and s.totals[0] + count == s.marks.len) {
        s.reserve.clear(a, &s.marks);
    }
    if (s.filter != null) refresh(w);
    w.book.dirty = true;
    w.saved = false;
    w.recovery.changed();
    w.dismiss(c);
}

pub fn indicator(c: *ui.Context, status: Status) void {
    const color = status.color();
    const tag = ui.div(c).row().itemsCenter().gap(5);
    defer tag.end();
    const dot = ui.div(c).size(6, 6).roundedFull();
    if (status == .unreviewed) dot.border(color).end() else dot.bg(color).end();
    v.text(c, status.label(), 11, color);
}

pub fn current(w: *W, c: *ui.Context, idx: usize) void {
    const status = w.review.at(idx);
    const tag = ui.div(c).row().itemsCenter().px(6).h(28).rounded(4).hover(v.hover).control().tooltip(w.keys.tip(c, "函数分析进度", .review), .{});
    defer tag.end();
    indicator(c, status);
    if (tag.clicked()) w.openDialog(.review);
}

// 与排序共用一行，保留原来的列表高度。
pub fn control(w: *W, c: *ui.Context) void {
    const filter = w.review.filter;
    const color = if (filter) |status| status.color() else v.muted;
    const button = ui.div(c).row().w(54).h(28).center().gap(3).rounded(4).bg(if (filter != null) v.selected else v.panel).hover(v.hover).control().tooltip(w.keys.tip(c, "筛选或修改函数进度", .review), .{});
    defer button.end();
    v.text(c, if (filter) |status| status.label() else "进度", 12, color);
    ui.icon(c, "chevron.down", .{ .size = 10, .color = color });
    if (button.clicked()) w.openDialog(.review);
}

fn summary(w: *W, c: *ui.Context) void {
    const s = &w.review;
    const total = w.functions().len;
    const done = s.totals[@backingInt(Status.reviewed)];
    {
        const line = ui.div(c).row().wFull().itemsCenter().gap(9);
        defer line.end();
        v.text(c, "已审阅", 13, v.ink);
        v.mono(c, c.print("{d} / {d}", .{ done, total }), 14, v.mint);
        v.space(c);
        v.mono(c, c.print("{d}%", .{done * 100 / total}), 17, v.mint);
    }
    const cv = ui.canvas(c, .{ .width = .fill, .height = .{ .px = 7 } });
    var x: f32 = 0;
    for ([_]Status{ .reviewed, .in_progress, .revisit, .unreviewed }) |status| {
        const n = s.totals[@backingInt(status)];
        if (n == 0) continue;
        const width = cv.size.w * @as(f32, @floatFromInt(n)) / @as(f32, @floatFromInt(total));
        cv.rect(.{ .x = x, .y = 0, .w = width, .h = 7 }, if (status == .unreviewed) v.border else status.color(), @min(3, width / 2));
        x += width;
    }
    {
        const line = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer line.end();
        v.text(c, "筛选函数列表", 13, v.muted);
        v.space(c);
        const reset = ui.div(c).row().px(8).h(25).itemsCenter().rounded(5).bg(if (s.filter == null) v.selected else v.elevated).hover(v.hover).control();
        defer reset.end();
        v.text(c, "全部进度", 12, if (s.filter == null) v.mint else v.ink);
        if (reset.clicked()) return filterBy(w, c, null);
    }
    const cards = ui.div(c).row().wFull().gap(if (c.size.w < 500) 5 else 9);
    defer cards.end();
    for (statuses, 0..) |status, i| {
        const color = status.color();
        const active = s.filter == status;
        ui.keyInt(c, i);
        const card = ui.div(c).column().w(0).grow().h(62).center().gap(4).rounded(8).bg(if (active) color.alpha(0.12) else v.elevated).border(if (active) color else v.border).hover(v.hover).control();
        defer card.end();
        v.mono(c, c.print("{d}", .{s.totals[i]}), 17, color);
        v.text(c, c.print("仅看{s}", .{status.label()}), if (c.size.w < 440) 11 else 12, color);
        if (card.clicked()) return filterBy(w, c, status);
    }
}

fn scope(w: *W, c: *ui.Context) void {
    const s = &w.review;
    const n = w.matches.items.len;
    {
        const tabs = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer tabs.end();
        for ([_]bool{ false, true }) |batch| {
            if (!batch and s.target == null) continue;
            const selected = s.batch == batch;
            const label = if (batch) c.print("筛选结果 ({d})", .{n}) else "单个函数";
            ui.key(c, label);
            const tab = ui.div(c).row().h(32).px(12).itemsCenter().rounded(6).bg(if (selected) v.selected else v.elevated).hover(v.hover).control();
            defer tab.end();
            v.text(c, label, 13, if (selected) v.mint else v.ink);
            if (tab.clicked() and !selected) {
                s.batch = batch;
                s.pending = null;
                c.changed = true;
            }
        }
    }
    const info = ui.div(c).row().wFull().h(26).itemsCenter().gap(9).clip();
    defer info.end();
    if (s.batch) {
        if (n == 0) return v.text(c, "当前筛选没有匹配的函数", 13, v.gold);
        v.text(c, c.print("将修改列表中的 {d} 个函数，含折叠分组。", .{n}), 13, v.muted);
    } else {
        const idx = s.target.?;
        const f = w.functions()[idx];
        const name = w.book.name(f);
        v.mono(c, c.print("0x{x}", .{f.address}), 12, v.muted);
        const title = ui.div(c).row().w(0).grow().clip().tooltip(name, .{});
        ui.text(c, name, .{ .size = 14, .mono = true, .color = v.ink, .truncate = .ellipsis });
        title.end();
        indicator(c, s.at(idx));
    }
}

fn choices(w: *W, c: *ui.Context) void {
    const s = &w.review;
    const left = c.input.key == .left or c.input.key == .up;
    const right = c.input.key == .right or c.input.key == .down;
    if (left or right) {
        const start = s.pending orelse if (s.batch) Status.unreviewed else s.at(s.target.?);
        const step: usize = if (left) statuses.len - 1 else 1;
        s.pending = statuses[(@backingInt(start) + step) % statuses.len];
        c.input.key = null;
        c.changed = true;
    }
    for (0..2) |row| {
        const line = ui.div(c).row().wFull().gap(10);
        defer line.end();
        for (statuses[row * 2 ..][0..2]) |status| {
            const color = status.color();
            const selected = s.pending == status;
            ui.keyInt(c, @backingInt(status));
            const item = ui.div(c).row().w(0).grow().h(43).px(12).itemsCenter().gap(8).rounded(7).bg(if (selected) color.alpha(0.12) else v.elevated).border(if (selected) color else v.border).hover(v.hover).control();
            defer item.end();
            ui.div(c).size(8, 8).roundedFull().bg(color).end();
            v.text(c, c.print("设为{s}", .{status.label()}), 13, if (selected) color else v.ink);
            v.space(c);
            if (selected) ui.icon(c, "checkmark", .{ .size = 14, .color = color });
            if (item.clicked()) {
                s.pending = status;
                c.changed = true;
            }
        }
    }
}

pub fn view(w: *W, c: *ui.Context) void {
    const s = &w.review;
    const n = s.scope.rows(w).len;
    {
        const content = ui.div(c).column().wFull().gap(11);
        const body = if (c.size.h < 424) content else content.grow().scrollY();
        defer body.end();
        if (s.scope == .selected) {
            Batch.heading(c, n);
        } else {
            summary(w, c);
            if (w.dialog == null) return;
            v.rule(c);
            scope(w, c);
        }
        if (!s.batch or n != 0) choices(w, c);
    }
    const footer = ui.div(c).row().wFull().h(38).itemsCenter().gap(8);
    defer footer.end();
    const count = s.changes(w);
    if (count == 0) {
        v.text(c, if (s.pending == null) "请选择新的进度" else "进度没有变化", 12, v.muted);
        v.space(c);
        if (v.button(c, "", "关闭", "Esc", false)) w.dismiss(c);
    } else {
        v.text(c, c.print("将更新 {d} 个函数", .{count}), 12, v.muted);
        v.space(c);
        if (v.button(c, "", "应用进度", "Enter", true) or c.input.key == .enter or c.shortcut(.{ .key = ui.Shortcut.enter })) apply(w, c, count);
    }
}
