const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const Snapshot = @import("kuna.zig").Snapshot;
const bookmarks = @import("bookmarks.zig");
const Note = @import("notes.zig").Note;
const v = @import("style.zig");

const Line = struct {
    target: ?Note = null,
    count: usize = 0,
    marked: usize = 0,

    fn resolve(w: *const W, page: *const Snapshot, i: usize) Line {
        const addresses = page.sourceAddresses(i);
        if (addresses.len == 0) return .{};
        if (w.book.rows.items.len == 0) {
            const addr = if (w.panels.code_line == i and page.sourceSlot(i, w.selected_address) != null) w.selected_address else addresses[0];
            return .{ .count = addresses.len, .target = w.book.at(addr) };
        }
        var result: Line = .{ .count = addresses.len };
        var selected = false;
        for (addresses, 0..) |addr, slot| {
            const n = w.book.at(addr);
            const marked = n.marked and !n.data;
            if (marked) result.marked += 1;
            if (w.panels.code_line == i and w.selected_address == addr) {
                result.target = n;
                selected = true;
            } else if (!selected and (slot == 0 or marked)) result.target = n;
        }
        // 优先用光标所在指令。未选中时可以撤销唯一书签，不能猜测要删哪一个。
        if (!selected and result.marked > 1) result.target = null;
        return result;
    }

    fn editable(line: Line, w: *const W) bool {
        const n = line.target orelse return false;
        return !w.busy() and w.database == null and !n.data;
    }

    fn change(line: Line, w: *W) void {
        if (!line.editable(w)) return;
        var note = line.target.?;
        if (note.alias.len == 0) note.owner = w.current.address;
        bookmarks.set(w, note, if (note.marked) null else "");
    }

    fn hint(line: Line, w: *const W, c: *ui.Context) []const u8 {
        if (line.count == 0) return "此行没有指令映射，无法设置行书签";
        const mappings = if (line.count > 1) c.print("\n{d} 条映射 · {d} 个书签 · 选中正文后用 {s} / {s} 切换", .{
            line.count,
            line.marked,
            w.keys.hint(.previous_mapping),
            w.keys.hint(.next_mapping),
        }) else "";
        const n = line.target orelse return c.print("本行有多个书签，请先选择指令{s}", .{mappings});
        if (n.data) return "此地址已有数据标注，无法设置行书签";
        const action = if (!line.editable(w)) "暂时无法编辑" else if (n.marked) "移除行书签" else "添加行书签";
        const label = if (n.label.len > 0) c.print("\n{s}", .{n.label}) else "";
        return c.print("{s}  0x{x}  ·  {s}{s}{s}\n仅作标记，不会暂停执行", .{ action, n.address, w.keys.hint(.line_mark), label, mappings });
    }
};

fn current(w: *const W) Line {
    if (w.current.kind != .pseudocode or w.show_list) return .{};
    const page = w.page() orelse return .{};
    return Line.resolve(w, page, w.panels.code_line orelse return .{});
}

pub fn available(w: *const W) bool {
    return current(w).editable(w);
}

pub fn toggle(w: *W) void {
    current(w).change(w);
}

// 折叠提示只查隐藏行，块首的书签由行号单独显示。
pub fn hiddenMarked(w: *const W, page: *const Snapshot, i: usize) bool {
    const notes = w.book.rows.items;
    if (notes.len == 0) return false;
    const last = i + page.folds.hidden(i);
    const mappings = page.mappingsIn(i + 1, last);
    if (mappings.len < notes.len) {
        for (mappings) |mapping| {
            for (mapping.addresses) |addr| {
                const n = w.book.at(addr);
                if (n.marked and !n.data) return true;
            }
        }
    } else {
        for (notes) |n| {
            if (!n.marked or n.data) continue;
            for (page.sourceLinks(n.address)) |link| {
                if (link.line > last) break;
                if (link.line > i) return true;
            }
        }
    }
    return false;
}

pub fn number(w: *W, c: *ui.Context, page: *const Snapshot, i: usize, color: ui.Color, height: f32) bool {
    const line = Line.resolve(w, page, i);
    const box = ui.div(c).row().size(41, height).itemsCenter().justifyEnd().rounded(4).clip().control();
    defer box.end();
    const hover = box.hovered();
    if (hover) _ = box.tooltip(line.hint(w, c), .{});
    const enabled = line.editable(w);
    if (enabled) _ = box.hover(v.hover);
    if (line.marked != 0 or (hover and enabled)) {
        const active = if (line.target) |n| n.marked and !n.data else false;
        const ink = if (active) v.red else if (line.marked != 0) v.gold else v.red.alpha(0.45);
        ui.div(c).absolute().offset(1, (height - 9) / 2).size(9, 9).rounded(5).bg(ink).end();
    }
    v.mono(c, c.print("{d: >4}", .{i + 1}), if (i >= 99999) 8 else if (i >= 9999) 10 else 12, color);
    if (!box.clicked()) return false;
    line.change(w);
    return true;
}
