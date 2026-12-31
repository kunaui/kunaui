const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const Page = @import("kuna.zig").Snapshot;
const Line = @import("expr_folds.zig").Line;
const pseudo = @import("pseudocode.zig");
const glyphs = @import("pseudo_glyphs.zig");
const v = @import("style.zig");
const C = ui.Context;
const Hit = struct { line: usize, start: usize };
const Step = enum { next, previous };

pub const State = struct {
    visible: bool = false,
    input: ui.TextBuffer = .{},
    needle: std.ArrayList(u8) = .empty,
    hits: std.ArrayList(Hit) = .empty,
    cursor: usize = 0,
    page_id: u64 = 0,
    signature: u64 = 0,
    step: ?Step = null,
    reveal: bool = false,
    horizontal: bool = false,

    pub fn deinit(s: *State, a: std.mem.Allocator) void {
        s.input.deinit();
        s.needle.deinit(a);
        s.hits.deinit(a);
    }

    fn close(s: *State, c: *C) void {
        s.visible = false;
        s.horizontal = false;
        s.step = null;
        c.focusId(0);
        c.changed = true;
    }

    fn refresh(s: *State, w: *W, c: *C, page: *const Page) void {
        const raw = s.input.text();
        if (raw.len == 0) {
            s.needle.clearRetainingCapacity();
            s.hits.clearRetainingCapacity();
            s.cursor = 0;
            return;
        }
        const nerd = glyphs.enabled(w.fonts.active.source.style().family);
        const needle = if (nerd) glyphs.text(c.alloc(), raw) else raw;
        const changed = !std.mem.eql(u8, needle, s.needle.items);
        const same_page = page.folds.id == s.page_id;
        const signature = displayKey(w, page, nerd);
        if (same_page and !changed and signature == s.signature) return;
        const a = w.engine.gpa;
        s.page_id = page.folds.id;
        s.signature = signature;
        const old = if (same_page and !changed and s.hits.items.len != 0) s.hits.items[s.cursor] else null;
        s.cursor = 0;
        s.hits.clearRetainingCapacity();
        if (changed) {
            s.needle.clearRetainingCapacity();
            s.needle.appendSlice(a, needle) catch @panic("OOM");
            s.reveal = true;
        }
        // 用未折叠的正文建立索引。命中只保留行号和显示字节位置。
        for (0..page.lines.len) |i| {
            const source = pseudo.lineText(w, c, page, i, null);
            const text = if (nerd) glyphs.text(c.alloc(), source) else source;
            var from: usize = 0;
            while (std.ascii.findIgnoreCase(text[from..], needle)) |relative| {
                const start = from + relative;
                if (old) |hit| {
                    if (hit.line == i and hit.start == start) s.cursor = s.hits.items.len;
                }
                s.hits.append(a, .{ .line = i, .start = start }) catch @panic("OOM");
                from = start + needle.len;
            }
        }
    }

    fn navigate(s: *State, w: *W, page: *const Page) void {
        defer s.step = null;
        defer s.reveal = false;
        if (s.hits.items.len == 0) {
            s.horizontal = false;
            return;
        }
        if (s.step) |step| {
            const n = s.hits.items.len;
            s.cursor = if (step == .next) (s.cursor + 1) % n else if (s.cursor == 0) n - 1 else s.cursor - 1;
        } else if (!s.reveal) return;
        const i = s.hits.items[s.cursor].line;
        w.listing.clear();
        w.source = .{ .reveal = i };
        pseudo.selectLine(w, page, i, null);
        s.horizontal = true;
    }
};

// 标注可能原位替换，不能只比较数量或快照地址。
fn displayKey(w: *const W, page: *const Page, nerd: bool) u64 {
    const function = page.request.address;
    var hash = std.hash.Wyhash.init(@intFromBool(nerd));
    const add = std.hash.autoHash;
    add(&hash, w.book.revision);
    for (w.book.rows.items) |note| {
        if (note.alias.len == 0) continue;
        add(&hash, note.address);
        add(&hash, note.alias.len);
        hash.update(note.alias);
    }
    add(&hash, w.types.committed);
    for (w.union_choice.entries.items) |entry| {
        if (entry.target.pos.function == function) add(&hash, entry);
    }
    for (w.listing.literals.entries.items) |entry| {
        if (entry.target.pos.function != function) continue;
        add(&hash, entry.target.pos);
        add(&hash, entry.format);
        if (entry.enum_key) |key| hash.update(key);
    }
    for (w.expr_cast.entries.items) |entry| {
        if (entry.target.pos.function != function) continue;
        add(&hash, entry.target.pos);
        hash.update(entry.type_name);
    }
    const simplified = w.listing.expressions.simplified.contains(function);
    add(&hash, simplified);
    if (simplified) add(&hash, w.source.cast);
    return hash.final();
}

pub fn open(w: *W) void {
    const s = &w.listing_search.pseudo;
    s.visible = true;
    s.reveal = true;
    s.input.focus();
    s.input.want_selection = .{ 0, s.input.text().len };
}

pub fn repeat(w: *W, forward: bool) void {
    const s = &w.listing_search.pseudo;
    if (s.input.text().len == 0) return open(w);
    s.visible = true;
    s.input.focus();
    s.step = if (forward) .next else .previous;
}

pub fn editing(w: *const W, c: *const C) bool {
    const s = &w.listing_search.pseudo;
    return s.visible and !w.show_list and w.current.kind == .pseudocode and c.focus != 0 and c.focus == s.input.last_id;
}

pub fn handle(w: *W, c: *C) bool {
    const s = &w.listing_search.pseudo;
    if (!s.visible or w.show_list or w.current.kind != .pseudocode or w.menu != null) return false;
    const focused = editing(w, c);
    if (!focused and c.focus != 0) return false;
    if (c.shortcut(.{ .key = ui.Shortcut.escape }) or c.input.key == .escape) {
        c.input.key = null;
        s.close(c);
        return true;
    }
    if (!focused) return false;
    inline for (.{ false, true }) |shift| {
        if (c.shortcut(.{ .key = ui.Shortcut.enter, .shift = shift }) or
            (c.input.key == .enter and c.input.shift == shift and !c.input.ctrl and !c.input.alt and !c.input.cmd))
        {
            c.input.key = null;
            s.step = if (shift) .previous else .next;
            c.changed = true;
            return true;
        }
    }
    return false;
}

pub fn view(w: *W, c: *C, page: *const Page, width: f32) void {
    const s = &w.listing_search.pseudo;
    if (!s.visible or w.current.kind != .pseudocode) return;
    ui.key(c, "pseudo-search");
    const bar = ui.div(c).row().wFull().h(40).px(6).gap(4).itemsCenter().bg(v.panel).clip();
    defer bar.end();
    if (width >= 460) ui.icon(c, "magnifyingglass", .{ .size = 14, .color = v.muted });
    const field = ui.div(c).row().w(0).grow().clip();
    const input = ui.textField(c, &s.input, .{ .width = .fill, .size = 13, .placeholder = "查找当前伪代码" });
    field.end();
    if (input.submitted and s.step == null) s.step = if (c.input.shift) .previous else .next;
    s.refresh(w, c, page);
    const n = s.hits.items.len;
    const previous = v.tool(c, "chevron.up", "上一个匹配  Shift+Enter", n > 0);
    const next = v.tool(c, "chevron.down", "下一个匹配  Enter", n > 0);
    if (previous or next) {
        s.step = if (next) .next else .previous;
        s.input.focus();
    }
    s.navigate(w, page);
    v.mono(c, c.print("{d}/{d}", .{ if (n == 0) 0 else s.cursor + 1, n }), 12, if (n == 0 and s.needle.items.len > 0) v.red else v.mint);
    if (v.tool(c, "xmark", "关闭查找  Esc", true)) s.close(c);
}

// 纵向滚动和展开折叠复用正文定位。横向按实际字体宽度找到同一行内的不同匹配。
pub fn scroll(w: *W, c: *C, page: *const Page, id: u64, viewport: ?ui.Rect) void {
    const s = &w.listing_search.pseudo;
    if (!s.horizontal or s.page_id != page.folds.id) return;
    const rect = viewport orelse return;
    s.horizontal = false;
    const hit = s.hits.items[s.cursor];
    const style = w.fonts.active.source.style();
    const raw = pseudo.lineText(w, c, page, hit.line, null);
    const text = if (glyphs.enabled(style.family)) glyphs.text(c.alloc(), raw) else raw;
    const end = hit.start + s.needle.items.len;
    if (end > text.len or !std.ascii.eqlIgnoreCase(text[hit.start..end], s.needle.items)) return;
    const left = 65 + ui.measureText(c, text[0..hit.start], style, null).w;
    const right = 65 + ui.measureText(c, text[0..end], style, null).w;
    const x = ui.scrollOffset(c, id, .x);
    if (left < x or right + 12 > x + rect.w) {
        ui.setScrollOffset(c, id, .x, @max(0, left - @max(0, rect.w - (right - left)) * 0.4));
    }
}

// 只拆分绘制色段，正文命中和右键操作仍按原词元定位。
pub fn highlight(w: *const W, c: *C, page: *const Page, i: usize, line: Line) []const ui.Span {
    const s = &w.listing_search.pseudo;
    if (!s.visible or w.current.kind != .pseudocode or page.folds.id != s.page_id or s.hits.items.len == 0) return line.spans;
    const needle = s.needle.items;
    const active = s.hits.items[s.cursor];
    var from: usize = 0;
    var part: usize = 0;
    var out: std.ArrayList(ui.Span) = .empty;
    while (std.ascii.findIgnoreCase(line.text[from..], needle)) |relative| {
        const start = from + relative;
        const end = start + needle.len;
        const current = active.line == i and active.start == start;
        while (part < line.spans.len and line.spans[part].start < end) {
            var span = line.spans[part];
            span.start = @intCast(@max(span.start, from));
            if (span.start < start) {
                var before = span;
                before.end = @intCast(@min(start, span.end));
                out.append(c.alloc(), before) catch @panic("OOM");
                span.start = before.end;
            }
            if (span.start < span.end) {
                span.end = @intCast(@min(end, span.end));
                if (line.marker(part) == null) {
                    span.background = if (current) v.gold.alpha(0.52) else v.gold.alpha(0.23);
                    if (current) span.underline = true;
                }
                out.append(c.alloc(), span) catch @panic("OOM");
            }
            if (line.spans[part].end > end) break;
            part += 1;
        }
        from = end;
    }
    if (out.items.len == 0) return line.spans;
    if (part < line.spans.len) {
        const first = out.items.len;
        out.appendSlice(c.alloc(), line.spans[part..]) catch @panic("OOM");
        out.items[first].start = @intCast(@max(out.items[first].start, from));
    }
    return out.items;
}
