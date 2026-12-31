const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const Span = @import("calls.zig").Span;
const v = @import("style.zig");

pub const Query = struct {
    text: []const u8,
    hex: bool,
    padded: ?u64,

    pub fn init(raw: []const u8) Query {
        const text = std.mem.trim(u8, raw, " \t\r\n");
        const digits = if (std.ascii.startsWithIgnoreCase(text, "0x")) text[2..] else text;
        const hex = for (digits) |ch| {
            if (!std.ascii.isHex(ch)) break false;
        } else true;
        const padded = if (hex and digits.len > 1 and digits[0] == '0') std.fmt.parseInt(u64, digits, 16) catch null else null;
        return .{ .text = text, .hex = hex, .padded = padded };
    }

    fn contains(q: Query, value: []const u8) bool {
        return std.ascii.findIgnoreCase(value, q.text) != null;
    }

    fn address(q: Query, va: u64) bool {
        if (q.padded == va) return true;
        var buf: [18]u8 = undefined;
        return q.contains(std.fmt.bufPrint(&buf, "0x{x}", .{va}) catch unreachable);
    }

    // 按整条调用边筛选，保留同一对函数的全部调用点。
    pub fn matches(q: Query, w: *const W, sites: Span, incoming: bool) bool {
        const calls = w.calls.source[sites.start..][0..sites.len];
        const va = if (incoming) calls[0].from else calls[0].to;
        if (q.contains(w.book.at(va).alias) or w.book.managed.matching(va, q.text) != null) return true;
        if (w.calls.nodes.getPtr(va).?.symbol) |i| {
            if (q.contains(w.functions()[i].name)) return true;
        } else {
            var buf: [20]u8 = undefined;
            if (q.contains(std.fmt.bufPrint(&buf, "sub_{x}", .{va}) catch unreachable)) return true;
        }
        if (!q.hex) return false;
        if (q.address(va)) return true;
        for (calls) |call| if (q.address(call.site)) return true;
        return false;
    }
};

pub const Filter = struct {
    input: ui.TextBuffer = .{},
    dirty: bool = true,
    tree: bool = false,
    callers: std.ArrayList(usize) = .empty,
    callees: std.ArrayList(usize) = .empty,
    recursive: bool = false,

    pub fn deinit(f: *Filter, a: std.mem.Allocator) void {
        f.input.deinit();
        f.callers.deinit(a);
        f.callees.deinit(a);
    }

    pub fn field(f: *Filter, w: *W, c: *ui.Context, wide: bool) void {
        if (wide) ui.icon(c, "magnifyingglass", .{ .size = 15, .color = v.muted });
        if (f.tree != w.calls.show_tree or f.input.want_caret != null) f.dirty = true;
        f.tree = w.calls.show_tree;
        const field_box = ui.div(c).row().w(0).grow().clip();
        const event = ui.textField(c, &f.input, .{
            .label = "筛选调用关系",
            .placeholder = "函数名、别名、地址或调用点",
            .width = .fill,
            .size = 13,
            .select_all_on_focus = true,
        });
        field_box.end();
        if (event.changed) f.dirty = true;
        if (event.submitted) c.focusId(0);
        if (f.input.text().len != 0 and v.button(c, "", "清除", "", false)) {
            f.input.clear();
            f.input.focus();
            f.dirty = true;
        }
        if (w.calls.show_tree) v.text(c, "已展开范围", 12, v.muted);
        if (wide) v.keycap(c, w.keys.hint(.filter));
    }

    pub fn query(f: *const Filter) ?Query {
        const q = Query.init(f.input.text());
        return if (q.text.len == 0) null else q;
    }

    pub fn scan(f: *Filter, w: *const W, q: Query, span: Span, incoming: bool) void {
        const indices = if (incoming) &f.callers else &f.callees;
        indices.clearRetainingCapacity();
        for (w.calls.links[span.start..][0..span.len], 0..) |sites, i| {
            if (q.matches(w, sites, incoming)) indices.append(w.engine.gpa, i) catch @panic("OOM");
        }
    }
};
