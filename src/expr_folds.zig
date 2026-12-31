const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const Page = @import("kuna.zig").Snapshot;
const v = @import("style.zig");
const Cast = @import("expr_cast.zig").Entry;
const Cut = @import("simplify.zig").Cut;
const Allocator = std.mem.Allocator;
const glyphs = @import("pseudo_glyphs.zig");

// 位置始终指向原行的左右括号，不借用快照中的文本。
pub const Target = struct {
    function: u64,
    generation: u64,
    line: usize,
    open: usize,
    close: usize,

    fn order(t: Target, other: Target) std.math.Order {
        if (t.function != other.function) return std.math.order(t.function, other.function);
        if (t.line != other.line) return std.math.order(t.line, other.line);
        return std.math.order(t.open, other.open);
    }

    // 右键时才扫描当前行。先闭合的括号对就是命中点的最内层。
    pub fn at(a: Allocator, page: *const Page, line: usize, column: usize) ?Target {
        const text = page.lines[line];
        var scanner = page.folds.rows[line].scanner;
        var stack: std.ArrayList(usize) = .empty;
        defer stack.deinit(a);
        var cursor: usize = 0;
        var content: usize = 0;
        var hit = false;
        while (scanner.next(text, &cursor)) |i| {
            const ch = text[i];
            if (i == column and ch != '\'' and ch != '"') hit = true;
            if (i > column and !hit) return null;
            switch (ch) {
                '(' => stack.append(a, i) catch @panic("OOM"),
                ')' => {
                    const start = stack.pop() orelse continue;
                    if (!hit or start > column) continue;
                    if (content <= start) return null;
                    return .{ .function = page.request.address, .generation = page.folds.id, .line = line, .open = start, .close = i };
                },
                else => if (!std.ascii.isWhitespace(ch)) {
                    content = i;
                },
            }
        }
        return null;
    }
};

pub const State = struct {
    entries: std.ArrayList(Target) = .empty,
    simplified: std.AutoHashMapUnmanaged(u64, void) = .empty,

    pub fn deinit(s: *State, a: Allocator) void {
        s.entries.deinit(a);
        s.simplified.deinit(a);
        s.* = .{};
    }

    fn index(s: *const State, target: Target) usize {
        return std.sort.lowerBound(Target, s.entries.items, target, Target.order);
    }

    pub fn folded(s: *const State, target: Target) bool {
        const i = s.index(target);
        return i < s.entries.items.len and std.meta.eql(s.entries.items[i], target);
    }

    fn first(s: *const State, function: u64, line: usize) usize {
        return s.index(.{ .function = function, .line = line, .generation = 0, .open = 0, .close = 0 });
    }

    pub fn hasFolds(s: *const State, page: *const Page) bool {
        const i = s.first(page.request.address, 0);
        if (i == s.entries.items.len) return false;
        const t = s.entries.items[i];
        return t.function == page.request.address and t.generation == page.folds.id;
    }

    pub fn clear(s: *State, function: u64) void {
        const start = s.first(function, 0);
        var end = start;
        while (end < s.entries.items.len and s.entries.items[end].function == function) end += 1;
        if (end > start) s.entries.replaceRangeAssumeCapacity(start, end - start, &.{});
    }

    fn row(s: *const State, page: *const Page, line: usize) []const Target {
        const function = page.request.address;
        const entries = s.entries.items[s.first(function, line)..];
        var count: usize = 0;
        for (entries) |t| {
            if (t.function != function or t.generation != page.folds.id or t.line != line) break;
            count += 1;
        }
        return entries[0..count];
    }
};

pub fn toggle(w: *W, target: Target) void {
    const page = w.cached(.pseudocode) orelse return;
    if (page.request.address != target.function or page.folds.id != target.generation) return;
    const s = &w.listing.expressions;
    const start = s.first(target.function, 0);
    if (start < s.entries.items.len) {
        const old = s.entries.items[start];
        if (old.function == target.function and old.generation != target.generation) s.clear(target.function);
    }
    const i = s.index(target);
    if (i < s.entries.items.len and std.meta.eql(s.entries.items[i], target)) {
        _ = s.entries.orderedRemove(i);
    } else s.entries.insert(w.engine.gpa, i, target) catch @panic("OOM");
}

// 精确跳转只展开遮住目标词元的层级，纯行号定位则恢复整行。
pub fn reveal(w: *W, page: *const Page, line: usize) void {
    const s = &w.listing.expressions;
    const targets = s.row(page, line);
    if (targets.len == 0) return;
    const first = s.first(page.request.address, line);
    const tokens = page.index.row(line);
    const id = w.source.token;
    if (id == null or tokens.len == 0 or id.? < page.index.starts[line] or id.? >= page.index.starts[line] + tokens.len) {
        s.entries.replaceRangeAssumeCapacity(first, targets.len, &.{});
        return;
    }
    const index = id.? - page.index.starts[line];
    var column: usize = 0;
    for (tokens[0..index]) |token| column += token.text.len;
    const end = column + tokens[index].text.len;
    var kept: usize = 0;
    for (targets) |target| {
        if (target.open + 1 < end and column < target.close) continue;
        s.entries.items[first + kept] = target;
        kept += 1;
    }
    if (kept < targets.len) s.entries.replaceRangeAssumeCapacity(first + kept, targets.len - kept, &.{});
}

const Origin = struct {
    token: ?usize,
    start: usize,
    end: usize,
    marker: ?usize = null,
};

pub const Line = struct {
    text: []const u8,
    spans: []const ui.Span,
    origins: []const Origin = &.{},
    targets: []const Target = &.{},
    arrows: []const usize = &.{},

    pub fn token(l: Line, index: usize) ?usize {
        return if (l.origins.len == 0) index else l.origins[index].token;
    }

    pub fn marker(l: Line, index: usize) ?Target {
        if (l.origins.len == 0) return null;
        return l.targets[l.origins[index].marker orelse return null];
    }

    // 复制和引用列表仍按原词元索引取色段，不把插入的类型算入词元。
    pub fn mapSpans(l: Line, spans: []ui.Span) void {
        if (l.origins.len == 0) return;
        var next: usize = 0;
        for (l.origins, l.spans) |origin, span| {
            const j = origin.token orelse continue;
            if (origin.start == origin.end) continue;
            if (next <= j) {
                // 已省略词元在相邻边界保留空区间，避免沿用原行的偏移。
                for (spans[next..j]) |*hidden| {
                    hidden.start = span.start;
                    hidden.end = span.start;
                }
                spans[j].start = span.start;
                next = j + 1;
            }
            spans[j].end = span.end;
        }
        for (spans[next..]) |*hidden| {
            hidden.start = @intCast(l.text.len);
            hidden.end = hidden.start;
        }
    }

    // 别名和数值可整段替换。普通文本按字节定位，旧库声明从行尾反推。
    pub fn column(l: Line, c: *ui.Context, page: *const Page, i: usize, index: usize, x: f32, style: ui.TextStyle) ?usize {
        if (l.marker(index) != null) return null;
        const tokens = page.index.row(i);
        const origin: Origin = if (l.origins.len != 0) l.origins[index] else if (tokens.len == 0)
            .{ .token = null, .start = 0, .end = page.lines[i].len }
        else blk: {
            var start: usize = 0;
            for (tokens[0..index]) |t| start += t.text.len;
            break :blk .{ .token = index, .start = start, .end = start + tokens[index].text.len };
        };
        const span = l.spans[index];
        const end = glyphs.original(l.arrows, span.end);
        if (origin.token != null and end - glyphs.original(l.arrows, span.start) != origin.end - origin.start)
            return origin.start;
        var lo: usize = span.start;
        var hi: usize = span.end;
        while (lo < hi) {
            var mid = lo + (hi - lo) / 2;
            while (mid > lo and l.text[mid] & 0xc0 == 0x80) mid -= 1;
            var next = mid + 1;
            while (next < hi and l.text[next] & 0xc0 == 0x80) next += 1;
            if (x < ui.measureText(c, l.text[0..next], style, null).w) hi = mid else lo = next;
        }
        const offset = end - glyphs.original(l.arrows, lo);
        if (offset > origin.end - origin.start) return null;
        return origin.end - offset;
    }
};

const Builder = struct {
    a: Allocator,
    text: std.ArrayList(u8) = .empty,
    spans: []ui.Span,
    origins: []Origin,
    n: usize = 0,

    fn append(b: *Builder, text: []const u8, style: ui.Span, origin: Origin) void {
        if (text.len == 0) return;
        var span = style;
        span.start = @intCast(b.text.items.len);
        b.text.appendSlice(b.a, text) catch @panic("OOM");
        span.end = @intCast(b.text.items.len);
        b.spans[b.n] = span;
        b.origins[b.n] = origin;
        b.n += 1;
    }
};

// 折叠和类型转换共用原行坐标。先插入同位置的转换，跳过折叠隐藏的内部标注。
pub fn render(s: ?*const State, a: Allocator, page: *const Page, i: usize, text: []const u8, spans: []const ui.Span, casts: []const Cast, cuts: []const Cut) Line {
    const targets: []const Target = if (s) |state| state.row(page, i) else &.{};
    if (targets.len == 0 and casts.len == 0 and cuts.len == 0) return .{ .text = text, .spans = spans };
    const tokens = page.index.row(i);
    const capacity = spans.len + 2 * (targets.len + casts.len) + cuts.len;
    var b: Builder = .{
        .a = a,
        .spans = a.alloc(ui.Span, capacity) catch @panic("OOM"),
        .origins = a.alloc(Origin, capacity) catch @panic("OOM"),
    };
    var next: usize = 0;
    var cast: usize = 0;
    var cut: usize = 0;
    var pos: usize = 0;
    var resume_at: usize = 0;
    var fold_close: ?usize = null;
    for (spans, 0..) |span, j| {
        const token: ?usize = if (tokens.len == 0) null else j;
        const end = pos + if (token) |id| tokens[id].text.len else page.lines[i].len;
        defer pos = end;
        if (end <= resume_at) continue;
        var start = @max(pos, resume_at);
        var display_start = if (start == pos) span.start else span.end - (end - start);
        while (start < end) {
            const fold_at = if (next < targets.len) targets[next].open else end;
            const cast_at = if (cast < casts.len) casts[cast].target.pos.column else end;
            const cut_at = if (cut < cuts.len) cuts[cut].start else end;
            if (@min(cast_at, fold_at, cut_at) >= end) break;
            if (cut_at < fold_at and cut_at < cast_at) {
                const range = cuts[cut];
                cut += 1;
                // 折叠标记的两侧必须保留原括号。
                if (cut_at < start or cut_at == fold_close) continue;
                const at = span.end - (end - cut_at);
                b.append(text[display_start..at], span, .{ .token = token, .start = start, .end = cut_at });
                resume_at = range.end;
                start = range.end;
                if (start < end) display_start = span.end - (end - start);
                continue;
            }
            if (cast_at <= fold_at) {
                const entry = casts[cast];
                cast += 1;
                if (cast_at < start or !entry.active(page)) continue;
                const at = if (cast_at == start) display_start else span.end - (end - cast_at);
                b.append(text[display_start..at], span, .{ .token = token, .start = start, .end = cast_at });
                var buf: Cast.Buffer = undefined;
                b.append(entry.prefix(&buf), .{ .start = 0, .end = 0, .color = v.purple }, .{ .token = token, .start = cast_at, .end = cast_at });
                display_start = at;
                start = cast_at;
                continue;
            }
            const marker = next;
            const t = targets[next];
            next += 1;
            if (t.open < start) continue;
            const stop = t.open + 1;
            const display_end = span.end - (end - stop);
            b.append(text[display_start..display_end], span, .{ .token = token, .start = start, .end = stop });
            b.append("…", .{ .start = 0, .end = 0, .color = v.mint, .background = v.mint.alpha(0.15), .underline = true }, .{ .token = null, .start = stop, .end = t.close, .marker = marker });
            resume_at = t.close;
            fold_close = t.close;
            start = t.close;
            if (start < end) display_start = span.end - (end - start);
        }
        if (start < end) b.append(text[display_start..span.end], span, .{ .token = token, .start = start, .end = end });
    }
    return .{ .text = b.text.items, .spans = b.spans[0..b.n], .origins = b.origins[0..b.n], .targets = targets };
}
