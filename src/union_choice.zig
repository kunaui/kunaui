const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const Page = @import("kuna.zig").Snapshot;
const Member = @import("source.zig").Member;
const fields = @import("fields.zig");
const layout = @import("type_layout.zig");
const Record = @import("struct_editor.zig").Record;
const v = @import("style.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const hash = std.hash.Wyhash.hash;

// 同一行、同一指令可能访问同一字段多次，按函数和完整标记序号区分。
const Position = struct {
    function: u64,
    token: usize = 0,

    fn order(pos: Position, entry: Entry) std.math.Order {
        const other = entry.target.pos;
        if (pos.function != other.function) return std.math.order(pos.function, other.function);
        return std.math.order(pos.token, other.token);
    }
};

const Target = struct {
    pos: Position,
    line: usize,
    column: usize,
    address: ?u64,
    fingerprint: u64,
};

// 选择序号仅在原行、接收者和完整联合体声明都未变化时有效。
const Entry = struct {
    target: Target,
    choice: usize,

    fn member(entry: Entry, page: *const Page, library: []const u8) ?layout.Member {
        const access = Access.at(page, entry.target.pos.token, entry.target.line, library) orelse return null;
        if (!std.meta.eql(access.target, entry.target)) return null;
        var it = std.mem.tokenizeScalar(u8, std.mem.trim(u8, access.record.body, " \t\r\n"), ';');
        var i: usize = 0;
        while (it.next()) |raw| : (i += 1) {
            if (i != entry.choice) continue;
            const item = layout.member(raw) orelse return null;
            return access.record.member(layout.fieldName(item.name));
        }
        return null;
    }
};

pub const Saved = struct { entries: []const Entry = &.{} };

const Access = struct {
    target: Target,
    record: Record,
    original: []const u8,

    fn order(token: usize, member: Member) std.math.Order {
        return std.math.order(token, member.token);
    }

    fn at(page: *const Page, token: usize, line: ?usize, library: []const u8) ?Access {
        const index = &page.index;
        if (token >= index.tokens.len) return null;
        const t = index.tokens[token];
        if (!t.is("field") or t.decl != null or t.function != null) return null;
        const i = std.sort.lowerBound(Member, index.members, token, order);
        if (i == index.members.len) return null;
        const site = index.members[i];
        if (site.token != token or (line != null and site.line != line.?)) return null;
        const owner = fields.receiver(index.*, token, library) orelse return null;
        const record = owner.record(library) orelse return null;
        if (!record.is_union or record.member(t.text) == null) return null;
        const identity = hash(hash(hash(0, owner.raw), record.name), record.body);
        return .{
            .target = .{
                .pos = .{ .function = page.request.address, .token = token },
                .line = site.line,
                .column = site.column,
                .address = t.address,
                .fingerprint = hash(hash(identity, page.lines[site.line]), t.text),
            },
            .record = record,
            .original = t.text,
        };
    }

    fn selected(w: *const W) ?Access {
        if (w.current.kind != .pseudocode or w.show_list or w.source.ambiguous or !w.canAnnotate()) return null;
        const token = w.source.token orelse return null;
        const page = w.page() orelse return null;
        return at(page, token, w.panels.code_line, w.types.text);
    }

    fn choices(access: Access, a: Allocator) ?[]const layout.Member {
        var items: std.ArrayList(layout.Member) = .empty;
        var names: std.StringHashMapUnmanaged(void) = .empty;
        var it = std.mem.tokenizeScalar(u8, std.mem.trim(u8, access.record.body, " \t\r\n"), ';');
        while (it.next()) |raw| {
            const item = layout.member(raw) orelse return null;
            const slot = names.getOrPut(a, layout.fieldName(item.name)) catch @panic("OOM");
            if (slot.found_existing) return null;
            items.append(a, item) catch @panic("OOM");
        }
        return items.items;
    }
};

pub const State = struct {
    entries: std.ArrayList(Entry) = .empty,
    target: ?Target = null,
    cursor: ?usize = null,
    reveal: bool = false,

    pub fn deinit(s: *State, a: Allocator) void {
        s.entries.deinit(a);
        s.* = .{};
    }

    pub fn save(s: *const State, a: Allocator) !Saved {
        return .{ .entries = try a.dupe(Entry, s.entries.items) };
    }

    pub fn restore(s: *State, a: Allocator, data: Saved) !void {
        for (data.entries, 0..) |entry, i| {
            if (entry.choice >= 32768 or entry.target.pos.token < 2) return error.InvalidDatabase;
            if (i != 0 and entry.target.pos.order(data.entries[i - 1]) != .gt) return error.InvalidDatabase;
        }
        const entries = try a.dupe(Entry, data.entries);
        s.deinit(a);
        s.entries = .fromOwnedSlice(entries);
    }

    fn index(s: *const State, pos: Position) usize {
        return std.sort.lowerBound(Entry, s.entries.items, pos, Position.order);
    }

    fn find(s: *const State, pos: Position) ?Entry {
        const at = s.index(pos);
        if (at == s.entries.items.len or pos.order(s.entries.items[at]) != .eq) return null;
        return s.entries.items[at];
    }

    pub fn has(s: *const State, function: u64) bool {
        const start = s.index(.{ .function = function });
        return start < s.entries.items.len and s.entries.items[start].target.pos.function == function;
    }

    pub fn member(s: *const State, page: *const Page, token: usize, library: []const u8) ?layout.Member {
        const entry = s.find(.{ .function = page.request.address, .token = token }) orelse return null;
        return entry.member(page, library);
    }

    // 只计算有覆盖的行，同时计入同一行的常量格式。
    pub fn columns(s: *const State, w: *const W, page: *const Page, minimum: usize) usize {
        if (page.request.kind != .pseudocode or s.entries.items.len == 0) return minimum;
        const start = s.index(.{ .function = page.request.address });
        var previous: ?usize = null;
        var width: usize = 0;
        var result = minimum;
        for (s.entries.items[start..]) |entry| {
            const pos = entry.target.pos;
            if (pos.function != page.request.address) break;
            const item = entry.member(page, w.types.text) orelse continue;
            const line = entry.target.line;
            if (previous != line) {
                previous = line;
                width = page.lines[line].len + 2;
                for (w.listing.literals.row(pos.function, line)) |literal| {
                    var buf: @import("literal_format.zig").Buffer = undefined;
                    const text = literal.text(page, &buf, &w.listing.enums) orelse continue;
                    width = width - page.index.row(line)[literal.target.pos.token].text.len + text.len;
                }
            }
            width = width - page.index.tokens[pos.token].text.len + layout.fieldName(item.name).len;
            result = @max(result, width);
        }
        return result;
    }

    fn put(s: *State, a: Allocator, target: Target, choice: ?usize) bool {
        const i = s.index(target.pos);
        const exists = i < s.entries.items.len and target.pos.order(s.entries.items[i]) == .eq;
        if (choice) |n| {
            const entry: Entry = .{ .target = target, .choice = n };
            if (exists) {
                if (std.meta.eql(s.entries.items[i], entry)) return false;
                s.entries.items[i] = entry;
            } else s.entries.insert(a, i, entry) catch @panic("OOM");
        } else {
            if (!exists) return false;
            _ = s.entries.orderedRemove(i);
        }
        return true;
    }

    fn apply(s: *State, w: *W, c: *ui.Context, choice: ?usize) void {
        if (s.put(w.engine.gpa, s.target.?, choice)) {
            w.book.dirty = true;
            @import("notes.zig").changed(w, false);
        }
        w.dismiss(c);
    }
};

pub fn available(w: *const W) bool {
    return Access.selected(w) != null;
}

pub fn open(w: *W) void {
    const access = Access.selected(w) orelse return;
    w.openDialog(.union_choice);
    if (w.dialog != .union_choice) return;
    const s = &w.union_choice;
    s.target = access.target;
    s.cursor = null;
    s.reveal = true;
}

fn pressed(c: *ui.Context, comptime key: anytype) bool {
    if (!c.shortcut(.{ .key = @field(ui.Shortcut, @tagName(key)) }) and c.input.key != key) return false;
    c.input.key = null;
    c.changed = true;
    return true;
}

const row_height = 40;

fn list(s: *State, c: *ui.Context, items: []const layout.Member, original: usize, current: usize) ?usize {
    var cursor = s.cursor orelse current;
    if (pressed(c, .down)) cursor = @min(items.len - 1, cursor + 1);
    if (pressed(c, .up)) cursor -|= 1;
    if (pressed(c, .home)) cursor = 0;
    if (pressed(c, .end)) cursor = items.len - 1;
    if (s.cursor != cursor) s.reveal = true;
    s.cursor = cursor;
    const body = ui.div(c).column().wFull().h(100).grow().bg(v.bg).rounded(8).clip();
    defer body.end();
    var scroll: ?f32 = null;
    if (s.reveal) {
        if (body.interaction().rect) |rect| {
            const y = @as(f32, @floatFromInt(cursor)) * row_height;
            const top = ui.scrollOffset(c, c.peekId(null), .y);
            if (y < top or y + row_height > top + rect.h) scroll = @max(0, y - @max(0, rect.h - row_height) * 0.4);
            s.reveal = false;
        } else c.frameIn(0);
    }
    var rows = ui.list(c, .{ .count = items.len, .row_height = row_height, .scroll_to = scroll });
    defer rows.end();
    while (rows.next()) |i| {
        const item = items[i];
        const active = cursor == i;
        ui.keyInt(c, i);
        const row = ui.div(c).row().wFull().h(row_height).px(10).gap(8).itemsCenter().bg(if (active) v.selected else v.bg).hover(v.hover).control().tooltip(c.print("{s} {s};", .{ item.kind, item.name }), .{});
        defer row.end();
        c.addA11y(row.index, .button, item.name, item.kind, active, true);
        const name = ui.div(c).row().w(0).grow().clip();
        ui.text(c, item.name, .{ .size = 14, .mono = true, .color = if (active) v.accent else v.ink, .truncate = .ellipsis });
        name.end();
        if (i == original) v.text(c, "原始", 12, v.muted);
        const kind = ui.div(c).row().w(if (c.size.w < 500) 105 else 180).clip();
        ui.text(c, item.kind, .{ .size = 13, .mono = true, .color = v.mint, .truncate = .ellipsis });
        kind.end();
        if (row.clicked()) return i;
    }
    return null;
}

pub fn view(w: *W, c: *ui.Context) void {
    const s = &w.union_choice;
    const target = s.target orelse return w.dismiss(c);
    const access = Access.selected(w) orelse return w.dismiss(c);
    if (!std.meta.eql(access.target, target)) return w.dismiss(c);
    const header = ui.div(c).row().wFull().itemsCenter().gap(8);
    const tag = ui.div(c).row().w(0).grow().clip();
    v.mono(c, c.print("union {s} · {s}", .{ access.record.name, access.original }), 14, v.gold);
    tag.end();
    v.text(c, c.print("L{d} · 仅此处显示", .{target.line + 1}), 13, v.muted);
    header.end();
    const items = access.choices(c.alloc()) orelse {
        v.text(c, "联合体中存在重名字段，请先检查本地类型。", 13, v.red);
        if (v.button(c, "xmark", "取消", "", false)) w.dismiss(c);
        return;
    };
    const original = for (items, 0..) |item, i| {
        if (eql(u8, layout.fieldName(item.name), access.original)) break i;
    } else unreachable;
    const saved = s.find(target.pos);
    const current = if (saved) |entry| blk: {
        if (std.meta.eql(entry.target, target) and entry.choice < items.len) break :blk entry.choice;
        break :blk original;
    } else original;
    if (list(s, c, items, original, current)) |i| return s.apply(w, c, if (i == original) null else i);
    const footer = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer footer.end();
    if (saved != null and v.button(c, "", "恢复原始", "", false)) return s.apply(w, c, null);
    v.space(c);
    if (v.button(c, "xmark", "取消", "", false)) return w.dismiss(c);
    if (v.button(c, "checkmark", "应用", "", true) or pressed(c, .enter)) s.apply(w, c, if (s.cursor == original) null else s.cursor);
}
