const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const source = @import("source.zig");
const layout = @import("type_layout.zig");
const fields = @import("fields.zig");
const links = @import("field_link.zig");
const v = @import("style.zig");
const Allocator = std.mem.Allocator;
const contains = std.ascii.findIgnoreCase;
const ws = " \t\r\n";

const Entry = struct {
    name: []const u8,
    alias: []const u8,
    start: usize,
    decl: []const u8,
    members: []const layout.Member,
    form: ?layout.Structure,
    managed: bool = false,

    // 普通结构体可进表单，typedef 和复杂声明保留原文，避免改写别名。
    fn parse(a: Allocator, start: usize, decl: []const u8) !?Entry {
        const left = std.mem.findScalar(u8, decl, '{') orelse return null;
        const right = std.mem.findScalarLast(u8, decl, '}') orelse return null;
        var words = std.mem.tokenizeScalar(u8, decl[0..left], ' ');
        const first = words.next() orelse return null;
        const typedef = std.mem.eql(u8, first, "typedef");
        const kind = if (typedef) words.next() orelse return null else first;
        if (!std.mem.eql(u8, kind, "struct")) return null;
        const tag = words.next() orelse "";
        const suffix = std.mem.trim(u8, decl[right + 1 .. decl.len - 1], " ");
        const alias = if (typedef and source.identifier(suffix)) suffix else "";
        const name = if (tag.len != 0) tag else alias;
        if (!source.identifier(name)) return null;
        var item: Entry = .{
            .name = name,
            .alias = if (std.mem.eql(u8, alias, name)) "" else alias,
            .start = start,
            .decl = decl,
            .members = &.{},
            .form = layout.Structure.parse(decl),
        };
        const body = std.mem.trim(u8, decl[left + 1 .. right], " ");
        var members: std.ArrayList(layout.Member) = .empty;
        if (item.form) |form| try members.ensureTotalCapacityPrecise(a, form.count);
        var it = std.mem.tokenizeScalar(u8, body, ';');
        while (it.next()) |line| try members.append(a, layout.member(line) orelse return item);
        item.members = members.items;
        return item;
    }

    fn match(item: Entry, q: []const u8) ?usize {
        if (q.len == 0 or contains(item.name, q) != null or contains(item.alias, q) != null) return 0;
        const dot = std.mem.findScalar(u8, q, '.');
        if (dot) |i| {
            const owner = q[0..i];
            if (!std.ascii.eqlIgnoreCase(owner, item.name) and !std.ascii.eqlIgnoreCase(owner, item.alias)) return null;
        }
        const term = if (dot) |i| q[i + 1 ..] else q;
        for (item.members, 0..) |m, i| {
            if (contains(m.name, term) != null or (dot == null and contains(m.kind, term) != null)) return i;
        }
        if (item.members.len == 0 and contains(item.decl, q) != null) return 0;
        return null;
    }
};

const Hit = struct { index: usize, field: usize };

pub const State = struct {
    storage: ?std.heap.ArenaAllocator = null,
    entries: []const Entry = &.{},
    hits: std.ArrayList(Hit) = .empty,
    abi: ?layout.Abi = null,
    records: layout.Records = .empty,
    cursor: usize = 0,
    field: usize = 0,
    reveal: bool = true,
    reveal_field: bool = true,
    from_source: bool = false,

    pub fn deinit(s: *State, _: Allocator) void {
        if (s.storage) |storage| storage.deinit();
        s.* = .{};
    }

    fn load(s: *State, a: Allocator, text: []const u8, managed: []const u8) !void {
        const decls = try source.declarations(a, text);
        var entries: std.ArrayList(Entry) = .empty;
        var pos: usize = 0;
        for (decls) |decl| {
            // declarations 折叠换行和制表符，但保留字节位置。
            while (pos < text.len and std.ascii.isWhitespace(text[pos])) pos += 1;
            if (try Entry.parse(a, pos, decl)) |item| try entries.append(a, item);
            pos += decl.len;
        }
        const local = entries.items.len;
        var lines = std.mem.tokenizeScalar(u8, managed, '\n');
        outer: while (lines.next()) |line| {
            var item = (try Entry.parse(a, 0, line)) orelse continue;
            for (entries.items[0..local]) |hand| {
                if (std.mem.eql(u8, hand.name, item.name) or std.mem.eql(u8, hand.alias, item.name)) continue :outer;
            }
            item.managed = true;
            try entries.append(a, item);
        }
        try s.hits.ensureTotalCapacityPrecise(a, entries.items.len);
        s.entries = entries.items;
    }

    fn filter(s: *State, raw: []const u8) void {
        const q = std.mem.trim(u8, raw, ws);
        s.hits.clearRetainingCapacity();
        for (s.entries, 0..) |item, i| {
            if (item.match(q)) |field| s.hits.appendAssumeCapacity(.{ .index = i, .field = field });
        }
        s.select(0);
    }

    fn select(s: *State, i: usize) void {
        s.cursor = i;
        s.field = if (s.hits.items.len == 0) 0 else s.hits.items[i].field;
        s.reveal = true;
        s.reveal_field = true;
    }

    fn selected(s: *const State) Entry {
        return s.entries[s.hits.items[s.cursor].index];
    }

    fn measure(s: *State, w: *const W) void {
        if (s.entries.len == 0) return;
        const abi = links.targetAbi(w) orelse return;
        if (s.abi == abi) return;
        s.abi = abi;
        s.records = layout.indexLibrary(s.storage.?.allocator(), abi, &w.types) catch |err| switch (err) {
            error.OutOfMemory => @panic("OOM"),
            else => .empty,
        };
    }
};

pub fn open(w: *W) void {
    const s = &w.structures;
    s.deinit(w.engine.gpa);
    s.storage = .init(w.engine.gpa);
    s.load(s.storage.?.allocator(), w.types.text, w.types.managed.text) catch |err| switch (err) {
        error.OutOfMemory => @panic("OOM"),
        else => w.dialog_error = "无法读取本地类型，请检查 C 声明。",
    };
    s.filter(w.input.text());
    if (w.current.kind != .pseudocode) return;
    const page = w.page() orelse return;
    const link = links.displayed(w, page, w.source.token orelse return) orelse return;
    const def = link.structure() orelse return;
    for (s.hits.items, 0..) |hit, i| {
        const item = s.entries[hit.index];
        if (!std.mem.eql(u8, item.name, def.tag)) continue;
        for (item.members, 0..) |m, j| {
            if (!std.mem.eql(u8, layout.fieldName(m.name), link.name)) continue;
            s.select(i);
            s.field = j;
            s.from_source = true;
            return;
        }
    }
}

fn edit(w: *W, c: *ui.Context, item: ?Entry) void {
    w.openDialog(.types);
    if (w.dialog != .types) return;
    c.changed = true;
    if (item) |entry| {
        const end = entry.start + entry.decl.len;
        if (entry.form) |form| {
            w.types.editor.begin(w, c, .{ .start = entry.start, .end = end }, form);
            w.types.editor.name.focus();
        } else w.input.want_selection = .{ entry.start, end };
    } else {
        const pos = w.input.text().len;
        w.types.editor.begin(w, c, .{ .start = pos, .end = pos }, null);
    }
}

fn move(s: *State, c: *ui.Context) void {
    const field_up = c.shortcut(.{ .key = ui.Shortcut.up, .alt = true });
    const field_down = c.shortcut(.{ .key = ui.Shortcut.down, .alt = true });
    const up = field_up or c.shortcut(.{ .key = ui.Shortcut.up }) or c.input.key == .up;
    const down = field_down or c.shortcut(.{ .key = ui.Shortcut.down }) or c.input.key == .down;
    if (!up and !down) return;
    c.input.key = null;
    c.changed = true;
    if (field_up or field_down or c.input.alt) {
        const n = s.selected().members.len;
        s.field = if (up) s.field -| 1 else @min(s.field + 1, n -| 1);
        s.reveal_field = true;
    } else s.select(if (up) s.cursor -| 1 else @min(s.cursor + 1, s.hits.items.len - 1));
}

pub fn view(w: *W, c: *ui.Context) void {
    const s = &w.structures;
    const compact = c.size.w < 680;
    s.measure(w);
    if (s.hits.items.len > 0) move(s, c);
    if (c.shortcut(.{ .key = 'f', .ctrl = true })) {
        w.input.focus();
        w.input.want_selection = .{ 0, w.input.text().len };
    }
    const refs = c.shortcut(.{ .key = ui.Shortcut.enter, .ctrl = true });
    if (!w.offline and c.shortcut(.{ .key = 'n', .ctrl = true })) return edit(w, c, null);
    const bar = ui.div(c).row().wFull().itemsCenter().gap(8);
    const back = s.from_source and (if (compact) v.tool(c, "chevron.left", "返回伪代码", true) else v.button(c, "chevron.left", "返回伪代码", w.keys.hint(.back), false));
    const search = ui.div(c).row().w(0).grow();
    const input = ui.textField(c, &w.input, .{ .width = .fill, .placeholder = if (compact) "结构体或字段" else "筛选结构体、字段或类型，如 Pair.y", .size = 14 });
    search.end();
    const clear = w.input.text().len > 0 and v.tool(c, "xmark", "清除结构体筛选", true);
    if (clear) {
        w.input.clear();
        w.input.focus();
    }
    if (clear or input.changed) s.filter(w.input.text());
    if (!compact) v.mono(c, c.print("{d}/{d}", .{ s.hits.items.len, s.entries.len }), 12, v.muted);
    const create = !w.offline and v.button(c, "plus", "新建", if (compact) "" else "Ctrl+N", false);
    if (w.offline) v.text(c, "离线只读", 12, v.gold);
    bar.end();
    if (back) return w.dismiss(c);
    if (create) return edit(w, c, null);
    if (s.hits.items.len == 0) {
        const empty = ui.div(c).column().wFull().grow().center().gap(8);
        defer empty.end();
        v.text(c, w.dialog_error orelse if (s.entries.len == 0) "暂无本地结构体" else "没有匹配的结构体", 14, v.muted);
        if (w.offline) v.text(c, "重新关联原文件后可编辑类型。", 12, v.faint);
        return;
    }
    const body = ui.div(c).wFull().grow().gap(10).clip();
    if (compact) _ = body.column() else _ = body.row();
    list(w, c, compact);
    const item = s.selected();
    const action = details(s, c, item, compact, w.offline);
    body.end();
    if (!compact) v.text(c, if (w.offline or item.managed) "↑ ↓ 选择结构体    Alt+↑ ↓ 选择字段    Enter 查看引用" else "↑ ↓ 选择结构体    Enter 编辑    Alt+↑ ↓ 选择字段    Ctrl+Enter 查看引用", 12, v.muted);
    if (action == .references or refs or (input.submitted and (w.offline or item.managed))) {
        if (item.members.len != 0) fields.openMember(w, c, item.name, layout.fieldName(item.members[s.field].name));
    } else if (!w.offline and (input.submitted or action == .edit)) edit(w, c, item);
}

fn scroll(reveal: *bool, i: usize, step: f32, height: f32) ?f32 {
    if (!reveal.*) return null;
    reveal.* = false;
    return @max(0, @as(f32, @floatFromInt(i)) * step - @max(0, height - step) * 0.4);
}

fn cell(c: *ui.Context, text: []const u8, color: ui.Color, width: ?f32) void {
    const box = ui.div(c).row().clip();
    defer box.end();
    if (width) |size| _ = box.w(size) else _ = box.w(0).grow();
    ui.text(c, text, .{ .mono = true, .size = 13, .color = color, .truncate = .ellipsis });
}

fn list(w: *W, c: *ui.Context, compact: bool) void {
    const s = &w.structures;
    const box = ui.div(c).column().bg(v.bg).rounded(8).clip();
    defer box.end();
    if (compact) _ = box.wFull().h(@min(124, c.size.h * 0.22)) else _ = box.w(@min(236, c.size.w * 0.28)).hFull();
    const height = if (box.interaction().rect) |r| r.h else 0;
    const step = 38;
    var rows = ui.list(c, .{ .count = s.hits.items.len, .row_height = step, .scroll_to = scroll(&s.reveal, s.cursor, step, height) });
    defer rows.end();
    while (rows.next()) |i| {
        const hit = s.hits.items[i];
        const item = s.entries[hit.index];
        const active = i == s.cursor;
        ui.keyInt(c, hit.index);
        const row = ui.div(c).row().wFull().h(step).px(10).gap(8).itemsCenter().bg(if (active) v.selected else v.bg).hover(v.hover).control().tooltip(item.name, .{});
        defer row.end();
        const count = c.print("{d} 个字段", .{item.members.len});
        c.addA11y(row.index, .button, item.name, count, active, true);
        cell(c, item.name, if (active) v.mint else v.ink, null);
        if (item.members.len == 0) v.text(c, "C 声明", 12, v.faint) else v.text(c, count, 12, v.muted);
        if (row.clicked()) {
            s.select(i);
            w.input.focus();
            c.changed = true;
        }
    }
}

const Action = enum { none, edit, references };

fn details(s: *State, c: *ui.Context, item: Entry, compact: bool, offline: bool) Action {
    const box = ui.div(c).column().grow().gap(6).bg(v.bg).rounded(8).p(8).clip();
    defer box.end();
    if (compact) _ = box.wFull().h(0) else _ = box.w(0).hFull();
    const head = ui.div(c).row().wFull().itemsCenter().gap(6);
    const title = if (item.alias.len == 0) item.name else c.print("{s} / {s}", .{ item.name, item.alias });
    cell(c, title, v.mint, null);
    var action: Action = .none;
    if (item.managed) {
        v.text(c, "IL2CPP", 12, v.mint);
        if (v.tool(c, "doc.on.doc", "复制结构体声明", true)) c.clipboard.write(c.clipboard.ctx, item.decl);
    } else if (!offline and v.button(c, "", if (item.form == null) "编辑声明" else "编辑", "", true)) action = .edit;
    head.end();
    const offsets = s.records.getPtr(item.name);
    const size = if (offsets) |o| o.total else null;
    if (s.abi) |abi| {
        const bytes = if (size) |n| c.print("{d} B", .{n}) else "大小未知";
        v.text(c, c.print("{s} 估算 · {s}", .{ abi.label(), bytes }), 12, if (size == null) v.gold else v.muted);
    } else v.text(c, "目标 ABI 未知，无法估算布局。", 12, v.gold);
    if (item.members.len == 0) {
        const raw = ui.div(c).column().wFull().grow().scrollY();
        defer raw.end();
        ui.text(c, item.decl, .{ .mono = true, .size = 13, .color = v.ink, .wrap = true });
        return action;
    }
    const heading = ui.div(c).row().wFull().itemsCenter().px(6).gap(6);
    cell(c, "偏移", v.faint, 58);
    cell(c, "大小", v.faint, 44);
    if (!compact) cell(c, "类型", v.faint, null);
    cell(c, if (compact) "字段 / 类型" else "字段", v.faint, null);
    v.text(c, "引用", 12, v.faint);
    heading.end();
    const list_box = ui.div(c).column().wFull().grow().clip();
    defer list_box.end();
    const height = if (list_box.interaction().rect) |r| r.h else 0;
    const step: f32 = if (compact) 48 else 36;
    var rows = ui.list(c, .{ .count = item.members.len, .row_height = step, .scroll_to = scroll(&s.reveal_field, s.field, step, height) });
    defer rows.end();
    while (rows.next()) |i| {
        const m = item.members[i];
        const slot = if (offsets) |o| o.slots.get(layout.fieldName(m.name)) else null;
        const offset = if (slot) |p| c.print("+0x{x}", .{p.offset}) else "?";
        const bytes = if (slot) |p| c.print("{d}", .{p.size.bytes}) else "?";
        const active = i == s.field;
        ui.keyInt(c, i);
        const row = ui.div(c).row().wFull().h(step).px(6).gap(6).itemsCenter().bg(if (active) v.selected else v.bg).hover(v.hover).control();
        defer row.end();
        const label = c.print("{s}.{s} · {s} · {s} · {s} B", .{ item.name, m.name, m.kind, offset, bytes });
        _ = row.tooltip(label, .{});
        c.addA11y(row.index, .button, label, "查看字段引用", active, true);
        cell(c, offset, v.mint, 58);
        cell(c, bytes, v.muted, 44);
        if (compact) {
            const pair = ui.div(c).column().w(0).grow().gap(3).clip();
            for ([_][]const u8{ m.name, m.kind }, [_]ui.Color{ v.gold, v.purple }) |text, color| {
                ui.text(c, text, .{ .size = 13, .mono = true, .color = color, .truncate = .ellipsis });
            }
            pair.end();
        } else {
            cell(c, m.kind, v.purple, null);
            cell(c, m.name, v.gold, null);
        }
        const arrow = ui.div(c).row().w(24).center();
        ui.icon(c, "chevron.right", .{ .size = 12, .color = if (active) v.mint else v.faint });
        arrow.end();
        if (row.clicked()) {
            s.field = i;
            action = .references;
        }
    }
    return action;
}
