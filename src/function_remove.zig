const std = @import("std");
const ui = @import("nanoui").ui;
const workspace = @import("workspace.zig");
const W = workspace.Workspace;
const v = @import("style.zig");

pub fn available(w: *const W) bool {
    if (w.current.symbol == null or w.busy() or w.database != null or w.db_diff.job != null) return false;
    return switch (w.current.kind) {
        .assembly, .hex, .pseudocode, .graph => true,
        else => false,
    };
}

fn remap(loc: *workspace.Location, index: usize) void {
    const i = loc.symbol orelse return;
    if (i == index) loc.symbol = null else if (i > index) loc.symbol = i - 1;
}

fn shrink(a: std.mem.Allocator, items: *[]u8, reserve: *@import("function_append.zig").Reserve, index: usize) void {
    if (items.len == 0) return;
    if (items.len == 1) return reserve.clear(a, items);
    std.mem.copyForwards(u8, items.*[index..], items.*[index + 1 ..]);
    items.len -= 1;
    reserve.spare += 1;
}

fn remove(w: *W) void {
    const index = w.current.symbol.?;
    const address = w.current.address;
    const inv = w.inventory.?;
    const a = w.engine.gpa;
    if (w.auto.running) w.cancel();
    w.linear.stop();
    const entries = w.bounds.functions orelse inv.arena.allocator().dupe(@import("kuna.zig").Function, inv.functions) catch @panic("OOM");
    std.mem.copyForwards(@import("kuna.zig").Function, entries[index..], entries[index + 1 ..]);
    w.bounds.functions = entries[0 .. entries.len - 1];
    inv.functions = w.bounds.functions.?;
    if (w.pages.store) |s| s.functions = null;
    // 地址仍然有效，历史与缓存不跟随函数一起删除。
    for (w.history[0..w.length]) |*loc| remap(loc, index);
    for (w.tabs.entries[0..w.tabs.len]) |tab| for (tab.history) |*loc| remap(loc, index);
    remap(&w.current, index);
    w.current.focus = w.selected_address;
    w.current.byte = w.panels.byte;
    w.history[w.cursor] = w.current;
    shrink(a, &w.groups.members, &w.groups.reserve, index);
    shrink(a, &w.review.marks, &w.review.reserve, index);
    shrink(a, &w.colors.marks, &w.colors.reserve, index);
    w.review.matched = null;
    _ = w.multi.escape();
    w.find.pages = null;
    w.find.hits.clearRetainingCapacity();
    w.paths.page = null;
    const tree = w.calls.show_tree;
    w.calls.reset(a);
    w.calls.show_tree = tree;
    w.map.deinit(a);
    w.linear.dirty = true;
    w.linear.last_id = null;
    w.tabs.clearViewports();
    if (index == w.auto.entry) {
        w.auto.deinit(a);
        w.auto = .init(w, true);
    } else if (index < w.auto.entry) w.auto.entry -= 1;
    const active = w.groups.tree.active;
    if (!active and w.groups.tree.closed.items.len > 0) {
        w.groups.tree.active = true;
        w.groups.tree.prepare(w);
        w.groups.tree.active = false;
    }
    w.filter();
    w.saved = false;
    w.book.dirty = true;
    w.recovery.changed();
    w.output.add(w, false, "删除函数定义 · 0x{x}", .{address});
    w.visit(w.current);
}

pub fn view(w: *W, c: *ui.Context) void {
    const f = w.symbol() orelse return w.dismiss(c);
    v.mono(c, w.book.name(f), 15, v.ink);
    v.mono(c, c.print("0x{x}    {d} B", .{ f.address, f.size }), 13, v.muted);
    v.rule(c);
    ui.text(c, "移除函数列表中的条目及其分组、颜色和审阅状态。保留原始字节、地址标注和已缓存的分析结果。", .{ .size = 13, .color = v.ink, .wrap = true });
    ui.text(c, "此操作不进入撤销历史。可按 P 重新定义函数。", .{ .size = 12, .color = v.muted, .wrap = true });
    v.space(c);
    const row = ui.div(c).row().wFull().itemsCenter().gap(10);
    defer row.end();
    v.space(c);
    if (v.button(c, "", "取消", "", false)) return w.dismiss(c);
    if (v.discardButton(c, "确认删除") and available(w)) {
        w.dismiss(c);
        remove(w);
    }
}
