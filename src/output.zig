const std = @import("std");
const ui = @import("nanoui").ui;
const v = @import("style.zig");
const W = @import("workspace.zig").Workspace;
const kuna = @import("kuna.zig");
const C = ui.Context;
const Allocator = std.mem.Allocator;
const limit = 256;

pub const Dock = struct {
    visible: bool = false,
    top: bool = false,
    height: f32 = 178,

    pub fn valid(d: Dock) bool {
        return d.height >= 100 and d.height <= 600;
    }
};

pub const Target = struct { kind: kuna.Kind, address: u64 };
pub const SavedRow = struct { text: []const u8, failed: bool, number: usize, target: ?Target = null };
const Row = struct { text: []const u8, failed: bool, number: usize, target: ?Target = null };
const Drag = struct { y: f32, height: f32 };

pub const Log = struct {
    rows: std.ArrayList(Row) = .empty,
    exporter: @import("export_output.zig").State = .{},
    list_id: u64 = 0,
    next: usize = 0,
    total: usize = 0,
    failures: usize = 0,
    errors_only: bool = false,
    query: ui.TextBuffer = .{},
    resize: ?Drag = null,
    moving: ?f32 = null,
    reveal: bool = false,
    follow_latest: bool = true,
    selected: ?usize = null,
    reveal_selected: bool = false,

    pub fn snapshot(self: *const Log, a: Allocator) ![]SavedRow {
        const saved = try a.alloc(SavedRow, self.rows.items.len);
        const oldest = if (self.rows.items.len == limit) self.next else 0;
        for (saved, 0..) |*item, i| {
            const row = self.rows.items[(oldest + i) % self.rows.items.len];
            item.* = .{ .text = try a.dupe(u8, row.text), .failed = row.failed, .number = row.number, .target = row.target };
        }
        return saved;
    }

    pub fn restore(self: *Log, a: Allocator, saved: []const SavedRow) !void {
        if (saved.len > limit) return error.InvalidOutputHistory;
        for (self.rows.items) |row| a.free(row.text);
        self.rows.clearRetainingCapacity();
        self.next = 0;
        self.total = 0;
        self.failures = 0;
        for (saved) |item| {
            if (item.text.len > 16 * 1024) return error.InvalidOutputHistory;
            if (item.target) |target| if (target.kind.global()) return error.InvalidOutputHistory;
            const text = try a.dupe(u8, item.text);
            normalize(text);
            errdefer a.free(text);
            try self.rows.append(a, .{ .text = text, .failed = item.failed, .number = item.number, .target = item.target });
            self.total = @max(self.total, item.number);
            self.failures += @intFromBool(item.failed);
        }
        self.next = self.rows.items.len % limit;
        self.selected = null;
        self.reveal = true;
    }

    pub fn clearAll(self: *Log, a: Allocator) void {
        for (self.rows.items) |row| a.free(row.text);
        self.rows.clearRetainingCapacity();
        self.next = 0;
        self.total = 0;
        self.failures = 0;
        self.selected = null;
        self.reveal = true;
    }

    pub fn clearVisible(self: *Log, a: Allocator) void {
        const count = self.rows.items.len;
        if (count == 0) return;
        var kept: std.ArrayList(Row) = .empty;
        const oldest = if (count == limit) self.next else 0;
        for (0..count) |offset| {
            const row = self.rows.items[(oldest + offset) % count];
            if (self.matches(row)) {
                a.free(row.text);
            } else {
                kept.append(a, row) catch @panic("OOM");
            }
        }
        self.rows.deinit(a);
        self.rows = kept;
        self.next = if (self.rows.items.len == limit) 0 else self.rows.items.len;
        self.failures = 0;
        for (self.rows.items) |row| self.failures += @intFromBool(row.failed);
        self.selected = null;
        self.reveal = true;
    }

    pub fn deinit(self: *Log, a: Allocator) void {
        self.exporter.deinit(a);
        for (self.rows.items) |row| a.free(row.text);
        self.rows.deinit(a);
        self.query.deinit();
        self.* = .{};
    }

    // 窗口只保留当前文件最近的事件，不借用任务快照。
    pub fn add(self: *Log, w: *W, failed: bool, comptime fmt: []const u8, args: anytype) void {
        self.addLocated(w, failed, null, fmt, args);
    }

    fn normalize(text: []u8) void {
        for (text) |*ch| if (ch.* == '\n' or ch.* == '\r' or ch.* == '\t') {
            ch.* = ' ';
        };
    }

    fn addLocated(self: *Log, w: *W, failed: bool, target: ?Target, comptime fmt: []const u8, args: anytype) void {
        const a = w.engine.gpa;
        const text = std.fmt.allocPrint(a, fmt, args) catch @panic("OOM");
        normalize(text);
        self.total += 1;
        const row: Row = .{ .text = text, .failed = failed, .number = self.total, .target = target };
        if (self.rows.items.len < limit) {
            self.rows.append(a, row) catch @panic("OOM");
        } else {
            const old = self.rows.items[self.next];
            self.failures -= @intFromBool(old.failed);
            a.free(old.text);
            self.rows.items[self.next] = row;
        }
        self.next = (self.next + 1) % limit;
        self.failures += @intFromBool(failed);
        if (self.matches(row)) {
            self.reveal = self.follow_latest;
            if (self.selected) |index| self.selected = if (self.follow_latest) 0 else @min(index + 1, limit - 1);
        }
    }

    pub fn record(self: *Log, w: *W, p: *const kuna.Snapshot) void {
        const kind = p.request.kind;
        const name: []const u8 = switch (kind) {
            .functions => "函数索引",
            .assembly => "反汇编",
            .graph => "控制流图",
            .pseudocode => "伪代码",
            .strings => "字符串",
            .references => "交叉引用",
            .object => "文件结构",
            .calls => "调用关系",
            .hex => "十六进制",
        };
        var buf: [24]u8 = undefined;
        const target = if (kind.global()) std.fs.path.basename(p.request.path) else std.fmt.bufPrint(&buf, "0x{x}", .{p.request.address}) catch unreachable;
        const location = if (kind.global()) null else Target{ .kind = kind, .address = p.request.address };
        if (p.problem) |problem| return self.addLocated(w, true, location, "{s}  ·  {s}  ·  {s}", .{ name, target, problem });
        const unit: []const u8 = switch (kind) {
            .graph => "基本块",
            .hex => "字节",
            .calls => "调用点",
            .pseudocode, .assembly => "行",
            else => "项",
        };
        self.addLocated(w, false, location, "{s}  ·  {s}  ·  {d} {s}{s}", .{ name, target, p.count(), unit, if (p.truncated) "（不完整）" else "" });
    }

    pub fn toggle(self: *Log, w: *W) void {
        const d = &w.layouts.output;
        d.visible = !d.visible;
        self.resize = null;
        self.moving = null;
        self.reveal = true;
        w.saved = false;
    }

    fn divider(self: *Log, w: *W, c: *C, height: f32, max: f32) void {
        const d = &w.layouts.output;
        const grip = ui.div(c).wFull().h(6).center().bg(v.panel).hover(v.selected).control().tooltip("拖动调整高度 · 双击复位", .{});
        defer grip.end();
        const hit = grip.interaction();
        const active = hit.hovered or self.resize != null;
        ui.div(c).wFull().h(if (active) 3 else 1).bg(if (active) v.mint else v.border).end();
        if (hit.pressed and c.input.pressed) self.resize = .{ .y = c.input.mouse.y, .height = height };
        if (self.resize) |start| {
            const delta = c.input.mouse.y - start.y;
            if (hit.clicked and c.input.click_count == 2) {
                d.height = 178;
            } else if (@abs(delta) > 0.5) {
                d.height = std.math.clamp(start.height + (if (d.top) delta else -delta), 100, max);
            }
            if (height != d.height) {
                w.saved = false;
                c.changed = true;
            }
            if (!c.input.down) self.resize = null;
        }
    }

    fn heading(self: *Log, w: *W, c: *C) void {
        const d = &w.layouts.output;
        const bar = ui.div(c).row().wFull().px(10).h(36).itemsCenter().gap(6).bg(v.elevated);
        defer bar.end();
        const handle = ui.div(c).row().grow().hFull().itemsCenter().gap(8).control().tooltip("拖动到窗口上方或下方停靠", .{});
        ui.icon(c, "terminal", .{ .size = 15, .color = v.mint });
        v.text(c, "输出", 13, v.ink);
        v.mono(c, c.print("{d}", .{self.visibleCount()}), 12, v.muted);
        if (c.size.w >= 620) {
            const field = ui.div(c).row().w(if (c.size.w < 730) 124 else 170).h(28);
            const changed = ui.textField(c, &self.query, .{ .placeholder = "筛选输出", .mono = true });
            field.end();
            if (changed.changed or changed.submitted) {
                self.selected = null;
                self.reveal = true;
                c.changed = true;
            }
        }
        if (c.size.w >= 730) v.text(c, if (self.moving != null) "松开以停靠" else if (self.follow_latest) "跟随最新" else "浏览历史", 12, if (self.follow_latest) v.mint else v.faint);
        if (handle.interaction().pressed and c.input.pressed) self.moving = c.input.mouse.y;
        handle.end();
        if (self.moving) |start| {
            const y = c.input.mouse.y;
            if (@abs(y - start) > 5) {
                const top = y < c.size.h * 0.5;
                const guide = ui.div(c).fixed().offset(0, if (top) 92 else c.size.h - 40).wFull().h(4).layer(8).bg(v.mint);
                guide.end();
                if (!c.input.down and top != d.top) {
                    d.top = top;
                    w.saved = false;
                    c.changed = true;
                }
            }
            if (!c.input.down) self.moving = null;
        }
        const errors = ui.div(c).row().h(25).px(8).rounded(6).itemsCenter().bg(if (self.errors_only) v.red.alpha(0.15) else v.panel).hover(v.hover).control().tooltip("仅显示错误", .{});
        v.text(c, c.print("错误 {d}", .{self.failures}), 12, if (self.errors_only or self.failures != 0) v.red else v.muted);
        if (errors.clicked()) {
            self.errors_only = !self.errors_only;
            self.selected = null;
            self.reveal = true;
        }
        errors.end();
        if (v.tool(c, "chevron.down", if (self.follow_latest) "暂停跟随最新" else "跟随最新日志", true)) {
            self.follow_latest = !self.follow_latest;
            if (self.follow_latest) {
                self.selected = 0;
                self.reveal = true;
                self.reveal_selected = false;
            }
            c.changed = true;
        }
        const available = self.hasVisible();
        if (c.size.w >= 370 and v.tool(c, "doc.on.doc", "复制可见日志", available)) self.copy(c);
        if (v.tool(c, "square.and.arrow.up", w.keys.tip(c, "导出可见日志", .export_output), available and w.database == null and w.loading != .functions)) w.openDialog(.export_output);
        if (c.size.w >= 620 and v.tool(c, "xmark", "清空筛选结果", available)) {
            self.clearVisible(w.engine.gpa);
            w.saved = false;
        }
        if (v.tool(c, "trash", "清空全部输出", self.rows.items.len != 0)) {
            self.clearAll(w.engine.gpa);
            w.saved = false;
        }
        if (c.size.w >= 355 and v.tool(c, if (d.top) "chevron.down" else "chevron.up", if (d.top) "停靠到底部" else "停靠到顶部", true)) {
            d.top = !d.top;
            w.saved = false;
        }
        if (v.tool(c, "xmark", w.keys.tip(c, "关闭输出窗口", .output), true)) self.toggle(w);
    }

    fn at(self: *const Log, i: usize) Row {
        return self.rows.items[(self.next + limit - 1 - i) % limit];
    }

    pub fn matchesText(text: []const u8, query: []const u8) bool {
        const q = std.mem.trim(u8, query, " \t");
        return q.len == 0 or std.ascii.findIgnoreCase(text, q) != null;
    }

    fn matches(self: *const Log, row: Row) bool {
        return (!self.errors_only or row.failed) and matchesText(row.text, self.query.text());
    }

    fn hasVisible(self: *const Log) bool {
        return self.visibleAt(0) != null;
    }

    pub fn canExport(self: *const Log, w: *const W) bool {
        return w.inventory != null and w.database == null and w.loading != .functions and w.layouts.output.visible and self.hasVisible();
    }

    fn visibleCount(self: *const Log) usize {
        var count: usize = 0;
        for (0..self.rows.items.len) |i| {
            const row = self.at(i);
            if (!self.matches(row)) continue;
            count += 1;
        }
        return count;
    }

    fn visibleAt(self: *const Log, index: usize) ?Row {
        var found: usize = 0;
        for (0..self.rows.items.len) |i| {
            const row = self.at(i);
            if (!self.matches(row)) continue;
            if (found == index) return row;
            found += 1;
        }
        return null;
    }

    pub fn nextIndex(current: ?usize, count: usize, forward: bool) ?usize {
        if (count == 0) return null;
        const index = current orelse return if (forward) 0 else count - 1;
        return if (forward) @min(index + 1, count - 1) else index -| 1;
    }

    pub fn edgeIndex(count: usize, first: bool) ?usize {
        if (count == 0) return null;
        return if (first) 0 else count - 1;
    }

    pub fn pageIndex(current: ?usize, count: usize, page: usize, forward: bool) ?usize {
        if (count == 0) return null;
        const step = @max(page, 1);
        const index = current orelse return if (forward) 0 else count - 1;
        return if (forward) @min(index +| step, count - 1) else index -| step;
    }

    fn copySelected(self: *const Log, c: *C) bool {
        const index = self.selected orelse return false;
        const row = self.visibleAt(index) orelse return false;
        c.clipboard.write(c.clipboard.ctx, row.text);
        return true;
    }

    pub fn keyboard(self: *Log, w: *W, c: *C) bool {
        if (c.focus == 0 or c.focus != self.list_id or !w.layouts.output.visible) return false;
        const commands = @import("commands.zig");
        if (commands.pressed(c, w.keys.get(.back))) {
            c.focusId(0);
            return true;
        }
        if (commands.pressed(c, w.keys.get(.copy))) return self.copySelected(c);
        if (commands.pressed(c, w.keys.get(.follow))) {
            const row = self.visibleAt(self.selected orelse 0) orelse return true;
            if (row.target) |target| {
                c.focusId(0);
                w.openAt(target.address, target.kind);
            }
            return true;
        }
        if (c.input.ctrl or c.input.alt or c.input.shift) return false;
        const count = self.visibleCount();
        if (count == 0) return false;
        const page_up = c.shortcut(.{ .key = ui.Shortcut.page_up }) or c.input.key == .page_up;
        const page_down = c.shortcut(.{ .key = ui.Shortcut.page_down }) or c.input.key == .page_down;
        const home = c.shortcut(.{ .key = ui.Shortcut.home }) or c.input.key == .home;
        const end = c.shortcut(.{ .key = ui.Shortcut.end }) or c.input.key == .end;
        const up = c.shortcut(.{ .key = ui.Shortcut.up }) or c.input.key == .up;
        const down = c.shortcut(.{ .key = ui.Shortcut.down }) or c.input.key == .down;
        if (page_up or page_down) {
            self.selected = pageIndex(self.selected, count, 8, page_down);
        } else if (home or end) {
            self.selected = edgeIndex(count, home);
        } else if (up or down) {
            self.selected = nextIndex(self.selected, count, down);
        } else return false;
        self.follow_latest = false;
        self.reveal_selected = true;
        c.input.key = null;
        c.changed = true;
        return true;
    }

    pub fn exportText(self: *const Log, a: Allocator) ![]u8 {
        var buf: std.Io.Writer.Allocating = .init(a);
        errdefer buf.deinit();
        for (0..self.rows.items.len) |i| {
            const row = self.at(i);
            if (!self.matches(row)) continue;
            try buf.writer.print("{d}\t{s}\t{s}\n", .{ row.number, if (row.failed) "错误" else "完成", row.text });
        }
        return buf.toOwnedSlice();
    }

    fn copy(self: *const Log, c: *C) void {
        const text = self.exportText(c.alloc()) catch @panic("OOM");
        c.clipboard.write(c.clipboard.ctx, text);
    }

    pub fn view(self: *Log, w: *W, c: *C) void {
        if (c.input.pointer_cancelled or !c.input.window_active or w.dialog != null or w.menu != null) {
            self.resize = null;
            self.moving = null;
        }
        const d = w.layouts.output;
        const max = std.math.clamp(c.size.h * 0.46, 100, 600);
        const height = @min(max, d.height);
        const pane = ui.div(c).column().wFull().h(height).bg(v.bg).clip();
        defer pane.end();
        if (!d.top) self.divider(w, c, height, max);
        self.heading(w, c);
        const body = ui.div(c).column().wFull().grow().clip();
        const count = self.visibleCount();
        if (count == 0) {
            const empty = ui.div(c).grow().wFull().center();
            v.text(c, if (self.errors_only and self.query.text().len == 0) "没有错误" else if (self.query.text().len != 0) "没有匹配的输出" else "暂无输出", 13, v.muted);
            empty.end();
        } else {
            if (self.selected == null or self.selected.? >= count) self.selected = 0;
            self.list_id = c.interact(body.index, .{ .focusable = true }).id;
            var list = ui.list(c, .{
                .count = count,
                .row_height = 26,
                .scroll_to = if (self.reveal) 0 else if (self.reveal_selected) @as(f32, @floatFromInt(self.selected.? * 26)) else null,
            });
            self.reveal = false;
            self.reveal_selected = false;
            defer list.end();
            while (list.next()) |i| {
                const row = self.visibleAt(i) orelse break;
                ui.keyInt(c, row.number);
                const focused = self.selected == i and c.focus == self.list_id;
                const line = ui.div(c).row().h(26).wFull().px(13).gap(10).itemsCenter().bg(if (focused) v.selected else v.bg).hover(v.hover).control().tooltip(if (row.target != null) "双击跳转到分析位置 · 单击复制日志" else row.text, .{});
                defer line.end();
                v.mono(c, c.print("{d:0>3}", .{row.number}), 11, if (focused) v.mint else v.faint);
                v.text(c, if (row.failed) "错误" else "完成", 12, if (row.failed) v.red else v.mint);
                v.text(c, row.text, 13, if (row.failed) v.red else v.muted);
                const hit = line.interaction();
                if (hit.double_clicked) {
                    self.follow_latest = false;
                    self.selected = i;
                    c.focusId(0);
                    if (row.target) |target| w.openAt(target.address, target.kind);
                } else if (hit.clicked) {
                    self.follow_latest = false;
                    self.selected = i;
                    c.focusId(self.list_id);
                    c.clipboard.write(c.clipboard.ctx, row.text);
                }
            }
        }
        body.end();
        if (d.top) self.divider(w, c, height, max);
    }
};
