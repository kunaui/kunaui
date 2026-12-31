const std = @import("std");
const s = @import("source.zig");
const Page = @import("kuna.zig").Snapshot;
const Token = s.Token;
const eq = std.mem.eql;

pub fn message(err: anyerror) []const u8 {
    return switch (err) {
        error.Duplicate => "名称已被使用，请换一个名称。",
        error.Identifier => "请使用合法的 C 变量名，最多 128 字节。",
        error.Declaration => "仅支持具有独立标识和简单声明的局部变量。",
        error.Assignment => "请选择函数顶层的独立赋值行，左侧需有明确的指令地址。",
        error.Branch => "存在跨行跳转、循环或取址，无法安全划分作用范围。",
        error.Overlap => "两个变量的使用区间重叠，无法合并。",
        error.DifferentType => "只允许合并声明类型一致的局部变量。",
        error.NoTarget => "未找到同名局部变量。",
        error.OutOfMemory => "内存不足，保留原伪代码。",
        else => "变量或赋值位置已变化，保留原伪代码。",
    };
}

pub fn linked(edits: []const s.Edit, name: []const u8) bool {
    for (edits) |e| switch (e.kind) {
        .split, .merge, .local_name => if (eq(u8, e.value, name) or eq(u8, e.target, name)) return true,
        else => {},
    };
    return false;
}

fn space(t: Token) bool {
    return t.is("whitespace") or std.mem.trim(u8, t.text, " \t").len == 0;
}

fn skip(tokens: []const Token, initial: usize) usize {
    var i = initial;
    while (i < tokens.len and !tokens[i].is("newline") and space(tokens[i])) i += 1;
    return i;
}

const Decl = struct {
    id: usize,
    local: s.Local,
    token: Token,
    start: usize,
    end: usize,
    first: usize = std.math.maxInt(usize),
    last: usize = 0,
};

fn lookup(index: *const s.Index, name: []const u8) !Decl {
    const tokens = index.tokens;
    var result: ?Decl = null;
    for (index.locals, 0..) |local, id| {
        const t = tokens[local.token];
        if (!eq(u8, t.text, name)) continue;
        if (result != null or t.variable == null or !t.is("variable") or index.localId(t) != id) return error.Declaration;
        var start = local.token;
        while (start > index.starts[local.line] and space(tokens[start - 1])) start -= 1;
        if (start == index.starts[local.line] or !tokens[start - 1].is("type")) return error.Declaration;
        start -= 1;
        var before = start;
        while (before > index.starts[local.line] and space(tokens[before - 1])) before -= 1;
        if (before != index.starts[local.line] and !eq(u8, tokens[before - 1].text, ";")) return error.Declaration;
        const end = skip(tokens, local.token + 1);
        if (end >= tokens.len or !eq(u8, tokens[end].text, ";")) return error.Declaration;
        result = .{ .id = id, .local = local, .token = t, .start = start, .end = end + 1 };
    }
    var d = result orelse return error.NoTarget;
    for (tokens, 0..) |t, i| {
        if (t.decl != null or index.localId(t) != d.id) continue;
        d.first = @min(i, d.first);
        d.last = i;
    }
    return d;
}

fn validName(name: []const u8) bool {
    if (!s.identifier(name)) return false;
    var words = std.mem.tokenizeScalar(u8, "auto break case char const continue default do double else enum extern float for goto if inline int long register restrict return short signed sizeof static struct switch typedef union unsigned void volatile while _Bool _Complex _Imaginary _Alignas _Alignof _Atomic _Generic _Noreturn _Static_assert _Thread_local", ' ');
    while (words.next()) |word| if (eq(u8, name, word)) return false;
    return true;
}

pub const Plan = struct {
    from: Decl,
    into: ?Decl = null,
    first: usize = 0,
    variable: usize,
    uses: usize = 0,
};

// 拆分从明确的写入开始。右值仍使用赋值前的变量。
pub fn plan(page: *const Page, edit: s.Edit) !Plan {
    const index = &page.index;
    const tokens = index.tokens;
    const from = try lookup(index, edit.target);
    var p: Plan = .{ .from = from, .variable = from.token.variable.?, .uses = from.local.uses };
    if (edit.kind == .merge) {
        const dest = try lookup(index, edit.value);
        if (dest.id == from.id) return error.Duplicate;
        if (!eq(u8, from.local.type_name, dest.local.type_name)) return error.DifferentType;
        if (dest.local.token >= from.first or (from.first <= dest.last and dest.first <= from.last)) return error.Overlap;
        p.into = dest;
        p.variable = dest.token.variable.?;
    } else {
        if (!validName(edit.value)) return error.Identifier;
        for (tokens) |t| if ((t.local() or t.is("function") or t.is("type")) and eq(u8, t.text, edit.value)) return error.Duplicate;
        if (edit.kind == .local_name) return p;
        const line = edit.line orelse return error.Assignment;
        if (line >= page.lines.len or line <= from.local.line) return error.Assignment;
        const first = skip(tokens, index.starts[line]);
        if (first >= tokens.len or index.localId(tokens[first]) != from.id or tokens[first].decl != null) return error.Assignment;
        const op = skip(tokens, first + 1);
        if (op >= tokens.len or !eq(u8, tokens[op].text, "=")) return error.Assignment;
        if (tokens[first].address != edit.site or page.sourceSlot(line, edit.site orelse return error.Assignment) == null) return error.Assignment;
        const row = std.mem.trimEnd(u8, page.lines[line], " \t");
        if (row.len == 0 or std.mem.findScalar(u8, row, ';') != row.len - 1) return error.Assignment;
        p.first = first;
        p.uses = 1;
    }
    var depth: usize = 0;
    var prev: []const u8 = "";
    for (tokens, 0..) |t, i| {
        if (space(t) or t.is("newline")) continue;
        if (eq(u8, t.text, "{")) depth += 1;
        if (eq(u8, t.text, "}")) depth -|= 1;
        if (eq(u8, t.text, "goto") or eq(u8, t.text, "while") or eq(u8, t.text, "for") or eq(u8, t.text, "do")) return error.Branch;
        if (i == p.first and edit.kind == .split and depth != 1) return error.Assignment;
        if (t.variable) |id| if (edit.kind == .split) {
            p.variable = @max(p.variable, std.math.add(usize, id, 1) catch return error.Declaration);
        };
        if (index.localId(t)) |id| {
            if ((id == from.id or (p.into != null and id == p.into.?.id)) and eq(u8, prev, "&")) return error.Branch;
            if (edit.kind == .split and id == from.id and i >= index.starts[edit.line.? + 1]) p.uses += 1;
        }
        prev = t.text;
    }
    return p;
}

fn apply(page: *Page, edit: s.Edit, a: std.mem.Allocator) !void {
    const p = try plan(page, edit);
    const idx = &page.index;
    var tokens: std.ArrayList(Token) = .empty;
    try tokens.ensureTotalCapacityPrecise(a, idx.tokens.len + 5);
    var code: std.ArrayList(u8) = .empty;
    try code.ensureTotalCapacity(a, page.code.len);
    for (0..page.lines.len) |line| {
        const start = tokens.items.len;
        for (idx.row(line), idx.starts[line]..) |raw, pos| {
            if (edit.kind == .merge and pos >= p.from.start and pos < p.from.end) continue;
            var t = raw;
            if (idx.localId(raw) == p.from.id and (edit.kind != .split or pos == p.first or line > edit.line.?)) {
                t.text = edit.value;
                t.variable = p.variable;
            }
            tokens.appendAssumeCapacity(t);
            if (edit.kind == .split and pos + 1 == p.from.end) {
                tokens.appendAssumeCapacity(.{ .kind = "whitespace", .text = " " });
                tokens.appendAssumeCapacity(idx.tokens[p.from.start]);
                tokens.appendAssumeCapacity(.{ .kind = "whitespace", .text = " " });
                var decl = p.from.token;
                decl.variable = p.variable;
                decl.text = edit.value;
                tokens.appendAssumeCapacity(decl);
                tokens.appendAssumeCapacity(raw);
            }
        }
        for (tokens.items[start..]) |t| try code.appendSlice(a, t.text);
        if (line + 1 < page.lines.len) {
            tokens.appendAssumeCapacity(.{ .kind = "newline", .text = "\n" });
            try code.append(a, '\n');
        }
    }
    const lines = try a.alloc([]const u8, page.lines.len);
    var it = std.mem.splitScalar(u8, code.items, '\n');
    for (lines) |*line| line.* = it.next() orelse return error.Declaration;
    page.code = code.items;
    page.lines = lines;
    page.index = try s.Index.build(a, page, tokens.items);
    if (page.index.starts.len == 0) return error.Declaration;
}

pub fn replay(page: *Page) !void {
    const edits = page.request.edits;
    var last: ?usize = null;
    for (edits, 0..) |e, i| switch (e.kind) {
        .merge, .split, .local_name => last = i,
        else => {},
    };
    const end = last orelse return;
    // 中间结果仅供下一步读取。词元文本始终借用原始快照与编辑记录。
    var scratch: [2]std.heap.ArenaAllocator = @splat(.init(page.arena.child_allocator));
    defer for (&scratch) |*arena| arena.deinit();
    var next: u1 = 0;
    for (edits[0 .. end + 1], 0..) |e, i| switch (e.kind) {
        .merge, .split, .local_name => {
            if (i == end) return apply(page, e, page.arena.allocator());
            _ = scratch[next].reset(.retain_capacity);
            try apply(page, e, scratch[next].allocator());
            next ^= 1;
        },
        else => {},
    };
}
