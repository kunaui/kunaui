const std = @import("std");
const ui = @import("nanoui").ui;
const Token = @import("source.zig").Token;
const v = @import("style.zig");
const eq = std.mem.eql;

pub const Kind = enum {
    read,
    write,
    read_write,
    address,
    unknown,

    fn label(k: Kind) []const u8 {
        return switch (k) {
            .read => "读",
            .write => "写",
            .read_write => "读写",
            .address => "取址",
            .unknown => "未知",
        };
    }

    pub fn draw(k: Kind, c: *ui.Context) void {
        v.text(c, k.label(), 12, switch (k) {
            .read => v.blue,
            .write => v.gold,
            .read_write => v.purple,
            .address => v.mint,
            .unknown => v.muted,
        });
    }
};

pub const Filter = struct {
    mode: ?Kind = null,
    counts: [5]usize = @splat(0),
    total: usize = 0,

    pub fn reset(f: *Filter) void {
        f.* = .{ .mode = f.mode };
    }

    // 先统计当前搜索范围，再按访问方式过滤。
    pub fn include(f: *Filter, kind: Kind) bool {
        f.total += 1;
        f.counts[@backingInt(kind)] += 1;
        return f.mode == null or f.mode == kind;
    }

    pub fn draw(f: *Filter, c: *ui.Context) bool {
        const bar = ui.div(c).row().wFull().h(31).p(2).gap(2).rounded(6).bg(v.elevated);
        defer bar.end();
        var chosen = f.mode;
        if (v.segment(c, c.print("全部 {d}", .{f.total}), f.mode == null)) chosen = null;
        for (std.enums.values(Kind)) |k| {
            const n = f.counts[@backingInt(k)];
            if (k == .unknown and n == 0 and f.mode != k) continue;
            const label = if (c.size.w < 540 and n > 99) k.label() else c.print("{s} {d}", .{ k.label(), n });
            if (v.segment(c, label, f.mode == k)) chosen = k;
        }
        if (chosen == f.mode) return false;
        f.mode = chosen;
        c.changed = true;
        return true;
    }
};

fn trivia(t: Token) bool {
    return t.is("whitespace") or t.is("newline") or t.is("comment");
}

fn prev(ts: []const Token, pos: usize) ?usize {
    var i = pos;
    while (i > 0) {
        i -= 1;
        if (!trivia(ts[i])) return i;
    }
    return null;
}

fn next(ts: []const Token, pos: usize) ?usize {
    var i = pos + 1;
    while (i < ts.len) : (i += 1) if (!trivia(ts[i])) return i;
    return null;
}

fn oneOf(text: []const u8, comptime choices: []const []const u8) bool {
    inline for (choices) |s| if (eq(u8, s, text)) return true;
    return false;
}

fn unary(ts: []const Token, op: usize) bool {
    const i = prev(ts, op) orelse return true;
    const t = ts[i];
    if (eq(u8, t.text, ")")) {
        const start = opening(ts, i) orelse return false;
        const kind = next(ts, start) orelse return false;
        return ts[kind].is("type");
    }
    return (t.is("operator") and !oneOf(t.text, &.{ "++", "--" })) or oneOf(t.text, &.{ "(", "[", "{", ";", ",", "?", ":", "return", "case" });
}

// 向左跨过完整的下标或括号，避免把下标内的操作符算到字段上。
fn opening(ts: []const Token, end: usize) ?usize {
    const close = ts[end].text;
    const open = if (eq(u8, close, "]")) "[" else "(";
    var depth: usize = 1;
    var i = end;
    while (prev(ts, i)) |p| {
        i = p;
        if (end - i > 256) return null;
        if (ts[i].is("string")) continue;
        if (eq(u8, ts[i].text, close)) depth += 1;
        if (eq(u8, ts[i].text, open)) {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

fn base(ts: []const Token, token: usize) ?usize {
    var start = token;
    while (prev(ts, start)) |dot| {
        if (!oneOf(ts[dot].text, &.{ ".", "->" })) break;
        start = prev(ts, dot) orelse return null;
        while (eq(u8, ts[start].text, "]")) start = prev(ts, opening(ts, start) orelse return null) orelse return null;
        if (eq(u8, ts[start].text, ")")) {
            start = opening(ts, start) orelse return null;
            if (prev(ts, start)) |p| if (ts[p].is("function")) {
                start = p;
            };
        }
        if (token - start > 256) return null;
    }
    return start;
}

// 只描述该标记所在的表达式，不把指针所指对象的写入归到指针本身。
pub fn classify(ts: []const Token, token: usize) Kind {
    var left = base(ts, token) orelse return .unknown;
    var right = token;
    while (true) {
        const after = next(ts, right) orelse return .unknown;
        const op = ts[after].text;
        if (eq(u8, op, ".")) {
            right = next(ts, after) orelse return .unknown;
            if (!ts[right].is("field") or right - token > 256) return .unknown;
            continue;
        }
        if (oneOf(op, &.{ "->", "(" })) return .read;
        if (right - token > 256) return .unknown;
        if (eq(u8, op, "[")) return .unknown;
        if (oneOf(op, &.{ "++", "--" })) return .read_write;
        if (prev(ts, left)) |p| {
            const before = ts[p].text;
            if (eq(u8, before, "(")) {
                const prefix = if (prev(ts, p)) |i| ts[i].text else "";
                if (oneOf(prefix, &.{ "sizeof", "_Alignof", "alignof", "typeof" })) return .unknown;
                if (eq(u8, op, ")") and unary(ts, p)) {
                    left = p;
                    right = after;
                    continue;
                }
            }
            if (oneOf(before, &.{ "++", "--" })) return .read_write;
            if (eq(u8, before, "&") and unary(ts, p)) return .address;
            if (eq(u8, before, "*") and unary(ts, p)) return .read;
            if (eq(u8, before, "sizeof")) return .unknown;
        }
        if (eq(u8, op, "=")) return .write;
        if (oneOf(op, &.{ "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "<<=", ">>=" })) return .read_write;
        if (oneOf(op, &.{ ";", ")", "]", ",", "?", ":", "}", "+", "-", "*", "/", "%", "&", "|", "^", "&&", "||", "<<", ">>", "==", "!=", "<", "<=", ">", ">=" })) return .read;
        return .unknown;
    }
}

fn check(expected: Kind, tokens: []const []const u8) !void {
    var row: [32]Token = undefined;
    var pos: usize = 0;
    for (tokens, 0..) |text, i| {
        if (eq(u8, text, "hit")) pos = i;
        const kind = if (eq(u8, text, "int *")) "type" else if (eq(u8, text, "child")) "field" else if (std.ascii.isAlphabetic(text[0])) "variable" else if (eq(u8, text, "/* */")) "comment" else if (oneOf(text, &.{ "(", ")", "[", "]" })) "punctuation" else "operator";
        row[i] = .{ .kind = kind, .text = text };
    }
    try std.testing.expectEqual(expected, classify(row[0..tokens.len], pos));
}

test "访问分类 · 区分取址、按位与、指针写入和聚合字段" {
    try check(.address, &.{ "return", "&", "obj", "->", "hit", ";" });
    try check(.address, &.{ "(", "int *", ")", "&", "(", "hit", ")", ";" });
    try check(.read, &.{ "flags", "&", "hit", ";" });
    try check(.read, &.{ "*", "hit", "=", "a", ";" });
    try check(.read, &.{ "hit", "->", "child", "=", "a", ";" });
    try check(.write, &.{ "hit", ".", "child", "=", "a", ";" });
    try check(.read_write, &.{ "++", "arr", "[", "i", "]", ".", "hit", ";" });
    try check(.read_write, &.{ "(", "hit", ")", "/* */", "<<=", "n", ";" });
    try check(.read, &.{ "hit", "==", "v", ";" });
    try check(.unknown, &.{ "sizeof", "(", "hit", ")", ";" });
    try check(.unknown, &.{ "hit", "[", "i", "]", "=", "v", ";" });
    try check(.unknown, &.{"hit"});
}
