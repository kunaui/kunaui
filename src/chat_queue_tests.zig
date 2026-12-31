const std = @import("std");
const ui = @import("nanoui").ui;
const App = @import("app.zig").State;
const support = @import("test_support.zig");
const t = std.testing;
const a = t.allocator;
const root = @import("config").root ++ "/tests/fixtures/";

test "Agent 队列 · 失败保留原任务，成功后才移除" {
    var q: @import("chat_queue.zig").Queue = .{};
    const a0 = a;
    q.endpoint = try a0.dupe(u8, "http://127.0.0.1/v1/responses");
    q.model = try a0.dupe(u8, "local");
    q.items[0] = .{ .id = 7, .prompt = try a0.dupe(u8, "retry me"), .scope = .{} };
    q.len = 1;
    q.running = true;
    q.active = 7;
    q.finish(a0, 7, false);
    try t.expect(q.len == 1 and !q.running and q.active == null and q.notice != null);
    q.running = true;
    q.active = 7;
    q.finish(a0, 7, true);
    try t.expect(q.len == 0 and !q.running and q.endpoint.len == 0 and q.model.len == 0);
}

fn setup(app: *App, tester: *ui.Tester, sample: []const u8) !void {
    try tester.init(a, app.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    errdefer tester.deinit();
    const w = &app.workspace;
    w.open(sample);
    try support.finish(app, tester);
    w.chat.initialized = true;
    w.chat.model.set("local");
    w.chat.url.set("http://127.0.0.1/v1/responses");
}

fn click(tester: *ui.Tester, label: []const u8) !void {
    try tester.clickText(label);
    tester.settle(0.18);
}

test "Agent 队列 · 固定函数和问题，窄屏置顶移除，切换模型后暂停" {
    var app = App.init(a, t.io);
    defer app.deinit();
    const w = &app.workspace;
    var tester: ui.Tester = undefined;
    try setup(&app, &tester, root ++ "got-slot-noreturn/status_x86_64.so");
    defer tester.deinit();
    const s = &w.chat;
    const q = &s.queue;
    w.openAt(0x1000, .assembly);
    try support.finish(&app, &tester);
    try click(&tester, "AI");
    try click(&tester, "Agent");
    tester.typeText("first");
    tester.settle(0.12);
    try click(&tester, "排队");
    try t.expect(q.len == 1 and !q.running and s.job == null and s.draft.text().len == 0);
    try click(&tester, "wide_zero");
    try support.finish(&app, &tester);
    s.draft.set("second");
    tester.settle(0.2);
    try click(&tester, "排队");
    tester.resize(390, 680);
    tester.settle(0.2);
    try click(&tester, "队列 2");
    try t.expect(tester.hasText("first") and tester.hasText("second"));
    try click(&tester, "置顶");
    try t.expectEqualSlices(u64, &.{0x102c}, q.items[0].scope.addresses());
    try t.expectEqualSlices(u64, &.{0x1000}, q.items[1].scope.addresses());
    try click(&tester, "移除");
    try t.expect(q.len == 1);
    try t.expectEqualStrings("first", q.items[0].prompt);
    s.model.set("different");
    try click(&tester, "开始队列");
    try t.expect(!q.running and s.job == null and s.count == 0 and q.len == 1 and q.notice != null);
    try click(&tester, "已暂停 1");
    try t.expect(tester.containsText("未发送任务"));
    try click(&tester, "清空等待");
    try t.expect(q.len == 0 and q.endpoint.len == 0);
}

test "Agent 队列 · 不继承写入授权和附件，超限不丢草稿，清空解除所有任务" {
    var app = App.init(a, t.io);
    defer app.deinit();
    var tester: ui.Tester = undefined;
    try setup(&app, &tester, root ++ "got-slot-noreturn/status_x86_64.so");
    defer tester.deinit();
    const w = &app.workspace;
    const s = &w.chat;
    const q = &s.queue;
    w.openAt(0x1000, .assembly);
    try support.finish(&app, &tester);
    s.agent_mode = true;
    s.draft.set("read");
    s.write_owner = 0x1000;
    q.enqueue(w);
    try t.expect(q.len == 0 and s.write_owner == 0x1000);
    s.write_owner = null;
    s.context = .{ .text = try a.dupe(u8, "private"), .address = 0x1000, .source = false, .lines = 1, .whole = false };
    q.enqueue(w);
    try t.expect(q.len == 0 and s.context != null);
    s.detach(a);
    for (0..6) |_| {
        s.draft.set("read");
        q.enqueue(w);
    }
    s.draft.set("keep");
    q.enqueue(w);
    try t.expect(q.len == 6 and s.problem != null);
    try t.expectEqualStrings("keep", s.draft.text());
    s.clear(a);
    try t.expect(q.len == 0 and !q.running and !s.agent_mode);
}

test "Agent 队列 · 切到窄屏后跟随最后一条完成的回答" {
    var app = App.init(a, t.io);
    defer app.deinit();
    var tester: ui.Tester = undefined;
    try setup(&app, &tester, root ++ "got-slot-noreturn/status_x86_64.so");
    defer tester.deinit();
    const s = &app.workspace.chat;
    s.visible = true;
    s.agent_mode = true;
    for (0..3) |i| {
        const text = if (i == 2) "最新回答" else "历史回答";
        s.turns[i] = .{ .task_id = i + 1, .context = null, .prompt = try a.dupe(u8, "逐项分析\n说明调用关系"), .buffer = try a.dupe(u8, text), .len = text.len };
        s.count += 1;
    }
    s.reveal = 2;
    tester.settle(0.3);
    tester.resize(390, 680);
    tester.settle(0.35);
    const last = tester.findText("最新回答") orelse return error.MissingReply;
    const composer = tester.findText("分析范围") orelse return error.MissingComposer;
    try t.expect(last.y > 120 and last.y + last.h <= composer.y);
}

test "Agent 调用链 · 保留真实调用点，确认前不发送，范围调整清除旧关系" {
    var app = App.init(a, t.io);
    defer app.deinit();
    var tester: ui.Tester = undefined;
    try setup(&app, &tester, root ++ "android-binder/x86_64-linux-android.so");
    defer tester.deinit();
    const w = &app.workspace;
    const s = &w.chat;
    try t.expect(w.jump("define_level"));
    try support.finish(&app, &tester);
    try t.expect(tester.shortcut(.{ .key = 'p', .ctrl = true, .alt = true }));
    try support.finish(&app, &tester);
    tester.typeText("0x4b20");
    tester.key(.enter);
    tester.settle(0.2);
    try click(&tester, "交给 AI");
    try t.expect(w.dialog == null and s.visible and s.target_editor.visible and s.job == null and s.targets.len == 0);
    try t.expect(tester.containsText("调用点 0x4a63"));
    try click(&tester, "确认范围");
    try t.expectEqualSlices(u64, &.{ 0x4a30, 0x4b20 }, s.targets.addresses());
    try t.expect(s.agent_mode and !s.targets.contains(0x4a63));
    const text = try s.targets.question(a, "follow");
    defer a.free(text);
    try t.expect(std.mem.find(u8, text, "0x4a30 @ 0x4a63 → 0x4b20") != null);
    s.draft.set("follow");
    s.queue.enqueue(w);
    var scope = s.queue.items[0].scope;
    try t.expect(scope.sites.?[0] == 0x4a63);
    scope.remove(1);
    try scope.add(0x4b20);
    try t.expect(scope.sites == null and !scope.same(&s.queue.items[0].scope));
}
