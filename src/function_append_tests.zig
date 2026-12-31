const std = @import("std");
const kuna = @import("kuna.zig");
const W = @import("workspace.zig").Workspace;
const append = @import("function_append.zig").append;
const a = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;

fn setup(w: *W) !void {
    w.inventory = try kuna.Snapshot.restore(a, .{ .path = "append.bin", .kind = .functions },
        \\{"functions":[{"address":4096,"name":"old_start","size":16},{"address":12288,"name":"old_end","size":8}]}
    );
    w.current = .{ .symbol = 0, .address = 0x1000 };
    w.offline = true;
}

test "手动建函数 · 保留原索引、分组、审阅、颜色和多选，展开新函数所在分支" {
    var w = W.init(a, std.testing.io);
    defer w.deinit();
    try setup(&w);
    try w.groups.restore(a, .{
        .groups = &.{.{ .name = "入口" }},
        .members = "\x01\x00",
        .tree = true,
        .folded = true,
    }, 2);
    try w.review.restore(a, .{ .marks = "21", .filter = 2 }, 2);
    try w.colors.restore(a, .{ .marks = "31", .filter = 3 }, 2);
    w.query.set("old_start");
    w.criteria.restore(.{ .facets = .{ .grouped = true }, .size = .{ .min = 4 } });
    w.filter();
    w.multi.extend(&w, 0, false);
    var name = "manual_entry".*;
    const idx = append(&w, .{ .address = 0x2000, .size = 4, .name = &name });
    name[0] = 'X';

    try expect(idx == 2 and w.current.symbol == 0);
    try expect(w.functions()[0].address == 0x1000 and w.functions()[1].address == 0x3000);
    try expect(w.functions()[idx].manual and w.functions()[idx].size == 4);
    try equal("manual_entry", w.functions()[idx].name);
    try expect(w.multi.count() == 1 and w.multi.contains(0) and w.multi.anchor == 0);
    try expect(w.reveal and w.matches.items[w.highlight] == idx and !w.groups.hidden(&w, idx));
    try expect(w.query.text().len == 0 and w.review.filter == null and w.colors.filter == null);
    try expect(w.criteria.active.facets.grouped == null and w.criteria.active.size.min == 4);
    try expect(w.review.at(idx) == .unreviewed and w.colors.at(idx) == 0);
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const groups = try w.groups.save(arena.allocator());
    try equal("入口", groups.groups[0].name);
    try equal("\x01\x00\x00", groups.members);
    try equal("210", (try w.review.save(arena.allocator())).marks);
    try equal("310", (try w.colors.save(arena.allocator())).marks);
}

test "手动建函数 · 连续追加保留旧边界和借用切片，更新地址顺序与调用目标" {
    var w = W.init(a, std.testing.io);
    defer w.deinit();
    try setup(&w);
    const inv = w.inventory.?;
    const edited = try inv.arena.allocator().dupe(kuna.Function, inv.functions);
    edited[0].original_size = edited[0].size;
    edited[0].size = 8;
    w.bounds.functions = edited;
    inv.functions = edited;
    w.filter();
    w.map.prepare(&w);
    w.linear.starts = try a.dupe(usize, &.{ 0, 2, 4 });
    w.linear.origin = 1;
    w.linear.last_id = 1;
    w.linear.dirty = false;
    try w.calls.prepare(a, &.{.{ .from = 0x1000, .to = 0x2000, .site = 0x1004 }}, w.functions());
    const first = append(&w, .{ .address = 0x2000, .name = "new_entry", .size = 8 });
    const borrowed = w.functions();
    try expect(w.calls.nodes.get(0x2000).?.symbol == first);
    try expect(w.linear.dirty and w.linear.starts.len == 0 and w.linear.origin == 0 and w.linear.last_id == null);
    w.map.prepare(&w);
    try expect(w.map.function(&w, 0x2004).?.address == 0x2000);
    try std.testing.expectEqualSlices(usize, &.{ 0, 2, 1 }, w.map.indices);

    for (1..40) |i| {
        const idx = append(&w, .{ .address = 0x2000 + i * 8, .name = "added", .size = 8 });
        try expect(idx == first + i and w.matches.items[w.highlight] == idx);
    }
    try expect(w.bounds.modified and w.bounds.functions.?.len == w.functions().len);
    try expect(w.bounds.functions.?[first].address == 0x2000);
    try expect(w.functions()[0].original_size == 16 and w.functions()[0].size == 8);
    try expect(edited[0].size == 8 and borrowed[first].address == 0x2000);
    try equal("new_entry", borrowed[first].name);
    try expect(w.groups.members.len == 0 and w.review.marks.len == 0 and w.colors.marks.len == 0);
}
