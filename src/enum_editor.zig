const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const source = @import("source.zig");
const v = @import("style.zig");
const Allocator = std.mem.Allocator;
const Buffer = ui.TextBuffer;
const eql = std.mem.eql;
const trim = std.mem.trim;
const ws = " \t\r\n";

// Kuna 按 C 语法识别八进制，超出 i64 的字面量会被截断。
fn integer(raw: []const u8) ?i64 {
    if (raw.len == 0) return null;
    const digits = if (raw[0] == '-') raw[1..] else raw;
    if (digits.len == 0) return null;
    if (digits.len > 1 and digits[0] == '0') {
        if (digits.len == 2 or (digits[1] != 'x' and digits[1] != 'X')) return null;
        for (digits[2..]) |ch| if (!std.ascii.isHex(ch)) return null;
    } else {
        for (digits) |ch| if (!std.ascii.isDigit(ch)) return null;
    }
    return std.fmt.parseInt(i64, raw, 0) catch null;
}

const Sequence = struct {
    next: ?i64 = 0,

    fn take(s: *Sequence, raw: []const u8) ?i64 {
        const n = if (raw.len == 0) s.next else integer(raw);
        s.next = if (n != null and n.? < std.math.maxInt(i64)) n.? + 1 else null;
        return n;
    }
};

const Member = struct {
    name: []const u8,
    value: []const u8,

    fn parse(raw: []const u8) ?Member {
        const index = std.mem.findScalar(u8, raw, '=');
        const name = trim(u8, raw[0 .. index orelse raw.len], ws);
        if (!source.identifier(name)) return null;
        const value = if (index) |i| trim(u8, raw[i + 1 ..], ws) else "";
        if (index != null and value.len == 0) return null;
        return .{ .name = name, .value = value };
    }
};

// 复杂枚举也保留其标签名，避免新建同名枚举。
fn enumTag(decl: []const u8) ?[]const u8 {
    const head = if (std.mem.startsWith(u8, decl, "typedef ")) trim(u8, decl[8..], ws) else decl;
    if (!std.mem.startsWith(u8, head, "enum ")) return null;
    const tag = trim(u8, head[5..], ws);
    return tag[0 .. std.mem.findAny(u8, tag, " {;:") orelse tag.len];
}

// 只接受完整的 enum 名称 { ... };，带别名、底层类型或表达式的声明留在源码里。
const Record = struct {
    name: []const u8,
    body: []const u8,
    count: usize,

    fn parse(decl: []const u8) ?Record {
        if (!std.mem.startsWith(u8, decl, "enum ")) return null;
        const start = std.mem.findScalar(u8, decl, '{') orelse return null;
        const name = trim(u8, decl[5..start], ws);
        if (!source.identifier(name)) return null;
        const end = std.mem.findScalar(u8, decl, '}') orelse return null;
        if (!eql(u8, trim(u8, decl[end + 1 ..], ws), ";")) return null;
        var body = trim(u8, decl[start + 1 .. end], ws);
        if (std.mem.endsWith(u8, body, ",")) body = body[0 .. body.len - 1];
        var it = std.mem.splitScalar(u8, body, ',');
        var count: usize = 0;
        var sequence: Sequence = .{};
        while (it.next()) |item| {
            const member = Member.parse(item) orelse return null;
            _ = sequence.take(member.value) orelse return null;
            count += 1;
        }
        return .{ .name = name, .body = body, .count = count };
    }

    fn matches(record: Record, name: []const u8, rows: []Row) bool {
        if (!eql(u8, record.name, name) or record.count != rows.len) return false;
        var it = std.mem.splitScalar(u8, record.body, ',');
        for (rows) |*row| {
            const original = Member.parse(it.next().?).?;
            const current = row.member();
            if (!eql(u8, original.name, current.name) or !eql(u8, original.value, current.value)) return false;
        }
        return true;
    }
};

pub const Constant = struct { owner: []const u8, name: []const u8, value: i64 };

// 只遍历整条声明都可解析的枚举，自动值与表格一致。
pub const Constants = struct {
    owner: []const u8,
    members: std.mem.SplitIterator(u8, .scalar),
    sequence: Sequence = .{},

    pub fn init(decl: []const u8) ?Constants {
        const record = Record.parse(decl) orelse return null;
        return .{ .owner = record.name, .members = std.mem.splitScalar(u8, record.body, ',') };
    }

    pub fn next(it: *Constants) ?Constant {
        const member = Member.parse(it.members.next() orelse return null).?;
        return .{ .owner = it.owner, .name = member.name, .value = it.sequence.take(member.value).? };
    }
};

const Row = struct {
    id: usize,
    name: Buffer = .{},
    value: Buffer = .{},

    fn deinit(row: *Row) void {
        row.name.deinit();
        row.value.deinit();
    }

    fn member(row: *Row) Member {
        return .{ .name = trim(u8, row.name.text(), ws), .value = trim(u8, row.value.text(), ws) };
    }
};

const Range = struct { start: usize, end: usize, index: ?usize = null };

pub const Editor = struct {
    mode: enum { hidden, list, form } = .hidden,
    range: Range = .{ .start = 0, .end = 0 },
    name: Buffer = .{},
    rows: std.ArrayList(Row) = .empty,
    serial: usize = 0,
    reveal: ?usize = null,

    pub fn deinit(e: *Editor, a: Allocator) void {
        for (e.rows.items) |*row| row.deinit();
        e.rows.deinit(a);
        e.name.deinit();
        e.* = .{};
    }

    fn append(e: *Editor, a: Allocator) *Row {
        e.serial += 1;
        const row = e.rows.addOne(a) catch @panic("OOM");
        row.* = .{ .id = e.serial };
        return row;
    }

    fn begin(e: *Editor, w: *W, c: *ui.Context, range: Range, record: ?Record) void {
        const a = w.engine.gpa;
        e.deinit(a);
        e.mode = .form;
        e.range = range;
        clear(w);
        c.focusId(0);
        if (record) |r| {
            e.name.set(r.name);
            e.rows.ensureTotalCapacity(a, r.count) catch @panic("OOM");
            var it = std.mem.splitScalar(u8, r.body, ',');
            while (it.next()) |item| {
                const m = Member.parse(item).?;
                const row = e.append(a);
                row.name.set(m.name);
                row.value.set(m.value);
            }
        } else {
            _ = e.append(a);
            e.name.focus();
        }
    }

    fn close(e: *Editor, w: *W, c: *ui.Context) void {
        e.mode = .list;
        clear(w);
        c.focusId(0);
    }

    fn replace(e: *Editor, w: *W, c: *ui.Context, text: []const u8) void {
        if (w.input.replace(e.range.start, e.range.end, text) != text.len) @panic("OOM");
        e.close(w, c);
    }

    pub fn commit(e: *Editor, w: *W, c: *ui.Context) bool {
        if (e.mode != .form) return true;
        const msg = &w.types.message;
        const name = trim(u8, e.name.text(), ws);
        if (!source.identifier(name)) {
            msg.set("请输入有效的枚举名称。");
            e.name.focus();
            return false;
        }
        if (e.rows.items.len == 0) {
            msg.set("请添加至少一个枚举项。");
            return false;
        }
        const decls = source.declarations(c.alloc(), w.input.text()) catch {
            msg.set("请先在 C 声明中修正语法。");
            return false;
        };
        if (e.range.index == null and decls.len == 128) {
            msg.set("类型库最多包含 128 条声明。");
            return false;
        }
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var unchanged = false;
        for (decls, 0..) |decl, i| {
            if (e.range.index == i) {
                unchanged = Record.parse(decl).?.matches(name, e.rows.items);
                continue;
            }
            const tag = enumTag(decl) orelse continue;
            if (eql(u8, name, tag)) {
                msg.set("枚举名称重复。");
                e.name.focus();
                return false;
            }
            const record = Record.parse(decl) orelse continue;
            var it = std.mem.splitScalar(u8, record.body, ',');
            while (it.next()) |item| seen.put(c.alloc(), Member.parse(item).?.name, {}) catch @panic("OOM");
        }
        var sequence: Sequence = .{};
        for (e.rows.items, 0..) |*row, i| {
            const m = row.member();
            if (!source.identifier(m.name)) {
                msg.set(c.print("第 {d} 行需要有效的枚举项名称。", .{i + 1}));
                return e.invalid(i, &row.name);
            }
            const entry = seen.getOrPut(c.alloc(), m.name) catch @panic("OOM");
            if (entry.found_existing) {
                msg.set(c.print("第 {d} 行枚举项名称重复。", .{i + 1}));
                return e.invalid(i, &row.name);
            }
            if (sequence.take(m.value) == null) {
                msg.set(c.print("第 {d} 行请输入 64 位有符号整数（十进制或 0x 十六进制），自动值也不能溢出。", .{i + 1}));
                return e.invalid(i, &row.value);
            }
        }
        if (unchanged) {
            e.close(w, c);
            return true;
        }
        var out: std.Io.Writer.Allocating = .init(c.alloc());
        if (e.range.index == null and e.range.start != 0) out.writer.writeByte('\n') catch @panic("OOM");
        out.writer.print("enum {s} {{\n", .{name}) catch @panic("OOM");
        for (e.rows.items, 0..) |*row, i| {
            const m = row.member();
            if (i != 0) out.writer.writeAll(",\n") catch @panic("OOM");
            out.writer.print("    {s}", .{m.name}) catch @panic("OOM");
            if (m.value.len != 0) out.writer.print(" = {s}", .{m.value}) catch @panic("OOM");
        }
        out.writer.writeAll("\n};") catch @panic("OOM");
        const text = out.written();
        if (w.input.text().len - (e.range.end - e.range.start) + text.len > 32768) {
            msg.set("类型库不能超过 32 KiB。");
            return false;
        }
        e.replace(w, c, text);
        return true;
    }

    fn invalid(e: *Editor, i: usize, field: *Buffer) bool {
        e.reveal = i;
        field.focus();
        return false;
    }

    pub fn view(e: *Editor, w: *W, c: *ui.Context) void {
        const frame = ui.div(c).column().wFull().grow().h(160).bg(v.bg).border(v.border).rounded(9).p(10).gap(8).clip();
        defer frame.end();
        if (e.mode == .form) return e.form(w, c);
        const text = w.input.text();
        const decls = source.declarations(c.alloc(), text) catch {
            v.text(c, "请先在 C 声明中修正语法。", 14, v.gold);
            return;
        };
        const header = ui.div(c).row().wFull().itemsCenter();
        v.text(c, "枚举列表", 14, v.ink);
        v.space(c);
        const create = v.button(c, "plus", "新建枚举", "", false);
        header.end();
        if (create) return e.begin(w, c, .{ .start = text.len, .end = text.len }, null);
        const body = ui.div(c).column().wFull().grow().scrollY().gap(4);
        defer body.end();
        var cursor: usize = 0;
        var editable: usize = 0;
        var complex = false;
        for (decls, 0..) |decl, i| {
            while (cursor < text.len and std.ascii.isWhitespace(text[cursor])) cursor += 1;
            const range: Range = .{ .start = cursor, .end = cursor + decl.len, .index = i };
            cursor = range.end;
            const record = Record.parse(decl) orelse {
                if (enumTag(decl) != null) complex = true;
                continue;
            };
            editable += 1;
            ui.keyInt(c, i);
            const row = ui.div(c).row().h(44).wFull().gap(10).px(12).itemsCenter().bg(v.panel).rounded(6).hover(v.hover).control();
            defer row.end();
            v.mono(c, "enum", 13, v.purple);
            const title = ui.div(c).row().w(0).grow().clip();
            v.mono(c, record.name, 14, v.mint);
            title.end();
            v.text(c, c.print("{d} 个枚举项", .{record.count}), 12, v.muted);
            ui.icon(c, "chevron.right", .{ .size = 12, .color = v.faint });
            if (row.clicked()) return e.begin(w, c, range, record);
        }
        if (editable == 0) v.text(c, "暂无可直接编辑的枚举。", 13, v.muted);
        if (complex) ui.text(c, "复杂枚举已保留，请在 C 声明中编辑。", .{ .size = 12, .color = v.faint, .wrap = true });
    }

    fn form(e: *Editor, w: *W, c: *ui.Context) void {
        const compact = c.size.w < 600;
        const head = ui.div(c).row().wFull().gap(8).itemsCenter();
        v.mono(c, "enum", 13, v.purple);
        input(w, c, &e.name, "枚举名称");
        const add = v.button(c, "plus", "枚举项", "", false);
        head.end();
        if (add) {
            e.append(w.engine.gpa).name.focus();
            e.reveal = e.rows.items.len - 1;
            clear(w);
        }
        const heading = ui.div(c).row().wFull().itemsCenter().gap(6);
        if (!compact) column(c, "#", 28, v.faint);
        for ([_][]const u8{ "名称", "值（留空自动）" }) |caption| {
            const cell = ui.div(c).row().w(0).grow();
            v.text(c, caption, 12, v.faint);
            cell.end();
        }
        if (!compact) column(c, "十进制", 156, v.faint);
        ui.div(c).w(30).end();
        heading.end();
        const list = ui.div(c).column().wFull().grow().clip();
        var rows = ui.list(c, .{ .count = e.rows.items.len, .row_height = 46, .scroll_to = if (e.reveal) |i| @as(f32, @floatFromInt(i)) * 46 else null });
        e.reveal = null;
        var remove: ?usize = null;
        var sequence: Sequence = .{};
        var cursor: usize = 0;
        while (rows.next()) |i| {
            while (cursor < i) : (cursor += 1) _ = sequence.take(e.rows.items[cursor].member().value);
            cursor = i + 1;
            const item = &e.rows.items[i];
            ui.keyInt(c, item.id);
            const row = ui.div(c).row().h(46).wFull().itemsCenter().gap(6);
            defer row.end();
            if (!compact) column(c, c.print("{d}", .{i + 1}), 28, v.faint);
            input(w, c, &item.name, "枚举项名称");
            input(w, c, &item.value, if (compact and sequence.next != null) c.print("自动 {d}", .{sequence.next.?}) else "自动");
            const value = sequence.take(item.member().value);
            if (!compact) column(c, if (value) |n| c.print("{d}", .{n}) else "—", 156, if (value != null) v.mint else v.red);
            if (v.tool(c, "xmark", "删除枚举项", true)) remove = i;
        }
        rows.end();
        list.end();
        if (remove) |i| {
            var old = e.rows.orderedRemove(i);
            old.deinit();
            clear(w);
            c.focusId(0);
        }
        v.text(c, if (compact) "十进制或 0x 十六进制，留空自动递增。" else "支持十进制和 0x 十六进制。自动值从 0 开始，依次加 1。", 12, v.muted);
        const footer = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer footer.end();
        if (v.button(c, "", "取消编辑", "", false)) return e.close(w, c);
        if (e.range.index != null and v.button(c, "", "删除枚举", "", false)) return e.replace(w, c, "");
        v.space(c);
        if (v.button(c, "", "写入草稿", "", false)) _ = e.commit(w, c);
    }
};

fn clear(w: *W) void {
    w.types.message.clear();
    w.types.success = false;
}

fn column(c: *ui.Context, text: []const u8, width: f32, color: ui.Color) void {
    const cell = ui.div(c).row().w(width).clip();
    defer cell.end();
    v.mono(c, text, 12, color);
}

fn input(w: *W, c: *ui.Context, buffer: *Buffer, hint: []const u8) void {
    const cell = ui.div(c).row().w(0).grow().clip();
    defer cell.end();
    const event = ui.textField(c, buffer, .{ .width = .fill, .size = 13, .mono = true, .placeholder = hint, .select_all_on_focus = true });
    if (event.changed) clear(w);
}
