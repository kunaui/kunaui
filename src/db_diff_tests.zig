const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const support = @import("test_support.zig");
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";

fn dialog(t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .key = 'd', .ctrl = true, .alt = true }));
    t.settle(0.1);
    try expect(t.hasText("数据库差异"));
}

fn compare(state: *State, t: *ui.Tester) !void {
    t.key(.enter);
    for (0..500) |_| {
        const s = &state.workspace.db_diff;
        if (s.job == null or s.job.?.task == null) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        t.frame();
    }
    t.settle(0.2);
    try expect(state.workspace.db_diff.job == null or state.workspace.db_diff.job.?.task == null);
}

test "离线库只读对比新增、删除、修改，筛选后定位并保留未保存内容" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "sample.so", io, .{});
    const input = try tmp.dir.realPathFileAlloc(io, "sample.so", a);
    defer a.free(input);
    const path = try std.mem.concat(a, u8, &.{ input, ".kdb" });
    defer a.free(path);
    {
        var state = State.init(a, io);
        defer state.deinit();
        var t: ui.Tester = undefined;
        try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
        defer t.deinit();
        const w = &state.workspace;
        w.open(input);
        try support.finish(&state, &t);
        try expect(w.jump("joined"));
        try support.finish(&state, &t);
        w.book.put(a, .{ .owner = 0x1000, .address = 0x100c, .comment = "old branch", .marked = true });
        w.save(path);
        try support.finish(&state, &t);
    }
    try tmp.dir.deleteFile(io, "sample.so");
    const original = try tmp.dir.readFileAlloc(io, "sample.so.kdb", a, .limited(8 * 1024 * 1024));
    defer a.free(original);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(path);
    try support.finish(&state, &t);
    try expect(w.offline);
    try dialog(&t);
    try t.clickText("旧备份");
    t.settle(0.1);
    try expect(t.containsText("未找到同名旧备份"));
    try std.testing.expectEqualStrings(path, w.input.text());
    try compare(&state, &t);
    try expect(t.hasText("分析记录一致"));
    t.key(.escape);
    t.settle(0.12);
    w.book.put(a, .{ .owner = 0x1000, .address = 0x100c, .comment = "revised branch" });
    w.book.put(a, .{ .owner = 0x1000, .address = 0x1000, .alias = "joined_review" });
    try expect(t.shortcut(.{ .key = 'g', .ctrl = true, .shift = true }));
    t.settle(0.12);
    t.typeText("Branch tests");
    try t.clickText("新建并移入");
    t.settle(0.12);
    try expect(t.shortcut(.{ .key = 'm', .ctrl = true, .alt = true }));
    t.settle(0.12);
    try t.clickText("设为待复查");
    t.key(.enter);
    t.settle(0.12);
    try expect(t.shortcut(.{ .key = 'k', .ctrl = true, .alt = true }));
    t.settle(0.12);
    try t.clickText("天蓝");
    t.key(.enter);
    t.settle(0.12);
    try dialog(&t);
    try compare(&state, &t);
    const job = w.db_diff.job orelse return error.MissingResult;
    try expect(job.total == 6 and job.counts.get(.modified) == 1 and job.counts.get(.added) == 4 and job.counts.get(.removed) == 1);
    try expect(t.hasText("Branch tests") and t.hasText("待复查") and t.hasText("天蓝"));
    try t.clickText("删除");
    t.settle(0.15);
    try expect(w.db_diff.hits.items.len == 1 and t.hasText("已标记"));
    try t.clickText("全部");
    t.resize(390, 680);
    t.settle(0.15);
    t.typeText("REVISED");
    t.settle(0.12);
    try expect(w.db_diff.hits.items.len == 1 and t.hasText("revised branch") and t.hasText("old branch"));
    t.key(.enter);
    try support.finish(&state, &t);
    try expect(w.dialog == null and w.selected_address == 0x100c and w.book.dirty and !w.note().marked);
    try std.testing.expectEqualStrings("revised branch", w.note().comment);
    try std.testing.expectEqualStrings(path, w.database_path.text());
    const after = try tmp.dir.readFileAlloc(io, "sample.so.kdb", a, .limited(8 * 1024 * 1024));
    defer a.free(after);
    try std.testing.expectEqualSlices(u8, original, after);
}

test "与旧备份对比本地类型和签名，忽略仅缓存的反汇编" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const path = try std.fs.path.join(a, &.{ root, "types.kdb" });
    defer a.free(path);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(sample);
    try support.finish(&state, &t);
    w.save(path);
    try support.finish(&state, &t);
    try tmp.dir.copyFile("types.kdb", tmp.dir, "types.kdb.bak", io, .{});
    w.openDialog(.types);
    t.settle(0.12);
    w.input.set("struct Pair { int x; int y; };");
    t.settle(0.12);
    try t.clickText("应用类型");
    try support.finish(&state, &t);
    try expect(w.types.success);
    t.key(.escape);
    w.openAt(0x1000, .pseudocode);
    try support.finish(&state, &t);
    w.recompile(&.{.{ .kind = .prototype, .value = "unsigned int joined(int flag)" }});
    try support.finish(&state, &t);
    try expect(w.jump("wide_zero"));
    try support.finish(&state, &t);
    w.save(path);
    try support.finish(&state, &t);
    try dialog(&t);
    try t.clickText("旧备份");
    t.settle(0.1);
    try compare(&state, &t);
    try expect(w.db_diff.hits.items.len == 2 and t.hasText("本地类型") and t.hasText("伪代码修改"));
    t.typeText("flag");
    t.settle(0.12);
    try expect(w.db_diff.hits.items.len == 1 and t.containsText("unsigned int joined(int flag)"));
    t.key(.enter);
    try support.finish(&state, &t);
    try expect(w.current.address == 0x1000 and w.current.kind == .pseudocode and !w.book.dirty);
}
test "跨版本按唯一符号合并移位别名，检索旧址后跳到当前入口" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const path = try std.fs.path.join(a, &.{ root, "old.kdb" });
    defer a.free(path);
    const dir = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/";
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(dir ++ "wrap_noplt_x86_64.so");
    try support.finish(&state, &t);
    w.book.put(a, .{ .owner = 0x1020, .address = 0x1020, .alias = "old_exit" });
    w.save(path);
    try support.finish(&state, &t);
    w.open(dir ++ "wrap_plt_x86_64.so");
    try support.finish(&state, &t);
    w.book.put(a, .{ .owner = 0x10b0, .address = 0x10b0, .alias = "new_exit" });
    try dialog(&t);
    w.input.set(path);
    try compare(&state, &t);
    try expect(w.db_diff.job.?.moved >= 2);
    t.resize(390, 680);
    t.typeText("0x1020");
    t.settle(0.15);
    const hits = w.db_diff.hits.items;
    try expect(hits.len == 2 and t.containsText("唯一符号"));
    const rows = w.db_diff.job.?.rows.items;
    const row = if (std.mem.eql(u8, rows[hits[0]].category, "别名")) rows[hits[0]] else rows[hits[1]];
    try expect(row.basis == .symbol and row.address == 0x10b0 and row.previous == 0x1020);
    try std.testing.expectEqualStrings("old_exit", row.before);
    try std.testing.expectEqualStrings("new_exit", row.after);
    t.key(.enter);
    try support.finish(&state, &t);
    try expect(w.current.address == 0x10b0 and w.current.kind == .assembly);
}

test "跨版本不按复用地址猜测，重复符号和不完整或重复字节保持未配对" {
    const kuna = @import("kuna.zig");
    const matcher = @import("function_match.zig");
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const mem = arena.allocator();
    const lhs = [_]kuna.Function{
        .{ .name = "sub_1000", .address = 0x1000, .size = 8 },
        .{ .name = "dup", .address = 0x1100 },
        .{ .name = "dup", .address = 0x1200 },
        .{ .name = "old", .address = 0x1300 },
    };
    const rhs = [_]kuna.Function{
        .{ .name = "sub_1000", .address = 0x1000, .size = 8 },
        .{ .name = "dup", .address = 0x2200 },
        .{ .name = "new", .address = 0x1300 },
        .{ .name = "renamed", .address = 0x2100, .size = 8 },
    };
    const origin = [_]kuna.Instruction{
        .{ .address = 0x1000, .bytes = "01020304", .mnemonic = "", .operands = "" },
        .{ .address = 0x1004, .bytes = "05060708", .mnemonic = "", .operands = "" },
    };
    var moved = origin;
    for (&moved) |*line| line.address += 0x1100;
    var left: matcher.Code = .empty;
    var right: matcher.Code = .empty;
    try left.put(mem, 0x1000, &origin);
    try right.put(mem, 0x2100, moved[0..1]);
    const incomplete = try matcher.compare(mem, &lhs, &rhs, left, right, false);
    for (incomplete.pairs) |pair| try expect(pair == null);
    try right.put(mem, 0x2100, &moved);
    const exact = try matcher.compare(mem, &lhs, &rhs, left, right, false);
    const pair = exact.match(0x1000).?;
    try expect(pair.index == 3 and pair.identical and pair.basis == .bytes and exact.bytes == 1);
    try right.put(mem, 0x1000, &origin);
    const ambiguous = try matcher.compare(mem, &lhs, &rhs, left, right, false);
    try expect(ambiguous.match(0x1000) == null);
}

test "参照库校验失败不替换工作区，切换不同原文件显示地址警告" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    const db = try std.fs.path.join(a, &.{ path, "reference.kdb" });
    defer a.free(db);
    const w = &state.workspace;
    w.open(sample);
    try support.finish(&state, &t);
    w.save(db);
    try support.finish(&state, &t);
    w.open(@import("config").root ++ "/tests/fixtures/field-offset-pointers/fields_x86_64.so");
    try support.finish(&state, &t);
    const inv = w.inventory;
    const selected = w.selected_address;
    try dialog(&t);
    t.typeText(sample);
    try compare(&state, &t);
    try expect(w.dialog_error != null and w.inventory == inv and w.db_diff.job == null);
    w.input.set(db);
    try compare(&state, &t);
    try expect(t.containsText("原文件指纹不同") and w.db_diff.hits.items.len > 0);
    try t.clickText("更换参照库");
    t.settle(0.12);
    try expect(t.hasText("开始对比"));
    t.key(.enter);
    t.key(.escape);
    try support.finish(&state, &t);
    try expect(w.dialog == null and w.inventory == inv and w.selected_address == selected);
}
