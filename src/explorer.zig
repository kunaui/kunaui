const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const kuna = @import("kuna.zig");
const v = @import("style.zig");
const C = ui.Context;

pub const Group = enum {
    imports,
    exports,
    sections,
    symbols,
    globals,

    pub fn rows(group: Group, object: kuna.Object) []const kuna.Item {
        return switch (group) {
            .globals => object.symbols,
            inline else => |g| @field(object, @tagName(g)),
        };
    }
};
const groups = [_]Group{ .imports, .exports, .sections, .symbols, .globals };
const labels = [_][]const u8{ "导入", "导出", "节区", "符号", "全局变量" };

pub const Saved = struct {
    group: Group = .imports,
    query: []const u8 = "",
    cursor: usize = 0,
};

pub const State = struct {
    group: Group = .imports,
    query: ui.TextBuffer = .{},
    matches: std.ArrayList(usize) = .empty,
    globals: std.ArrayList(usize) = .empty,
    by_address: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    cursor: usize = 0,
    reveal: bool = false,

    pub fn deinit(self: *State, a: std.mem.Allocator) void {
        self.query.deinit();
        self.matches.deinit(a);
        self.globals.deinit(a);
        self.by_address.deinit(a);
    }

    pub fn save(self: *const State, a: std.mem.Allocator) !Saved {
        return .{ .group = self.group, .query = try a.dupe(u8, self.query.text()), .cursor = self.cursor };
    }

    pub fn restore(self: *State, w: *W, saved: Saved) void {
        if (w.cached(.object)) |page| @import("globals.zig").index(w, page.object.?);
        self.group = saved.group;
        self.query.set(saved.query);
        self.filter(w);
        self.cursor = @min(saved.cursor, self.matches.items.len -| 1);
    }

    pub fn choose(self: *State, w: *W, group: Group) void {
        if (self.group != group) {
            self.group = group;
            self.query.clear();
            self.filter(w);
        }
        w.switchTo(.object);
    }

    pub fn filter(self: *State, w: *W) void {
        self.matches.clearRetainingCapacity();
        self.cursor = 0;
        self.reveal = true;
        const page = w.cached(.object) orelse return;
        const q = std.mem.trim(u8, self.query.text(), " \t");
        const digits = if (std.ascii.startsWithIgnoreCase(q, "0x")) q[2..] else q;
        const addr = std.fmt.parseInt(u64, digits, 16) catch null;
        const items = self.group.rows(page.object.?);
        const data = self.group == .globals;
        for (0..if (data) self.globals.items.len else items.len) |j| {
            const i = if (data) self.globals.items[j] else j;
            const item = items[i];
            if (q.len > 0 and (addr == null or item.address != addr) and std.ascii.findIgnoreCase(item.name, q) == null and std.ascii.findIgnoreCase(item.detail, q) == null) {
                if (!data) continue;
                const n = w.book.at(item.address.?);
                if (std.ascii.findIgnoreCase(n.alias, q) == null and std.ascii.findIgnoreCase(n.comment, q) == null and std.ascii.findIgnoreCase(@import("global_types.zig").get(w, item.address.?), q) == null) continue;
            }
            self.matches.append(w.engine.gpa, i) catch @panic("OOM");
        }
    }

    pub fn label(self: *const State, w: *const W, item: kuna.Item) []const u8 {
        if (self.group != .globals) return item.name;
        const alias = w.book.at(item.address.?).alias;
        return if (alias.len == 0) item.name else alias;
    }

    pub fn selected(self: *const State, w: *const W) ?kuna.Item {
        if (self.matches.items.len == 0) return null;
        return self.group.rows(w.cached(.object).?.object.?)[self.matches.items[self.cursor]];
    }

    pub fn move(self: *State, down: bool) void {
        if (self.matches.items.len == 0) return;
        self.cursor = if (down) @min(self.cursor + 1, self.matches.items.len - 1) else self.cursor -| 1;
        self.reveal = true;
    }

    pub fn visit(self: *const State, w: *W, kind: ?kuna.Kind) void {
        const row = self.selected(w) orelse return;
        const address = row.address orelse return;
        w.openAt(address, kind orelse if (row.code) .assembly else .hex);
    }

    pub fn copy(self: *const State, w: *const W, c: *C) void {
        const item = self.selected(w) orelse return;
        c.clipboard.write(c.clipboard.ctx, c.print("{s}\t{s}\t{d}\t{s}", .{ addressLabel(c, item), self.label(w, item), item.size, item.detail }));
    }
};

fn addressLabel(c: *C, item: kuna.Item) []const u8 {
    return if (item.address) |addr| c.print("0x{x}", .{addr}) else "—";
}

pub fn view(w: *W, c: *C, object: kuna.Object) void {
    const s = &w.explorer;
    const outer = ui.div(c).column().grow().wFull().clip();
    defer outer.end();
    const width = if (outer.interaction().rect) |r| r.w else c.size.w;
    const compact = width < 610;
    const pad: f32 = if (compact) 10 else 16;
    {
        const bar = ui.div(c).row().wFull().h(56).px(pad).gap(10).itemsCenter();
        defer bar.end();
        const format = if (std.mem.eql(u8, object.format, "Elf")) "ELF" else if (std.mem.eql(u8, object.format, "Pe")) "PE" else if (std.mem.eql(u8, object.format, "MachO")) "Mach-O" else object.format;
        v.mono(c, format, 13, v.mint);
        if (width >= 440) v.mono(c, object.arch, 13, v.muted);
        const field = ui.div(c).row().grow();
        const event = ui.textField(c, &s.query, .{ .width = .fill, .placeholder = "筛选名称、地址或描述", .select_all_on_focus = true, .size = 13 });
        field.end();
        if (event.changed) s.filter(w);
        if (event.submitted) {
            c.focusId(0);
            s.visit(w, null);
            if (w.current.kind != .object) return;
        }
        if (s.query.text().len > 0) {
            if (v.tool(c, "xmark", "清除筛选", true)) {
                s.query.clear();
                s.filter(w);
                s.query.focus();
            }
        } else if (!compact) v.keycap(c, w.keys.hint(.filter));
    }
    {
        const strip = ui.div(c).row().wFull().h(52).px(pad).gap(6).pb(10);
        defer strip.end();
        const colors = [_]ui.Color{ v.blue, v.mint, v.gold, v.purple, v.mint };
        for (groups, labels, colors) |group, label, color| {
            const active = group == s.group;
            ui.key(c, label);
            const tab = ui.div(c).row().w(@max(0, (width - pad * 2 - 24) / groups.len)).hFull().gap(if (compact) 4 else 10).center().rounded(7).bg(if (active) color.alpha(0.13) else v.panel).border(if (active) color.alpha(0.48) else v.border).hover(v.hover).control();
            defer tab.end();
            v.text(c, if (group == .globals and width < 450) "变量" else label, 13, if (active) color else v.muted);
            const count = if (group == .globals) s.globals.items.len else group.rows(object).len;
            if (width >= 690 or (width >= 555 and count < 1000)) v.mono(c, c.print("{d}", .{count}), 12, color);
            if (tab.clicked()) {
                c.focusId(0);
                s.choose(w, group);
            }
        }
    }
    const items = s.group.rows(object);
    const selected = s.selected(w) orelse {
        const empty = ui.div(c).column().wFull().grow().center();
        defer empty.end();
        v.text(c, if (s.group == .globals and s.globals.items.len == 0) "未找到带符号的数据变量" else if (items.len == 0) "文件中没有此类条目" else "没有匹配项", 14, v.muted);
        return;
    };
    const addr_width: f32 = if (compact) 110 else 160;
    {
        const header = ui.div(c).row().wFull().h(30).px(pad).gap(9).itemsCenter().bg(v.panel);
        defer header.end();
        cell(c, "地址", addr_width, v.faint, false);
        const name = ui.div(c).row().grow();
        v.text(c, c.print("名称  ·  {d}", .{s.matches.items.len}), 12, v.faint);
        name.end();
        if (!compact) {
            cell(c, "大小 (B)", 84, v.faint, false);
            cell(c, if (s.group == .globals) "类型 / 描述" else "描述", width * 0.27, v.faint, false);
        }
    }
    const body = ui.div(c).column().grow().wFull().clip();
    const target = @as(f32, @floatFromInt(s.cursor)) * 34;
    const height = if (body.interaction().rect) |r| r.h else 0;
    var rows = ui.list(c, .{ .count = s.matches.items.len, .row_height = 34, .scroll_to = if (s.reveal) @max(0, target - height * 0.4) else null });
    s.reveal = false;
    var activate = false;
    while (rows.next()) |i| {
        const item = items[s.matches.items[i]];
        const active = i == s.cursor;
        ui.keyInt(c, s.matches.items[i]);
        const row = ui.div(c).row().h(34).wFull().px(pad).itemsCenter().gap(9).bg(if (active) v.selected else v.bg).hover(if (active) v.selected else v.hover).control().tooltip(item.name, .{});
        defer row.end();
        cell(c, addressLabel(c, item), addr_width, if (active) v.mint else v.muted, true);
        const name = ui.div(c).row().grow().clip();
        if (s.group == .globals and w.book.at(item.address.?).marked) ui.icon(c, "star.fill", .{ .size = 14, .color = v.gold });
        ui.text(c, s.label(w, item), .{ .size = 13, .mono = true, .color = if (item.code) v.blue else v.ink, .truncate = .ellipsis });
        name.end();
        if (!compact) {
            cell(c, if (item.size > 0) c.print("{d}", .{item.size}) else "—", 84, v.muted, true);
            const kind = if (s.group == .globals) @import("global_types.zig").get(w, item.address.?) else "";
            cell(c, if (kind.len != 0) kind else item.detail, width * 0.27, if (kind.len != 0) v.mint else v.muted, false);
        }
        const secondary = @import("context_menu.zig").open(w, c, row, .object, i);
        if (row.clicked() or secondary) {
            c.focusId(0);
            s.cursor = i;
            activate = !secondary and c.input.click_count == 2;
        }
    }
    rows.end();
    body.end();
    if (activate) return s.visit(w, null);
    v.rule(c);
    const footer = ui.div(c).column().wFull().bg(v.panel).px(pad).py(10).gap(6);
    defer footer.end();
    const title = ui.div(c).row().wFull().gap(8).itemsCenter();
    const label = ui.div(c).row().grow().clip().tooltip(selected.name, .{});
    v.text(c, s.label(w, selected), 14, v.ink);
    label.end();
    if (object.vtables) |tables| if (tables.len != 0) {
        if (v.tool(c, "list.bullet", w.keys.tip(c, "C++ 虚函数表", .vtables), true)) w.openDialog(.vtables);
    };
    if (v.tool(c, "doc.on.doc", w.keys.tip(c, "复制条目", .copy), true)) s.copy(w, c);
    if (selected.address != null) {
        if (v.tool(c, "arrow.triangle.branch", "交叉引用  X", true)) s.visit(w, .references);
        if (v.button(c, "", if (selected.code) "反汇编" else "查看字节", if (compact) "" else "Enter", false)) s.visit(w, null);
    }
    title.end();
    if (s.group == .globals and w.current.kind == .object) {
        const note = w.book.at(selected.address.?);
        const tools = ui.div(c).row().wFull().itemsCenter().gap(6);
        defer tools.end();
        @import("inspector.zig").actions(w, c);
        if (v.button(c, "", "类型", w.keys.get(.retype).hint, false)) w.openDialog(.global_type);
        if (v.tool(c, "magnifyingglass", w.keys.tip(c, "伪代码使用位置", .usages), true)) w.openDialog(.usages);
        v.text(c, if (note.comment.len > 0) note.comment else if (note.alias.len > 0) selected.name else "重命名、注释或添加书签", 12, if (note.comment.len > 0) v.gold else v.muted);
    }
    const detail = ui.div(c).row().wFull().itemsCenter().gap(10).clip().tooltip(selected.detail, .{});
    defer detail.end();
    v.mono(c, if (selected.address != null) addressLabel(c, selected) else "无映射地址", 12, v.mint);
    if (selected.size > 0) v.mono(c, c.print("{d} B", .{selected.size}), 12, v.gold);
    if (s.group == .globals) {
        const kind = @import("global_types.zig").get(w, selected.address.?);
        if (kind.len != 0) v.mono(c, kind, 13, v.mint);
    }
    v.text(c, selected.detail, 12, v.muted);
}

fn cell(c: *C, text: []const u8, width: f32, color: ui.Color, mono: bool) void {
    const box = ui.div(c).row().w(width).clip();
    defer box.end();
    ui.text(c, text, .{ .size = 12, .mono = mono, .color = color, .truncate = .ellipsis });
}
