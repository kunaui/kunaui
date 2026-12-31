const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const layouts = @import("layouts.zig");
const finish = @import("test_support.zig").finish;
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";

fn shortcut(t: *ui.Tester, key: u8) !void {
    try expect(t.shortcut(.{ .key = key, .ctrl = true, .alt = true }));
    t.settle(0.15);
}

fn setup(state: *State, t: *ui.Tester, path: []const u8) !void {
    try t.init(a, .init(state, State.view), .{ .width = 1640, .height = 960, .scale = 1 });
    errdefer t.deinit();
    const w = &state.workspace;
    w.open(path);
    try finish(state, t);
    try expect(w.jump("joined"));
    try finish(state, t);
    try shortcut(t, 'v');
    try finish(state, t);
    try expect(t.hasText("2/2"));
}

fn move(t: *ui.Tester, text: []const u8, x: f32, y: f32) !void {
    const r = t.findText(text) orelse return error.MissingDock;
    t.drag(r.x + 6, r.y + 6, x, y);
    t.settle(0.2);
}

test "旧数据库和命名布局的停靠方向仍按右侧和底部恢复" {
    const legacy =
        \\{"variables":{"visible":true,"bottom":true,"height":188},"xrefs":{"visible":true,"width":320},
        \\"entries":[{"name":"Inspect","sidebar":275,"notes":false,
        \\"variables":{"visible":true,"bottom":false},"xrefs":{"visible":true,"bottom":true},
        \\"layout":{"enabled":true,"root":0,"byte":null,"nodes":[{"mode":"tabs","ids":[0,1,2]}]}}]}
    ;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const saved = try std.json.parseFromSliceLeaky(layouts.Saved, arena.allocator(), legacy, .{});
    var restored: layouts.State = .{};
    defer restored.deinit(a);
    try restored.restore(a, saved);
    try std.testing.expectEqualStrings("底部", restored.variables.label());
    try std.testing.expectEqualStrings("右侧", restored.xrefs.label());
    try expect(restored.variables.height == 188 and restored.xrefs.width == 320);
    const preset = restored.entries.items[0];
    try std.testing.expectEqualStrings("右侧", preset.variables.label());
    try std.testing.expectEqualStrings("底部", preset.xrefs.label());
}

test "按需反编译 · 停靠标签和变量都隐藏时跳过，点开后加载并复用" {
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t, sample);
    defer t.deinit();
    const w = &state.workspace;
    try shortcut(&t, 'x');
    try expect(t.hasText("引用来源") and !t.hasText("函数变量"));
    const panels = @import("panels.zig");
    const layout = panels.Saved{ .enabled = true, .root = 0, .nodes = &.{.{ .mode = .tabs, .ids = &.{ 0, 1, 2 } }}, .byte = null };
    w.panels.tree = (try layout.restore()).tree;
    w.panels.enabled = true;
    try expect(w.jump("wide_zero"));
    try finish(&state, &t);
    try expect(w.cached(.assembly) != null and w.cached(.pseudocode) == null and w.cached(.hex) == null);
    try @import("test_support.zig").clickTop(&t, "伪代码");
    try finish(&state, &t);
    const page = w.cached(.pseudocode) orelse return error.MissingDecompilation;
    try expect(w.current.kind == .pseudocode and w.cached(.hex) == null);
    try @import("test_support.zig").clickTop(&t, "反汇编");
    try @import("test_support.zig").clickTop(&t, "变量");
    try expect(w.cached(.pseudocode) == page and t.hasText("函数变量"));
    try @import("test_support.zig").clickTop(&t, "引用");
    try expect(w.jump("atomic_status"));
    try finish(&state, &t);
    try expect(w.cached(.pseudocode) == null);
    try @import("test_support.zig").clickTop(&t, "变量");
    try finish(&state, &t);
    try expect(w.current.kind == .assembly and w.cached(.pseudocode) != null);
}

test "辅助面板四边预览、取消、分边停靠和同边标签切换" {
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t, sample);
    defer t.deinit();
    const w = &state.workspace;
    const cursor = w.cursor;
    const address = w.selected_address;
    const title = t.findText("函数变量").?;
    const top = title.y + 6;
    t.down(title.x + 6, top);
    t.move(25, 430);
    try expect(t.hasText("松开停靠左侧") and t.hasText("停靠顶部"));
    try expect(t.findText("函数变量").?.x == title.x);
    t.key(.escape);
    try expect(!t.hasText("松开停靠左侧"));
    t.up();
    t.down(title.x + 6, top);
    t.move(820, top);
    try expect(t.hasText("松开停靠顶部"));
    try expect(t.shortcut(.{ .key = ui.Shortcut.escape }));
    t.up();
    try move(&t, "函数变量", 820, 430);
    try move(&t, "函数变量", 820, 8);
    try expect(t.findText("函数变量").?.x == title.x and w.cursor == cursor);
    try move(&t, "函数变量", 25, 430);
    const before_resize = t.findText("函数").?.x;
    try expect(t.findText("函数变量").?.x < 80 and before_resize > 300);
    t.down(297, 430);
    t.move(346, 430);
    t.key(.escape);
    t.up();
    t.settle(0.2);
    try expect(t.findText("函数").?.x == before_resize and w.layouts.variables.width == 300);
    t.drag(297, 430, 357, 430);
    t.settle(0.2);
    try expect(w.layouts.variables.width == 360 and t.findText("函数").?.x > before_resize);
    try shortcut(&t, 'x');
    try expect(t.findText("引用来源").?.x > 1300 and t.findText("函数变量").?.x < 80);
    t.drag(1343, 430, 1303, 430);
    t.settle(0.2);
    try expect(w.layouts.xrefs.width == 340 and w.layouts.variables.width == 360);
    t.resize(1200, 780);
    t.settle(0.2);
    try expect(t.findText("引用来源").?.x > 900 and t.findText("函数变量").?.y > 450);
    t.resize(1640, 960);
    t.settle(0.2);
    try expect(t.findText("函数变量").?.x < 80 and t.findText("引用来源").?.x > 1300);
    try move(&t, "函数变量", 1610, 430);
    try expect(t.findText("函数变量").?.x > 1250 and !t.hasText("引用来源"));
    try t.clickText("引用");
    t.settle(0.2);
    try expect(!t.hasText("函数变量") and t.hasText("引用来源"));
    try move(&t, "引用来源", 820, 900);
    try expect(t.findText("引用来源").?.y > 650 and t.findText("函数变量").?.x > 1250);
    try move(&t, "函数变量", 820, top);
    const main = t.findText("反汇编").?;
    try expect(t.findText("函数变量").?.y < main.y and t.findText("引用来源").?.y > main.y);
    try expect(w.selected_address == address and w.cursor == cursor);
    t.resize(390, 540);
    t.settle(0.2);
    try expect(t.hasText("函数变量") and t.hasText("引用") and !t.hasText("引用来源"));
    try t.clickText("引用");
    t.settle(0.2);
    try expect(t.hasText("引用来源") and !t.hasText("函数变量") and t.hasText("反汇编"));
    t.resize(1640, 960);
    t.settle(0.2);
    try expect(t.findText("函数变量").?.y < main.y and t.findText("引用来源").?.y > main.y);
}

test "左侧变量与顶部引用分别调整尺寸，离线数据库和预设还原位置" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "inspect.so", io, .{});
    const input = try tmp.dir.realPathFileAlloc(io, "inspect.so", a);
    defer a.free(input);
    const path = try std.mem.concat(a, u8, &.{ input, ".kdb" });
    defer a.free(path);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t, input);
    defer t.deinit();
    const w = &state.workspace;
    try move(&t, "函数变量", 30, 430);
    t.drag(297, 430, 341, 430);
    t.settle(0.2);
    try shortcut(&t, 'x');
    const title = t.findText("引用来源").?;
    try move(&t, "引用来源", 820, title.y + 6);
    const head = t.findText("引用来源").?;
    try expect(head.x > 344 and head.x < 440 and head.y < t.findText("反汇编").?.y);
    const y = head.y + head.h / 2 - 18.5 + 197;
    t.drag(820, y, 820, y + 45);
    t.settle(0.2);
    try expect(w.layouts.xrefs.height == 245 and w.layouts.variables.width == 344);
    try shortcut(&t, 'l');
    t.typeText("Inspect");
    t.key(.enter);
    t.key(.escape);
    t.settle(0.15);
    w.save(path);
    try finish(&state, &t);
    try tmp.dir.deleteFile(io, "inspect.so");
    w.open(path);
    try finish(&state, &t);
    try expect(w.offline and t.hasText("2/2"));
    try expect(w.layouts.xrefs.height == 245 and w.layouts.variables.width == 344);
    const left = t.findText("函数变量").?;
    const right = t.findText("引用来源").?;
    const main = t.findText("反汇编").?;
    try expect(left.x < 80 and right.x > 344 and right.x < 440 and main.y > right.y + 200);
    try move(&t, "函数变量", 1610, 430);
    try move(&t, "引用来源", 820, 900);
    try expect(t.findText("函数变量").?.x > 1250 and t.findText("引用来源").?.y > 600);
    try shortcut(&t, 'l');
    try t.clickText("应用");
    try finish(&state, &t);
    try expect(t.findText("函数变量").?.x == left.x and t.findText("引用来源").?.x == right.x);
    try expect(t.findText("反汇编").?.y == main.y);
    try expect(w.layouts.xrefs.height == 245 and w.layouts.variables.width == 344);
}
