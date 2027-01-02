const std = @import("std");
const globals = @import("globals.zig");
const ui = @import("nanoui").ui;
const C = ui.Context;
const workspace = @import("workspace.zig");
const W = workspace.Workspace;
const kuna = @import("kuna.zig");
const source = @import("source.zig");
const links = @import("field_link.zig");
const Cursor = @import("variables.zig").Cursor;
const literals = @import("literal_format.zig");
const expressions = @import("expr_folds.zig");
const simplify = @import("simplify.zig");
const casts = @import("expr_cast.zig");
const v = @import("style.zig");
const eql = std.mem.eql;

pub const Selection = struct {
    token: ?usize = null,
    cast: ?casts.Hit = null,
    caret: ?casts.Hit = null,
    reveal: ?usize = null,
    pending_follow: bool = false,
    ambiguous: bool = false,

    pub fn selected(s: Selection, page: *const kuna.Snapshot) ?source.Token {
        const i = s.token orelse return null;
        return if (i < page.index.tokens.len) page.index.tokens[i] else null;
    }
};

pub fn display(w: *const W, t: source.Token) []const u8 {
    if (t.data()) |addr| return w.book.label(addr, if (w.types.managed.data.usage(addr)) |u| u.label else t.text);
    if (t.function) |addr| return w.book.codeLabel(addr, t.text);
    return t.text;
}

pub fn displayAt(w: *const W, page: *const kuna.Snapshot, token: usize) []const u8 {
    const t = page.index.tokens[token];
    return if (t.is("field")) links.displayName(w, page, token) else display(w, t);
}

pub fn columns(w: *const W, page: *const kuna.Snapshot) usize {
    const minimum = w.union_choice.columns(w, page, w.listing.literals.columns(page, &w.listing.enums));
    return w.expr_cast.columns(w, page, minimum);
}

// 旧数据库没有标记，只能替换声明中的函数名。
fn legacy(w: *const W, c: *C, text: []const u8) []const u8 {
    const f = w.symbol() orelse return text;
    const alias = w.book.codeLabel(f.address, "");
    if (alias.len == 0 or f.name.len == 0) return text;
    const end = std.mem.findScalar(u8, text, '(') orelse return text;
    const prefix = std.mem.trimEnd(u8, text[0..end], " \t");
    if (!std.mem.endsWith(u8, prefix, f.name)) return text;
    const start = prefix.len - f.name.len;
    if (start > 0 and (std.ascii.isAlphanumeric(prefix[start - 1]) or prefix[start - 1] == '_')) return text;
    return c.print("{s}{s}{s}", .{ prefix[0..start], alias, text[prefix.len..] });
}

pub fn copy(w: *const W, c: *C, page: *const kuna.Snapshot) void {
    const selection = @import("listing_selection.zig").range(w, page);
    if (selection == null and !w.book.hasLabels() and !w.listing.literals.has(page.request.address) and !w.union_choice.has(page.request.address) and !w.expr_cast.has(page.request.address) and !w.listing.expressions.simplified.contains(page.request.address)) return c.clipboard.write(c.clipboard.ctx, page.code);
    const lines: @import("listing_selection.zig").Range = selection orelse .{ .first = 0, .end = page.lines.len };
    var out = std.Io.Writer.Allocating.init(c.alloc());
    for (lines.first..lines.end) |i| {
        if (i != lines.first) out.writer.writeByte('\n') catch return;
        out.writer.writeAll(@import("inline_notes.zig").copyLine(w, c, page, i)) catch return;
    }
    if (lines.end == page.lines.len and std.mem.endsWith(u8, page.code, "\n")) out.writer.writeByte('\n') catch return;
    c.clipboard.write(c.clipboard.ctx, out.written());
}

// 只测量指针所在行，按显示后的字形定位标记。
fn hit(c: *C, text: []const u8, spans: []const ui.Span, x: f32, print_style: ui.TextStyle) ?usize {
    if (x < 0) return null;
    var lo: usize = 0;
    var hi = spans.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const width = ui.measureText(c, text[0..spans[mid].end], print_style, null).w;
        if (x < width) hi = mid else lo = mid + 1;
    }
    return if (lo < spans.len) lo else null;
}

// 类型转换和数字标注保持原有作用范围，简化不覆盖它们。
fn removals(w: *const W, c: *C, page: *const kuna.Snapshot, i: usize, entries: []const casts.Entry) []const simplify.Cut {
    const function = page.request.address;
    if (entries.len != 0 or !w.listing.expressions.simplified.contains(function) or w.listing.literals.row(function, i).len != 0) return &.{};
    const cuts = simplify.removals(c.alloc(), page, i);
    if (w.source.cast) |hit_at| {
        if (hit_at.generation == page.generation and hit_at.line == i) {
            for (cuts) |cut| if (cut.start <= hit_at.column and hit_at.column < cut.end) return &.{};
        }
    }
    return cuts;
}

// 预览、复制和正文共享函数别名、联合体成员与数值格式。
pub fn lineText(w: *const W, c: *C, page: *const kuna.Snapshot, i: usize, spans: ?[]ui.Span) []const u8 {
    const cursor = if (spans != null) Cursor.capture(w) else Cursor{};
    const entries = w.expr_cast.row(page.request.address, i);
    const cuts = removals(w, c, page, i, entries);
    if ((entries.len == 0 and cuts.len == 0) or page.index.row(i).len == 0) return styledText(w, c, page, i, spans, cursor);
    const parts = spans orelse c.alloc().alloc(ui.Span, page.index.row(i).len) catch @panic("OOM");
    const text = styledText(w, c, page, i, parts, cursor);
    const rendered = expressions.render(null, c.alloc(), page, i, text, parts, entries, cuts);
    if (spans) |out| rendered.mapSpans(out);
    return rendered.text;
}

fn styledText(w: *const W, c: *C, page: *const kuna.Snapshot, i: usize, spans: ?[]ui.Span, cursor: Cursor) []const u8 {
    const original = page.lines[i];
    var formats = w.listing.literals.row(page.request.address, i);
    const choices = w.union_choice.has(page.request.address);
    if (spans == null and !w.book.hasLabels() and formats.len == 0 and !choices) return original;
    const tokens = page.index.row(i);
    const foreground = cursor.page_id == page.generation;
    const selected = if (foreground) (Selection{ .token = cursor.token }).selected(page) else null;
    const mapped = foreground and cursor.token == null and (cursor.line == i or cursor.ambiguous) and page.sourceSlot(i, cursor.address) != null;
    const palette = w.theme.colors(w.dialog == .theme);
    var replacement: std.ArrayList(u8) = .empty;
    var start: usize = 0;
    var rewritten = false;
    var field: ?links.Link = null;
    for (tokens, 0..) |t, j| {
        const pos = page.index.starts[i] + j;
        var buf: literals.Buffer = undefined;
        const text = if (formats.len != 0 and formats[0].target.pos.token == j) blk: {
            const entry = formats[0];
            formats = formats[1..];
            break :blk entry.text(page, &buf, &w.listing.enums) orelse display(w, t);
        } else if (choices) displayAt(w, page, pos) else display(w, t);
        if (!rewritten and !eql(u8, text, t.text)) {
            rewritten = true;
            replacement.appendSlice(c.alloc(), original[0..start]) catch @panic("OOM");
        }
        if (rewritten) replacement.appendSlice(c.alloc(), text) catch @panic("OOM");
        if (spans) |parts| {
            const current = foreground and cursor.token == pos;
            const active = if (selected) |s| blk: {
                if (current) break :blk true;
                if (!t.is("field")) break :blk !s.is("field") and s.same(t);
                if (!s.is("field") or (!choices and !eql(u8, s.text, t.text))) break :blk false;
                if (field == null) field = links.displayed(w, page, cursor.token.?);
                const link = field orelse break :blk false;
                break :blk link.definition != null and link.matches(&page.index, pos, w.types.text, text);
            } else false;
            const candidate = mapped and cursor.ambiguous and t.address == cursor.address and t.local() and t.decl == null;
            const exact = current or candidate or (mapped and !cursor.ambiguous and t.address == cursor.address and (t.local() or t.is("function") or t.is("field") or t.data() != null));
            const tint = if (candidate) v.gold else palette.focus;
            parts[j] = .{ .start = @intCast(start), .end = @intCast(start + text.len), .color = if (active or candidate) tint else palette.color(t), .background = if (active or candidate) tint.alpha(0.18) else null, .underline = exact };
        }
        start += text.len;
    }
    return if (rewritten) replacement.items else if (tokens.len == 0 and i == 0 and w.cached(.pseudocode) == page) legacy(w, c, original) else original;
}

fn selectable(t: source.Token) bool {
    return t.local() or t.function != null or t.is("field") or t.is("global");
}

// 预览不折叠表达式，点击时按实际显示宽度取标记，再交给标签切换恢复。
pub fn previewLine(w: *const W, c: *C, page: *const kuna.Snapshot, i: usize, cursor: Cursor, focus_address: u64, clicked: bool) ?Cursor {
    const tokens = page.index.row(i);
    const visible = renderLine(w, c, page, i, cursor, false, w.expr_cast.row(page.request.address, i));
    const style = w.fonts.active.source.style();
    const box = ui.div(c).row().grow().itemsCenter();
    defer box.end();
    ui.richText(c, visible.text, if (tokens.len == 0) @import("pseudo_patch.zig").lineColors(c, visible.text) else visible.spans, style);
    if (!clicked) return null;
    const x = if (c.rects.get(box.id())) |r| c.input.mouse.x - r.x else -1;
    const part = hit(c, visible.text, visible.spans, x, style);
    const pos = if (part != null and tokens.len != 0) visible.token(part.?) else null;
    const target = if (pos) |j| tokens[j] else null;
    return .{
        .page_id = page.generation,
        .line = i,
        .address = mapping(page, i, if (target) |t| t.address orelse focus_address else focus_address) orelse focus_address,
        .token = if (target != null and selectable(target.?)) page.index.starts[i] + pos.? else null,
    };
}

pub fn castPreview(w: *const W, c: *C, page: *const kuna.Snapshot, i: usize, entries: []const casts.Entry) expressions.Line {
    return renderLine(w, c, page, i, .{}, false, entries);
}

// 分享保留折叠标记，仍使用源码中的 -> 运算符。
pub fn visibleText(w: *const W, c: *C, page: *const kuna.Snapshot, i: usize) []const u8 {
    if (w.listing.expressions.entries.items.len == 0) return lineText(w, c, page, i, null);
    return renderText(w, c, page, i, .{}, true, w.expr_cast.row(page.request.address, i)).text;
}

fn renderText(w: *const W, c: *C, page: *const kuna.Snapshot, i: usize, cursor: Cursor, fold: bool, entries: []const casts.Entry) expressions.Line {
    const n = page.index.row(i).len;
    const spans = c.alloc().alloc(ui.Span, @max(n, 1)) catch @panic("OOM");
    const text = styledText(w, c, page, i, spans[0..n], cursor);
    if (n == 0) spans[0] = .{ .start = 0, .end = @intCast(text.len) };
    return expressions.render(if (fold) &w.listing.expressions else null, c.alloc(), page, i, text, spans, entries, removals(w, c, page, i, entries));
}

fn renderLine(w: *const W, c: *C, page: *const kuna.Snapshot, i: usize, cursor: Cursor, fold: bool, entries: []const casts.Entry) expressions.Line {
    var line_view = renderText(w, c, page, i, cursor, fold, entries);
    const shaped = @import("pseudo_glyphs.zig").shape(c.alloc(), line_view.text, line_view.spans, w.fonts.active.source.style().family);
    line_view.text = shaped.str;
    line_view.spans = shaped.spans;
    line_view.arrows = shaped.arrows;
    return line_view;
}

pub fn line(w: *W, c: *C, page: *const kuna.Snapshot, i: usize, clicked: bool) bool {
    const tokens = page.index.row(i);
    const box = ui.div(c).row().grow().itemsCenter();
    const visible = renderLine(w, c, page, i, Cursor.capture(w), true, w.expr_cast.row(page.request.address, i));
    defer {
        box.end();
        @import("source_folds.zig").summary(w, c, page, i, visible.text);
    }
    const print_style = w.fonts.active.source.style();
    const spans = @import("pseudo_search.zig").highlight(w, c, page, i, visible);
    const plain = tokens.len == 0 and spans.ptr == visible.spans.ptr;
    ui.richText(c, visible.text, if (plain) @import("pseudo_patch.zig").lineColors(c, visible.text) else spans, print_style);
    @import("inline_notes.zig").draw(w, c, page, i);
    // 编辑时不弹出遮住输入框的符号预览，仍允许点击代码切换目标。
    if (!clicked and w.listing.comment.target != null) return false;
    const rect = c.rects.get(box.id());
    const over = rect != null and rect.?.contains(c.input.mouse) and w.dialog == null and (w.menu == null or clicked) and (tokens.len != 0 or visible.targets.len != 0);
    if (!clicked and !over) return false;
    if (over) c.wants_moves = true;
    const x = if (rect) |r| c.input.mouse.x - r.x else -1;
    const part = hit(c, visible.text, visible.spans, x, print_style);
    var cast: ?casts.Hit = null;
    var caret_column: usize = if (x < 0) 0 else page.lines[i].len;
    if (part) |index| {
        if (over and visible.marker(index) != null) c.cursor = .hand;
        if (clicked) {
            if (visible.marker(index)) |marker| {
                if (w.menu) |*menu| {
                    menu.expression = marker;
                } else {
                    focus(w);
                    expressions.toggle(w, marker);
                    return false;
                }
            } else if (visible.column(c, page, i, index, x, print_style)) |column| {
                caret_column = column;
                const text = page.lines[i];
                const paren = column < text.len and (text[column] == '(' or text[column] == ')');
                if (tokens.len != 0 and tokens[visible.token(index).?].local()) cast = .{ .generation = page.generation, .line = i, .column = column };
                if (w.menu != null or paren) {
                    const group = expressions.Target.at(c.alloc(), page, i, column);
                    if (w.menu) |*menu| menu.expression = group;
                    if (tokens.len != 0 and paren and group != null) cast = .{ .generation = page.generation, .line = i, .column = group.?.open };
                }
            }
        }
    }
    const pos = if (part != null and tokens.len != 0) visible.token(part.?) else null;
    const target = if (pos) |idx| tokens[idx] else null;
    if (over and w.menu == null) if (target) |t| {
        if (t.local() or t.function != null or t.is("function") or t.is("field") or t.data() != null) {
            @import("preview.zig").symbol(w, c, box, page, i, page.index.starts[i] + pos.?);
        }
    };
    if (!clicked) return false;
    // 类型转换可能定位到整个括号组，编辑仍保留实际点击的源码列。
    w.source = .{ .cast = cast, .caret = .{ .generation = page.generation, .line = i, .column = caret_column } };
    if (target) |t| {
        if (selectable(t)) {
            w.source.token = page.index.starts[i] + pos.?;
        } else if (literals.Target.at(page, i, pos.?)) |literal| {
            if (w.menu) |*menu| menu.literal = literal;
            var column: usize = 0;
            for (tokens[0..pos.?]) |prior| column += prior.text.len;
            w.source.cast = .{ .generation = page.generation, .line = i, .column = column };
        }
    }
    selectLine(w, page, i, if (target) |t| t.address else null);
    return c.input.click_count == 2 and w.source.token != null;
}

pub fn mapping(page: *const kuna.Snapshot, i: usize, preferred: ?u64) ?u64 {
    const addresses = page.sourceAddresses(i);
    if (addresses.len == 0) return null;
    if (preferred) |addr| if (page.sourceSlot(i, addr) != null) return addr;
    return addresses[0];
}

pub fn jumpToken(w: *W, page: *const kuna.Snapshot, i: usize, token: usize) void {
    selectLine(w, page, i, page.index.tokens[token].address);
    w.source = .{ .token = token, .reveal = i };
}

pub fn selectLine(w: *W, page: *const kuna.Snapshot, i: usize, preferred: ?u64) void {
    if (mapping(page, i, preferred)) |addr| {
        w.panels.pick(w, .pseudocode, addr);
    } else {
        // 无映射行只移动源码光标，保留导航地址。
        focus(w);
    }
    w.panels.last_code = w.selected_address;
    w.panels.code_line = i;
}

fn focus(w: *W) void {
    if (w.current.kind == .pseudocode) return;
    w.current.kind = .pseudocode;
    w.history[w.cursor].kind = .pseudocode;
}

pub fn follow(w: *W) void {
    const page = w.cached(.pseudocode) orelse return;
    const t = w.source.selected(page) orelse return;
    if (t.data()) |addr| {
        if (!globals.locate(w, addr, "")) globals.bytes(w, addr);
        return;
    }
    if (t.is("field")) {
        if (links.displayed(w, page, w.source.token.?)) |link| {
            if (link.structure() != null) return w.openDialog(.structures);
        }
        return w.openDialog(.fields);
    }
    if (t.function) |addr| {
        if (addr == w.current.address) return w.openAt(addr, .assembly);
        return w.openAt(addr, .pseudocode);
    }
    if (page.index.localFor(t)) |local| return jumpToken(w, page, local.line, local.token);
    const decl = page.index.declaration(t) orelse return;
    for (page.index.starts[1..], 0..) |end, i| {
        if (end > decl) return jumpToken(w, page, i, decl);
    }
}

pub fn refs(w: *W) void {
    if (w.page()) |page| {
        if (w.source.selected(page)) |t| {
            if (t.data()) |addr| return w.openAt(addr, .references);
            if (t.is("global")) return;
            if (t.local()) return w.openDialog(.usages);
            if (t.is("field")) return w.openDialog(.fields);
            if (t.function) |addr| return w.openAt(addr, .references);
        }
    }
    w.switchTo(.references);
}

pub fn cycle(w: *W, forward: bool) void {
    const page = w.cached(.pseudocode) orelse return;
    const i = w.panels.code_line orelse return;
    const addresses = page.sourceAddresses(i);
    if (addresses.len < 2) return;
    const current = page.sourceSlot(i, w.selected_address) orelse return;
    const next = if (forward) (current + 1) % addresses.len else (current + addresses.len - 1) % addresses.len;
    w.source = .{ .reveal = i };
    w.panels.pick(w, .pseudocode, addresses[next]);
    const cursor = Cursor.resolve(page, w.selected_address);
    if (cursor.line == i) w.source.token = cursor.token;
    w.source.ambiguous = cursor.ambiguous;
    w.panels.last_code = w.selected_address;
}

pub fn begin(w: *W, rename: bool) void {
    if (!rename and globals.addressOf(w) != null) return w.openDialog(.global_type);
    if (w.current.kind != .pseudocode) {
        if (rename) w.openDialog(.rename);
        return;
    }
    if (!w.canAnnotate()) return;
    const page = w.page().?;
    if (w.source.selected(page)) |t| {
        if (t.is("global") and !rename) return;
        if (rename and t.is("field")) return w.openDialog(.rename_field);
        if (t.local()) {
            if (!rename) return w.openDialog(.retype);
            w.openDialog(.variable);
            w.input.set(t.text);
            w.input.want_selection = .{ 0, w.input.text().len };
            return;
        }
    }
    if (rename) return w.openDialog(.rename);
    w.openDialog(.signature);
    w.prototype.open(w, page);
}

pub fn nameTaken(page: *const kuna.Snapshot, value: []const u8) bool {
    for (page.index.tokens) |other| {
        if ((other.local() or other.is("function")) and eql(u8, other.text, value)) return true;
    }
    return false;
}

fn submit(w: *W, c: *C, page: *const kuna.Snapshot) ?[]const u8 {
    const edits = page.request.edits;
    if (edits.len >= source.limit) return "本函数已有 64 条修改，请先撤销或恢复。";
    const value = if (w.dialog == .signature) @import("prototype.zig").value(w.input.text()) else std.mem.trim(u8, w.input.text(), " \t");
    const t = w.source.selected(page);
    var edit: source.Edit = .{ .kind = .prototype, .value = value };
    if (w.dialog != .signature) {
        const target = t orelse return "请先选择局部变量或参数。";
        edit.kind = if (w.dialog == .variable) .name else .type;
        edit.target = target.text;
        edit.parameter = target.is("parameter");
        if (edit.kind == .name) {
            if (eql(u8, target.text, value)) return "请输入新名称。";
            if (nameTaken(page, value)) return "该名称已被使用。";
            if (!edit.parameter and @import("local_rewrite.zig").linked(edits, edit.target)) edit.kind = .local_name;
        }
    } else if (w.prototype.problem) |problem| return problem;
    if (!edit.valid()) return if (edit.kind == .name) "请使用合法的 C 标识符，最多 128 字节。" else "请输入单行 C 声明，最多 1024 字节。";
    const next = c.alloc().alloc(source.Edit, edits.len + 1) catch @panic("OOM");
    @memcpy(next[0..edits.len], edits);
    next[edits.len] = edit;
    w.recompile(next);
    return null;
}

pub fn dialog(w: *W, c: *C) void {
    const page = w.cached(.pseudocode) orelse return w.dismiss(c);
    const signature = w.dialog == .signature;
    const submitted = switch (w.dialog.?) {
        .signature => w.prototype.view(w, c, page),
        .retype => w.type_picker.view(w, c, page),
        .variable => blk: {
            const field = ui.textField(c, &w.input, .{ .width = .fill, .mono = true });
            if (field.changed) w.dialog_error = null;
            ui.text(c, w.dialog_error orelse "只修改当前函数内的变量，字符串常量不受影响。", .{ .size = 13, .color = if (w.dialog_error != null) v.red else v.muted, .wrap = true });
            break :blk field.submitted;
        },
        else => unreachable,
    };
    const row = ui.div(c).row().wFull().itemsCenter().gap(8).pt(6);
    defer row.end();
    if (page.request.edits.len > 0 and v.button(c, "", "恢复整个函数", "", false)) {
        w.recompile(&.{});
        return w.dismiss(c);
    }
    v.space(c);
    if (v.button(c, "", "重新反编译", if (c.size.w >= 460) "Enter" else "", true) or submitted) {
        w.dialog_error = submit(w, c, page);
        if (w.dialog_error == null) return w.dismiss(c);
        if (signature) w.prototype.focus(w) else w.input.focus();
    }
}

pub fn footer(w: *W, c: *C, page: *const kuna.Snapshot, width: f32) void {
    v.rule(c);
    const area = ui.div(c).column().wFull().px(10).py(5).bg(v.panel);
    defer area.end();
    const t = w.source.selected(page);
    const local = t != null and t.?.local();
    const member = t != null and t.?.is("field");
    const global = t != null and t.?.is("global");
    const data = if (t) |token| token.data() else null;
    const named = data != null and w.explorer.by_address.contains(data.?);
    const link = if (member) links.displayed(w, page, w.source.token.?) else null;
    const union_member = link != null and link.?.definition != null and link.?.definition.?.is_union;
    const small = width < 620;
    const row = ui.div(c).row().wFull().h(34).itemsCenter().gap(6);
    const label = ui.div(c).row().grow().clip().itemsCenter().gap(7);
    if (w.arm_edit.patches.method(page.request.address) != null) {
        if (action(c, if (small) "已修改" else "已修改 · 查看方法", w.keys.hint(.pseudo_patch), true)) w.openDialog(.pseudo_patch);
    }
    if (t) |token| {
        if (!small and local) v.mono(c, page.index.typeOf(token), 12, v.purple);
        if (data) |addr| {
            const kind = @import("global_types.zig").get(w, addr);
            if (!small and kind.len != 0) v.mono(c, kind, 12, v.purple);
            v.mono(c, c.print("0x{x}", .{addr}), 12, v.blue);
        } else if (global) v.text(c, "无数据地址", 12, v.muted);
        if (member) v.mono(c, if (link) |field| field.owner else "类型未知", 12, v.purple);
        v.mono(c, if (link) |field| field.name else display(w, token), 13, v.gold);
    } else if (w.source.ambiguous) {
        v.text(c, if (small) "多个变量" else "多个变量 · 点击金色标记选择", 12, v.gold);
    } else if (page.index.tokens.len == 0) {
        v.text(c, "仅行定位", 12, v.muted);
    } else v.text(c, if (small) "选择变量" else "点击变量编辑，双击符号跟随", 12, v.muted);
    label.end();
    const mapping_info = if (w.panels.code_line) |i| blk: {
        const idx = page.sourceSlot(i, w.selected_address) orelse break :blk null;
        break :blk .{ .count = page.sourceAddresses(i).len, .slot = idx };
    } else null;
    if (!small) if (mapping_info) |m| addressBar(w, c, m.count, m.slot);
    if (!w.busy() and w.database == null) {
        if (data != null and w.current.kind == .pseudocode and action(c, "使用位置", w.keys.hint(.usages), true)) {
            focus(w);
            w.openDialog(.usages);
        }
        if (local and action(c, "使用位置", w.keys.hint(.refs), small)) {
            focus(w);
            refs(w);
        }
        const callee = w.current.kind == .pseudocode and t != null and t.?.function != null and t.?.function != w.current.address and @import("alias.zig").available(w);
        if (union_member and action(c, "选择成员", w.keys.hint(.union_choice), small)) {
            focus(w);
            @import("union_choice.zig").open(w);
        }
        if ((local or (member and !union_member) or callee or (named and !small)) and action(c, if (member) "字段改名" else "改名", w.keys.hint(.rename), small)) {
            focus(w);
            begin(w, true);
        }
        if (link != null and link.?.structure() != null and action(c, "字段定义", w.keys.hint(.follow), small)) {
            focus(w);
            w.source.pending_follow = true;
        }
        if (member and action(c, "字段引用", w.keys.hint(.fields), small)) {
            focus(w);
            w.openDialog(.fields);
        }
        if (t != null and !local and !member and (!global or data != null) and action(c, if (named) "定义" else "跟随", w.keys.hint(.follow), small)) {
            focus(w);
            w.source.pending_follow = true;
        }
        if (!member and (!global or named) and action(c, if (local or named) "类型" else "签名", w.keys.hint(.retype), small)) {
            focus(w);
            begin(w, false);
        }
        const history = @import("edit_history.zig");
        if (page.request.edits.len > 0 and history.available(w, false) and action(c, "撤销", w.keys.hint(.undo), small)) {
            focus(w);
            history.run(w, false);
        }
        if (history.available(w, true) and action(c, "重做", w.keys.hint(.redo), true)) {
            focus(w);
            history.run(w, true);
        }
        if (w.source_diff.available(page.request.address) and action(c, "差异", w.keys.hint(.source_diff), true)) w.openDialog(.source_diff);
    }
    row.end();
    if (small) if (mapping_info) |m| {
        const details = ui.div(c).row().wFull().h(30).itemsCenter().gap(6);
        defer details.end();
        addressBar(w, c, m.count, m.slot);
    };
}

fn addressBar(w: *W, c: *C, count: usize, idx: usize) void {
    v.mono(c, c.print("0x{x}", .{w.selected_address}), 12, v.muted);
    if (count > 1) {
        if (v.tool(c, "chevron.left", w.keys.tip(c, "上一条映射指令", .previous_mapping), true)) cycle(w, false);
        v.mono(c, c.print("{d}/{d}", .{ idx + 1, count }), 12, v.muted);
        if (v.tool(c, "chevron.right", w.keys.tip(c, "下一条映射指令", .next_mapping), true)) cycle(w, true);
    }
}

fn action(c: *C, title: []const u8, key: []const u8, small: bool) bool {
    ui.key(c, title);
    const btn = ui.div(c).row().h(28).px(7).gap(6).itemsCenter().rounded(4).hover(v.hover).control().tooltip(key, .{});
    c.addA11y(btn.index, .button, title, key, false, true);
    defer btn.end();
    v.text(c, title, 12, v.ink);
    if (!small) v.mono(c, key, 11, v.muted);
    return btn.clicked();
}
