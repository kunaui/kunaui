const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const a = std.testing.allocator;
const io = std.testing.io;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";

fn setup(state: *State, t: *ui.Tester, path: []const u8) !void {
    try t.init(a, .init(state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    errdefer t.deinit();
    const w = &state.workspace;
    w.open(path);
    try finish(state, t);
    try expect(w.jump("joined"));
    try finish(state, t);
}

fn click(t: *ui.Tester, label: []const u8) !void {
    try t.clickText(label);
    t.settle(0.12);
}

fn open(t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .key = 'q', .ctrl = true, .alt = true }));
    t.settle(0.12);
    try expect(t.hasText("函数筛选"));
}

fn enter(t: *ui.Tester, text: []const u8) void {
    t.typeText(text);
    t.key(.enter);
    t.settle(0.12);
}

fn typeInto(t: *ui.Tester, label: []const u8, text: []const u8) !void {
    try click(t, label);
    t.typeText(text);
    t.settle(0.12);
}

test "函数筛选 · 双闭区间预览不改变选区，应用后收窄，清空不扩选" {
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t, sample);
    defer t.deinit();
    const w = &state.workspace;
    const idx = w.current.symbol.?;
    const f = w.functions()[idx];
    const n = w.functions().len;
    try click(&t, "全选");
    try click(&t, "筛选");
    t.typeText("20");
    try typeInto(&t, "最大字节数", "19");
    t.key(.enter);
    t.settle(0.1);
    try expect(w.dialog == .function_filters and t.hasText("最小字节数不能大于最大字节数"));
    try click(&t, "清空条件");
    try typeInto(&t, "起始地址", "0x10000000000000000");
    try expect(w.dialog_error != null);
    try click(&t, "清空条件");
    try typeInto(&t, "结束地址", "fff");
    try expect(t.containsText("匹配 0 /") and w.multi.count() == n and w.matches.items.len == n);
    t.key(.escape);
    t.settle(0.1);
    try expect(w.criteria.active.count() == 0 and w.multi.count() == n);
    try open(&t);
    var buf: [64]u8 = undefined;
    t.typeText(try std.fmt.bufPrint(&buf, "{d}", .{f.size}));
    try typeInto(&t, "最大字节数", try std.fmt.bufPrint(&buf, "0x{x}", .{f.size}));
    try typeInto(&t, "起始地址", "1000");
    try typeInto(&t, "结束地址", "0X1000");
    try expect(t.containsText("匹配 1 /") and t.containsText("保留已选 1 /"));
    try expect(w.multi.count() == n and w.matches.items.len == n);
    try click(&t, "应用筛选");
    try std.testing.expectEqualSlices(usize, &.{idx}, w.matches.items);
    try expect(w.multi.contains(idx) and w.multi.count() == 1 and t.hasText("筛选 2"));
    try expect(w.criteria.active.size.min == f.size and w.criteria.active.size.max == f.size);
    try click(&t, "筛选 2");
    try click(&t, "清空条件");
    try click(&t, "应用筛选");
    try expect(w.matches.items.len == n and w.multi.contains(idx) and w.multi.count() == 1);
}

test "函数筛选 · 指令标注和分组按函数归属匹配，离线恢复后即时更新" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "filter.so", io, .{});
    const file = try tmp.dir.realPathFileAlloc(io, "filter.so", a);
    defer a.free(file);
    const db = try std.mem.concat(a, u8, &.{ file, ".kdb" });
    defer a.free(db);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t, file);
    defer t.deinit();
    const w = &state.workspace;
    const idx = w.current.symbol.?;
    t.typeText("n");
    t.settle(0.1);
    enter(&t, "audit_entry");
    try click(&t, "0000100c");
    t.typeText(";");
    t.settle(0.1);
    enter(&t, "branch condition");
    try expect(t.shortcut(.{ .key = 'm', .alt = true }));
    try expect(t.shortcut(.{ .key = 'g', .ctrl = true, .shift = true }));
    t.settle(0.12);
    enter(&t, "Network");
    try open(&t);
    t.typeText("0");
    try typeInto(&t, "结束地址", "1000");
    for ([_][]const u8{ "有书签", "有注释", "有别名", "已分组" }) |label| try click(&t, label);
    try typeInto(&t, "分组名包含", "net");
    try typeInto(&t, "注释或书签名包含", "BRANCH");
    try expect(t.containsText("匹配 1 /"));
    t.key(.enter);
    t.settle(0.12);
    try std.testing.expectEqualSlices(usize, &.{idx}, w.matches.items);
    w.save(db);
    try finish(&state, &t);
    try tmp.dir.deleteFile(io, "filter.so");
    try open(&t);
    try click(&t, "清空条件");
    try click(&t, "应用筛选");
    try expect(w.matches.items.len == w.functions().len);
    w.open(db);
    try finish(&state, &t);
    try expect(w.offline and w.criteria.active.count() == 8 and w.criteria.active.address.max == 0x1000);
    try std.testing.expectEqualStrings("net", w.criteria.active.group_name);
    try std.testing.expectEqualStrings("BRANCH", w.criteria.active.annotation);
    try std.testing.expectEqualSlices(usize, &.{idx}, w.matches.items);
    try expect(t.shortcut(.{ .key = 'm', .alt = true }));
    try expect(w.matches.items.len == 0);
    try expect(t.shortcut(.{ .key = 'm', .alt = true }));
    try std.testing.expectEqualSlices(usize, &.{idx}, w.matches.items);
    w.openDialog(.comment);
    w.input.clear();
    t.settle(0.12);
    t.key(.enter);
    t.settle(0.12);
    try expect(w.matches.items.len == 0);
    t.typeText(";");
    t.settle(0.12);
    enter(&t, "Branch target");
    try std.testing.expectEqualSlices(usize, &.{idx}, w.matches.items);
    w.openDialog(.groups);
    t.settle(0.12);
    enter(&t, "Parser");
    try expect(w.matches.items.len == 0);
    try expect(w.jump("audit_entry"));
    try finish(&state, &t);
    try expect(w.criteria.active.count() == 7 and w.criteria.active.group_name.len == 0);
    try std.testing.expectEqualSlices(usize, &.{idx}, w.matches.items);
    w.openDialog(.rename);
    t.settle(0.12);
    try click(&t, "恢复原名");
    try expect(w.matches.items.len == 0);
}

test "函数筛选 · 叠加名称、进度和颜色，跳转只放宽冲突条件" {
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t, sample);
    defer t.deinit();
    const w = &state.workspace;
    const idx = w.current.symbol.?;
    try expect(t.shortcut(.{ .key = 'f', .ctrl = true }));
    t.settle(0.1);
    t.typeText("joined");
    t.settle(0.1);
    w.openDialog(.review);
    t.settle(0.1);
    try click(&t, "仅看未审阅");
    w.openDialog(.colors);
    t.settle(0.1);
    try click(&t, "仅看珊瑚红");
    t.resize(390, 680);
    try open(&t);
    try click(&t, "无书签");
    try click(&t, "无别名");
    try expect(t.containsText("匹配 0 /"));
    try click(&t, "应用筛选");
    try expect(w.matches.items.len == 0 and w.show_list);
    try expect(w.jump("joined"));
    try finish(&state, &t);
    try expect(w.colors.filter == null and w.review.filter == .unreviewed);
    try std.testing.expectEqualStrings("joined", w.query.text());
    try std.testing.expectEqualSlices(usize, &.{idx}, w.matches.items);
    try expect(w.criteria.active.count() == 2);
    try open(&t);
    try click(&t, "清空条件");
    try click(&t, "应用筛选");
    try expect(w.criteria.active.count() == 0 and w.review.filter == .unreviewed);
    try std.testing.expectEqualSlices(usize, &.{idx}, w.matches.items);
    w.openDialog(.review);
    t.settle(0.1);
    try click(&t, "仅看已审阅");
    try open(&t);
    try click(&t, "无注释");
    try expect(t.containsText("匹配 0 /"));
    try click(&t, "应用筛选");
    w.open(sample);
    try finish(&state, &t);
    try expect(w.criteria.active.count() == 0 and w.matches.items.len == w.functions().len);
}

test "函数筛选 · 连续收窄、替换、退格和改名后仍遵守当前排序与范围" {
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    w.inventory = try @import("kuna.zig").Snapshot.restore(a, .{ .path = "symbols", .kind = .functions },
        \\{"functions":[{"name":"Foo::GetCode","address":4096,"size":10},{"name":"Foo::GetData","address":8192,"size":20},{"name":"Foo::GetCode","address":12288,"size":1},{"name":"Foo::SetCode","address":16384,"size":10}]}
    );
    w.order = .{ .key = .size, .descending = true };
    w.groups.tree.active = true;
    w.criteria.active.size.min = 2;
    w.filter();
    const functions = @import("functions.zig");
    const Cases = struct { []const u8, []const usize };
    for ([_]Cases{
        .{ "GET", &.{ 1, 0 } }, .{ "getC", &.{0} },     .{ "GetCoDeX", &.{} },
        .{ "get", &.{ 1, 0 } }, .{ "set", &.{3} },      .{ " 0X10 ", &.{0} },
        .{ "x2", &.{1} },       .{ "", &.{ 1, 0, 3 } },
        .{ "下载", &.{} },
    }) |case| {
        w.query.set(case[0]);
        functions.refine(w);
        try std.testing.expectEqualSlices(usize, case[1], w.matches.items);
    }
    w.book.put(a, .{ .address = 8192, .owner = 8192, .alias = "下载数据" });
    w.filter();
    try std.testing.expectEqualSlices(usize, &.{1}, w.matches.items);
    w.query.set("下载数据");
    functions.refine(w);
    try std.testing.expectEqualSlices(usize, &.{1}, w.matches.items);
    w.query.set("GetData");
    functions.refine(w);
    try std.testing.expectEqualSlices(usize, &.{1}, w.matches.items);
    functions.reveal(w, 3);
    try expect(w.matches.items[w.highlight] == 3 and w.matches.items.len == 3);
}

test "函数筛选 · 拒绝倒置区间和非法分组条件" {
    const Saved = @import("function_filters.zig").Saved;
    try std.testing.expectError(error.InvalidDatabase, (Saved{ .address = .{ .min = 0x1010, .max = 0x1000 } }).validate());
    try std.testing.expectError(error.InvalidDatabase, (Saved{ .size = .{ .min = 1, .max = 0 } }).validate());
    try std.testing.expectError(error.InvalidDatabase, (Saved{ .group_name = "A", .facets = .{ .grouped = false } }).validate());
}
