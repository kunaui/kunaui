const std = @import("std");
const kuna = @import("kuna.zig");
const W = @import("workspace.zig").Workspace;
const Allocator = std.mem.Allocator;

// 分组和标记只保存有效字节，未启用时继续使用空切片。
pub const Reserve = struct {
    spare: usize = 0,

    fn extend(r: *Reserve, a: Allocator, items: *[]u8, value: u8) void {
        if (items.len == 0) return;
        var list: std.ArrayList(u8) = .empty;
        list.items = items.*;
        list.capacity = items.len + r.spare;
        list.append(a, value) catch @panic("OOM");
        items.* = list.items;
        r.spare = list.capacity - list.items.len;
    }

    pub fn clear(r: *Reserve, a: Allocator, items: *[]u8) void {
        a.free(items.ptr[0 .. items.len + r.spare]);
        items.* = &.{};
        r.spare = 0;
    }
};

/// 追加已验证的手动函数，原函数索引与后台任务借用的切片保持有效。
pub fn append(w: *W, f: kuna.Function) usize {
    const inv = w.inventory.?;
    const arena = inv.arena.allocator();
    const index = inv.functions.len;
    const bounds = &w.bounds;
    if (index >= bounds.function_capacity) {
        const capacity = index + @max(8, index / 2);
        const storage = arena.alloc(kuna.Function, capacity) catch @panic("OOM");
        @memcpy(storage[0..index], inv.functions);
        bounds.functions = storage[0..index];
        bounds.function_capacity = capacity;
    }
    const functions = bounds.functions.?.ptr[0 .. index + 1];
    functions[index] = f;
    functions[index].name = arena.dupe(u8, f.name) catch @panic("OOM");
    functions[index].manual = true;
    bounds.functions = functions;
    bounds.modified = true;
    inv.functions = functions;
    if (w.pages.store) |s| s.functions = null;

    const a = w.engine.gpa;
    if (index == 0 and w.groups.groups.items.len != 0) {
        w.groups.members = a.dupe(u8, "\x00") catch @panic("OOM");
    } else w.groups.reserve.extend(a, &w.groups.members, 0);
    w.review.reserve.extend(a, &w.review.marks, '0');
    w.colors.reserve.extend(a, &w.colors.marks, '0');
    w.review.matched = null;
    if (w.calls.nodes.getPtr(f.address)) |node| node.symbol = index;
    w.paths.page = null;
    w.find.pages = null;
    w.find.hits.clearRetainingCapacity();
    w.map.deinit(a);
    a.free(w.linear.starts);
    w.linear.starts = &.{};
    w.linear.origin = 0;
    w.linear.last_id = null;
    w.linear.dirty = true;
    w.tabs.clearViewports();

    // 新索引不在旧列表中，reveal 会放宽冲突条件并重建一次列表。
    @import("functions.zig").reveal(w, index);
    return index;
}
