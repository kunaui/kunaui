const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const Group = @import("windows.zig").Group;
const finish = @import("test_support.zig").finish;
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";

fn init(t: *ui.Tester, state: *State) !void {
    try t.init(a, .init(state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    errdefer t.deinit();
    t.frame();
    try finish(state, t);
}

fn click(t: *ui.Tester, text: []const u8) !void {
    try t.clickText(text);
    t.settle(0.1);
}

test "上次会话按窗口恢复，另存的库离线重开，标签、地址和书签不丢失" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "work.so", io, .{});
    const raw = try tmp.dir.realPathFileAlloc(io, "work.so", a);
    defer a.free(raw);
    const db = try std.mem.concat(a, u8, &.{ raw, ".kdb" });
    defer a.free(db);
    const settings = try std.fs.path.join(a, &.{ std.fs.path.dirname(raw).?, "recent.json" });
    defer a.free(settings);
    {
        var group: Group = .{ .gpa = a, .io = io, .file = settings };
        defer group.deinit();
        const left = try group.open(raw);
        const w = &left.workspace;
        var t: ui.Tester = undefined;
        try init(&t, left);
        defer t.deinit();
        try expect(w.jump("joined"));
        try finish(left, &t);
        try click(&t, "0000100c");
        w.bookmark();
        w.tabs.add(w);
        w.layouts.sidebar = 352;
        w.switchTo(.graph);
        try finish(left, &t);
        w.save(db);
        try finish(left, &t);
        const right = try group.open(sample);
        var second: ui.Tester = undefined;
        try init(&second, right);
        defer second.deinit();
        right.workspace.recent.togglePin(&right.workspace, 1);
        try expect(@import("resume.zig").count(w) == 0);
    }
    try tmp.dir.deleteFile(io, "work.so");
    var group: Group = .{ .gpa = a, .io = io, .file = settings };
    defer group.deinit();
    const state = try group.open(null);
    var t: ui.Tester = undefined;
    try init(&t, state);
    defer t.deinit();
    const w = &state.workspace;
    try expect(t.hasText("上次会话 · 2 个项目") and w.inventory == null);
    try click(&t, "恢复会话");
    try expect(t.hasText("已选 2 / 2") and w.dialog == .resume_session);
    t.typeText(" ");
    t.settle(0.1);
    try expect(t.hasText("已选 1 / 2"));
    t.typeText(" ");
    t.key(.enter);
    try finish(state, &t);
    try expect(group.items.items.len == 2 and w.offline and w.tabs.len == 2 and w.layouts.sidebar == 352);
    try expect(w.current.kind == .graph and w.selected_address == 0x100c and w.note().marked);
    try expect(w.page() != null and w.page().?.blocks.len > 0);
    const right = group.items.items[1];
    var second: ui.Tester = undefined;
    try init(&second, right);
    defer second.deinit();
    try expect(right.workspace.inventory != null and !right.workspace.offline);
    try expect(t.shortcut(.{ .ctrl = true, .shift = true, .key = 't' }));
    t.settle(0.15);
    try expect(t.hasText("没有可恢复项目") and t.hasText("已打开"));
    t.key(.escape);
    try expect(w.tabs.len == 2 and group.items.items.len == 2);
}

test "上次会话窄屏跳过失效路径，清空历史不再出现恢复项" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const settings = try std.fs.path.join(a, &.{ root, "recent.json" });
    defer a.free(settings);
    const missing = try std.fs.path.join(a, &.{ root, "moved.kdb" });
    defer a.free(missing);
    const binary = try std.Io.Dir.cwd().realPathFileAlloc(io, sample, a);
    defer a.free(binary);
    const bytes = try std.json.Stringify.valueAlloc(a, .{ .paths = .{ "relative", missing, binary, binary }, .session = .{ 0, 1, 2, 2, 3, 99 } }, .{});
    defer a.free(bytes);
    try tmp.dir.writeFile(io, .{ .sub_path = "recent.json", .data = bytes });
    var group: Group = .{ .gpa = a, .io = io, .file = settings };
    defer group.deinit();
    const state = try group.open(null);
    var t: ui.Tester = undefined;
    try init(&t, state);
    defer t.deinit();
    t.resize(390, 680);
    t.settle(0.12);
    try expect(t.shortcut(.{ .ctrl = true, .shift = true, .key = 't' }));
    t.settle(0.15);
    try expect(t.hasText("不可用") and t.hasText("已选 1 / 2"));
    try click(&t, "取消全选");
    try expect(t.hasText("请选择项目"));
    try click(&t, "全选可用");
    try click(&t, "恢复所选");
    try finish(state, &t);
    try expect(state.workspace.inventory != null and group.items.items.len == 1);
    try expect(t.shortcut(.{ .ctrl = true, .shift = true, .key = 'o' }));
    t.settle(0.15);
    try click(&t, "清空记录");
    try expect(@import("resume.zig").count(&state.workspace) == 0);
    var fresh: Group = .{ .gpa = a, .io = io, .file = settings };
    defer fresh.deinit();
    const again = try fresh.open(null);
    try expect(again.workspace.recent.len == 0);
}
