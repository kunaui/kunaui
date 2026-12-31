const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const kuna = @import("kuna.zig");
const marks = @import("gutter_marks.zig");
const v = @import("style.zig");
const none = std.math.maxInt(u32);

const Row = struct {
    last: u32,
    parent: u32 = none,
    indent: u32,
    folded: bool = false,
    close: bool = false,
    scanner: Scanner,
    visual: u32,
    original: u32,
};

// 保留跨行注释和续行字符串的状态，标记流仍由 Kuna 管理。
const Scanner = enum {
    code,
    comment,
    continued,
    string,
    character,

    // 只返回源码字符和引号起点，跳过注释和字面量内部。
    pub fn next(s: *Scanner, text: []const u8, cursor: *usize) ?usize {
        if (s.* == .continued) {
            if (!std.mem.endsWith(u8, text, "\\")) s.* = .code;
            return null;
        }
        while (cursor.* < text.len) {
            const i = cursor.*;
            cursor.* += 1;
            const ch = text[i];
            const after = if (cursor.* < text.len) text[cursor.*] else 0;
            switch (s.*) {
                .continued => unreachable,
                .comment => if (ch == '*' and after == '/') {
                    s.* = .code;
                    cursor.* += 1;
                },
                .string, .character => if (ch == '\\') {
                    if (cursor.* == text.len) return null;
                    cursor.* += 1;
                } else if (ch == @as(u8, if (s.* == .string) '"' else '\'')) {
                    s.* = .code;
                },
                .code => {
                    if (ch == '/' and after == '/') {
                        if (std.mem.endsWith(u8, text, "\\")) s.* = .continued;
                        return null;
                    }
                    if (ch == '/' and after == '*') {
                        s.* = .comment;
                        cursor.* += 1;
                        continue;
                    }
                    if (ch == '\'') s.* = .character;
                    if (ch == '"') s.* = .string;
                    return i;
                },
            }
        }
        if (s.* != .comment) s.* = .code;
        return null;
    }
};

// 地址和内存都可能复用，后台重建的快照单独编号。
var generation = std.atomic.Value(u64).init(1);

pub const State = struct {
    rows: []Row = &.{},
    id: u64 = 0,
    count: usize = 0,

    pub fn build(a: std.mem.Allocator, lines: []const []const u8) !State {
        const rows = try a.alloc(Row, lines.len);
        var scanner: Scanner = .code;
        var stack: std.ArrayList(u32) = .empty;
        defer stack.deinit(a);
        for (lines, 0..) |text, i| {
            const n: u32 = @intCast(i);
            const indent = text.len - std.mem.trimStart(u8, text, " \t").len;
            rows[i] = .{ .last = n, .indent = @intCast(indent), .original = n, .visual = n, .scanner = scanner };
            var cursor: usize = 0;
            while (scanner.next(text, &cursor)) |at| switch (text[at]) {
                '{' => try stack.append(a, n),
                '}' => {
                    const start = stack.pop() orelse continue;
                    if (start == n) continue;
                    // 保留同一行的 else、while 和尾注。
                    const close = std.mem.eql(u8, std.mem.trim(u8, text, " \t"), "}");
                    rows[start].last = if (close) n else n - 1;
                    rows[start].close = close;
                },
                else => {},
            };
        }
        // 只让配对且能隐藏整行的块成为父节点。
        var parent: u32 = none;
        for (rows, 0..) |*row, i| {
            while (parent != none and rows[parent].last < i) parent = rows[parent].parent;
            row.parent = parent;
            if (row.last > i) parent = @intCast(i);
        }
        return .{ .rows = rows, .count = lines.len, .id = generation.fetchAdd(1, .monotonic) };
    }

    // 折叠区的每个原始行都指向同一个可见行，反向只指向块首。
    fn reindex(s: *State) void {
        var i: usize = 0;
        s.count = 0;
        while (i < s.rows.len) : (s.count += 1) {
            const end = i + s.hidden(i) + 1;
            s.rows[s.count].original = @intCast(i);
            for (s.rows[i..end]) |*row| row.visual = @intCast(s.count);
            i = end;
        }
    }

    pub fn visual(s: State, i: usize) usize {
        return s.rows[i].visual;
    }

    pub fn original(s: State, i: usize) usize {
        return s.rows[i].original;
    }

    pub fn hidden(s: State, i: usize) usize {
        return if (s.rows[i].folded) s.rows[i].last - i else 0;
    }

    fn flip(s: *State, i: usize) void {
        s.rows[i].folded = !s.rows[i].folded;
        s.reindex();
    }

    /// 定位时只展开通往目标行的祖先。
    pub fn reveal(s: *State, i: usize) usize {
        if (s.original(s.visual(i)) != i) {
            var parent = s.rows[i].parent;
            while (parent != none) : (parent = s.rows[parent].parent) s.rows[parent].folded = false;
            s.reindex();
        }
        return s.visual(i);
    }
};

/// 光标在块内时切换最近的代码块，保留原始行和地址。
pub fn toggle(w: *W) void {
    const page = w.cached(.pseudocode) orelse return;
    const s = &page.folds;
    const header = if (w.panels.code_line) |line| blk: {
        if (line >= s.rows.len) return;
        const i = s.original(s.visual(line));
        if (s.rows[i].last > i) break :blk i;
        if (i + 1 < s.rows.len and s.rows[i + 1].last > i + 1 and std.mem.startsWith(u8, std.mem.trimStart(u8, page.lines[i + 1], " \t"), "{")) break :blk i + 1;
        if (s.rows[i].parent == none) return;
        break :blk s.rows[i].parent;
    } else for (s.rows, 0..) |row, i| {
        if (row.last > i) break i;
    } else return;
    s.flip(header);
    w.source.reveal = header;
}

pub fn expandAll(w: *W) void {
    const page = w.cached(.pseudocode) orelse return;
    w.listing.expressions.clear(page.request.address);
    const s = &page.folds;
    if (s.count == s.rows.len) return;
    for (s.rows) |*row| row.folded = false;
    s.reindex();
    w.source.reveal = w.panels.code_line;
}

const text_x = 3 + 62;
fn guides(c: *ui.Context, s: State, i: usize, height: f32, advance: f32) void {
    const row = s.rows[i];
    if (row.parent == none or row.indent == 0) return;
    const cv = ui.canvas(c, .{
        .absolute = true,
        .offset = .{ .x = text_x, .y = 0 },
        .width = .{ .px = advance * @as(f32, @floatFromInt(row.indent)) },
        .height = .{ .px = height },
    });
    var parent = row.parent;
    var indent = row.indent;
    while (parent != none) : (parent = s.rows[parent].parent) {
        const at = s.rows[parent].indent;
        if (at >= indent) continue;
        indent = at;
        const x = @floor(advance * (@as(f32, @floatFromInt(at)) + 0.5)) + 0.5;
        cv.line(.{ .x = x, .y = 0 }, .{ .x = x, .y = height }, .{ .color = v.faint.alpha(0.32), .width = 1 });
    }
}

const Hit = enum { none, fold, mark };

/// 行号和箭头各占原来的 41、21 点，正文命中区域保持不变。
pub fn gutter(w: *W, c: *ui.Context, page: *const kuna.Snapshot, i: usize, color: ui.Color, height: f32, advance: f32) Hit {
    const s = page.folds;
    const box = ui.div(c).row().size(62, height).itemsCenter();
    var hit: Hit = if (marks.number(w, c, page, i, color, height)) .mark else .none;
    const row = s.rows[i];
    if (row.last > i) {
        const marked = row.folded and marks.hiddenMarked(w, page, i);
        const tip = if (marked) "展开代码块 · 折叠区内有书签" else if (row.folded) "展开代码块" else "折叠代码块";
        const button = ui.div(c).size(21, 22).center().rounded(4).hover(v.hover).control().tooltip(tip, .{});
        const ink = if (marked) v.gold else if (button.hovered() or row.folded) v.mint else v.faint;
        if (marked) ui.div(c).absolute().offset(14, 2).size(6, 6).rounded(3).bg(v.red).end();
        const cv = ui.canvas(c, .{ .width = .{ .px = 12 }, .height = .{ .px = 12 } });
        if (row.folded) {
            cv.triangle(.{ .x = 3, .y = 1 }, .{ .x = 10, .y = 6 }, .{ .x = 3, .y = 11 }, ink, 0);
        } else {
            cv.triangle(.{ .x = 1, .y = 3 }, .{ .x = 11, .y = 3 }, .{ .x = 6, .y = 10 }, ink, 0);
        }
        if (button.clicked()) hit = .fold;
        button.end();
    }
    box.end();
    guides(c, s, i, height, advance);
    return hit;
}

pub fn summary(w: *const W, c: *ui.Context, page: *const kuna.Snapshot, i: usize, text: []const u8) void {
    const hidden = page.folds.hidden(i);
    if (hidden == 0) return;
    const width = ui.measureText(c, text, w.fonts.active.source.style(), null).w;
    const badge = ui.div(c).absolute().offset(text_x + 7 + width, w.fonts.active.source.height() / 2 - 10).row().h(20).px(7).rounded(4).bg(v.mint.alpha(0.11)).itemsCenter();
    defer badge.end();
    const close = if (page.folds.rows[i].close) " }" else "";
    v.text(c, c.print("…{s}  已折叠 {d} 行", .{ close, hidden }), 12, v.mint);
}

// 列表遍历完毕再改变映射；点击箭头不触发正文的选词和跳转。
pub fn click(w: *W, page: *kuna.Snapshot, i: usize) void {
    page.folds.flip(i);
    if (w.current.kind != .pseudocode) {
        w.current.kind = .pseudocode;
        w.history[w.cursor].kind = .pseudocode;
    }
}
