const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const literals = @import("literal_format.zig");
const editor = @import("enum_editor.zig");
const source = @import("source.zig");
const v = @import("style.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const row_height = 40;

pub fn validKey(key: []const u8) bool {
    const dot = std.mem.findScalar(u8, key, '.') orelse return false;
    return source.identifier(key[0..dot]) and source.identifier(key[dot + 1 ..]);
}

fn signed(n: literals.Number) ?i64 {
    const negative = eql(u8, n.sign, "-");
    if (negative and n.value != 0 and std.mem.findAny(u8, n.suffix, "uU") != null) return null;
    const magnitude: i128 = n.value;
    return std.math.cast(i64, if (negative) -magnitude else magnitude);
}

pub const State = struct {
    storage: ?std.heap.ArenaAllocator = null,
    constants: std.ArrayList(editor.Constant) = .empty,
    by_name: std.StringHashMapUnmanaged(?usize) = .empty,
    matches: std.ArrayList(usize) = .empty,
    target: ?literals.Target = null,
    cursor: usize = 0,
    reveal: bool = false,

    pub fn deinit(s: *State, a: Allocator) void {
        if (s.storage) |*arena| arena.deinit();
        s.constants.deinit(a);
        s.by_name.deinit(a);
        s.matches.deinit(a);
        s.* = .{};
    }

    // 仅在应用或恢复声明时建索引。刷新同时作废旧选择框。
    pub fn refresh(s: *State, w: *const W) void {
        const a = w.engine.gpa;
        s.deinit(a);
        if (w.types.text.len == 0) return;
        s.storage = .init(a);
        const decls = source.declarations(s.storage.?.allocator(), w.types.text) catch |err| switch (err) {
            error.OutOfMemory => @panic("OOM"),
            else => return,
        };
        for (decls) |decl| {
            var it = editor.Constants.init(decl) orelse continue;
            while (it.next()) |item| {
                const slot = s.by_name.getOrPut(a, item.name) catch @panic("OOM");
                // C 枚举项显示为裸名称，重名时不能安全替换。
                if (slot.found_existing) {
                    slot.value_ptr.* = null;
                    continue;
                }
                slot.value_ptr.* = s.constants.items.len;
                s.constants.append(a, item) catch @panic("OOM");
            }
        }
    }

    pub fn name(s: *const State, key: []const u8, n: literals.Number) ?[]const u8 {
        const dot = std.mem.findScalar(u8, key, '.') orelse return null;
        const index = (s.by_name.get(key[dot + 1 ..]) orelse return null) orelse return null;
        const item = s.constants.items[index];
        if (!eql(u8, item.owner, key[0..dot]) or signed(n) != item.value) return null;
        return item.name;
    }

    fn choose(s: *State, w: *W, c: *ui.Context, index: usize) void {
        const item = s.constants.items[s.matches.items[index]];
        const key = c.print("{s}.{s}", .{ item.owner, item.name });
        if (w.listing.literals.setEnum(w.engine.gpa, s.target.?, key)) {
            w.book.dirty = true;
            @import("notes.zig").changed(w, false);
        }
        w.dismiss(c);
    }
};

pub fn open(w: *W, target: literals.Target) void {
    const page = w.cached(.pseudocode) orelse return;
    const n = target.resolve(page) orelse return;
    w.openDialog(.enum_display);
    if (w.dialog != .enum_display) return;
    const s = &w.listing.enums;
    s.target = target;
    s.cursor = 0;
    s.reveal = true;
    s.matches.clearRetainingCapacity();
    const value = signed(n) orelse return;
    const current = w.listing.literals.enumName(target, n, s);
    for (s.constants.items, 0..) |item, i| {
        if (item.value != value or s.by_name.get(item.name).? == null) continue;
        if (current) |selected| if (eql(u8, selected, item.name)) {
            s.cursor = s.matches.items.len;
        };
        s.matches.append(w.engine.gpa, i) catch @panic("OOM");
    }
}

fn pressed(c: *ui.Context, comptime key: anytype) bool {
    if (!c.shortcut(.{ .key = @field(ui.Shortcut, @tagName(key)) }) and c.input.key != key) return false;
    c.input.key = null;
    c.changed = true;
    return true;
}

fn list(s: *State, c: *ui.Context) ?usize {
    const count = s.matches.items.len;
    const body = ui.div(c).column().wFull().h(100).grow().bg(v.bg).rounded(8).clip();
    defer body.end();
    const previous = s.cursor;
    if (pressed(c, .down)) s.cursor = @min(count - 1, s.cursor + 1);
    if (pressed(c, .up)) s.cursor -|= 1;
    if (pressed(c, .home)) s.cursor = 0;
    if (pressed(c, .end)) s.cursor = count - 1;
    var scroll: ?f32 = null;
    if (s.reveal or previous != s.cursor) {
        if (body.interaction().rect) |rect| {
            const y = @as(f32, @floatFromInt(s.cursor)) * row_height;
            const top = ui.scrollOffset(c, c.peekId(null), .y);
            if (y < top or y + row_height > rect.h + top) scroll = @max(0, y - @max(0, rect.h - row_height) * 0.4);
            s.reveal = false;
        } else c.frameIn(0);
    }
    var rows = ui.list(c, .{ .count = count, .row_height = row_height, .scroll_to = scroll });
    defer rows.end();
    while (rows.next()) |index| {
        const item = s.constants.items[s.matches.items[index]];
        const active = s.cursor == index;
        ui.keyInt(c, index);
        const row = ui.div(c).row().wFull().h(row_height).px(10).gap(10).itemsCenter().bg(if (active) v.selected else v.bg).hover(v.hover).control().tooltip(c.print("enum {s} · {s}", .{ item.owner, item.name }), .{});
        defer row.end();
        c.addA11y(row.index, .button, item.name, item.owner, active, true);
        const member = ui.div(c).row().w(0).grow().clip();
        ui.text(c, item.name, .{ .size = 14, .mono = true, .color = if (active) v.accent else v.ink, .truncate = .ellipsis });
        member.end();
        const owner = ui.div(c).row().w(if (c.size.w < 500) 100 else 160).clip();
        ui.text(c, item.owner, .{ .size = 13, .mono = true, .color = v.mint, .truncate = .ellipsis });
        owner.end();
        if (row.clicked()) return index;
    }
    return null;
}

pub fn view(w: *W, c: *ui.Context) void {
    const s = &w.listing.enums;
    const target = s.target orelse return w.dismiss(c);
    const page = w.cached(.pseudocode) orelse return w.dismiss(c);
    const n = target.resolve(page) orelse return w.dismiss(c);
    const count = s.matches.items.len;
    const header = ui.div(c).row().wFull().itemsCenter().gap(8);
    v.text(c, "原值", 13, v.muted);
    const original = ui.div(c).row().w(0).grow().clip();
    v.mono(c, n.original, 14, v.gold);
    original.end();
    v.text(c, c.print("{d} 个匹配项", .{count}), 13, v.muted);
    header.end();
    if (count == 0) {
        const empty = ui.div(c).column().wFull().grow().center().gap(6).p(12).bg(v.bg).rounded(8);
        v.text(c, "没有匹配的枚举常量", 14, v.ink);
        ui.text(c, "请在本地类型中定义同值且名称唯一的枚举项。仅支持可在表格中编辑的枚举。", .{ .size = 13, .color = v.muted, .wrap = true });
        empty.end();
    } else if (list(s, c)) |index| return s.choose(w, c, index);
    const footer = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer footer.end();
    if (count > 0 and c.size.w >= 500) v.text(c, "↑ ↓ 选择，Enter 应用", 12, v.muted);
    v.space(c);
    if (v.button(c, "xmark", "取消", "", false)) return w.dismiss(c);
    if (count > 0 and (v.button(c, "checkmark", "应用", "", true) or pressed(c, .enter))) s.choose(w, c, s.cursor);
}
