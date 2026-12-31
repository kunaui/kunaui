const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const Page = @import("kuna.zig").Snapshot;
const source = @import("source.zig");
const pseudo = @import("pseudocode.zig");
const literals = @import("literal_format.zig");
const v = @import("style.zig");
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;
const max_type = 128;

// 数字和括号不占用局部变量的导航光标。点击位置只对当前快照有效。
pub const Hit = struct { generation: usize, line: usize, column: usize };

const Position = struct {
    function: u64,
    line: usize = 0,
    column: usize = 0,

    fn order(pos: Position, entry: Entry) std.math.Order {
        const other = entry.target.pos;
        if (pos.function != other.function) return std.math.order(pos.function, other.function);
        if (pos.line != other.line) return std.math.order(pos.line, other.line);
        return std.math.order(pos.column, other.column);
    }
};

// 同址、同名的两次使用要能分别标注。源码不变时也核对词元边界和变量身份。
fn fingerprint(page: *const Page, line: usize) u64 {
    var hash = std.hash.Wyhash.init(0);
    hash.update(page.lines[line]);
    std.hash.autoHash(&hash, page.folds.rows[line].scanner);
    std.hash.autoHash(&hash, page.index.starts[line]);
    for (page.index.row(line)) |token| {
        std.hash.autoHash(&hash, token.text.len);
        std.hash.autoHash(&hash, token.kind.len);
        hash.update(token.kind);
        // autoHash 对 null 不写字节，需区分“仅有地址”和“仅有变量编号”。
        inline for (.{ token.variable, token.address, token.function }) |id| {
            std.hash.autoHash(&hash, id != null);
            std.hash.autoHash(&hash, id);
        }
        std.hash.autoHash(&hash, token.decl != null);
        if (token.decl) |decl| {
            std.hash.autoHash(&hash, decl.len);
            hash.update(decl);
        }
    }
    for (page.sourceAddresses(line)) |addr| std.hash.autoHash(&hash, addr);
    return hash.final();
}

fn value(t: source.Token) bool {
    if (t.decl != null or t.function != null) return false;
    if (t.local()) return source.identifier(t.text);
    return literals.Number.parse(t) != null;
}

// 拒绝左值、成员名、后缀运算和调用参数列表，避免插入后改变结合范围。
fn safeContext(text: []const u8, start: usize, end: usize) bool {
    const left = std.mem.trimEnd(u8, text[0..start], " \t");
    const right = std.mem.trimStart(u8, text[end..], " \t");
    if (left.len != 0) {
        const ch = left[left.len - 1];
        if (std.ascii.isAlphanumeric(ch) or ch == '_') {
            var i = left.len;
            while (i > 0 and (std.ascii.isAlphanumeric(left[i - 1]) or left[i - 1] == '_')) i -= 1;
            if (!eq(u8, left[i..], "return") or (left.len == start and text[start] != '(')) return false;
        }
        if (ch == '.' or ch == ']' or ch == ')' or (ch == '&' and !std.mem.endsWith(u8, left, "&&"))) return false;
        for ([_][]const u8{ "->", "++", "--" }) |op| if (std.mem.endsWith(u8, left, op)) return false;
    }
    if (right.len != 0 and (std.ascii.isAlphanumeric(right[0]) or std.mem.findScalar(u8, "_[(.{", right[0]) != null)) return false;
    // 括号本身不改变左值性质，例如 (x) += 1 和 &(x)。
    var before = left;
    var after = right;
    while (std.mem.endsWith(u8, before, "(") and std.mem.startsWith(u8, after, ")")) {
        before = std.mem.trimEnd(u8, before[0 .. before.len - 1], " \t");
        after = std.mem.trimStart(u8, after[1..], " \t");
        if (std.mem.endsWith(u8, before, "&") and !std.mem.endsWith(u8, before, "&&")) return false;
        if (std.mem.endsWith(u8, before, "++") or std.mem.endsWith(u8, before, "--")) return false;
    }
    if (std.mem.startsWith(u8, after, "=") and !std.mem.startsWith(u8, after, "==")) return false;
    for ([_][]const u8{ "->", "++", "--", "+=", "-=", "*=", "/=", "%=", "|=", "^=", "&=", "<<=", ">>=" }) |op| {
        if (std.mem.startsWith(u8, after, op)) return false;
    }
    return true;
}

const Target = struct {
    pos: Position,
    end: usize,
    identity: u64,

    fn at(page: *const Page, line: usize, column: usize) ?Target {
        if (line >= page.lines.len) return null;
        const text = page.lines[line];
        if (column >= text.len) return null;
        const row = page.index.row(line);
        const group = text[column] == '(';
        var scanner = page.folds.rows[line].scanner;
        var cursor: usize = 0;
        while (scanner.next(text, &cursor)) |at_col| {
            if (at_col > column) return null;
            if (at_col == column) break;
        } else return null;
        var end = column;
        if (group) {
            var depth: usize = 1;
            while (scanner.next(text, &cursor)) |i| {
                switch (text[i]) {
                    '(' => depth += 1,
                    ')' => {
                        depth -= 1;
                        if (depth == 0) {
                            end = i + 1;
                            break;
                        }
                    },
                    ';', '{', '}' => return null,
                    else => {},
                }
            } else return null;
        }
        var offset: usize = 0;
        var found = false;
        for (row, 0..) |t, j| {
            const start = offset;
            offset += t.text.len;
            if (offset <= column) continue;
            if (!group) {
                if (column != start or !value(t)) return null;
                if (!t.local() and literals.Target.at(page, line, j) == null) return null;
                end = offset;
                found = true;
                break;
            }
            if (start >= end) break;
            if (t.decl != null or t.is("type")) return null;
            if (start <= column and !t.is("text") and !t.is("operator") and !t.is("punctuation") and !eq(u8, t.text, "(")) return null;
            if (start > column and offset < end and value(t)) found = true;
        }
        if (!found or !safeContext(text, column, end)) return null;
        return .{ .pos = .{ .function = page.request.address, .line = line, .column = column }, .end = end, .identity = fingerprint(page, line) };
    }

    fn selected(w: *const W) ?Target {
        if (w.current.kind != .pseudocode or w.show_list or w.source.ambiguous or !w.canAnnotate()) return null;
        const page = w.page() orelse return null;
        const line = w.panels.code_line orelse return null;
        if (line >= page.lines.len) return null;
        if (w.source.cast) |hit| {
            if (hit.generation != page.generation or hit.line != line) return null;
            if (w.source.token == null) return at(page, line, hit.column);
        }
        const id = w.source.token orelse return null;
        const row = page.index.row(line);
        if (row.len == 0 or id < page.index.starts[line] or id >= page.index.starts[line] + row.len) return null;
        var column: usize = 0;
        for (row[0 .. id - page.index.starts[line]]) |t| column += t.text.len;
        return at(page, line, column);
    }
};

fn validType(text: []const u8) bool {
    if (text.len > max_type or !@import("type_layout.zig").validType(text)) return false;
    const base = std.mem.trimEnd(u8, text, " *");
    if (std.mem.findScalar(u8, base, '*') != null) return false;
    var words = std.mem.tokenizeScalar(u8, base, ' ');
    var sign = false;
    var short = false;
    var longs: usize = 0;
    var name: ?[]const u8 = null;
    while (words.next()) |word| {
        if (!source.identifier(word)) return false;
        if (eq(u8, word, "const") or eq(u8, word, "volatile")) continue;
        if (eq(u8, word, "signed") or eq(u8, word, "unsigned")) {
            if (sign) return false;
            sign = true;
        } else if (eq(u8, word, "short")) {
            if (short or longs > 0) return false;
            short = true;
        } else if (eq(u8, word, "long")) {
            if (short or longs >= 2) return false;
            longs += 1;
        } else {
            if (name != null) return false;
            if (eq(u8, word, "struct") or eq(u8, word, "union") or eq(u8, word, "enum")) {
                if (!source.identifier(words.next() orelse return false)) return false;
            }
            for ([_][]const u8{ "return", "break", "case", "continue", "goto", "switch", "default", "if", "else", "do", "while", "for", "sizeof", "typedef", "extern", "static", "register", "auto", "inline" }) |keyword| {
                if (eq(u8, word, keyword)) return false;
            }
            name = word;
        }
    }
    const modified = sign or short or longs != 0;
    const kind = name orelse return modified;
    if (!modified or eq(u8, kind, "int")) return true;
    if (eq(u8, kind, "char")) return !short and longs == 0;
    return eq(u8, kind, "double") and !sign and !short and longs == 1;
}

pub const Entry = struct {
    target: Target,
    type_name: []const u8,

    pub fn active(entry: Entry, page: *const Page) bool {
        const pos = entry.target.pos;
        const actual = Target.at(page, pos.line, pos.column) orelse return false;
        return std.meta.eql(entry.target, actual);
    }

    pub const Buffer = [max_type + 2]u8;

    pub fn prefix(entry: Entry, buf: *Buffer) []const u8 {
        return std.fmt.bufPrint(buf, "({s})", .{entry.type_name}) catch unreachable;
    }
};

pub const Saved = struct { entries: []const Entry = &.{} };

pub const State = struct {
    entries: std.ArrayList(Entry) = .empty,
    target: ?Target = null,
    generation: usize = 0,

    pub fn deinit(s: *State, a: Allocator) void {
        for (s.entries.items) |entry| a.free(entry.type_name);
        s.entries.deinit(a);
        s.* = .{};
    }

    fn clone(a: Allocator, items: []const Entry) ![]Entry {
        const result = try a.alloc(Entry, items.len);
        var copied: usize = 0;
        errdefer {
            for (result[0..copied]) |entry| a.free(entry.type_name);
            a.free(result);
        }
        for (items, result) |entry, *dest| {
            dest.* = .{ .target = entry.target, .type_name = try a.dupe(u8, entry.type_name) };
            copied += 1;
        }
        return result;
    }

    pub fn save(s: *const State, a: Allocator) !Saved {
        return .{ .entries = try clone(a, s.entries.items) };
    }

    pub fn restore(s: *State, a: Allocator, saved: Saved) !void {
        for (saved.entries, 0..) |entry, i| {
            if (!validType(entry.type_name) or entry.target.end <= entry.target.pos.column) return error.InvalidDatabase;
            if (i != 0 and entry.target.pos.order(saved.entries[i - 1]) != .gt) return error.InvalidDatabase;
        }
        const items = try clone(a, saved.entries);
        s.deinit(a);
        s.entries = .fromOwnedSlice(items);
    }

    fn index(s: *const State, pos: Position) usize {
        return std.sort.lowerBound(Entry, s.entries.items, pos, Position.order);
    }

    fn get(s: *const State, target: Target) ?[]const u8 {
        const i = s.index(target.pos);
        if (i == s.entries.items.len or !std.meta.eql(target, s.entries.items[i].target)) return null;
        return s.entries.items[i].type_name;
    }

    pub fn has(s: *const State, function: u64) bool {
        const start = s.index(.{ .function = function });
        return start < s.entries.items.len and s.entries.items[start].target.pos.function == function;
    }

    pub fn row(s: *const State, function: u64, line: usize) []const Entry {
        const items = s.entries.items[s.index(.{ .function = function, .line = line })..];
        for (items, 0..) |entry, i| {
            if (entry.target.pos.function != function or entry.target.pos.line != line) return items[0..i];
        }
        return items;
    }

    pub fn columns(s: *const State, w: *const W, page: *const Page, minimum: usize) usize {
        if (page.request.kind != .pseudocode or s.entries.items.len == 0) return minimum;
        const function = page.request.address;
        var result = minimum;
        var previous: ?usize = null;
        var width: usize = 0;
        for (s.entries.items[s.index(.{ .function = function })..]) |entry| {
            if (entry.target.pos.function != function) break;
            if (!entry.active(page)) continue;
            const line = entry.target.pos.line;
            if (previous != line) {
                previous = line;
                width = 2;
                for (page.index.row(line), page.index.starts[line]..) |_, token| width += pseudo.displayAt(w, page, token).len;
                for (w.listing.literals.row(function, line)) |literal| {
                    var buf: literals.Buffer = undefined;
                    const text = literal.text(page, &buf, &w.listing.enums) orelse continue;
                    width = width - page.index.row(line)[literal.target.pos.token].text.len + text.len;
                }
            }
            width += entry.type_name.len + 2;
            result = @max(result, width);
        }
        return result;
    }

    fn apply(s: *State, w: *W, c: *ui.Context, name: ?[]const u8) void {
        const target = s.target.?;
        const a = w.engine.gpa;
        const i = s.index(target.pos);
        const exists = i < s.entries.items.len and target.pos.order(s.entries.items[i]) == .eq;
        if (name) |text| {
            if (s.get(target)) |old| if (eq(u8, text, old)) return w.dismiss(c);
            const entry: Entry = .{ .target = target, .type_name = a.dupe(u8, text) catch @panic("OOM") };
            if (exists) {
                a.free(s.entries.items[i].type_name);
                s.entries.items[i] = entry;
            } else s.entries.insert(a, i, entry) catch @panic("OOM");
        } else {
            a.free(s.entries.orderedRemove(i).type_name);
        }
        w.book.dirty = true;
        @import("notes.zig").changed(w, false);
        w.dismiss(c);
    }
};

pub fn available(w: *const W) bool {
    return Target.selected(w) != null;
}

pub fn open(w: *W) void {
    const target = Target.selected(w) orelse return;
    w.openDialog(.expr_cast);
    if (w.dialog != .expr_cast) return;
    w.expr_cast.target = target;
    w.expr_cast.generation = w.page().?.generation;
    w.input.set(w.expr_cast.get(target) orelse "");
    w.input.want_selection = .{ 0, w.input.text().len };
    w.input.focus();
}

fn preview(w: *const W, c: *ui.Context, page: *const Page, target: Target, name: []const u8) void {
    const pos = target.pos;
    const existing = w.expr_cast.row(pos.function, pos.line);
    const i = std.sort.lowerBound(Entry, existing, pos, Position.order);
    const tail = if (i < existing.len and pos.order(existing[i]) == .eq) existing[i + 1 ..] else existing[i..];
    const items = c.alloc().alloc(Entry, i + 1 + tail.len) catch @panic("OOM");
    @memcpy(items[0..i], existing[0..i]);
    items[i] = .{ .target = target, .type_name = name };
    @memcpy(items[i + 1 ..], tail);
    const rendered = pseudo.castPreview(w, c, page, pos.line, items);
    ui.richText(c, rendered.text, rendered.spans, .{ .mono = true, .size = 14, .color = v.ink, .wrap = true, .max_lines = 5 });
}

pub fn view(w: *W, c: *ui.Context) void {
    const s = &w.expr_cast;
    const page = w.page() orelse return w.dismiss(c);
    const target = s.target orelse return w.dismiss(c);
    const current = Target.selected(w) orelse return w.dismiss(c);
    if (s.generation != page.generation or !std.meta.eql(target, current)) return w.dismiss(c);
    const existing = s.get(target);
    const line = target.pos.line;
    v.text(c, c.print("第 {d} 行 · 仅改变此处的显示和复制结果", .{line + 1}), 13, v.muted);
    ui.text(c, page.lines[line][target.pos.column..target.end], .{ .mono = true, .size = 14, .color = v.gold, .truncate = .ellipsis });
    const field = ui.textField(c, &w.input, .{ .label = "目标类型", .width = .fill, .mono = true, .placeholder = "例如 uint32_t 或 const char *" });
    if (field.changed) w.dialog_error = null;
    const choices = ui.div(c).row().wFull().gap(6);
    for ([_][]const u8{ "int", "uint32_t", "uint64_t", "void *", "char *" }) |name| {
        if (c.size.w < 510 and eq(u8, name, "uint64_t")) continue;
        if (v.segment(c, name, eq(u8, w.input.text(), name))) {
            w.input.set(name);
            w.input.focus();
        }
    }
    choices.end();
    const name = std.mem.trim(u8, w.input.text(), " \t");
    const valid = validType(name);
    const box = ui.div(c).column().wFull().grow().rounded(8).bg(v.bg).p(12).gap(8).clip();
    v.text(c, "预览", 13, v.muted);
    if (valid) {
        preview(w, c, page, target, name);
    } else if (name.len == 0 and w.dialog_error == null) {
        v.text(c, "输入类型或选择常用类型。", 13, v.faint);
    } else ui.text(c, "请输入单个 C 类型或指针类型，最多 128 字节。", .{ .size = 13, .color = v.red, .wrap = true });
    box.end();
    const footer = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer footer.end();
    if (existing != null and v.button(c, "", "移除转换", "", false)) return s.apply(w, c, null);
    v.space(c);
    if (v.button(c, "xmark", "取消", "", false)) return w.dismiss(c);
    if (v.button(c, "checkmark", "应用", if (c.size.w >= 500) "Enter" else "", true) or field.submitted) {
        if (valid) return s.apply(w, c, name);
        w.dialog_error = "请输入目标类型。";
        w.input.focus();
    }
}
