const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const Snapshot = @import("kuna.zig").Snapshot;
const source = @import("source.zig");
const v = @import("style.zig");
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;
const row_height = 32;

const Choice = struct {
    name: []const u8,
    label: []const u8,

    fn matches(item: Choice, query: []const u8) bool {
        var terms = std.mem.tokenizeScalar(u8, query, ' ');
        while (terms.next()) |term| {
            const base = std.mem.trimEnd(u8, term, "*");
            if (term.len != base.len and !std.mem.endsWith(u8, item.name, term[base.len..])) return false;
            if (base.len > 0 and std.ascii.findIgnoreCase(item.name, base) == null and std.ascii.findIgnoreCase(item.label, base) == null) return false;
        }
        return true;
    }
};

const common = blk: {
    const first = [_][]const u8{ "int", "unsigned int", "char *", "void *", "const char *", "char", "int *", "unsigned int *", "char **", "void **" };
    const values = [_][]const u8{ "unsigned char", "size_t", "bool", "short", "unsigned short", "long", "unsigned long", "long long", "unsigned long long", "float", "double", "int8_t", "uint8_t", "int16_t", "uint16_t", "int32_t", "uint32_t", "int64_t", "uint64_t", "intptr_t", "uintptr_t" };
    var result: [first.len + values.len * 2]Choice = undefined;
    for (first, 0..) |name, i| result[i] = .{ .name = name, .label = if (name[name.len - 1] == '*') "指针" else "常用" };
    for (values, first.len..) |name, i| {
        result[i] = .{ .name = name, .label = "常用" };
        result[i + values.len] = .{ .name = name ++ " *", .label = "指针" };
    }
    break :blk result;
};

// 在打开时拆分已提交的声明，保留引擎接受的标签名和 typedef 名。
const LocalTypes = struct {
    items: std.ArrayList(Choice) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,

    fn add(self: *LocalTypes, a: Allocator, name: []const u8, label: []const u8) !void {
        if (!source.identifier(name) or (try self.seen.getOrPut(a, name)).found_existing) return;
        try self.items.append(a, .{ .name = name, .label = label });
        try self.items.append(a, .{ .name = try std.mem.concat(a, u8, &.{ name, " *" }), .label = label });
    }

    fn parse(a: Allocator, text: []const u8, managed: []const u8) ![]const Choice {
        var local: LocalTypes = .{};
        for (try source.declarations(a, text)) |decl| {
            const open = std.mem.findScalar(u8, decl, '{');
            var words = std.mem.tokenizeAny(u8, decl[0 .. open orelse decl.len], " *;:");
            const first = words.next() orelse continue;
            const typedef = eq(u8, first, "typedef");
            const kind = if (typedef) words.next() orelse continue else first;
            const tag: ?[]const u8 = if (eq(u8, kind, "struct")) "结构体" else if (eq(u8, kind, "enum")) "枚举" else if (eq(u8, kind, "union")) "联合体" else null;
            if (tag) |label| {
                if (words.next()) |name| try local.add(a, name, label);
            }
            if (!typedef) continue;
            const tail = if (std.mem.findScalarLast(u8, decl, '}')) |end| decl[end + 1 ..] else decl[8..];
            // 函数指针的参数不是新声明。
            if (std.mem.findScalar(u8, tail, '(')) |left| {
                const declarator = std.mem.trimStart(u8, tail[left + 1 ..], " ");
                if (std.mem.startsWith(u8, declarator, "*")) {
                    var ids = std.mem.tokenizeAny(u8, declarator, " *()");
                    if (ids.next()) |name| try local.add(a, name, "别名");
                }
                continue;
            }
            var aliases = std.mem.tokenizeScalar(u8, tail, ',');
            while (aliases.next()) |alias| {
                const end = std.mem.findScalar(u8, alias, '[') orelse alias.len;
                var ids = std.mem.tokenizeAny(u8, alias[0..end], " *;");
                var name: []const u8 = "";
                while (ids.next()) |id| name = id;
                try local.add(a, name, "别名");
            }
        }
        var lines = std.mem.tokenizeScalar(u8, managed, '\n');
        while (lines.next()) |line| {
            const open = std.mem.findScalar(u8, line, '{').?;
            try local.add(a, std.mem.trim(u8, line[7..open], " \t"), "IL2CPP");
        }
        return local.items.items;
    }
};

pub const State = struct {
    storage: ?std.heap.ArenaAllocator = null,
    local: []const Choice = &.{},
    query: ui.TextBuffer = .{},
    hits: std.ArrayList(usize) = .empty,
    cursor: usize = 0,
    reveal: bool = true,

    pub fn deinit(self: *State, a: Allocator) void {
        if (self.storage) |arena| arena.deinit();
        self.query.deinit();
        self.hits.deinit(a);
        self.* = .{};
    }

    pub fn open(self: *State, w: *W) void {
        const a = w.engine.gpa;
        self.deinit(a);
        const page = w.cached(.pseudocode) orelse return;
        const target = w.source.selected(page) orelse return;
        w.input.set(page.index.typeOf(target));
        w.input.want_selection = .{ 0, w.input.text().len };
        if (w.types.text.len != 0 or w.types.managed.text.len != 0) {
            self.storage = .init(a);
            self.local = LocalTypes.parse(self.storage.?.allocator(), w.types.text, w.types.managed.text) catch |err| switch (err) {
                error.OutOfMemory => @panic("OOM"),
                else => blk: {
                    w.dialog_error = "无法读取本地类型，请检查类型声明。";
                    break :blk &.{};
                },
            };
        }
        self.hits.ensureTotalCapacity(a, self.local.len + common.len) catch @panic("OOM");
        self.filter();
    }

    fn choice(self: *const State, index: usize) Choice {
        return if (index < self.local.len) self.local[index] else common[index - self.local.len];
    }

    fn filter(self: *State) void {
        self.cursor = 0;
        self.reveal = true;
        self.hits.clearRetainingCapacity();
        const q = std.mem.trim(u8, self.query.text(), " \t");
        for (0..self.local.len + common.len) |i| {
            if (q.len == 0 or self.choice(i).matches(q)) self.hits.appendAssumeCapacity(i);
        }
    }

    fn pick(self: *State, w: *W, c: *ui.Context, i: usize) void {
        self.cursor = i;
        w.dialog_error = null;
        w.input.set(self.choice(self.hits.items[i]).name);
        w.input.focus();
        c.changed = true;
    }

    pub fn view(self: *State, w: *W, c: *ui.Context, page: *const Snapshot) bool {
        const target = w.source.selected(page) orelse return false;
        const header = ui.div(c).row().wFull().itemsCenter().gap(8);
        v.text(c, if (target.is("parameter")) "参数" else "局部变量", 13, v.muted);
        const name = ui.div(c).row().w(0).grow().clip();
        v.mono(c, target.text, 14, v.gold);
        name.end();
        v.text(c, "原类型", 12, v.muted);
        const old = ui.div(c).row().w(0).grow().clip();
        v.mono(c, page.index.typeOf(target), 13, v.purple);
        old.end();
        header.end();

        // 筛选框的回车仅填入，声明框的回车才提交给引擎。
        const plain = !c.input.shift and !c.input.ctrl and !c.input.cmd and !c.input.alt;
        const up = c.shortcut(.{ .key = ui.Shortcut.up }) or (plain and c.input.key == .up);
        const down = c.shortcut(.{ .key = ui.Shortcut.down }) or (plain and c.input.key == .down);
        if (up or down) {
            c.input.key = null;
            if (c.focus == self.query.last_id) {
                self.cursor = if (up) self.cursor -| 1 else @min(self.cursor + 1, self.hits.items.len -| 1);
            } else self.query.focus();
            self.reveal = true;
            c.changed = true;
        }
        if (c.shortcut(.{ .key = 'f', .ctrl = true })) {
            self.query.focus();
            self.query.want_selection = .{ 0, self.query.text().len };
        }
        const field = ui.textField(c, &w.input, .{ .label = "新类型", .width = .fill, .placeholder = "输入 C 类型或从下方选择", .mono = true });
        if (field.changed) w.dialog_error = null;
        const bar = ui.div(c).row().wFull().itemsCenter().gap(8);
        const search = ui.div(c).row().w(0).grow();
        const input = ui.textField(c, &self.query, .{ .width = .fill, .size = 13, .placeholder = "筛选类型", .select_all_on_focus = true });
        search.end();
        const clear = self.query.text().len > 0 and v.tool(c, "xmark", "清除类型筛选", true);
        if (clear) {
            self.query.clear();
            self.query.focus();
        }
        if (clear or input.changed) self.filter();
        if (self.query.text().len == 0 and c.size.w >= 460) v.keycap(c, "Ctrl+F");
        v.mono(c, c.print("{d}/{d}", .{ if (self.hits.items.len == 0) 0 else self.cursor + 1, self.hits.items.len }), 12, v.mint);
        bar.end();
        if (input.submitted and self.hits.items.len != 0) self.pick(w, c, self.cursor);
        self.list(w, c, input.focused);
        const draft: source.Edit = .{ .kind = .type, .target = target.text, .value = std.mem.trim(u8, w.input.text(), " \t") };
        const issue: ?[]const u8 = w.dialog_error orelse if (!draft.valid()) "请输入单行 C 类型，最多 1024 字节。" else null;
        const hint: []const u8 = if (input.focused) "↑ ↓ 选择，Enter 填入后可继续编辑。" else "↑ ↓ 选择类型，Enter 重新反编译。";
        ui.text(c, issue orelse hint, .{ .size = 13, .color = if (issue != null) v.red else v.muted, .wrap = true });
        return field.submitted;
    }

    fn list(self: *State, w: *W, c: *ui.Context, focused: bool) void {
        const body = ui.div(c).column().wFull().h(80).grow().bg(v.bg).rounded(7).clip();
        defer body.end();
        if (self.hits.items.len == 0) {
            const empty = ui.div(c).column().sizeFull().center().gap(6);
            defer empty.end();
            v.text(c, "没有匹配的类型", 13, v.muted);
            v.text(c, "仍可在上方直接输入 C 类型。", 12, v.faint);
            return;
        }
        var scroll: ?f32 = null;
        if (self.reveal) {
            if (body.interaction().rect) |rect| {
                const y = @as(f32, @floatFromInt(self.cursor)) * row_height;
                const top = ui.scrollOffset(c, c.peekId(null), .y);
                if (y < top or y + row_height > top + rect.h) scroll = @max(0, y - @max(0, rect.h - row_height) * 0.4);
                self.reveal = false;
            } else c.frameIn(0);
        }
        var rows = ui.list(c, .{ .count = self.hits.items.len, .row_height = row_height, .scroll_to = scroll });
        defer rows.end();
        while (rows.next()) |i| {
            const index = self.hits.items[i];
            const item = self.choice(index);
            const active = if (focused) i == self.cursor else eq(u8, w.input.text(), item.name);
            ui.keyInt(c, index);
            const row = ui.div(c).row().wFull().h(row_height).px(10).itemsCenter().gap(8).bg(if (active) v.selected else v.bg).hover(v.hover).control().tooltip(item.name, .{});
            defer row.end();
            c.addA11y(row.index, .button, item.name, item.label, active, true);
            const cell = ui.div(c).row().w(0).grow().clip();
            ui.text(c, item.name, .{ .size = 14, .mono = true, .color = if (active) v.accent else v.ink, .truncate = .ellipsis });
            cell.end();
            v.text(c, item.label, 12, if (index < self.local.len) v.mint else v.faint);
            if (row.clicked()) self.pick(w, c, i);
        }
    }
};
