const std = @import("std");
const W = @import("workspace.zig").Workspace;
const Page = @import("kuna.zig").Snapshot;
const source = @import("source.zig");
const Number = @import("literal_format.zig").Number;
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;

pub fn available(w: *const W) bool {
    if (w.show_list or w.current.kind != .pseudocode) return false;
    const page = w.page() orelse return false;
    return page.index.tokens.len != 0;
}

pub fn enabled(w: *const W) bool {
    return available(w) and w.listing.expressions.simplified.contains(w.current.address);
}

pub fn toggle(w: *W) void {
    if (!available(w)) return;
    const set = &w.listing.expressions.simplified;
    if (!set.remove(w.current.address)) set.put(w.engine.gpa, w.current.address, {}) catch @panic("OOM");
}

// 只记录原行要略去的区间。不改词元，也不按显示文本反查标注。
pub const Cut = struct {
    start: usize,
    end: usize,

    fn less(_: void, left: Cut, right: Cut) bool {
        return left.start < right.start;
    }
};

const Expr = struct {
    end: usize,
    precedence: u8 = 12,
    group: ?Cut = null,
    integer: bool = false,
    neutral: ?u64 = null,
};

// 排除会发生整型提升的窄类型。声明中的星号可能独立成词元。
fn promoted(index: *const source.Index, t: source.Token) bool {
    const local = index.localFor(t) orelse return false;
    const tokens = index.tokens;
    var i = local.token;
    while (i > 0 and tokens[i - 1].is("whitespace")) i -= 1;
    if (i == 0 or !tokens[i - 1].is("type")) return false;
    i = local.token + 1;
    while (i < tokens.len and tokens[i].is("whitespace")) i += 1;
    if (i < tokens.len and std.mem.startsWith(u8, tokens[i].text, "[")) return false;
    for ([_][]const u8{ "int", "unsigned", "unsigned int", "long", "unsigned long", "long long", "unsigned long long", "int32_t", "uint32_t", "int64_t", "uint64_t" }) |name| {
        if (eq(u8, local.type_name, name)) return true;
    }
    return false;
}

const Op = struct {
    text: []const u8,
    precedence: u8,

    fn read(text: []const u8) ?Op {
        for ([_][]const u8{ "||", "&&", "==", "!=", "<=", ">=", "<<", ">>" }, [_]u8{ 2, 3, 7, 7, 8, 8, 9, 9 }) |op, prec| {
            if (std.mem.startsWith(u8, text, op)) return .{ .text = op, .precedence = prec };
        }
        if (text.len == 0) return null;
        return .{ .text = text[0..1], .precedence = switch (text[0]) {
            '|' => 4,
            '^' => 5,
            '&' => 6,
            '<', '>' => 8,
            '+', '-' => 10,
            '*', '/', '%' => 11,
            else => return null,
        } };
    }

    fn identity(op: Op, rhs: Expr) bool {
        if (op.text.len != 1) return false;
        return switch (op.text[0]) {
            '+', '-', '|', '^' => rhs.neutral == 0,
            '*', '/' => rhs.neutral == 1,
            else => false,
        };
    }
};

// 只接受完整的单行语句。值必须来自准确的词元，标点可与空白合并在旧库的 text 中。
const Parser = struct {
    a: Allocator,
    index: *const source.Index,
    row: []const source.Token,
    text: []const u8,
    pos: usize = 0,
    token: usize = 0,
    offset: usize = 0,
    cuts: std.ArrayList(Cut) = .empty,

    fn skip(p: *Parser) void {
        while (p.pos < p.text.len and (p.text[p.pos] == ' ' or p.text[p.pos] == '\t')) p.pos += 1;
    }

    fn take(p: *Parser, word: []const u8) bool {
        if (!std.mem.startsWith(u8, p.text[p.pos..], word)) return false;
        p.pos += word.len;
        p.skip();
        return true;
    }

    fn cut(p: *Parser, start: usize, end: usize) void {
        p.cuts.append(p.a, .{ .start = start, .end = end }) catch @panic("OOM");
    }

    fn strip(p: *Parser, expr: Expr, minimum: u8) void {
        const pair = expr.group orelse return;
        if (expr.precedence < minimum) return;
        // return(x) 去掉括号后会与关键字连写。
        if (pair.start > 0 and std.ascii.isAlphanumeric(p.text[pair.start - 1])) return;
        p.cut(pair.start, pair.start + 1);
        p.cut(pair.end - 1, pair.end);
    }

    fn value(p: *Parser, lhs: bool) ?Expr {
        while (p.token < p.row.len) : (p.token += 1) {
            const t = p.row[p.token];
            const end = p.offset + t.text.len;
            if (end <= p.pos) {
                p.offset = end;
                continue;
            }
            if (p.offset != p.pos) return null;
            p.pos = end;
            p.skip();
            if (t.local() and source.identifier(t.text)) return .{ .end = end, .integer = !lhs and promoted(p.index, t) };
            if (lhs) return null;
            const number = Number.parse(t) orelse return null;
            if (number.sign.len != 0) return null;
            const small = number.suffix.len == 0 and number.value <= 32767;
            return .{ .end = end, .integer = small, .neutral = if (small) number.value else null };
        }
        return null;
    }

    fn primary(p: *Parser, depth: usize) ?Expr {
        const start = p.pos;
        if (!p.take("(")) return p.value(false);
        var inner = p.expression(1, depth + 1) orelse return null;
        const end = p.pos + 1;
        if (!p.take(")")) return null;
        p.strip(inner, 1);
        inner.end = end;
        inner.group = .{ .start = start, .end = end };
        inner.neutral = null;
        return inner;
    }

    fn expression(p: *Parser, minimum: u8, depth: usize) ?Expr {
        if (depth > 32) return null;
        var left = p.primary(depth) orelse return null;
        while (Op.read(p.text[p.pos..])) |op| {
            if (op.precedence < minimum) break;
            p.pos += op.text.len;
            p.skip();
            const right = p.expression(op.precedence + 1, depth + 1) orelse return null;
            if (left.integer and op.identity(right)) {
                p.cut(left.end, right.end);
                left.end = right.end;
                left.neutral = null;
                continue;
            }
            // 同级运算符左结合，右子树同级时仍须保留括号。
            p.strip(left, op.precedence);
            p.strip(right, op.precedence + 1);
            left = .{ .end = right.end, .precedence = op.precedence };
        }
        if (minimum == 1 and p.take("?")) {
            const yes = p.expression(2, depth + 1) orelse return null;
            if (!p.take(":")) return null;
            const no = p.expression(2, depth + 1) orelse return null;
            p.strip(left, 2);
            p.strip(yes, 2);
            p.strip(no, 2);
            left = .{ .end = no.end, .precedence = 1 };
        }
        return left;
    }

    fn statement(p: *Parser) bool {
        p.skip();
        const control = p.take("if") or p.take("while");
        if (control) {
            if (!p.take("(")) return false;
        } else if (!p.take("return")) {
            _ = p.value(true) orelse return false;
            if (!p.take("=")) return false;
        }
        const expr = p.expression(1, 0) orelse return false;
        if (control) {
            if (!p.take(")")) return false;
            _ = p.take("{");
        } else if (!p.take(";")) return false;
        if (p.pos != p.text.len) return false;
        p.strip(expr, 1);
        return true;
    }
};

pub fn removals(a: Allocator, page: *const Page, line: usize) []const Cut {
    const row = page.index.row(line);
    if (row.len == 0 or page.folds.rows[line].scanner != .code) return &.{};
    for (row) |t| {
        if (t.decl != null or t.function != null or t.global != null) return &.{};
        if (!t.local() and !t.is("text") and !t.is("operator") and !t.is("punctuation") and !t.is("keyword") and !t.is("whitespace") and Number.parse(t) == null) return &.{};
    }
    var parser: Parser = .{ .a = a, .index = &page.index, .row = row, .text = page.lines[line] };
    if (!parser.statement() or parser.cuts.items.len == 0) return &.{};
    const cuts = parser.cuts.items;
    std.mem.sortUnstable(Cut, cuts, {}, Cut.less);
    // 即使常量为零，也保留带指令映射的词元。
    var next: usize = 0;
    var offset: usize = 0;
    for (row) |t| {
        const end = offset + t.text.len;
        defer offset = end;
        if (t.address == null) continue;
        while (next < cuts.len and cuts[next].end <= offset) next += 1;
        if (next < cuts.len and cuts[next].start < end) return &.{};
    }
    return cuts;
}
