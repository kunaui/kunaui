const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const shortcut: ui.Shortcut = .{ .key = 't', .ctrl = true, .alt = true, .shift = true };

fn click(t: *ui.Tester, name: []const u8) !void {
    try t.clickText(name);
    t.settle(0.12);
}

fn launch(t: *ui.Tester) !void {
    try expect(t.shortcut(shortcut));
    t.settle(0.12);
    try expect(t.hasText("自定义工具栏"));
}

fn init(state: *State, t: *ui.Tester, file: []const u8) !void {
    const w = &state.workspace;
    w.recent.load(a, io, file);
    w.toolbar.load(w);
    try t.init(a, .init(state, State.view), .{ .width = 1280, .height = 780, .scale = 1 });
    t.settle(0.2);
}

fn before(t: *ui.Tester, left: []const u8, right: []const u8) !void {
    const first = t.findText(left) orelse return error.MissingFirstTool;
    // 菜单栏也有“跳转”，只比较同一行的按钮。
    for (t.ctx.nodes.items) |node| {
        if (node.content != .text or !std.mem.eql(u8, node.content.text.str, right)) continue;
        if (@abs(first.y - node.rect.y) < 4) return expect(first.x + first.w < node.rect.x);
    }
    return error.MissingSecondTool;
}

test "工具栏排序、隐藏、添加与恢复默认跨工作区生效，取消不改配置" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const file = try std.fs.path.join(a, &.{ dir, "recent.json" });
    defer a.free(file);
    try tmp.dir.writeFile(io, .{ .sub_path = "toolbar.json", .data =
        \\["theme","help","new_window"]
    });
    {
        var state = State.init(a, io);
        defer state.deinit();
        var t: ui.Tester = undefined;
        try init(&state, &t, file);
        defer t.deinit();
        const w = &state.workspace;
        try before(&t, "伪代码配色", "快捷键");
        try launch(&t);
        try click(&t, "隐藏");
        t.key(.escape);
        t.settle(0.12);
        try before(&t, "伪代码配色", "快捷键");
        try launch(&t);
        try click(&t, "下移");
        t.key(.down);
        try expect(t.shortcut(.{ .key = ' ' }));
        t.settle(0.12);
        try click(&t, "应用");
        try expect(w.dialog == null and !w.book.dirty and !t.hasText("新建窗口"));
        try before(&t, "快捷键", "伪代码配色");
    }
    {
        var state = State.init(a, io);
        defer state.deinit();
        var t: ui.Tester = undefined;
        try init(&state, &t, file);
        defer t.deinit();
        try before(&t, "快捷键", "伪代码配色");
        try expect(!t.hasText("新建窗口"));
        try click(&t, "伪代码配色");
        try expect(state.workspace.dialog == .theme);
        t.key(.escape);
        t.resize(390, 680);
        t.settle(0.15);
        try launch(&t);
        try click(&t, "恢复默认");
        try click(&t, "可添加");
        try expect(t.hasText("新建窗口"));
        try click(&t, "添加");
        try click(&t, "应用");
        t.resize(1280, 780);
        t.settle(0.15);
        try before(&t, "快捷键", "新建窗口");
        try expect(!t.hasText("伪代码配色"));
        try launch(&t);
        try click(&t, "恢复默认");
        t.key(.enter);
        t.settle(0.15);
        try expect(!t.hasText("新建窗口") and t.hasText("快捷键"));
    }
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try init(&state, &t, file);
    defer t.deinit();
    try expect(!state.workspace.toolbar.warning and !t.hasText("新建窗口"));
    state.workspace.open(@import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so");
    try @import("test_support.zig").finish(&state, &t);
    try before(&t, "全局搜索", "本地类型");
    try before(&t, "保存数据库", "跳转");
    t.resize(1119, 780);
    t.settle(0.15);
    try expect(!t.hasText("全局搜索") and t.hasText("分屏"));
    t.resize(1120, 780);
    t.settle(0.15);
    try click(&t, "全局搜索");
    try expect(state.workspace.dialog == .find);
}

test "工具栏拒绝重复、未知和无效设置，跨窗口刷新不丢失草稿" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const file = try std.fs.path.join(a, &.{ dir, "recent.json" });
    defer a.free(file);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try init(&state, &t, file);
    defer t.deinit();
    const w = &state.workspace;
    try expect(!w.toolbar.warning);
    var oversized: [4097]u8 = @splat(' ');
    @memcpy(oversized[0..2], "[]");
    for ([_][]const u8{ "[\"theme\",\"theme\"]", "[\"theme\",\"quit\"]", "[1]", "{}", "[", &oversized }) |bad| {
        try tmp.dir.writeFile(io, .{ .sub_path = "toolbar.json", .data = bad });
        w.toolbar.load(w);
        t.frame();
        try expect(w.toolbar.warning and t.hasText("快捷键") and !t.hasText("伪代码配色"));
    }
    try launch(&t);
    try expect(t.containsText("无法读取工具栏设置"));
    try click(&t, "可添加");
    try click(&t, "添加");
    try tmp.dir.writeFile(io, .{ .sub_path = "toolbar.json", .data = "[]" });
    w.toolbar.load(w);
    try click(&t, "应用");
    try expect(!w.toolbar.warning);
    try before(&t, "快捷键", "新建窗口");
    try tmp.dir.writeFile(io, .{ .sub_path = "toolbar.json", .data = "[]" });
    w.toolbar.load(w);
    t.settle(0.12);
    try expect(!w.toolbar.warning and !t.hasText("快捷键"));
    try launch(&t);
    try expect(t.containsText("从「可添加」中选择工具"));
}

test "窄屏更多菜单可点击和键盘执行，放宽窗口后恢复完整顺序" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const file = try std.fs.path.join(a, &.{ dir, "recent.json" });
    defer a.free(file);
    try tmp.dir.writeFile(io, .{ .sub_path = "toolbar.json", .data =
        \\["theme","recent","palette","new_window","toolbar","help"]
    });
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try init(&state, &t, file);
    defer t.deinit();
    t.resize(320, 680);
    t.settle(0.15);
    try click(&t, "更多");
    try expect(t.hasText("自定义工具栏") and t.hasText("快捷键帮助"));
    t.key(.enter);
    try expect(state.workspace.dialog == .toolbar);
    t.key(.escape);
    t.settle(0.12);
    try click(&t, "更多");
    try click(&t, "快捷键帮助");
    try expect(state.workspace.dialog == .help);
    t.key(.escape);
    t.settle(0.12);
    try click(&t, "更多");
    t.resize(1280, 780);
    t.settle(0.15);
    try before(&t, "伪代码配色", "自定义工具栏");
    try expect(state.bar.current == null and !t.hasText("更多"));
    try click(&t, "自定义工具栏");
    try expect(state.workspace.dialog == .toolbar);
}
