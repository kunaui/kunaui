const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const W = @import("workspace.zig").Workspace;
const Page = kuna.Snapshot;
const adrl = @import("adrl.zig");
const v = @import("style.zig");

// 光标按可见行移动，复制时还原折叠区的完整范围。
pub const Range = struct {
    first: usize,
    end: usize,

    pub fn contains(r: Range, i: usize) bool {
        return i >= r.first and i < r.end;
    }
};

const Rows = struct {
    page: *const Page,
    pairs: adrl.Index,
    count: usize,

    fn init(w: *const W, page: *const Page) Rows {
        const pairs = adrl.index(w, page);
        return .{
            .page = page,
            .pairs = pairs,
            .count = switch (page.request.kind) {
                .pseudocode => page.folds.count,
                .assembly => page.instructions.len - pairs.pairs.len,
                else => 0,
            },
        };
    }

    fn original(rows: Rows, row: usize) usize {
        if (row == rows.count) return rows.page.count();
        return if (rows.page.request.kind == .pseudocode) rows.page.folds.original(row) else rows.pairs.original(row);
    }

    fn cursor(rows: Rows, w: *const W) ?usize {
        if (w.current.kind != rows.page.request.kind) return null;
        if (w.current.kind == .pseudocode) {
            const i = w.panels.code_line orelse return null;
            return if (i < rows.page.lines.len) rows.page.folds.visual(i) else null;
        }
        return rows.pairs.visual(rows.page.instructionAt(w.selected_address) orelse return null);
    }
};

const text = @import("asm_text.zig");
const data_listing = @import("data_listing.zig");
const Drag = struct { page: usize, start: usize, moved: bool = false, next: f64 = 0, horizontal: ?text.Drag = null };
const Selection = struct { page: usize, count: usize, anchor: usize, head: usize, revision: usize, slice: ?text.Slice = null };

pub const State = struct {
    comment: @import("asm_comment.zig").State = .{},
    functions: @import("function_nav.zig").State = .{},
    literals: @import("literal_format.zig").State = .{},
    enums: @import("enum_display.zig").State = .{},
    expressions: @import("expr_folds.zig").State = .{},
    register: [8]u8 = undefined,
    sidebar: bool = false,
    data_lines: bool = true,
    released_drag: bool = false,
    selection: ?Selection = null,
    drag: ?Drag = null,

    pub fn deinit(s: *State, a: std.mem.Allocator) void {
        s.comment.deinit();
        s.literals.deinit(a);
        s.enums.deinit(a);
        s.expressions.deinit(a);
    }

    pub fn clear(s: *State) void {
        s.sidebar = false;
        s.drag = null;
        s.selection = null;
    }
};

fn valid(w: *const W, rows: Rows) ?Selection {
    const sel = w.listing.selection orelse return null;
    if (rows.page.request.kind == .assembly and sel.revision != w.data_defs.revision) return null;
    if (sel.page != @intFromPtr(rows.page) or sel.count != rows.count or rows.count == 0 or rows.cursor(w) != sel.head) return null;
    return sel;
}

pub fn range(w: *const W, page: *const Page) ?Range {
    if (w.listing.selection == null) return null;
    const rows = Rows.init(w, page);
    const s = valid(w, rows) orelse return null;
    return .{ .first = rows.original(@min(s.anchor, s.head)), .end = rows.original(@max(s.anchor, s.head) + 1) };
}

pub fn partial(w: *const W, page: *const Page) ?text.Slice {
    if (w.listing.selection == null or w.listing.selection.?.slice == null) return null;
    return (valid(w, Rows.init(w, page)) orelse return null).slice;
}

pub fn capture(w: *W, c: *ui.Context, page: *const Page, row: usize, bytes: bool) ?*text.Drag {
    if (!c.input.pressed) return null;
    const d = if (w.listing.drag) |*d| d else return null;
    if (d.page != @intFromPtr(page) or d.start != row) return null;
    d.horizontal = .{ .start = c.input.mouse.x, .bytes = bytes };
    return &d.horizontal.?;
}

fn extend(w: *W, c: *ui.Context, rows: Rows, anchor: usize, head: usize, reveal: bool) void {
    const i = rows.original(head);
    const page = rows.page;
    c.focusId(0);
    w.operand = null;
    w.register_name = "";
    if (page.request.kind == .assembly) {
        w.selected_line = i;
        w.panels.pick(w, .assembly, page.instructions[i].address);
        w.reveal_instruction = reveal;
    } else {
        w.source = .{ .reveal = if (reveal) i else null };
        @import("pseudocode.zig").selectLine(w, page, i, null);
    }
    w.listing.sidebar = false;
    w.listing.selection = .{ .page = @intFromPtr(page), .count = rows.count, .anchor = anchor, .head = head, .revision = w.data_defs.revision };
    c.changed = true;
}

pub fn sync(w: *W, c: *ui.Context) void {
    const state = &w.listing;
    state.released_drag = false;
    if (state.drag != null and !c.input.down and !c.input.released) state.drag = null;
    if (state.selection == null) return;
    const page = w.page() orelse return state.clear();
    if (valid(w, Rows.init(w, page)) == null) state.selection = null;
}

pub fn handle(w: *W, c: *ui.Context) bool {
    const page = w.page() orelse return false;
    const rows = Rows.init(w, page);
    if (rows.count == 0) return false;
    const s = valid(w, rows);
    if ((s != null or w.listing.drag != null) and @import("commands.zig").pressed(c, w.keys.get(.back))) {
        w.listing.clear();
        return true;
    }
    const raw_all = c.input.ctrl and !c.input.alt and !c.input.shift and std.ascii.eqlIgnoreCase(c.input.chars, "a");
    if (c.shortcut(.{ .key = 'a', .ctrl = true }) or raw_all) {
        c.input.chars = "";
        if (w.listing.sidebar and w.multi.count() != 0 and !w.layouts.hidden and !w.show_notes and @import("side_panel.zig").available(w, c) >= 740) {
            w.multi.selectAll(w, c);
        } else extend(w, c, rows, 0, rows.count - 1, false);
        return true;
    }
    inline for (.{ .up, .down }) |dir| {
        const raw = c.input.key == dir and c.input.shift and !c.input.ctrl and !c.input.alt and !c.input.cmd;
        if (c.shortcut(.{ .key = @field(ui.Shortcut, @tagName(dir)), .shift = true }) or raw) {
            c.input.key = null;
            const at = rows.cursor(w) orelse 0;
            const head = if (dir == .up) at -| 1 else @min(rows.count - 1, at + 1);
            extend(w, c, rows, if (s) |sel| sel.anchor else at, head, true);
            return true;
        }
    }
    return false;
}

// 拖至视口之外时继续逐行滚动。普通按下仍留给词元与双击跳转。
pub fn drag(w: *W, c: *ui.Context, page: *const Page, rect: ui.Rect, id: u64, height: f32) ?f32 {
    const d = if (w.listing.drag) |*d| d else return null;
    if (d.page != @intFromPtr(page)) return null;
    defer if (!c.input.down) {
        w.listing.drag = null;
    };
    if (c.input.pointer_cancelled or (!c.input.down and !c.input.released) or w.dialog != null or w.menu != null or rect.h <= 0) {
        w.listing.drag = null;
        return null;
    }
    const rows = Rows.init(w, page);
    if (d.start >= rows.count) return null;
    const y = c.input.mouse.y - rect.y;
    const limit = ui.scrollMax(c, id);
    var top = std.math.clamp(ui.scrollOffset(c, id, .y), 0, limit);
    const up = y < 0 and top > 0;
    if (c.input.down and (up or (y >= rect.h and top < limit))) {
        if (c.time >= d.next) {
            top = std.math.clamp(if (up) top - height else top + height, 0, limit);
            d.next = c.time + 0.055;
        }
        c.frameIn(@floatCast(d.next - c.time));
    }
    const row: usize = @intFromFloat((top + std.math.clamp(y, 0, @max(0, rect.h - 1))) / height);
    const base = if (page.request.kind == .assembly) w.linear.origin else 0;
    const head = @min(row -| base, rows.count - 1);
    const slice = if (head == d.start and d.horizontal != null)
        d.horizontal.?.select(c, data_listing.row(w, c, rows.pairs.instruction(page, rows.original(head))).ins, w.fonts.active.assembly.style())
    else
        null;
    if (!d.moved and head == d.start and slice == null) return null;
    if (!d.moved or valid(w, rows) == null or rows.cursor(w) != head) extend(w, c, rows, d.start, head, false);
    d.moved = true;
    w.listing.released_drag = c.input.released;
    if (d.horizontal != null and head == d.start and slice == null) {
        w.listing.selection = null;
    } else if (w.listing.selection) |*sel| sel.slice = slice;
    return top;
}

pub fn click(w: *W, c: *ui.Context, page: *const Page, row: usize, line: anytype, secondary: bool) bool {
    const hit = line.interaction();
    if (page.request.kind == .references) return hit.clicked;
    if (c.input.pressed and hit.pressed and !c.right_press and c.input.button == .left) {
        w.listing.drag = .{ .page = @intFromPtr(page), .start = row };
    }
    if (!secondary and (!hit.clicked or w.listing.released_drag)) return false;
    const rows = Rows.init(w, page);
    if (secondary) {
        if (range(w, page)) |r| if (r.contains(rows.original(row))) return false;
    } else if (c.input.shift) {
        const anchor = if (valid(w, rows)) |s| s.anchor else rows.cursor(w) orelse row;
        extend(w, c, rows, anchor, row, false);
        return false;
    }
    w.listing.clear();
    return true;
}

pub fn footer(w: *W, c: *ui.Context, page: *const Page, width: f32) bool {
    const r = range(w, page) orelse return false;
    const s = w.listing.selection.?;
    const n = @max(s.anchor, s.head) - @min(s.anchor, s.head) + 1;
    v.rule(c);
    const bar = ui.div(c).row().h(36).wFull().px(10).gap(10).itemsCenter().bg(v.panel).clip();
    defer bar.end();
    if (s.slice) |chars| {
        const displayed = data_listing.row(w, c, adrl.index(w, page).instruction(page, r.first));
        const str = chars.text(c, displayed.ins);
        v.text(c, c.print("已选 {d} 字符", .{std.unicode.utf8CountCodepoints(str) catch str.len}), 13, v.accent);
        if (width > 450) {
            const preview = ui.div(c).row().w(0).grow().clip();
            ui.text(c, str, .{ .size = 12, .mono = true, .color = v.muted, .truncate = .ellipsis });
            preview.end();
        }
    } else v.text(c, c.print("已选 {d} 行", .{n}), 13, v.accent);
    if (width > 450 and s.slice == null) {
        if (page.request.kind == .assembly) {
            v.mono(c, c.print("0x{x} – 0x{x}", .{ page.instructions[r.first].address, page.instructions[r.end - 1].address }), 12, v.muted);
        } else v.mono(c, c.print("L{d} – L{d}", .{ r.first + 1, r.end }), 12, v.muted);
        if (r.end - r.first > n) v.text(c, if (page.request.kind == .assembly) "含合并指令" else "含折叠正文", 12, v.muted);
    }
    v.space(c);
    if (v.button(c, "", "复制选区", if (width > 350) w.keys.hint(.copy) else "", false)) @import("analysis.zig").copy(w, c);
    if (v.tool(c, "xmark", "取消选择  Esc", true)) w.listing.clear();
    return true;
}
