const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("source_diff.zig").State;
const Kind = @import("instruction_diff.zig").Kind;
const a = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;

const before = "int f() {\r\n  int x = 1;\r\n\r\n  log(x);\r\n  ready();\r\n}\r\n";
const after = "int f() {\n  int x = 2;\n\n  ready();\n  return x;\n}\n";

test "伪代码差异在原页面释放后仍按空行和相同行对齐增删改" {
    var s: State = .{};
    defer s.deinit(a);
    {
        const left = try a.dupe(u8, before);
        defer a.free(left);
        const right = try a.dupe(u8, after);
        defer a.free(right);
        s.record(a, 0x1000, left, right);
    }
    s.open(0x1000);
    const r = (try s.comparison(a)).?;
    const expected = [_]Kind{ .equal, .changed, .equal, .removed, .equal, .added, .equal };
    try expect(r.result.rows.items.len == expected.len);
    for (r.result.rows.items, expected) |row, kind| try expect(row.kind == kind);
    try std.testing.expectEqualSlices(u32, &.{ 1, 3, 5 }, r.changes);
    try equal("  int x = 1;", r.lines[1]);
    try equal("  int x = 2;", r.lines[r.split + 1]);
    try equal("", r.lines[2]);
    try expect(r.result.rows.items[4].left == 4 and r.result.rows.items[4].right == 3);
    try expect(r.result.rows.items[5].right == 4);
}

test "伪代码差异忽略行尾格式，保留空行与缩进变化及空侧行号" {
    var s: State = .{};
    defer s.deinit(a);
    s.record(a, 1, "f();\r\n\r\ng();\r\n", "f();\n\ng();");
    try expect(!s.available(1));
    s.record(a, 1, "", "a();\n\n");
    s.open(1);
    const added = (try s.comparison(a)).?;
    try expect(added.result.counts.get(.added) == 2 and added.result.rows.items[1].right == 1);
    s.record(a, 1, "a();\n\n", "");
    const removed = (try s.comparison(a)).?;
    try expect(removed.result.counts.get(.removed) == 2 and removed.result.rows.items[0].left == 0);
    s.record(a, 2, "  return;\n", "    return;\n");
    s.open(2);
    try expect((try s.comparison(a)).?.result.counts.get(.changed) == 1);
}

test "伪代码差异按最近修改的函数淘汰，跳过无变化刷新并清除超限旧记录" {
    var s: State = .{};
    defer s.deinit(a);
    for (0..s.history.len) |addr| s.record(a, addr, "old", "new");
    s.open(1);
    try equal("old", (try s.comparison(a)).?.lines[0]);
    s.record(a, 0, "new", "renamed");
    s.record(a, 0, "renamed", "renamed");
    s.record(a, 0x1000, "a", "b");
    try expect(!s.available(1) and s.available(0) and s.available(0x1000));
    try expect(try s.comparison(a) == null);
    s.open(0);
    const r = (try s.comparison(a)).?;
    try equal("new", r.lines[0]);
    try equal("renamed", r.lines[1]);
    const huge = try a.alloc(u8, 1024 * 1024);
    defer a.free(huge);
    @memset(huge, '\n');
    s.record(a, 0, "renamed", huge);
    try expect(!s.available(0) and try s.comparison(a) == null);
    s.record(a, 0x1000, "b", huge[0..32000]);
    try expect(!s.available(0x1000) and s.available(2));
}

test "伪代码差异限制大段重写的对齐开销，保留共同尾行及两侧顺序" {
    var s: State = .{};
    defer s.deinit(a);
    var left: [4096]u8 = undefined;
    var right: [4096]u8 = undefined;
    for (0..2048) |i| {
        left[2 * i] = 'a';
        right[2 * i] = 'b';
        left[2 * i + 1] = '\n';
        right[2 * i + 1] = '\n';
    }
    left[4094] = '}';
    right[4094] = '}';
    s.record(a, 0x1020, &left, &right);
    s.open(0x1020);
    const r = (try s.comparison(a)).?;
    try expect(r.result.approximate and r.result.counts.get(.changed) == 2047);
    try expect(r.result.rows.items[2047].kind == .equal);
    for (r.result.rows.items, 0..) |row, i| try expect(row.left == i and row.right == i);
}

fn click(t: *ui.Tester, label: []const u8) !void {
    try t.clickText(label);
    t.settle(0.12);
}

test "伪代码差异在原型重编译后可复制前后代码，窄屏定位与复制差异不改变当前函数" {
    const App = @import("app.zig").State;
    const finish = @import("test_support.zig").finish;
    var state = App.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, App.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(@import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so");
    try finish(&state, &t);
    w.openAt(0x1000, .pseudocode);
    try finish(&state, &t);
    const original = try a.dupe(u8, w.cached(.pseudocode).?.code);
    defer a.free(original);
    w.recompile(&.{.{ .kind = .prototype, .value = "unsigned int joined(int flag)" }});
    try finish(&state, &t);
    const page = w.cached(.pseudocode).?;
    try expect(!std.mem.eql(u8, original, page.code));
    try expect(t.shortcut(.{ .key = 'd', .ctrl = true, .alt = true, .shift = true }));
    t.settle(0.12);
    try expect(t.hasText("伪代码差异"));
    try click(&t, "修改前");
    try equal(original, t.clipboard.items);
    try click(&t, "修改后");
    try equal(page.code, t.clipboard.items);
    const s = &w.source_diff;
    s.record(w.engine.gpa, 0x1000, before, after);
    t.resize(390, 680);
    t.settle(0.12);
    try expect(t.hasText("  log(x);") and t.hasText("  return x;"));
    try click(&t, "下一处");
    try expect(s.cursor == 1);
    try click(&t, "仅看差异");
    try expect(!t.hasText("  ready();") and t.hasText("  log(x);"));
    t.key(.down);
    t.settle(0.12);
    try expect(s.cursor == 2);
    try click(&t, "下一处");
    try expect(s.cursor == 0);
    try click(&t, "上一处");
    try expect(s.cursor == 2);
    try click(&t, "复制差异");
    try equal("--- 0x1000 修改前\n+++ 0x1000 修改后\n" ++
        "@@ -2,1 +2,1 @@\n-  int x = 1;\n+  int x = 2;\n" ++
        "@@ -4,1 +3,0 @@\n-  log(x);\n" ++
        "@@ -5,0 +5,1 @@\n+  return x;\n", t.clipboard.items);
    t.key(.escape);
    t.settle(0.15);
    try expect(w.dialog == null and w.current.address == 0x1000 and w.cached(.pseudocode) == page);
}
