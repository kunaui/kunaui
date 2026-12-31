const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const Review = @import("chat_review.zig").Review;
const history = @import("edit_history.zig");
const notes = @import("notes.zig");
const support = @import("test_support.zig");
const a = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";
const owner = 0x1000;
const rename =
    \\{"name":"rename","arguments":{"address":"0x1000","name":"check_status"}}
;
const comment =
    \\{"name":"set_comment","arguments":{"address":"0x1000","comment":"检查状态"}}
;
const variable =
    \\{"name":"rename_variable","arguments":{"address":"0x1000","variable":"status","name":"result"}}
;
const kind =
    \\{"name":"set_variable_type","arguments":{"address":"0x1000","variable":"status","type":"unsigned int"}}
;
const begin = "```kunaui\n[";
const end = "]\n```";

fn setup(state: *State, t: *ui.Tester) !void {
    try t.init(a, state.content(), .{ .width = 1100, .height = 760, .scale = 1 });
    errdefer t.deinit();
    const w = &state.workspace;
    w.open(sample);
    try support.finish(state, t);
    w.openAt(owner, .pseudocode);
    try support.finish(state, t);
}

test "AI 建议 · 只识别完整专用围栏，拒绝嵌套示例、重复键和超量建议" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t);
    defer t.deinit();
    const w = &state.workspace;
    var r: Review = .{};
    defer r.deinit(a);
    const valid = begin ++ rename ++ end;
    const dozen = comptime blk: {
        var rows: []const u8 = "";
        for (0..12) |_| rows = rows ++ rename ++ ",";
        break :blk rows;
    };
    for ([_][]const u8{ rename, "```json\n[" ++ rename ++ end, "````markdown\n" ++ valid ++ "\n````", "~~~\n" ++ valid ++ "\n~~~", "示例 " ++ valid }) |text| {
        r.parse(w, owner, text);
        try expect(r.items.len == 0 and r.message.len == 0);
    }
    for ([_][]const u8{
        begin ++ rename ++ "]",
        begin ++ rename ++ "," ++ end,
        valid ++ "\n" ++ valid,
        "```kunaui\n" ++ rename ++ "\n```",
        begin ++ end,
        begin ++ dozen ++ rename ++ end,
        begin ++ "{\"name\":\"rename\",\"name\":\"set_comment\",\"arguments\":{}}" ++ end,
    }) |text| {
        r.parse(w, owner, text);
        try expect(r.items.len == 0 and r.message.len != 0);
    }
    const text = "正文\r\n```kunaui\r\n[" ++ rename ++ "]\r\n```\r\n末尾";
    r.parse(w, owner, text);
    try equal("正文\r\n", text[0..r.start]);
    try equal("末尾", text[r.end..]);
    try expect(r.items[0].canApply(w) and w.edits.past.len == 0 and w.book.rows.items.len == 0);
}

test "AI 建议 · 拒绝跨函数、非法变量与额外参数，保留同一批中有效的指令注释" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t);
    defer t.deinit();
    const w = &state.workspace;
    w.openAt(owner, .assembly);
    try support.finish(&state, &t);
    const ins = w.page().?.instructions;
    const site = ins[1].address;
    const gap = for (ins[1..], ins[0 .. ins.len - 1]) |next, prev| {
        if (next.address > prev.address + 1) break prev.address + 1;
    } else return error.NoInstructionGap;
    w.openAt(0x102c, .pseudocode);
    try support.finish(&state, &t);
    const text = try std.fmt.allocPrint(a,
        \\```kunaui
        \\[
        \\{{"name":"rename","arguments":{{"address":"0x102c","name":"elsewhere"}}}},
        \\{{"name":"set_comment","arguments":{{"address":"0x102c","comment":"elsewhere"}}}},
        \\{{"name":"rename","arguments":{{"address":"0x{x}","name":"interior"}}}},
        \\{{"name":"set_comment","arguments":{{"address":"0x{x}","comment":"gap"}}}},
        \\{{"name":"undo_edit","arguments":{{}}}},
        \\{{"name":"set_comment","arguments":{{"address":"0x1000","append":true,"comment":"extra"}}}},
        \\{{"name":"rename_variable","arguments":{{"address":"0x1000","variable":"status","name":"a0"}}}},
        \\{{"name":"set_variable_type","arguments":{{"address":"0x1000","variable":"absent","type":"int"}}}},
        \\{{"name":"rename","arguments":{{"address":"0x1000","name":"x\u202eabc"}}}},
        \\{{"name":"set_variable_type","arguments":{{"address":"0x1000","variable":"status","type":"int; int bad"}}}},
        \\{{"name":"set_comment","arguments":{{"address":"0x{x}","comment":"这里"}}}}
        \\]
        \\```
    , .{ site, gap, site });
    var r: Review = .{};
    defer r.deinit(a);
    r.parse(w, owner, text);
    a.free(text);
    try expect(r.items.len == 11);
    for (r.items[0..10]) |*item| {
        try expect(item.status == .invalid and item.message.len > 0 and !item.canApply(w));
        item.apply(w);
    }
    try expect(w.edits.past.len == 0 and !w.busy());
    const item = &r.items[10];
    item.apply(w);
    try equal("这里", w.book.at(site).comment);
    try expect(w.book.at(site).owner == owner and w.current.address == 0x102c);
    item.undo(w);
    try expect(w.book.rows.items.len == 0 and w.mcp.history.len == 0);
}

test "AI 建议 · 原值独立保存，只撤销该条修改，不跨过手动编辑或已淘汰的记录" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t);
    defer t.deinit();
    const w = &state.workspace;
    _ = try notes.setComment(w, w.book.at(owner), "旧注释");
    var r: Review = .{};
    defer r.deinit(a);
    r.parse(w, owner, begin ++ comment ++ "," ++ rename ++ end);
    const first = &r.items[0];
    const second = &r.items[1];
    first.apply(w);
    try equal("旧注释", first.before);
    try equal("检查状态", w.book.at(owner).comment);
    second.apply(w);
    try equal("check_status", w.book.at(owner).alias);
    first.undo(w);
    try expect(!first.canUndo(w) and first.message.len > 0);
    try equal("check_status", w.book.at(owner).alias);
    second.undo(w);
    try expect(second.status == .undone and first.canUndo(w));
    first.undo(w);
    try equal("旧注释", w.book.at(owner).comment);
    history.run(w, true);
    r.sync(w);
    try expect(first.canUndo(w) and second.status == .undone);
    _ = try notes.setComment(w, w.book.at(owner), "手动修改");
    first.undo(w);
    try equal("手动修改", w.book.at(owner).comment);
    for (0..16) |i| _ = try notes.setComment(w, w.book.at(owner), if (i % 2 == 0) "中间值" else "检查状态");
    r.sync(w);
    first.undo(w);
    try expect(first.status == .conflict and !first.canUndo(w));
    try equal("检查状态", w.book.at(owner).comment);
    second.dismiss();
    second.apply(w);
    try equal("", w.book.at(owner).alias);
    try expect(w.mcp.history.len == 0 and w.mcp.activity.len == 0);
}

test "AI 建议 · 变量改名和类型逐项验证，缓存替换后仍能比对、撤销和重做" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t);
    defer t.deinit();
    const w = &state.workspace;
    var r: Review = .{};
    defer r.deinit(a);
    r.parse(w, owner, begin ++ variable ++ "," ++ kind ++ end);
    const name = &r.items[0];
    const change = &r.items[1];
    try equal("int", change.before);
    w.offline = true;
    change.apply(w);
    try expect(!change.canApply(w) and change.message.len > 0 and w.types.batch == null);
    w.offline = false;
    name.apply(w);
    try expect(name.working and !change.canApply(w));
    change.apply(w);
    try support.finish(&state, &t);
    r.sync(w);
    try expect(name.canUndo(w) and change.status == .conflict);
    try expect(std.mem.find(u8, w.page().?.code, "int result;") != null);
    try equal("status", name.before);
    try equal("int", change.before);
    name.undo(w);
    try support.finish(&state, &t);
    r.sync(w);
    try expect(name.status == .undone and change.canApply(w));
    change.apply(w);
    try support.finish(&state, &t);
    r.sync(w);
    try expect(change.canUndo(w) and w.edits.past.len == 1);
    try expect(std.mem.find(u8, w.page().?.code, "unsigned int status") != null);
    try equal("int", change.before);
    history.run(w, false);
    try support.finish(&state, &t);
    r.sync(w);
    try expect(change.status == .undone and w.page().?.request.edits.len == 0);
    history.run(w, true);
    try support.finish(&state, &t);
    r.sync(w);
    try expect(change.canUndo(w) and w.mcp.history.len == 0 and w.mcp.activity.len == 0);
}

test "AI 建议 · 验证失败或取消保留原历史，清空对话不影响已确认的后台事务" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t);
    defer t.deinit();
    const w = &state.workspace;
    const original = w.page().?;
    var r: Review = .{};
    defer r.deinit(a);
    const bad =
        \\{"name":"set_variable_type","arguments":{"address":"0x1000","variable":"status","type":"UnknownType"}}
    ;
    r.parse(w, owner, begin ++ comment ++ "," ++ bad ++ "," ++ variable ++ end);
    r.items[0].apply(w);
    r.items[1].apply(w);
    try support.waitForJobs(&state, &t);
    r.sync(w);
    try expect(w.error_message.text().len > 0 and r.items[1].message.len > 0 and !r.items[1].working);
    try expect(w.page() == original and r.items[0].canUndo(w) and w.edits.past.len == 1);
    const name = &r.items[2];
    name.apply(w);
    w.cancel();
    r.sync(w);
    try expect(name.canApply(w) and name.message.len > 0 and r.items[0].canUndo(w));
    name.apply(w);
    r.deinit(a);
    try support.finish(&state, &t);
    try expect(w.edits.past.len == 2 and std.mem.find(u8, w.page().?.code, "int result;") != null);
    history.run(w, false);
    try support.finish(&state, &t);
    try expect(w.page().?.request.edits.len == 0 and w.mcp.history.len == 0);
    try equal("检查状态", w.book.at(owner).comment);
}
