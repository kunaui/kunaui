const std = @import("std");
const ui = @import("nanoui").ui;
const App = @import("app.zig").State;
const W = @import("workspace.zig").Workspace;
const Run = @import("chat_agent.zig").Run;
const Call = @import("chat_transport.zig").Call;
const support = @import("test_support.zig");
const history = @import("edit_history.zig");
const notes = @import("notes.zig");
const t = std.testing;
const a = t.allocator;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";
const addr = 0x1000;
const read: Call = .{ .id = "p", .name = "get_pseudocode", .arguments = "{\"address\":\"0x1000\"}" };
const rename: Call = .{ .id = "n", .name = "rename", .arguments = "{\"address\":\"0x1000\",\"name\":\"return_code\"}" };
const comment: Call = .{ .id = "c", .name = "set_comment", .arguments = "{\"address\":\"0x1000\",\"comment\":\"读取状态\"}" };
const variable: Call = .{ .id = "v", .name = "rename_variable", .arguments = "{\"address\":\"0x1000\",\"variable\":\"status\",\"name\":\"result\"}" };

fn setup(app: *App, tester: *ui.Tester) !void {
    try tester.init(a, app.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    errdefer tester.deinit();
    const w = &app.workspace;
    w.open(sample);
    try support.finish(app, tester);
    w.openAt(addr, .pseudocode);
    try support.finish(app, tester);
    w.auto.paused = true;
}

fn turn(w: *W) !*Run {
    const run = try Run.create(w, addr);
    const s = &w.chat;
    s.turns[s.count] = .{ .context = null, .prompt = try a.dupe(u8, "检查当前函数"), .buffer = try a.dupe(u8, "ok"), .len = 2, .trace = run.trace };
    s.count += 1;
    run.trace.writable = true;
    return run;
}

test "Agent 写入 · 限定入口、拒绝越界，回退保留手动注释与上一轮" {
    var app = App.init(a, t.io);
    defer app.deinit();
    var tester: ui.Tester = undefined;
    try setup(&app, &tester);
    defer tester.deinit();
    const w = &app.workspace;
    const s = &w.chat;
    const first = try turn(w);
    defer first.destroy();
    try first.begin(&.{ read, comment }, "");
    try t.expect(!try first.advance());
    try t.expect(try first.advance());
    try t.expectEqualStrings("读取状态", w.book.at(addr).comment);
    const second = try turn(w);
    defer second.destroy();
    const cross: Call = .{ .id = "x", .name = "rename", .arguments = "{\"address\":\"0x102c\",\"name\":\"other\"}" };
    try second.begin(&.{ comment, read, cross, rename }, "");
    for (0..4) |i| try t.expect((try second.advance()) == (i == 3));
    try t.expect(second.trace.steps[0].failure != null and second.trace.steps[2].failure != null);
    try t.expectEqualStrings("", w.book.at(0x102c).alias);
    try t.expectEqualStrings("return_code", w.book.at(addr).alias);
    for (0..18) |i| _ = try notes.setComment(w, w.book.at(addr), if (i % 2 == 0) "A" else "B");
    s.rewind(w);
    try t.expect(s.count == 1 and w.edits.past.len == 16);
    try t.expectEqualStrings("", w.book.at(addr).alias);
    try t.expectEqualStrings("B", w.book.at(addr).comment);
    s.rewind(w);
    try t.expect(s.count == 1 and s.problem != null);
    try t.expectEqualStrings("B", w.book.at(addr).comment);
}

test "Agent 写入 · 推理期间发生手动编辑后必须重新读取" {
    var app = App.init(a, t.io);
    defer app.deinit();
    var tester: ui.Tester = undefined;
    try setup(&app, &tester);
    defer tester.deinit();
    const w = &app.workspace;
    const run = try turn(w);
    defer run.destroy();
    try run.begin(&.{ read, comment, read, rename }, "");
    try t.expect(!try run.advance());
    _ = try notes.setComment(w, w.book.at(addr), "手动填写");
    try t.expect(!try run.advance());
    try t.expectEqualStrings("原值已变", run.trace.steps[1].failure.?);
    try t.expect(!try run.advance());
    try t.expect(try run.advance());
    try t.expectEqualStrings("return_code", w.book.at(addr).alias);
    w.chat.rewind(w);
    try t.expectEqualStrings("手动填写", w.book.at(addr).comment);
    try t.expectEqualStrings("", w.book.at(addr).alias);
}

test "Agent 写入 · 变量与多项标注一起回滚，取消验证保留对话，保存后重开" {
    var app = App.init(a, t.io);
    defer app.deinit();
    var tester: ui.Tester = undefined;
    try setup(&app, &tester);
    defer tester.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    const db = try std.fs.path.join(a, &.{ dir, "agent.kdb" });
    defer a.free(db);
    const w = &app.workspace;
    w.save(db);
    try support.finish(&app, &tester);
    const run = try turn(w);
    defer run.destroy();
    try run.begin(&.{ read, rename, comment, variable }, "");
    for (0..4) |_| try t.expect(!try run.advance());
    try support.finish(&app, &tester);
    try t.expect(try run.advance());
    try t.expect(w.chat.turns[0].journal.count() == 3);
    try t.expect(std.mem.find(u8, w.page().?.code, "int result;") != null);
    try support.finish(&app, &tester);
    w.chat.rewind(w);
    try t.expect(w.chat.rewinding);
    w.cancel();
    tester.settle(0.15);
    try t.expect(!w.chat.rewinding and w.chat.count == 1);
    try t.expectEqualStrings("return_code", w.book.at(addr).alias);
    try t.expectEqualStrings("读取状态", w.book.at(addr).comment);
    w.chat.rewind(w);
    try support.finish(&app, &tester);
    try t.expect(w.chat.count == 0 and w.edits.past.len == 0 and w.edits.future.len == 0);
    try t.expect(w.page().?.request.edits.len == 0 and w.saved);
    w.open(db);
    try support.finish(&app, &tester);
    try t.expectEqualStrings("", w.book.at(addr).alias);
    try t.expectEqualStrings("", w.book.at(addr).comment);
    try t.expect(w.cached(.pseudocode).?.request.edits.len == 0);
}

test "Agent 写入 · 窄屏确认与取消，回退手动采纳的建议并清理重做" {
    var app = App.init(a, t.io);
    defer app.deinit();
    var tester: ui.Tester = undefined;
    try setup(&app, &tester);
    defer tester.deinit();
    const w = &app.workspace;
    const s = &w.chat;
    s.visible = true;
    s.initialized = true;
    s.agent_mode = true;
    const run = try turn(w);
    defer run.destroy();
    const r = &s.turns[0].review;
    r.parse(w, addr, "```kunaui\n[{\"name\":\"rename\",\"arguments\":" ++ rename.arguments ++ "},{\"name\":\"set_comment\",\"arguments\":" ++ comment.arguments ++ "}]\n```");
    r.items[0].apply(w);
    r.items[1].apply(w);
    history.run(w, false);
    r.start = 0;
    r.end = 0;
    tester.resize(390, 680);
    tester.settle(0.2);
    try tester.clickText("允许本轮写入");
    try t.expect(s.write_owner == addr);
    try tester.clickText("上一轮");
    tester.settle(0.1);
    try tester.clickText("取消");
    tester.settle(0.1);
    try t.expect(s.count == 1 and w.edits.future.len == 1);
    try tester.clickText("上一轮");
    tester.settle(0.1);
    try tester.clickText("回滚并返回");
    tester.settle(0.1);
    try t.expect(s.count == 0 and s.write_owner == null and w.edits.future.len == 0);
    try t.expectEqualStrings("", w.book.at(addr).alias);
    try t.expectEqualStrings("检查当前函数", s.draft.text());
}

fn runNotes(w: *W, calls: []const Call) !void {
    const run = try turn(w);
    defer run.destroy();
    try run.begin(calls, "");
    for (calls, 0..) |_, i| try t.expect((try run.advance()) == (i + 1 == calls.len));
    try t.expectEqual(calls.len - 1, w.chat.turns[w.chat.count - 1].journal.count());
}

test "Agent 记录 · 跨会话回滚一整轮，保留独立书签，不写聊天内容" {
    var app = App.init(a, t.io);
    defer app.deinit();
    var tester: ui.Tester = undefined;
    try setup(&app, &tester);
    defer tester.deinit();
    const w = &app.workspace;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const path = try std.fs.path.join(scratch, &.{ try tmp.dir.realPathFileAlloc(t.io, ".", scratch), "reopen.kdb" });
    const run = try turn(w);
    defer run.destroy();
    try run.begin(&.{ read, rename, variable, comment }, "");
    try t.expect(!try run.advance());
    try t.expect(!try run.advance());
    try t.expect(!try run.advance());
    try support.finish(&app, &tester);
    try t.expect(!try run.advance());
    try t.expect(try run.advance());
    try t.expect(w.edits.agent.len == 1 and w.edits.agent.dirty);
    var mark = w.book.at(addr);
    mark.marked = true;
    mark.label = "保留这个书签";
    history.note(w, mark);
    w.book.put(a, mark);
    w.save(path);
    try support.finish(&app, &tester);
    const stored = try @import("database.zig").load(scratch, path);
    for (stored.entries) |item| try t.expect(std.mem.find(u8, item.payload, "检查当前函数") == null);
    try t.expect(std.mem.find(u8, stored.session, "检查当前函数") == null);
    w.open(path);
    try support.finish(&app, &tester);
    try t.expect(w.chat.count == 0 and w.edits.agent.len == 1 and !w.edits.agent.dirty);
    w.chat.visible = true;
    w.chat.settings = true;
    tester.resize(390, 680);
    tester.settle(0.25);
    try tester.clickText("修改记录");
    tester.settle(0.15);
    try t.expect(tester.hasText("return_code") and tester.hasText("result") and tester.hasText("读取状态"));
    try tester.clickText("回滚这一轮");
    tester.settle(0.15);
    try tester.clickText("确认回滚");
    try support.finish(&app, &tester);
    try t.expect(w.edits.agent.len == 0 and w.edits.past.len == 1 and w.chat.count == 0);
    try t.expect(w.book.at(addr).marked and w.book.at(addr).alias.len == 0 and w.book.at(addr).comment.len == 0);
    try t.expectEqualStrings("保留这个书签", w.book.at(addr).label);
    try t.expect(w.cached(.pseudocode).?.request.edits.len == 0);
    try support.finish(&app, &tester);
    w.open(path);
    try support.finish(&app, &tester);
    try t.expect(w.edits.agent.len == 0 and w.book.at(addr).marked and w.book.at(addr).alias.len == 0);
    try t.expect(w.cached(.pseudocode).?.request.edits.len == 0);
}

test "Agent 记录 · 超过桌面撤销栈后离线重开，冲突时保留整轮并允许重试" {
    var app = App.init(a, t.io);
    defer app.deinit();
    var tester: ui.Tester = undefined;
    try setup(&app, &tester);
    defer tester.deinit();
    const w = &app.workspace;
    try runNotes(w, &.{ read, rename, comment });
    w.chat.clear(a);
    for (0..18) |i| _ = try notes.setComment(w, w.book.at(addr), if (i % 2 == 0) "A" else "B");
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const bytes = (try w.edits.encode(scratch)).?;
    w.edits.deinit();
    w.edits = .{};
    try w.edits.restore(a, scratch, &w.pages, bytes);
    w.offline = true;
    const b = &w.chat.archive;
    b.open(w);
    b.rollback(w);
    try t.expect(std.mem.find(u8, b.notice.?, "注释") != null);
    try t.expectEqualStrings("return_code", w.book.at(addr).alias);
    try t.expectEqualStrings("B", w.book.at(addr).comment);
    _ = try notes.setComment(w, w.book.at(addr), "读取状态");
    b.rollback(w);
    try t.expect(w.edits.past.len == 16 and w.edits.agent.len == 0);
    try t.expectEqualStrings("", w.book.at(addr).alias);
    try t.expectEqualStrings("", w.book.at(addr).comment);
}

test "Agent 记录 · 重新载入保留重做关联和轮次边界，回滚后不能重做已移除的修改" {
    var app = App.init(a, t.io);
    defer app.deinit();
    var tester: ui.Tester = undefined;
    try setup(&app, &tester);
    defer tester.deinit();
    const w = &app.workspace;
    try runNotes(w, &.{ read, rename });
    try runNotes(w, &.{ read, comment });
    history.run(w, false);
    w.chat.clear(a);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const bytes = (try w.edits.encode(scratch)).?;
    w.edits.deinit();
    w.edits = .{};
    try w.edits.restore(a, scratch, &w.pages, bytes);
    try t.expect(w.edits.agent.len == 2 and w.edits.agent.rounds[1].journal.count() == 0);
    history.run(w, true);
    try t.expect(w.edits.agent.rounds[1].journal.count() == 1);
    const b = &w.chat.archive;
    b.open(w);
    b.selected = w.edits.agent.rounds[0].id;
    b.rollback(w);
    try t.expect(w.edits.past.len == 1 and w.edits.agent.len == 1);
    try t.expectEqualStrings("", w.book.at(addr).alias);
    try t.expectEqualStrings("读取状态", w.book.at(addr).comment);
    history.run(w, false);
    try t.expectEqualStrings("", w.book.at(addr).comment);
}

test "Agent 记录 · 第九轮淘汰最早一轮，回退第八条仍保留首轮结果" {
    var app = App.init(a, t.io);
    defer app.deinit();
    var tester: ui.Tester = undefined;
    try setup(&app, &tester);
    defer tester.deinit();
    const w = &app.workspace;
    const extra: Call = .{ .id = "m", .name = "set_comment", .arguments = "{\"address\":\"0x1000\",\"comment\":\"更新状态\"}" };
    for (0..9) |i| {
        try runNotes(w, &.{ read, if (i % 2 == 0) comment else extra });
        w.chat.clear(a);
    }
    try t.expect(w.edits.agent.len == 8 and w.edits.past.len == 9);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const bytes = (try w.edits.encode(scratch)).?;
    w.edits.deinit();
    w.edits = .{};
    try w.edits.restore(a, scratch, &w.pages, bytes);
    w.chat.archive.open(w);
    for (0..8) |_| w.chat.archive.rollback(w);
    try t.expect(w.edits.agent.len == 0 and w.edits.past.len == 1);
    try t.expectEqualStrings("读取状态", w.book.at(addr).comment);
    history.run(w, false);
    try t.expectEqualStrings("", w.book.at(addr).comment);
}

test "Agent 记录 · 保存失败保留记录，重试后显示已保存并可在对话中回滚建议" {
    var app = App.init(a, t.io);
    defer app.deinit();
    var tester: ui.Tester = undefined;
    try setup(&app, &tester);
    defer tester.deinit();
    const w = &app.workspace;
    const s = &w.chat;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    const path = try std.fs.path.join(a, &.{ dir, "missing", "new.kdb" });
    defer a.free(path);
    w.database_path.set(path);
    const run = try turn(w);
    defer run.destroy();
    const review = &s.turns[0].review;
    review.parse(w, addr, "```kunaui\n[{\"name\":\"rename\",\"arguments\":" ++ rename.arguments ++ "}]\n```");
    review.items[0].apply(w);
    w.save(path);
    try support.waitForJobs(&app, &tester);
    try t.expect(w.edits.agent.failed and w.edits.agent.dirty);
    try t.expectEqualStrings("return_code", w.book.at(addr).alias);
    try tmp.dir.createDir(t.io, "missing", .default_dir);
    s.visible = true;
    s.initialized = true;
    s.settings = true;
    tester.settle(0.2);
    try tester.clickText("重试");
    try support.finish(&app, &tester);
    try t.expect(!w.edits.agent.failed and !w.edits.agent.dirty and tester.hasText("已保存到数据库"));
    s.archive.open(w);
    s.archive.rollback(w);
    tester.frame();
    try support.finish(&app, &tester);
    try t.expect(s.count == 1 and review.items[0].status == .undone);
    try t.expectEqualStrings("", w.book.at(addr).alias);
}
test "Agent 记录 · 拒绝重复引用、越界和未分组的损坏步骤，旧库默认无记录" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    var edits: history.State = .{};
    defer edits.deinit();
    const old =
        \\{"past":[{"annotations":[{"before":{"address":4,"owner":4},"after":{"address":4,"owner":4,"alias":"foo"}}],"functions":[]}],"future":[]
    ;
    for ([_][]const u8{
        "[[{\"step\":{\"past\":0}},{\"step\":{\"past\":0}}]]",
        "[[{\"step\":{\"future\":0}}]]",
        "[[]]",
    }) |groups| {
        const data = try std.mem.concat(scratch, u8, &.{ old, ",\"agent\":", groups, "}" });
        try t.expectError(error.InvalidDatabase, edits.restore(a, scratch, &.empty, data));
    }
    try edits.restore(a, scratch, &.empty, old ++ "}");
    try t.expect(edits.past.len == 1 and edits.agent.len == 0);
}
