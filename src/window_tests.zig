const std = @import("std");
const builtin = @import("builtin");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const State = @import("app.zig").State;
const Group = @import("windows.zig").Group;
const finish = @import("test_support.zig").finish;
const project = @import("project.zig");
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";

fn initTest(t: *ui.Tester, state: *State) !void {
    try t.init(a, .init(state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    errdefer t.deinit();
    t.frame();
    try finish(state, t);
}

test "独立窗口保留各自的标签、导航和未保存标注，共享最近项目，拒绝写入另一窗口的库" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const settings = try std.fs.path.join(a, &.{ dir, "recent.json" });
    defer a.free(settings);
    const db = try std.fs.path.join(a, &.{ dir, "window.kdb" });
    defer a.free(db);
    const alias = try std.mem.concat(a, u8, &.{ dir, "/./window.kdb" });
    defer a.free(alias);
    var windows: Group = .{ .gpa = a, .io = io, .file = settings };
    defer windows.deinit();
    const first = try windows.open(sample);
    const left = &first.workspace;
    var one: ui.Tester = undefined;
    try initTest(&one, first);
    var alive = true;
    defer if (alive) one.deinit();
    try expect(left.jump("joined"));
    try finish(first, &one);
    left.bookmark();
    try expect(one.shortcut(.{ .ctrl = true, .key = 'n' }));
    one.settle(0.12);
    try expect(windows.items.items.len == 2);
    const second = windows.items.items[1];
    const right = &second.workspace;
    var two: ui.Tester = undefined;
    try initTest(&two, second);
    defer two.deinit();
    try expect(right.inventory == null and right.recent.len == 1);
    right.open(sample);
    try finish(second, &two);
    try expect(right.jump("wide_zero"));
    try finish(second, &two);
    try expect(two.shortcut(.{ .ctrl = true, .key = 't' }));
    two.settle(0.1);
    try expect(right.tabs.len == 2 and left.tabs.len == 1 and right.current.address != left.current.address);
    try expect(left.book.dirty and left.note().marked and right.book.rows.items.len == 0);
    left.save(db);
    try expect(left.database != null);
    right.save(alias);
    try expect(right.database == null and std.mem.find(u8, right.error_message.text(), "另一个窗口") != null);
    try finish(first, &one);
    try expect(right.recent.len == 2 and std.mem.eql(u8, right.recent.paths[0], db));
    right.open(alias);
    try expect(right.database == null and right.tabs.len == 2);
    try expect(!first.exit.request(left));
    one.settle(0.15);
    try expect(one.hasText("退出前保存数据库？") and second.exit.phase == .idle);
    one.deinit();
    alive = false;
    windows.remove(first);
    right.open(alias);
    try finish(second, &two);
    try expect(right.current.address == 0x1000 and right.note().marked and right.tabs.len == 1);
}

test "macOS 卷按真实大小写规则识别已有和未创建目标" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const existing = try std.fs.path.join(a, &.{ dir, "Thing.kdb" });
    defer a.free(existing);
    const lower = try std.fs.path.join(a, &.{ dir, "thing.kdb" });
    defer a.free(lower);
    try tmp.dir.writeFile(io, .{ .sub_path = "Thing.kdb", .data = "database" });
    const lower_exists = std.Io.Dir.cwd().statFile(io, lower, .{}) catch null;
    try expect(project.sameTarget(io, existing, existing));
    try expect(project.sameTarget(io, existing, lower) == (lower_exists != null));
    const existing_alias = try std.fs.path.join(a, &.{ dir, "./Thing.kdb" });
    defer a.free(existing_alias);
    try expect(project.sameTarget(io, existing, existing_alias));
    try tmp.dir.symLink(io, "Thing.kdb", "thing-alias.kdb", .{});
    const symlink_alias = try std.fs.path.join(a, &.{ dir, "thing-alias.kdb" });
    defer a.free(symlink_alias);
    try expect(project.sameTarget(io, existing, symlink_alias));

    const future = try std.fs.path.join(a, &.{ dir, "Future.kdb" });
    defer a.free(future);
    const future_lower = try std.fs.path.join(a, &.{ dir, "future.kdb" });
    defer a.free(future_lower);
    try expect(project.sameTarget(io, future, future));
    try expect(project.sameTarget(io, future, future_lower) == (lower_exists != null));
}

test "选项窗口 · 单例、非模态、项目开关、快捷键录制与关闭清理" {
    if (builtin.os.tag != .linux or builtin.abi.isAndroid()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const file = try std.fs.path.join(a, &.{ dir, "recent.json" });
    defer a.free(file);
    const app = try a.create(nanoui.App);
    app.* = .{ .gpa = a, .io = io, .options = .{}, .headless = true };
    var windows: Group = .{ .gpa = a, .io = io, .file = file, .app = app };
    defer windows.deinit();
    defer app.destroy();
    const owner = try windows.open(@import("config").root ++ "/tests/fixtures/android-jni/aarch64-linux-android.so");
    const w = &owner.workspace;
    const prefs = @import("preferences.zig");
    var t: ui.Tester = undefined;
    try initTest(&t, owner);
    defer t.deinit();
    try expect(w.jump("ordinary_lookup"));
    try finish(owner, &t);
    try expect(t.hasText("ADRL"));
    try t.clickText("选项");
    t.settle(0.15);
    const child = owner.preferences.native orelse return error.MissingSettings;
    try expect(app.windows.items.len == 2 and windows.items.items.len == 1);
    try expect(w.dialog == null and owner.bar.current == null and !t.hasText("快捷键帮助"));
    try expect(t.shortcut(.{ .ctrl = true, .key = ',' }));
    try expect(owner.preferences.native == child and app.windows.items.len == 2);
    {
        var panel: ui.Tester = undefined;
        try panel.init(a, prefs.content(owner), .{ .width = 712, .height = 586, .scale = 1 });
        defer panel.deinit();
        panel.settle(0.2);
        try panel.clickText("合并 ADRP + ADD");
        t.settle(0.2);
        try expect(!w.layouts.adrl and t.hasText("000048b4"));
        try panel.clickText("数据引用连线");
        try expect(!w.listing.data_lines);
        try expect(t.shortcut(.{ .ctrl = true, .alt = true, .key = 'a' }));
        try finish(owner, &t);
        try expect(t.hasText("ADRL") and owner.preferences.native == child);
        panel.resize(390, 680);
        panel.settle(0.2);
        const last = panel.findText("快捷键").?;
        try expect(last.x >= 0 and last.x + last.w <= 390);
        try panel.clickText("快捷键");
        panel.settle(0.15);
        w.openDialog(.jump);
        w.input.set("ordinary_lookup");
        try panel.clickText("跳转到地址或符号");
        t.settle(0.1);
        try expect(w.keys.recording == .jump and w.dialog == .jump);
        panel.key(.escape);
        try expect(w.keys.recording == null and !owner.preferences.closing);
        try expect(std.mem.eql(u8, w.input.text(), "ordinary_lookup"));
        t.key(.escape);
        try expect(panel.shortcut(.{ .key = '3', .ctrl = true }));
        panel.settle(0.15);
        try expect(panel.hasText("反汇编指令"));
        try panel.clickText("工具栏");
        panel.settle(0.15);
        try expect(panel.hasText("可添加"));
        try panel.clickText("配色");
        panel.settle(0.1);
        try panel.clickText("暮色");
        panel.settle(0.15);
        try panel.clickText("应用配色");
    }
    nanoui.runFor(0.02);
    try expect(w.theme.active == .dusk and owner.preferences.native == null and app.windows.items.len == 1);
    t.resize(390, 680);
    t.settle(0.12);
    t.key(.f10);
    t.key(.left);
    t.key(.enter);
    t.settle(0.15);
    try expect(owner.preferences.native != null and owner.bar.current == null);
    {
        var panel: ui.Tester = undefined;
        try panel.init(a, prefs.content(owner), .{ .width = 712, .height = 586, .scale = 1, .dark = true });
        defer panel.deinit();
        panel.settle(0.2);
        try panel.clickText("命令面板");
        try expect(w.dialog == .palette);
        try expect(panel.shortcut(.{ .key = 'w', .ctrl = true }));
    }
    nanoui.runFor(0.02);
    try expect(owner.preferences.native == null and w.dialog == .palette);
    t.key(.escape);
    t.key(.f1);
    t.settle(0.15);
    try expect(owner.preferences.native != null and owner.preferences.pane == .keys and w.dialog == null);
    owner.exit.phase = .allowed;
    owner.window.?.close();
    try expect(app.windows.items.len == 0 and windows.items.items.len == 0);
}

test "退出确认后只关闭当前窗口，保存成功无需再次点击关闭" {
    if (builtin.os.tag != .linux or builtin.abi.isAndroid()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const db = try std.fs.path.join(a, &.{ dir, "exit.kdb" });
    defer a.free(db);
    const app = try a.create(nanoui.App);
    app.* = .{ .gpa = a, .io = io, .options = .{}, .headless = true };
    var windows: Group = .{ .gpa = a, .io = io, .file = null, .app = app };
    defer windows.deinit();
    defer app.destroy();
    const first = try windows.open(sample);
    const second = try windows.open(sample);
    {
        var t: ui.Tester = undefined;
        try initTest(&t, first);
        defer t.deinit();
        first.window.?.close();
        t.settle(0.1);
        try t.clickText("取消");
        nanoui.runFor(0.01);
        try expect(windows.items.items.len == 2 and first.exit.phase == .idle);
        first.window.?.close();
        t.settle(0.1);
        try t.clickText("不保存");
        t.settle(0.1);
        try expect(app.windows.items.len == 2);
    }
    nanoui.runFor(0.01);
    try expect(windows.items.items.len == 1 and windows.items.items[0] == second);
    try expect(app.windows.items.len == 1 and app.windows.items[0] == second.window.?);
    {
        var t: ui.Tester = undefined;
        try initTest(&t, second);
        defer t.deinit();
        second.workspace.bookmark();
        try expect(t.shortcut(.{ .ctrl = true, .key = 'q' }));
        t.settle(0.1);
        second.exit.path.set(db);
        try t.clickText("保存并退出");
        try finish(second, &t);
        try expect(second.workspace.saved and app.windows.items.len == 1);
    }
    nanoui.runFor(0.01);
    try expect(windows.items.items.len == 0 and app.windows.items.len == 0);
    try expect((try tmp.dir.statFile(io, "exit.kdb", .{})).size > 0);

    const empty = try windows.open(null);
    {
        var t: ui.Tester = undefined;
        try initTest(&t, empty);
        defer t.deinit();
        try expect(t.shortcut(.{ .ctrl = true, .key = 'q' }));
    }
    nanoui.runFor(0.01);
    try expect(windows.items.items.len == 0 and app.windows.items.len == 0);
}
