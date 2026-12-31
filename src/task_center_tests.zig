const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const support = @import("test_support.zig");
const a = std.testing.allocator;
const io = std.testing.io;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";

test "任务中心预计剩余时间只在有进度样本时显示" {
    const tasks = @import("task_center.zig");
    try std.testing.expect(tasks.eta(0, 1, 10) == null);
    try std.testing.expect(tasks.eta(10, 0, 10) == null);
    try std.testing.expect(tasks.eta(10, 10, 10) == null);
    try std.testing.expectEqual(@as(?u64, 30), tasks.eta(10, 2, 8));
}

test "任务中心汇总自动分析并支持打开详情" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "task.so", io, .{});
    const path = try tmp.dir.realPathFileAlloc(io, "task.so", a);
    defer a.free(path);
    var state = State.init(a, io);
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer tester.deinit();
    state.workspace.open(path);
    try support.finish(&state, &tester);
    try std.testing.expect(tester.shortcut(.{ .key = 'a', .ctrl = true, .shift = true }));
    try std.testing.expect(appCenterVisible(&tester));
    try std.testing.expect(tester.containsText("Kuna 自动分析"));
    try tester.clickText("Kuna 自动分析");
    tester.settle(0.1);
    try std.testing.expect(tester.containsText("文件索引"));
    try std.testing.expect(state.workspace.tasks.details);
    try support.clickTop(&tester, "全部任务");
    try std.testing.expect(tester.hasText("全部完成"));
    try std.testing.expect(state.workspace.auto.completedCount(&state.workspace) == @import("auto_analysis.zig").stages.len);
}

test "任务中心窄屏显示空闲状态" {
    var state = State.init(a, io);
    defer state.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(a, .init(&state, State.view), .{ .width = 390, .height = 680, .scale = 1 });
    defer tester.deinit();
    try std.testing.expect(tester.shortcut(.{ .key = 'a', .ctrl = true, .shift = true }));
    tester.settle(0.15);
    try std.testing.expect(appCenterVisible(&tester));
    try std.testing.expect(tester.containsText("当前没有后台任务"));
}

const expect = std.testing.expect;
const click = support.clickTop;

fn center(t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .key = 'a', .ctrl = true, .shift = true }));
    t.settle(0.15);
    try expect(appCenterVisible(t));
}

fn appCenterVisible(t: *ui.Tester) bool {
    return t.hasText("任务中心") and t.hasText("AI 分析队列");
}

test "任务中心内存 · 窄屏按秒显示 RSS，缺样隐藏，关闭后停止采样" {
    var app = State.init(a, io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, app.content(), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    const tasks = &app.workspace.tasks;
    t.settle(0.2);
    try expect(tasks.rss == null and tasks.sample_at == 0);
    try center(&t);
    switch (@import("builtin").os.tag) {
        .linux, .macos, .windows => {},
        else => {
            try expect(tasks.rss == null and tasks.sample_at == 0 and !t.containsText("RSS "));
            return;
        },
    }
    const first = tasks.rss orelse return error.MissingResidentMemory;
    var buf: [48]u8 = undefined;
    try expect(t.hasText(try std.fmt.bufPrint(&buf, "RSS {d} MiB", .{first})));
    const deadline = tasks.sample_at;
    try expect(t.ctx.frame_in == 1);
    tasks.rss = null;
    t.advance(0.25);
    try expect(!t.containsText("RSS ") and tasks.sample_at == deadline);
    t.advance(0.8);
    try expect(t.containsText("RSS ") and tasks.sample_at > deadline);
    t.key(.escape);
    const last = tasks.sample_at;
    t.advance(1.1);
    try expect(app.workspace.dialog == null and tasks.sample_at == last and t.ctx.frame_in == null);
}

fn finishUnity(app: *State, t: *ui.Tester) !void {
    for (0..200) |_| {
        t.frame();
        if (app.workspace.il2cpp.job == null and app.workspace.il2cpp_reports.job == null) return t.settle(0.12);
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.Timeout;
}

test "任务中心 · 元数据取消后重试并在比较失败时保留两边输入" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data = @import("il2cpp_metadata_tests.zig").fixture();
    try tmp.dir.writeFile(io, .{ .sub_path = "input.dat", .data = &data });
    const path = try tmp.dir.realPathFileAlloc(io, "input.dat", a);
    defer a.free(path);
    var app = State.init(a, io);
    defer app.deinit();
    const w = &app.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, app.content(), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    w.openDialog(.il2cpp);
    w.input.set(path);
    try w.il2cpp.load(w, path);
    w.il2cpp.job.?.cancel();
    try center(&t);
    try finishUnity(&app, &t);
    try expect(t.hasText("已取消") and w.il2cpp.metadata == null);
    try click(&t, "重新解析");
    try finishUnity(&app, &t);
    try expect(w.il2cpp.metadata.?.methods.len > 0 and w.dialog == .tasks);
    try click(&t, "IL2CPP 元数据");
    try expect(w.dialog == .il2cpp);
    w.il2cpp.query.set("play");
    w.openDialog(.il2cpp_diff);
    const reports = &w.il2cpp_reports;
    const right = try std.mem.concat(a, u8, &.{ path, ".next" });
    defer a.free(right);
    reports.path.set(right);
    reports.start(w, &t.ctx);
    try center(&t);
    try finishUnity(&app, &t);
    try expect(t.hasText("找不到对比文件。"));
    try tmp.dir.writeFile(io, .{ .sub_path = "input.dat.next", .data = &data });
    try click(&t, "重新比较");
    try finishUnity(&app, &t);
    try expect(reports.diff_report.?.rows.len == 0);
    t.key(.escape);
    t.settle(0.15);
    try expect(w.dialog == .il2cpp_diff and t.hasText("未发现元数据差异"));
    t.key(.escape);
    try expect(w.dialog == .il2cpp);
    try std.testing.expectEqualStrings("play", w.il2cpp.query.text());
}

test "任务中心 · 取消数据库保存保留旧版本，提交后拒绝取消" {
    const db = @import("database.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const path = try std.fs.path.join(alloc, &.{ dir, "state.kdb" });
    const initial: db.Data = .{ .path = sample, .session = "old", .entries = &.{} };
    var changed = initial;
    changed.session = "new";
    try db.save(alloc, path, initial);
    var cancelled: db.Progress = .{};
    try expect(cancelled.cancel());
    try std.testing.expectError(error.Cancelled, db.saveChecked(alloc, path, changed, null, &cancelled));
    try std.testing.expectEqualStrings("old", (try db.load(alloc, path)).session);
    var committed: db.Progress = .{};
    try db.saveChecked(alloc, path, changed, null, &committed);
    try expect(committed.stage.load(.acquire) == .committing);
    try expect(!committed.cancel());
    try std.testing.expectEqualStrings("new", (try db.load(alloc, path)).session);
}

test "任务中心 · 队列重试检查原模型，保存失败返回另存为" {
    var app = State.init(a, io);
    defer app.deinit();
    const w = &app.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, app.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    w.open(sample);
    try support.finish(&app, &t);
    const s = &w.chat;
    s.initialized = true;
    s.agent_mode = true;
    s.url.set("http://127.0.0.1/v1/responses");
    s.model.set("local");
    s.draft.set("explain");
    s.queue.enqueue(w);
    s.queue.pause("已暂停");
    s.model.set("other");
    try center(&t);
    try click(&t, "重试任务");
    try expect(!s.queue.running and s.job == null and s.queue.len == 1 and s.queue.notice != null);
    try std.testing.expect(std.mem.startsWith(u8, s.queue.notice.?, "模型或连接已变化"));
    try click(&t, "AI 分析队列");
    try expect(w.dialog == null and s.visible and s.queue.visible and t.hasText("explain"));
    const wrong = sample ++ "/invalid.kdb";
    w.save(wrong);
    try center(&t);
    try support.waitForJobs(&app, &t);
    try expect(w.tasks.database.failure != null and t.hasText("重试操作"));
    try click(&t, "重试操作");
    try expect(w.dialog == .save);
    try std.testing.expectEqualStrings(wrong, w.input.text());
}

test "任务中心 · 释放闲置索引后离线保留代码、别名和活动筛选，重新打开函数树" {
    var app = State.init(a, io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&app, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &app.workspace;
    w.open(sample);
    try support.finish(&app, &t);
    try expect(w.jump("joined"));
    w.switchTo(.pseudocode);
    try support.finish(&app, &t);
    const code = w.page().?;
    const idx = w.current.symbol.?;
    w.offline = true;
    w.book.put(a, .{ .owner = w.current.address, .address = w.current.address, .alias = "检查结果" });
    const tree = @import("function_tree.zig");
    tree.toggle(w);
    tree.toggle(w);
    w.query.set("检查");
    w.filter();
    t.resize(390, 680);
    try center(&t);
    try click(&t, "释放缓存");
    try expect(!t.hasText("释放缓存") and w.groups.tree.paths.capacity == 0);
    try expect(w.page() == code and w.loading == null and w.book.dirty);
    try std.testing.expectEqualStrings("检查结果", w.book.name(w.functions()[idx]));
    try std.testing.expectEqualSlices(usize, &.{idx}, w.matches.items);
    t.key(.escape);
    w.query.clear();
    @import("functions.zig").refine(w);
    try expect(w.matches.items.len == w.functions().len);
    tree.toggle(w);
    try expect(w.groups.tree.paths.items.len == w.functions().len);
    try w.find.hits.ensureTotalCapacity(a, 100000);
    @import("view_cache.zig").trim(w);
    try expect(w.find.hits.capacity == 0 and w.groups.tree.paths.items.len == w.functions().len);
    try expect(w.page() == code and w.offline);
}

test "任务中心 · 暂停自动分析不会误取消独立元数据读取" {
    var app = State.init(a, io);
    defer app.deinit();
    const w = &app.workspace;
    w.open(sample);
    for (0..500) |_| {
        w.sync();
        if (w.auto.running) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    try expect(w.auto.running);
    try w.il2cpp.load(w, sample);
    w.auto.pause(w);
    try expect(w.auto.paused and !w.auto.running and w.loading == null);
    try expect(!w.il2cpp.job.?.cancelled.load(.acquire));
}
