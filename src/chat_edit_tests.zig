const std = @import("std");
const ui = @import("nanoui").ui;
const App = @import("app.zig").State;
const W = @import("workspace.zig").Workspace;
const review = @import("chat_review.zig");
const history = @import("edit_history.zig");
const notes = @import("notes.zig");
const support = @import("test_support.zig");
const a = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";
const owner = 0x1000;
const variable =
    \\{"name":"rename_variable","arguments":{"address":"0x1000","variable":"status","name":"result"}}
;
const begin = "```kunaui\n[";
const end = "]\n```";

fn setup(app: *App, tester: *ui.Tester, answer: []const u8) !*review.Review {
    try tester.init(a, app.content(), .{ .width = 1200, .height = 850, .scale = 1 });
    errdefer tester.deinit();
    const w = &app.workspace;
    w.open(sample);
    try support.finish(app, tester);
    w.openAt(owner, .pseudocode);
    try support.finish(app, tester);
    w.auto.paused = true;
    const s = &w.chat;
    s.initialized = true;
    s.model.set("local");
    s.url.set("http://127.0.0.1/v1/responses");
    s.turns[0] = .{ .prompt = try a.dupe(u8, "检查状态"), .context = null, .buffer = try a.dupe(u8, answer), .len = answer.len };
    s.count = 1;
    const batch = &s.turns[0].review;
    batch.parseTargets(w, &.{owner}, answer);
    return batch;
}

fn click(tester: *ui.Tester, label: []const u8) !void {
    try tester.clickText(label);
    tester.settle(0.15);
}

fn change(w: *W, item: *review.Item, text: []const u8) !void {
    item.beginEdit(w);
    try expect(item.draft != null);
    item.draft.?.set(text);
    item.confirmEdit(w);
    try expect(item.draft == null and item.canApply(w));
}

test "AI 建议编辑 · 窄屏键盘只改草稿，取消恢复预览，确认后另行应用并按轮回滚" {
    var app = App.init(a, std.testing.io);
    defer app.deinit();
    var tester: ui.Tester = undefined;
    const batch = try setup(&app, &tester, begin ++ variable ++ end);
    defer tester.deinit();
    const item = &batch.items[0];
    const w = &app.workspace;
    const s = &w.chat;
    s.visible = true;
    tester.resize(390, 850);
    tester.settle(0.2);
    try click(&tester, "预览 L3");
    try click(&tester, "编辑值");
    try expect(s.editing(&tester.ctx) and !tester.hasText("应用"));
    try equal("result", item.draft.?.text());
    const cancel = tester.findText("取消") orelse return error.NoCancel;
    const confirm = tester.findText("确认编辑") orelse return error.NoConfirm;
    try expect(cancel.x >= 0 and cancel.x + cancel.w < confirm.x and confirm.x + confirm.w < 390 and confirm.y + confirm.h <= 850);
    tester.typeText("g");
    tester.typeText("xy");
    tester.settle(0.15);
    try expect(w.dialog == null and s.draft.text().len == 0 and tester.containsText("int gxy;"));
    item.apply(w);
    try expect(!w.busy() and w.edits.past.len == 0);
    try click(&tester, "取消");
    try expect(!s.editing(&tester.ctx) and tester.containsText("int result;"));
    try click(&tester, "编辑值");
    tester.typeText("while");
    try click(&tester, "确认编辑");
    try expect(item.issue.len > 0 and tester.hasText(item.issue) and !tester.hasText("应用"));
    try equal("result", item.after);
    try click(&tester, "取消");
    try click(&tester, "编辑值");
    tester.typeText("exit_code");
    try click(&tester, "确认编辑");
    try expect(!s.editing(&tester.ctx) and tester.containsText("int exit_code;") and tester.hasText("应用"));
    try expect(w.page().?.request.edits.len == 0 and s.turns[0].journal.count() == 0);
    try equal(begin ++ variable ++ end, s.turns[0].answer());
    try click(&tester, "应用");
    try support.finish(&app, &tester);
    try expect(item.canUndo(w) and std.mem.find(u8, w.page().?.code, "int exit_code;") != null);
    try click(&tester, "上一轮");
    try expect(tester.containsText("status → exit_code"));
    try click(&tester, "回滚并返回");
    try support.finish(&app, &tester);
    try expect(s.count == 0 and w.page().?.request.edits.len == 0 and w.edits.agent.len == 0);
}

test "AI 建议编辑 · 禁止越界和无效值，保留原注释冲突，函数名和多行注释一起回退" {
    var app = App.init(a, std.testing.io);
    defer app.deinit();
    var tester: ui.Tester = undefined;
    const batch = try setup(&app, &tester,
        \\```kunaui
        \\[{"name":"rename","arguments":{"address":"0x1000","name":"check_status"}},
        \\ {"name":"set_comment","arguments":{"address":"0x1000","comment":"检查状态"}},
        \\ {"name":"rename","arguments":{"address":"0x102c","name":"other"}}]
        \\```
    );
    defer tester.deinit();
    const w = &app.workspace;
    const name = &batch.items[0];
    const comment = &batch.items[1];
    const denied = &batch.items[2];
    denied.beginEdit(w);
    try expect(denied.status == .invalid and denied.draft == null and !denied.canApply(w));
    name.beginEdit(w);
    name.draft.?.set("invalid name");
    name.confirmEdit(w);
    try expect(name.issue.len != 0 and name.draft != null);
    try equal("check_status", name.after);
    name.cancelEdit();
    try change(w, name, "  read_status  ");
    try equal("read_status", name.after);
    try change(w, name, "read_state");
    comment.beginEdit(w);
    const too_long: [4097]u8 = @splat('x');
    for ([_][]const u8{ "", " \t", "a\u{202e}b", &too_long }) |bad| {
        comment.draft.?.set(bad);
        comment.confirmEdit(w);
        try expect(comment.issue.len != 0 and !comment.canApply(w));
        try equal("检查状态", comment.after);
    }
    const updated = "读取返回值\n失败时提前退出";
    comment.draft.?.set(updated);
    _ = try notes.setComment(w, w.book.at(owner), "手动注释");
    comment.confirmEdit(w);
    try expect(comment.status == .conflict and comment.draft != null);
    try equal("", comment.before);
    try equal("检查状态", comment.after);
    try equal("手动注释", w.book.at(owner).comment);
    history.run(w, false);
    comment.confirmEdit(w);
    try equal(updated, comment.after);
    try expect(w.chat.turns[0].journal.count() == 0);
    try equal("", w.book.at(owner).comment);
    try equal("", w.book.at(owner).alias);
    name.apply(w);
    comment.apply(w);
    try equal("read_state", w.book.at(owner).alias);
    try equal(updated, w.book.at(owner).comment);
    try equal("", w.book.at(0x102c).alias);
    try expect(w.chat.turns[0].journal.count() == 2);
    w.chat.rewind(w);
    try expect(w.chat.count == 0 and w.edits.agent.len == 0);
    try equal("", w.book.at(owner).comment);
    try equal("", w.book.at(owner).alias);
}

test "AI 建议编辑 · 类型校验沿用原声明，变量改名期间不能确认，撤销后可继续" {
    var app = App.init(a, std.testing.io);
    defer app.deinit();
    var tester: ui.Tester = undefined;
    const kind =
        \\{"name":"set_variable_type","arguments":{"address":"0x1000","variable":"status","type":"short"}}
    ;
    const batch = try setup(&app, &tester, begin ++ kind ++ "," ++ variable ++ end);
    defer tester.deinit();
    const w = &app.workspace;
    const item = &batch.items[0];
    const name = &batch.items[1];
    item.beginEdit(w);
    for ([_][]const u8{ "int", "int; int bad", "int = 1" }) |bad| {
        item.draft.?.set(bad);
        item.confirmEdit(w);
        try expect(item.issue.len != 0 and item.draft != null);
        try equal("short", item.after);
    }
    item.draft.?.set("unsigned int");
    name.apply(w);
    try support.finish(&app, &tester);
    item.confirmEdit(w);
    try expect(item.status == .conflict and item.draft != null);
    try equal("status", item.variable);
    try equal("int", item.before);
    try equal("short", item.after);
    name.undo(w);
    try support.finish(&app, &tester);
    item.confirmEdit(w);
    try expect(item.canApply(w) and w.page().?.request.edits.len == 0);
    item.apply(w);
    try support.finish(&app, &tester);
    try expect(item.canUndo(w) and std.mem.find(u8, w.page().?.code, "unsigned int status") != null);
    item.undo(w);
    try support.finish(&app, &tester);
    try expect(w.page().?.request.edits.len == 0);
}

test "AI 建议编辑 · 重做旧值不会将已修订的建议标为已应用" {
    var app = App.init(a, std.testing.io);
    defer app.deinit();
    var tester: ui.Tester = undefined;
    const batch = try setup(&app, &tester,
        \\```kunaui
        \\[{"name":"set_comment","arguments":{"address":"0x1000","comment":"第一次"}}]
        \\```
    );
    defer tester.deinit();
    const w = &app.workspace;
    const item = &batch.items[0];
    item.apply(w);
    item.undo(w);
    try change(w, item, "第二次");
    history.run(w, true);
    batch.sync(w);
    try equal("第一次", w.book.at(owner).comment);
    try equal("第二次", item.after);
    try expect(item.status == .conflict and !item.canUndo(w));
    history.run(w, false);
    batch.sync(w);
    item.apply(w);
    try equal("第二次", w.book.at(owner).comment);
    w.chat.rewind(w);
    try expect(w.chat.count == 0 and w.edits.future.len == 0);
    try equal("", w.book.at(owner).comment);
}
