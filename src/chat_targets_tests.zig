const std = @import("std");
const ui = @import("nanoui").ui;
const App = @import("app.zig").State;
const W = @import("workspace.zig").Workspace;
const targets = @import("chat_targets.zig");
const agent = @import("chat_agent.zig");
const Call = @import("chat_transport.zig").Call;
const support = @import("test_support.zig");
const t = std.testing;
const a = t.allocator;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";
const suggestions =
    \\```kunaui
    \\[{"name":"rename_variable","arguments":{"address":"0x1000","variable":"status","name":"result"}},
    \\ {"name":"rename","arguments":{"address":"0x102c","name":"second_value"}},
    \\ {"name":"set_comment","arguments":{"address":"0x1055","comment":"ignored"}}]
    \\```
;

fn setup(app: *App, tester: *ui.Tester) !void {
    try tester.init(a, app.content(), .{ .width = 1200, .height = 850, .scale = 1 });
    errdefer tester.deinit();
    const w = &app.workspace;
    w.open(sample);
    try support.finish(app, tester);
    w.openAt(0x1000, .pseudocode);
    try support.finish(app, tester);
    w.chat.initialized = true;
    w.chat.model.set("local");
    w.chat.url.set("http://127.0.0.1/v1/responses");
}

fn click(tester: *ui.Tester, label: []const u8) !void {
    try tester.clickText(label);
    tester.settle(0.15);
}

fn batch(w: *W) !*agent.Run {
    const run = try agent.Run.create(w, null);
    try run.trace.targets.add(0x1000);
    try run.trace.targets.add(0x102c);
    try run.trace.targets.add(0x1055);
    w.chat.turns[0] = .{ .context = null, .prompt = try a.dupe(u8, "比较三个函数"), .buffer = try a.dupe(u8, suggestions), .len = suggestions.len, .trace = run.trace };
    w.chat.count = 1;
    return run;
}

test "Agent 范围 · 选择顺序、去重、移除、超限和同范围上下文" {
    var set: targets.Set = .{};
    for (0..8) |i| try set.add(i);
    try set.add(4);
    try t.expectError(error.TooManyTargets, set.add(8));
    set.remove(2);
    try set.add(8);
    try t.expectEqualSlices(u64, &.{ 0, 1, 3, 4, 5, 6, 7, 8 }, set.addresses());
    var app = App.init(a, t.io);
    defer app.deinit();
    const s = &app.workspace.chat;
    const run = try batch(&app.workspace);
    defer run.destroy();
    s.targets = run.trace.targets;
    const same = try s.payload(a, "比较", null);
    defer a.free(same);
    try t.expect(std.mem.find(u8, same, "比较三个函数") != null);
    s.targets.remove(2);
    const changed = try s.payload(a, "比较", null);
    defer a.free(changed);
    try t.expect(std.mem.find(u8, changed, "0x1000 0x102c") != null);
    try t.expect(std.mem.find(u8, changed, "0x1055") == null and std.mem.find(u8, changed, "比较三个函数") == null);
}

test "Agent 范围 · 侧栏多选后取消写授权，窄屏调整范围不改变导航" {
    var app = App.init(a, t.io);
    defer app.deinit();
    var tester: ui.Tester = undefined;
    try setup(&app, &tester);
    defer tester.deinit();
    const w = &app.workspace;
    const s = &w.chat;
    s.write_owner = 0x1000;
    s.agent_mode = true;
    const before = w.current;
    tester.setMods(.{ .ctrl = true });
    try click(&tester, "wide_zero");
    try click(&tester, "atomic_status");
    tester.setMods(.{});
    try t.expect(w.multi.count() == 2);
    try t.expect(tester.shortcut(.{ .key = 'k', .ctrl = true, .shift = true }));
    tester.settle(0.2);
    try click(&tester, "分析范围");
    try click(&tester, "加入所选 2");
    try click(&tester, "加入当前");
    try t.expect(s.write_owner == null);
    tester.resize(390, 680);
    tester.settle(0.2);
    try click(&tester, "确认范围");
    try t.expect(s.targets.len == 3 and !tester.hasText("允许本轮写入"));
    try t.expect(s.targets.contains(0x1000) and s.targets.contains(0x102c) and s.targets.contains(0x1055));
    try click(&tester, "分析范围 · 3 个函数");
    try click(&tester, "移除全部");
    try click(&tester, "取消");
    try t.expect(s.targets.len == 3 and std.meta.eql(before, w.current));
    try click(&tester, "Agent");
    try t.expect(s.targets.len == 0 and !s.agent_mode);
}

test "Agent 范围 · 禁止全局检索、越界读写及未读取的建议，支持离线缺页" {
    var app = App.init(a, t.io);
    defer app.deinit();
    var tester: ui.Tester = undefined;
    try setup(&app, &tester);
    defer tester.deinit();
    const w = &app.workspace;
    w.offline = true;
    const run = try batch(w);
    defer run.destroy();
    const payload = try run.payload(a, "local");
    defer a.free(payload);
    try t.expect(std.mem.find(u8, payload, "list_functions") == null and std.mem.find(u8, payload, "rename_variable") == null);
    const calls = [_]Call{
        .{ .id = "1", .name = "get_pseudocode", .arguments = "{\"address\":\"0x1000\"}" },
        .{ .id = "2", .name = "get_pseudocode", .arguments = "{\"address\":\"0x102c\"}" },
        .{ .id = "3", .name = "get_disassembly", .arguments = "{\"address\":\"0x109a\"}" },
        .{ .id = "4", .name = "rename", .arguments = "{\"address\":\"0x1000\",\"name\":\"forbidden\"}" },
    };
    try run.begin(&calls, "");
    for (calls, 0..) |_, i| try t.expect((try run.advance()) == (i == 3));
    const trace = run.trace;
    try t.expectEqualSlices(u64, &.{0x1000}, trace.seen.addresses());
    try t.expectEqualStrings("离线缺页", trace.steps[1].failure.?);
    try t.expectEqualStrings("超出目标范围", trace.steps[2].failure.?);
    try t.expectEqualStrings("已拒绝", trace.steps[3].failure.?);
    const r = &w.chat.turns[0].review;
    r.parseTargets(w, trace.seen.addresses(), suggestions);
    try t.expect(r.items[0].status == .pending and r.items[1].status == .invalid and r.items[2].status == .invalid);
    r.items[1].apply(w);
    try t.expect(w.edits.past.len == 0 and w.book.at(0x1000).alias.len == 0);
}

test "Agent 范围 · 声明预览、重新审查、跨函数提交和重开后整轮回滚" {
    var app = App.init(a, t.io);
    defer app.deinit();
    var tester: ui.Tester = undefined;
    try setup(&app, &tester);
    defer tester.deinit();
    const w = &app.workspace;
    const s = &w.chat;
    const run = try batch(w);
    defer run.destroy();
    try run.trace.seen.add(0x1000);
    try run.trace.seen.add(0x102c);
    const r = &s.turns[0].review;
    r.parseTargets(w, run.trace.seen.addresses(), suggestions);
    s.visible = true;
    tester.settle(0.25);
    try click(&tester, "预览 L3");
    try t.expect(tester.containsText("int result;") and w.edits.past.len == 0);
    try click(&tester, "跳过");
    try t.expect(r.items[0].status == .dismissed);
    try click(&tester, "重新审查");
    try click(&tester, "应用");
    try support.finish(&app, &tester);
    try t.expect(r.items[0].status == .applied);
    r.items[1].apply(w);
    try t.expectEqualStrings("second_value", w.book.at(0x102c).alias);
    try t.expect(w.edits.agent.len == 1 and w.edits.agent.rounds[0].journal.count() == 2);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(scratch, &.{ try tmp.dir.realPathFileAlloc(t.io, ".", scratch), "scope.kdb" });
    w.save(path);
    try support.finish(&app, &tester);
    w.open(path);
    try support.finish(&app, &tester);
    try t.expect(w.edits.agent.len == 1 and w.edits.agent.rounds[0].journal.count() == 2);
    w.chat.archive.open(w);
    w.chat.archive.rollback(w);
    try support.finish(&app, &tester);
    try t.expectEqualStrings("", w.book.at(0x102c).alias);
    try t.expect(w.pages.get(.{ .kind = .pseudocode, .address = 0x1000 }).?.request.edits.len == 0);
}
