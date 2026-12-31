const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const W = @import("workspace.zig").Workspace;
const groups = @import("groups.zig");
const tree = @import("function_tree.zig");
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const a = std.testing.allocator;
const io = std.testing.io;
const sample = @import("config").root ++ "/tests/fixtures/field-offset-pointers/fields_x86_64.so";

fn setup(state: *State, t: *ui.Tester, path: []const u8) !void {
    try t.init(a, .init(state, State.view), .{ .width = 1200, .height = 1180, .scale = 1 });
    errdefer t.deinit();
    const w = &state.workspace;
    w.open(path);
    try finish(state, t);
    try expect(w.jump("put_bss"));
    try finish(state, t);
}

fn click(t: *ui.Tester, text: []const u8) !void {
    try t.clickText(text);
    t.settle(0.12);
}

fn select(t: *ui.Tester, text: []const u8, shift: bool) !void {
    t.setMods(.{ .ctrl = !shift, .shift = shift });
    defer t.setMods(.{});
    try click(t, text);
}

fn toggle(t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .key = 'n', .ctrl = true, .alt = true }));
    t.settle(0.12);
}

fn index(w: *const W, name: []const u8) usize {
    for (w.functions(), 0..) |f, i| if (std.mem.eql(u8, name, f.name)) return i;
    unreachable;
}

fn position(w: *const W, name: []const u8) usize {
    return std.mem.findScalar(usize, w.matches.items, index(w, name)).?;
}

fn alias(w: *W, original: []const u8, name: []const u8) void {
    const address = w.functions()[index(w, original)].address;
    w.book.put(w.engine.gpa, .{ .address = address, .owner = address, .alias = name });
}

test "函数树 · 前缀内排序、跨折叠节点连选、全选与跳转" {
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t, sample);
    defer t.deinit();
    const w = &state.workspace;
    const before = w.cursor;
    try expect(!tree.enabled(w) and w.groups.height == w.matches.items.len);
    try toggle(&t);
    try expect(tree.enabled(w) and t.hasText("get") and w.matches.items[w.highlight] == w.current.symbol.?);
    try click(&t, "名称");
    const first = position(w, "get_code");
    const local = index(w, "get_local");
    try expect(position(w, "get_data") == first + 1 and position(w, "get_local") == first + 2);
    const height = w.groups.height;
    const data = index(w, "get_data");
    try select(&t, "get_data", false);
    try expect(w.multi.contains(data));
    try click(&t, "get");
    try expect(w.groups.height + 3 == height and !t.hasText("get_data"));
    try expect(w.groups.rowOf(first) == w.groups.rowOf(position(w, "get_local")));
    try expect(w.multi.count() == 0 and w.multi.anchor == null);
    try select(&t, "conn_leaf", false);
    try select(&t, "near_leaf", false);
    try expect(w.multi.count() == 2 and w.multi.contains(index(w, "conn_leaf")) and w.multi.contains(index(w, "near_leaf")));
    try click(&t, "全选");
    try expect(w.multi.count() == w.matches.items.len - 3 and !w.multi.contains(data) and w.cursor == before);
    try click(&t, "清空");
    try toggle(&t);
    try expect(!tree.enabled(w) and t.hasText("get_data") and !t.hasText("get"));
    try toggle(&t);
    try expect(!t.hasText("get_data"));
    try expect(w.jump("get_local"));
    try finish(&state, &t);
    try expect(t.hasText("get_data") and w.matches.items[w.highlight] == local and w.groups.height == height);
    try expect(w.groups.rowOf(position(w, "get_local")) == w.groups.rowOf(first) + 2);
}

test "函数树 · 手动分组嵌套命名空间，按组独立折叠、临时搜索并离线恢复" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "input.so", io, .{});
    const file = try tmp.dir.realPathFileAlloc(io, "input.so", a);
    defer a.free(file);
    const db = try std.mem.concat(a, u8, &.{ file, ".kdb" });
    defer a.free(db);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t, file);
    defer t.deinit();
    const w = &state.workspace;
    alias(w, "get_data", "api::io::read");
    alias(w, "get_local", "api::io::write");
    alias(w, "get_code", "api::flush");
    alias(w, "near_leaf", "api::io::other");
    try toggle(&t);
    try select(&t, "api::io::read", false);
    try select(&t, "api::io::write", false);
    try select(&t, "api::flush", false);
    try click(&t, "分组");
    t.typeText("接口");
    try click(&t, "新建并移入");
    try click(&t, "清空");
    const read = index(w, "get_data");
    const other = index(w, "near_leaf");
    try expect(w.groups.members[read] == 1 and w.groups.members[other] == 0);
    try expect(w.groups.rowOf(position(w, "get_code")) < w.groups.rowOf(position(w, "get_data")));
    try expect(t.findText("api::io::read").?.x > t.findText("api::flush").?.x);
    try click(&t, "io");
    try expect(!t.hasText("api::io::read") and t.hasText("api::flush") and t.hasText("api::io::other"));
    try click(&t, "接口");
    try click(&t, "接口");
    try expect(w.groups.rowOf(position(w, "get_local")) > 0 and !w.groups.hidden(w, other));
    w.save(db);
    try finish(&state, &t);
    try tmp.dir.deleteFile(io, "input.so");
    w.open(db);
    try finish(&state, &t);
    try expect(w.offline and tree.enabled(w) and w.groups.hidden(w, read));
    try expect(t.hasText("api::flush") and !t.hasText("api::io::read"));
    w.query.set("api::io::read");
    w.filter();
    t.settle(0.12);
    try expect(w.groups.height > 0 and !w.groups.hidden(w, read) and w.matches.items[0] == read);
    w.query.clear();
    w.filter();
    t.settle(0.12);
    try expect(w.groups.hidden(w, read));
    try click(&t, "api");
    try click(&t, "接口");
    try expect(w.jump("get_data"));
    t.settle(0.12);
    try expect(!w.groups.hidden(w, read) and w.matches.items[w.highlight] == read);
}

test "函数树 · 旧分组兼容，拒绝非法路径、重复折叠和越界分组" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const legacy =
        \\{"groups":[{"name":"IO","folded":true}],"members":"\u0001\u0000","folded":false}
    ;
    const data = try std.json.parseFromSliceLeaky(groups.Saved, arena.allocator(), legacy, .{});
    var old: groups.State = .{};
    defer old.deinit(a);
    try old.restore(a, data, 2);
    try expect(!old.tree.active and old.groups.items[0].folded and old.members[0] == 1 and old.members[1] == 0);
    const branch: tree.Fold = .{ .group = 0, .prefix = "api::" };
    var inactive: groups.State = .{};
    defer inactive.deinit(a);
    try inactive.restore(a, .{ .tree = false, .branches = &.{branch} }, 2);
    const saved = try inactive.save(arena.allocator());
    try expect(!saved.tree and saved.branches.len == 1 and std.mem.eql(u8, saved.branches[0].prefix, "api::"));
    for ([_][]const tree.Fold{
        &.{.{ .group = 1, .prefix = "api::" }},
        &.{ .{ .group = 0, .prefix = "api::" }, .{ .group = 0, .prefix = "api::bad" } },
        &.{.{ .group = 0, .prefix = "x\ny_" }},
        &.{.{ .group = 0, .prefix = "a.b.c.d." }},
        &.{ branch, branch },
    }) |branches| {
        var invalid: groups.State = .{};
        defer invalid.deinit(a);
        try std.testing.expectError(error.InvalidDatabase, invalid.restore(a, .{ .tree = true, .branches = branches }, 2));
    }
}
