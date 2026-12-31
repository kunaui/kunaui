const std = @import("std");
const ui = @import("nanoui").ui;
const source = @import("source.zig");
const layout = @import("type_layout.zig");
const byte_map = @import("struct_map.zig");
const v = @import("style.zig");
const W = @import("workspace.zig").Workspace;
const Buffer = ui.TextBuffer;
const Allocator = std.mem.Allocator;
const trim = std.mem.trim;
const ws = " \t\r\n";

pub const Field = struct {
    id: usize,
    kind: Buffer = .{},
    name: Buffer = .{},
    slot: ?layout.Slot = null,

    fn deinit(field: *Field) void {
        field.kind.deinit();
        field.name.deinit();
    }
};

const Range = struct { start: usize, end: usize };
const Structure = layout.Structure;

// 在已经过校验的声明中保留原文切片，改名只替换字段标识符。
pub const Record = struct {
    name: []const u8,
    body: []const u8,
    is_union: bool,

    pub fn find(text: []const u8, owner: []const u8) ?Record {
        var name = owner;
        var tagged_union: ?bool = null;
        // 声明总数不超过 128，循环别名无法解析。
        for (0..128) |_| {
            var alias: ?[]const u8 = null;
            var record: ?Record = null;
            var remaining = text;
            while (nextDeclaration(&remaining)) |decl| {
                const left = std.mem.findScalar(u8, decl, '{');
                var words = std.mem.tokenizeAny(u8, decl[0 .. left orelse decl.len], ws);
                const first = words.next() orelse continue;
                const typedef = std.mem.eql(u8, first, "typedef");
                const kind = if (typedef) words.next() orelse continue else first;
                if (left == null) {
                    if (!typedef) continue;
                    // 仅跟随 typedef struct Tag Alias 和 typedef Tag Alias。
                    const tagged = std.mem.eql(u8, kind, "struct") or std.mem.eql(u8, kind, "union");
                    const base = if (tagged) words.next() orelse continue else kind;
                    const id = words.next() orelse continue;
                    var last = id;
                    while (words.next()) |part| last = part;
                    if (!std.mem.eql(u8, std.mem.trimStart(u8, last, "*"), name)) continue;
                    if (!std.mem.eql(u8, id, name) or id.ptr != last.ptr or !source.identifier(base) or alias != null) return null;
                    if (tagged) {
                        const is_union = std.mem.eql(u8, kind, "union");
                        if (tagged_union != null and tagged_union.? != is_union) return null;
                        tagged_union = is_union;
                    }
                    if (!std.mem.eql(u8, base, name)) alias = base;
                    continue;
                }
                const right = std.mem.findScalarLast(u8, decl, '}') orelse return null;
                const tag = words.next() orelse "";
                const suffix = trim(u8, decl[right + 1 ..], ws);
                if (!std.mem.eql(u8, tag, name) and !(typedef and std.mem.eql(u8, suffix, name))) continue;
                const is_union = std.mem.eql(u8, kind, "union");
                if (record != null or words.next() != null or (!is_union and !std.mem.eql(u8, kind, "struct"))) return null;
                if (tag.len != 0 and !source.identifier(tag)) return null;
                if (if (typedef) !source.identifier(suffix) else suffix.len != 0) return null;
                record = .{ .name = if (tag.len == 0) suffix else tag, .body = decl[left.? + 1 .. right], .is_union = is_union };
            }
            if (alias == null) {
                const result = record orelse return null;
                if (tagged_union) |tag| if (result.is_union != tag or !std.mem.eql(u8, result.name, name)) return null;
                return result;
            }
            if (record != null) return null;
            name = alias.?;
        }
        return null;
    }

    fn nextDeclaration(rest: *[]const u8) ?[]const u8 {
        var depth: usize = 0;
        for (rest.*, 0..) |ch, i| switch (ch) {
            '{' => depth += 1,
            '}' => if (depth == 0) return null else {
                depth -= 1;
            },
            ';' => if (depth == 0) {
                const decl = rest.*[0..i];
                rest.* = rest.*[i + 1 ..];
                return decl;
            },
            else => {},
        };
        return null;
    }

    pub fn member(r: Record, name: []const u8) ?layout.Member {
        const body = trim(u8, r.body, ws);
        if (!std.mem.endsWith(u8, body, ";")) return null;
        var entries = std.mem.tokenizeScalar(u8, body, ';');
        var match: ?layout.Member = null;
        while (entries.next()) |entry| {
            const item = layout.member(entry) orelse return null;
            if (!std.mem.eql(u8, layout.fieldName(item.name), name)) continue;
            if (match != null) return null;
            match = item;
        }
        return match;
    }
};

pub const Editor = struct {
    mode: enum { source, list, form } = .source,
    range: Range = .{ .start = 0, .end = 0 },
    name: Buffer = .{},
    fields: std.ArrayList(Field) = .empty,
    serial: usize = 0,
    reveal: ?usize = null,
    focused_field: ?usize = null,
    offset: Buffer = .{},
    storage: ?std.heap.ArenaAllocator = null,
    types: layout.Types = undefined,

    pub fn deinit(e: *Editor, a: Allocator) void {
        for (e.fields.items) |*field| field.deinit();
        e.fields.deinit(a);
        if (e.storage) |arena| arena.deinit();
        e.name.deinit();
        e.offset.deinit();
        e.* = .{};
    }

    fn append(e: *Editor, a: Allocator, kind: []const u8, name: []const u8) void {
        e.serial += 1;
        const f = e.fields.addOne(a) catch @panic("OOM");
        f.* = .{ .id = e.serial };
        f.kind.set(kind);
        f.name.set(name);
    }

    pub fn begin(e: *Editor, w: *W, c: *ui.Context, range: Range, record: ?Structure) void {
        const a = w.engine.gpa;
        e.deinit(a);
        e.mode = .form;
        e.range = range;
        w.types.message.clear();
        c.focusId(0);
        if (record) |s| {
            e.name.set(s.name);
            var it = std.mem.tokenizeScalar(u8, s.body, ';');
            while (it.next()) |line| {
                const item = layout.member(line).?;
                e.append(a, item.kind, item.name);
            }
        } else {
            e.append(a, "int", "");
            e.name.focus();
        }
    }

    // 只替换目标声明，其他类型、顺序和换行原样保留。
    pub fn commit(e: *Editor, w: *W, c: *ui.Context) bool {
        if (e.mode != .form) return true;
        const msg = &w.types.message;
        const name = trim(u8, e.name.text(), ws);
        if (!source.identifier(name)) {
            msg.set("请输入有效的结构体名称。");
            e.name.focus();
            return false;
        }
        if (e.fields.items.len == 0) {
            msg.set("请添加至少一个字段。");
            return false;
        }
        var out: std.Io.Writer.Allocating = .init(c.alloc());
        if (e.range.start == e.range.end and e.range.start > 0) out.writer.writeByte('\n') catch @panic("OOM");
        out.writer.print("struct {s} {{\n", .{name}) catch @panic("OOM");
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (e.fields.items, 0..) |*f, i| {
            const kind = trim(u8, f.kind.text(), ws);
            const id = trim(u8, f.name.text(), ws);
            if (!layout.validType(kind) or !layout.validName(id)) {
                msg.set(c.print("第 {d} 行需要类型和字段名，如 int 和 values[4]。", .{i + 1}));
                if (!layout.validType(kind)) f.kind.focus() else f.name.focus();
                return false;
            }
            const entry = seen.getOrPut(c.alloc(), layout.fieldName(id)) catch @panic("OOM");
            if (entry.found_existing) {
                msg.set(c.print("第 {d} 行字段名重复。", .{i + 1}));
                f.name.focus();
                return false;
            }
            out.writer.print("    {s} {s};\n", .{ kind, id }) catch @panic("OOM");
        }
        out.writer.writeAll("};") catch @panic("OOM");
        const text = out.written();
        if (w.input.text().len - (e.range.end - e.range.start) + text.len > 32768) {
            msg.set("类型库不能超过 32 KiB。");
            return false;
        }
        if (w.input.replace(e.range.start, e.range.end, text) != text.len) @panic("OOM");
        e.mode = .list;
        msg.clear();
        c.focusId(0);
        return true;
    }

    pub fn view(e: *Editor, w: *W, c: *ui.Context) void {
        const frame = ui.div(c).column().wFull().grow().h(160).bg(v.bg).border(v.border).rounded(9).p(10).gap(8).clip();
        defer frame.end();
        if (e.mode == .form) {
            _ = frame.gap(4);
            return e.form(w, c);
        }
        const text = w.input.text();
        const decls = source.declarations(c.alloc(), text) catch {
            v.text(c, "请先在 C 声明中修正语法。", 14, v.gold);
            return;
        };
        const header = ui.div(c).row().wFull().itemsCenter();
        v.text(c, "结构体列表", 14, v.ink);
        v.space(c);
        const create = v.button(c, "plus", "新建结构体", "", false);
        header.end();
        if (create) return e.begin(w, c, .{ .start = text.len, .end = text.len }, null);
        const body = ui.div(c).column().wFull().grow().scrollY().gap(4);
        defer body.end();
        var cursor: usize = 0;
        var editable: usize = 0;
        for (decls, 0..) |decl, i| {
            while (cursor < text.len and std.ascii.isWhitespace(text[cursor])) cursor += 1;
            const range: Range = .{ .start = cursor, .end = cursor + decl.len };
            cursor = range.end;
            const record = Structure.parse(decl) orelse continue;
            editable += 1;
            ui.keyInt(c, i);
            const row = ui.div(c).row().h(44).wFull().gap(10).px(12).itemsCenter().bg(v.panel).rounded(6).hover(v.hover).control();
            defer row.end();
            v.mono(c, "struct", 13, v.purple);
            const title = ui.div(c).row().w(0).grow().clip();
            v.mono(c, record.name, 14, v.mint);
            title.end();
            v.text(c, c.print("{d} 个字段", .{record.count}), 12, v.muted);
            ui.icon(c, "chevron.right", .{ .size = 12, .color = v.faint });
            if (row.clicked()) return e.begin(w, c, range, record);
        }
        if (editable == 0) v.text(c, "暂无可直接编辑的结构体。", 13, v.muted);
        if (editable < decls.len) ui.text(c, "别名、枚举及复杂声明请在 C 声明中编辑。", .{ .size = 12, .color = v.faint, .wrap = true });
    }

    fn measure(e: *Editor, w: *W) ?layout.Layout {
        const snapshot = w.cached(.object) orelse return null;
        const object = snapshot.object orelse return null;
        const abi = layout.Abi.detect(object.format, object.arch) orelse return null;
        // 表单打开期间，前面的声明不会变化。
        if (e.storage == null or e.types.abi != abi) {
            if (e.storage) |arena| arena.deinit();
            e.storage = .init(w.engine.gpa);
            e.types = layout.Types.init(e.storage.?.allocator(), abi, w.input.text()[0..e.range.start]) catch @panic("OOM");
        }
        var result: layout.Layout = .{};
        for (e.fields.items) |*f| f.slot = result.add(&e.types, f.kind.text(), f.name.text());
        return result;
    }

    fn form(e: *Editor, w: *W, c: *ui.Context) void {
        const compact = c.size.w < 600;
        const head = ui.div(c).row().wFull().gap(8).itemsCenter();
        v.mono(c, "struct", 13, v.purple);
        _ = input(w, c, &e.name, "结构体名称");
        const add = v.button(c, "plus", "字段", "", false);
        head.end();
        if (add) {
            e.append(w.engine.gpa, "int", "");
            e.offset.clear();
            e.reveal = e.fields.items.len - 1;
        }
        const result = e.measure(w);
        const heading = ui.div(c).row().wFull().gap(6).itemsCenter();
        const columns = ui.div(c).row().w(if (compact) 52 else 224).itemsCenter().gap(4);
        if (!compact) column(c, "#", 22, v.faint);
        column(c, "偏移", if (compact) 52 else 62, v.faint);
        if (!compact) {
            column(c, "大小", 56, v.faint);
            column(c, "对齐", 34, v.faint);
            column(c, "填充", 34, v.faint);
        }
        columns.end();
        for ([_][]const u8{ "类型", "字段名" }) |caption| {
            const col = ui.div(c).row().w(0).grow();
            v.text(c, caption, 12, v.faint);
            col.end();
        }
        ui.div(c).w(if (compact) 76 else 98).end();
        heading.end();
        const list = ui.div(c).column().wFull().grow().clip();
        var selected = if (result != null) e.selectedByte() else null;
        var focused: ?usize = null;
        const height = if (list.interaction().rect) |rect| rect.h else 0;
        const top = if (e.reveal) |i| @max(0, @as(f32, @floatFromInt(i)) * 46 - (height - 46) / 2) else null;
        var rows = ui.list(c, .{ .count = e.fields.items.len, .row_height = 46, .scroll_to = top });
        var remove: ?usize = null;
        var swap: ?usize = null;
        while (rows.next()) |i| {
            const f = &e.fields.items[i];
            ui.keyInt(c, f.id);
            const row = ui.div(c).row().h(46).wFull().itemsCenter().gap(6);
            defer row.end();
            const slot = if (result != null) f.slot else null;
            const active = selected != null and slot != null and slot.?.contains(selected.?);
            if (active) _ = row.bg(v.selected).rounded(5);
            const clicked = metrics(c, i, slot, compact);
            if (clicked or i == e.reveal) f.name.focus();
            const kind_focus = input(w, c, &f.kind, "类型");
            const name_focus = input(w, c, &f.name, "字段名");
            if (kind_focus or name_focus) focused = f.id;
            // 由字节定位到字段时，保留字段内部的精确偏移。
            if (clicked or (focused == f.id and e.focused_field != f.id and i != e.reveal and !active)) {
                selected = if (slot) |s| s.offset else null;
                if (selected) |byte| e.offset.set(c.print("0x{x}", .{byte})) else e.offset.clear();
                c.changed = true;
            }
            const actions = ui.div(c).row().w(if (compact) 76 else 98).itemsCenter().gap(2);
            defer actions.end();
            if (action(c, "chevron.up", "上移", i > 0, compact)) swap = i - 1;
            if (action(c, "chevron.down", "下移", i + 1 < e.fields.items.len, compact)) swap = i;
            if (action(c, "xmark", "删除字段", true, compact)) remove = i;
        }
        rows.end();
        e.focused_field = focused;
        e.reveal = null;
        list.end();
        if (result) |r| {
            preview(e, c, r, compact, selected);
        } else v.text(c, "目标 ABI 未知，无法估算字段布局。", 12, v.gold);
        if (swap) |i| std.mem.swap(Field, &e.fields.items[i], &e.fields.items[i + 1]);
        if (remove) |i| {
            var old = e.fields.orderedRemove(i);
            old.deinit();
        }
        if (swap != null or remove != null) {
            e.offset.clear();
            w.types.message.clear();
            c.focusId(0);
        }
        const footer = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer footer.end();
        if (v.button(c, "", "取消编辑", "", false)) {
            e.mode = .list;
            w.types.message.clear();
            c.focusId(0);
        }
        v.space(c);
        if (v.button(c, "", "写入草稿", "", false)) _ = e.commit(w, c);
    }

    fn selectedByte(e: *const Editor) ?u64 {
        const text = trim(u8, e.offset.text(), ws);
        return layout.parseOffset(if (std.mem.startsWith(u8, text, "+")) text[1..] else text);
    }
};

fn column(c: *ui.Context, text: []const u8, width: f32, color: ui.Color) void {
    const cell = ui.div(c).row().w(width).clip();
    defer cell.end();
    ui.text(c, text, .{ .size = 12, .mono = true, .color = color, .truncate = .ellipsis });
}

fn metrics(c: *ui.Context, i: usize, slot: ?layout.Slot, compact: bool) bool {
    const cell = ui.div(c).w(if (compact) 52 else 224).rounded(4).control();
    defer cell.end();
    if (cell.hovered()) _ = cell.bg(v.hover).tooltip(if (slot) |s| byte_map.details(c, i, s) else c.print("第 {d} 行 · 偏移未知", .{i + 1}), .{});
    if (compact) {
        _ = cell.column().gap(1);
    } else {
        _ = cell.row().itemsCenter().gap(4);
        column(c, c.print("{d}", .{i + 1}), 22, v.faint);
    }
    const s = slot orelse {
        column(c, "—", 40, v.faint);
        return cell.clicked();
    };
    column(c, c.print("0x{x:0>2}", .{s.offset}), if (compact) 52 else 62, byte_map.fieldColor(i));
    if (compact) {
        column(c, c.print("{d} B", .{s.size.bytes}), 52, v.muted);
    } else {
        column(c, c.print("{d} B", .{s.size.bytes}), 56, v.muted);
        column(c, c.print("{d}", .{s.size.alignment}), 34, v.muted);
        if (s.padding > 0) column(c, c.print("+{d}", .{s.padding}), 34, v.gold);
    }
    return cell.clicked();
}

fn preview(e: *Editor, c: *ui.Context, result: layout.Layout, compact: bool, selected: ?u64) void {
    const abi = e.types.abi;
    const fields = e.fields.items;
    const summary = result.finish(abi);
    const card = ui.div(c).column().wFull().bg(v.panel).p(5).gap(4).rounded(6).clip();
    defer card.end();
    const line = ui.div(c).row().wFull().itemsCenter().gap(if (compact) 8 else 16);
    v.text(c, c.print("{s} 估算", .{abi.label()}), 12, v.faint);
    v.space(c);
    if (summary) |s| {
        v.text(c, c.print("大小 {d} B", .{s.size.bytes}), 12, v.ink);
        v.text(c, c.print("对齐 {d} B", .{s.size.alignment}), 12, v.muted);
        v.text(c, c.print("填充 {d} B", .{s.padding}), 12, if (s.padding != 0) v.gold else v.muted);
        if (!compact) v.text(c, c.print("尾部 {d} B", .{s.tail}), 12, v.faint);
    } else if (result.stopped) {
        v.text(c, c.print("第 {d} 行起偏移未知", .{result.known + 1}), 12, v.gold);
        if (!compact and result.end > 0) v.text(c, c.print("仅显示前 {d} B", .{result.end}), 12, v.muted);
    } else v.text(c, if (fields.len == 0) "请添加字段" else "总大小超出目标范围", 12, v.gold);
    line.end();
    const total = if (summary) |s| s.size.bytes else result.end;
    if (total == 0) return;
    const map = byte_map.Map{ .fields = fields[0..result.known], .total = total };
    const picked = map.draw(c, selected);
    if (picked) |byte| e.offset.set(c.print("0x{x}", .{byte}));
    const row = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer row.end();
    const event = ui.textField(c, &e.offset, .{ .width = .{ .px = if (compact) 86 else 136 }, .size = 13, .mono = true, .placeholder = "偏移 0x4", .select_all_on_focus = true });
    const label = ui.div(c).row().w(0).grow().clip();
    defer label.end();
    const byte = (if (event.changed) e.selectedByte() else picked orelse selected) orelse {
        const empty = e.offset.text().len == 0;
        v.text(c, if (!empty) "请输入十进制或十六进制偏移" else if (compact) "点击色块或回车定位" else "点击色块，或输入偏移后按 Enter 定位字段", 12, if (empty) v.muted else v.gold);
        return;
    };
    const span = map.at(byte) orelse return v.text(c, if (summary == null) "该位置的字段布局未知" else "超出结构体范围", 12, v.gold);
    switch (span.kind) {
        .padding => return v.text(c, "字段间填充", 12, v.gold),
        .tail => return v.text(c, "尾部填充", 12, v.gold),
        .field => {},
    }
    if (picked != null or event.submitted) {
        e.reveal = span.index;
        c.changed = true;
    }
    const where = if (byte == span.start) "字段起点" else c.print("内部 +0x{x}", .{byte - span.start});
    ui.text(c, c.print("第 {d} 行 · {s} · {s}", .{ span.index + 1, fields[span.index].name.text(), where }), .{ .size = 12, .color = byte_map.fieldColor(span.index), .truncate = .ellipsis });
}

fn input(w: *W, c: *ui.Context, buffer: *Buffer, hint: []const u8) bool {
    const cell = ui.div(c).row().w(0).grow().clip();
    defer cell.end();
    const event = ui.textField(c, buffer, .{ .width = .fill, .size = 13, .mono = true, .placeholder = hint, .select_all_on_focus = true });
    if (event.changed) w.types.message.clear();
    return event.focused;
}

fn action(c: *ui.Context, icon: []const u8, title: []const u8, enabled: bool, small: bool) bool {
    ui.key(c, title);
    const b = ui.div(c).size(if (small) 24 else 30, 30).center().rounded(5).hover(if (enabled) v.hover else v.bg).control().tooltip(title, .{});
    defer b.end();
    ui.icon(c, icon, .{ .size = 13, .color = if (!enabled) v.border else if (std.mem.eql(u8, icon, "xmark")) v.red else v.muted });
    return enabled and b.clicked();
}
