const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const Review = @import("chat_review.zig").Review;
const history = @import("edit_history.zig");
const notes = @import("notes.zig");
const marks = @import("agent_marks.zig");
const finish = @import("test_support.zig").finish;
const a = std.testing.allocator;
const expect = std.testing.expect;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";
const owner = 0x1000;

fn setup(app: *State, t: *ui.Tester) !void {
    try t.init(a, app.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    errdefer t.deinit();
    const w = &app.workspace;
    w.open(sample);
    try finish(app, t);
    w.openAt(owner, .assembly);
    try finish(app, t);
    w.openAt(owner, .pseudocode);
    try finish(app, t);
    w.auto.paused = true;
}

fn apply(app: *State, t: *ui.Tester, suggestion: []const u8) !u64 {
    const w = &app.workspace;
    var review: Review = .{};
    defer review.deinit(a);
    var buf: [512]u8 = undefined;
    review.parse(w, owner, try std.fmt.bufPrint(&buf, "```kunaui\n[{s}]\n```", .{suggestion}));
    try expect(review.items.len == 1);
    const item = &review.items[0];
    item.apply(w);
    try finish(app, t);
    review.sync(w);
    try expect(item.canUndo(w));
    return item.id;
}

fn click(t: *ui.Tester, label: []const u8) !void {
    for (t.ctx.a11y_items.items) |item| {
        if (item.role != .button or !std.mem.eql(u8, item.label, label)) continue;
        const r = t.ctx.node(item.node_index).rect;
        t.click(r.x + r.w / 2, r.y + r.h / 2);
        t.settle(0.15);
        return;
    }
    return error.MarkNotFound;
}

test "AI 修改标记 · 精确映射指令注释，点击函数名打开对应轮次，手改同值不冒领" {
    var app = State.init(a, std.testing.io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    try setup(&app, &t);
    defer t.deinit();
    const w = &app.workspace;
    const rename = try apply(&app, &t,
        \\{"name":"rename","arguments":{"address":"0x1000","name":"check_status"}}
    );
    const code = w.cached(.pseudocode).?;
    const assembly = w.cached(.assembly).?;
    const site = 0x100c;
    const line = code.sourceLine(site).?;
    const comment = try apply(&app, &t,
        \\{"name":"set_comment","arguments":{"address":"0x100c","comment":"读取状态"}}
    );
    const row = assembly.instructionAt(site).?;
    try expect(marks.find(w, assembly, row, false).?.round == comment);
    try expect(marks.find(w, assembly, row - 1, true).?.round == comment);
    try expect(marks.find(w, code, line, false).?.round == comment);
    try expect(marks.find(w, assembly, 0, false).?.round == rename);
    try expect(marks.find(w, code, 0, false).?.round == rename);
    w.openAt(owner, .assembly);
    try finish(&app, &t);
    const selected = w.selected_line;
    try click(&t, "AI 已修改 · 函数名称 · 0x1000");
    try expect(w.chat.visible and w.chat.archive.visible and w.chat.archive.selected == rename);
    try expect(t.hasText("check_status") and w.selected_line == selected);
    w.chat.toggle(&t.ctx);
    _ = try notes.setComment(w, w.book.at(site), "手工说明");
    try expect(marks.find(w, code, line, false) == null);
    _ = try notes.setComment(w, w.book.at(site), "读取状态");
    try expect(marks.find(w, assembly, row, false) == null);
    history.run(w, false);
    history.run(w, false);
    try expect(marks.find(w, assembly, row, false).?.round == comment);
    history.run(w, false);
    try expect(marks.find(w, assembly, row, false) == null);
    try expect(marks.find(w, code, 0, false).?.round == rename);
    history.run(w, true);
    try expect(marks.find(w, code, line, false).?.round == comment);
}

test "AI 修改标记 · 类型跟随改名，变量使用映射到汇编，清空对话和重载历史后仍可撤销" {
    var app = State.init(a, std.testing.io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    try setup(&app, &t);
    defer t.deinit();
    const w = &app.workspace;
    _ = try apply(&app, &t,
        \\{"name":"set_variable_type","arguments":{"address":"0x1000","variable":"status","type":"unsigned int"}}
    );
    const renamed = try apply(&app, &t,
        \\{"name":"rename_variable","arguments":{"address":"0x1000","variable":"status","name":"result"}}
    );
    const code = w.cached(.pseudocode).?;
    const token = try @import("mcp_source.zig").local(code, "result");
    const local = code.index.localFor(token).?;
    const declaration = marks.find(w, code, local.line, false).?;
    try expect(declaration.kind == .name and declaration.round == renamed and declaration.count == 2);
    const assembly = w.cached(.assembly).?;
    for ([_]u64{ 0x100c, 0x101c }) |site| {
        try expect(marks.find(w, assembly, assembly.instructionAt(site).?, false).?.count == 2);
        try expect(marks.find(w, code, code.sourceLine(site).?, false).?.round == renamed);
    }
    try expect(marks.find(w, assembly, assembly.instructionAt(0x1008).?, false) == null);
    w.chat.clear(a);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const saved = (try w.edits.encode(scratch)).?;
    w.edits.deinit();
    try w.edits.restore(a, scratch, &w.pages, saved);
    try expect(marks.find(w, code, local.line, false).?.count == 2);
    history.run(w, false);
    try finish(&app, &t);
    const current = w.cached(.pseudocode).?;
    const status = try @import("mcp_source.zig").local(current, "status");
    const remaining = marks.find(w, current, current.index.localFor(status).?.line, false).?;
    try expect(remaining.count == 1 and remaining.kind == .type);
    history.run(w, false);
    try finish(&app, &t);
    for (assembly.instructions, 0..) |_, i| try expect(marks.find(w, assembly, i, false) == null);
}
