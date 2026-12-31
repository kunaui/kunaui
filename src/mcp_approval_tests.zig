const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const Client = @import("mcp_source_tests.zig").Client;
const support = @import("test_support.zig");
const a = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";
const none = struct {}{};
const alias = .{ .address = "0x1000", .name = "check_state" };
const note = .{ .address = "0x100c", .comment = "核对返回值" };

fn setup(state: *State, t: *ui.Tester, alloc: std.mem.Allocator) !Client {
    const w = &state.workspace;
    w.openConfirmed(sample);
    try support.finish(state, t);
    w.openAt(0x1000, .pseudocode);
    try support.finish(state, t);
    w.openDialog(.mcp);
    t.settle(0.2);
    try click(t, "源码编辑");
    try click(t, "逐次确认");
    var buf: [40]u8 = undefined;
    w.input.set(try std.fmt.bufPrint(&buf, "approve-{d}", .{std.os.linux.getpid()}));
    try click(t, "开启服务");
    try expect(w.mcp.require_review and w.mcp.listener >= 0);
    t.key(.escape);
    t.settle(0.2);
    return .{ .state = state, .alloc = alloc, .session = .{ .phase = .ready, .allow_edits = true, .allow_source = true } };
}

fn click(t: *ui.Tester, text: []const u8) !void {
    try t.clickText(text);
    t.settle(0.15);
}

fn finish(client: *Client, t: *ui.Tester, failed: bool) ![]const u8 {
    const w = &client.state.workspace;
    const raw = try client.session.finishEdit(client.alloc, w) orelse blk: {
        try support.finish(client.state, t);
        break :blk try client.session.finishEdit(client.alloc, w);
    };
    t.settle(0.2);
    return client.read(raw, failed);
}

test "MCP 逐次确认 · 拒绝无副作用，允许标注返回原协议字段，撤销方向正确" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    var client = try setup(&state, &t, arena.allocator());
    const w = &state.workspace;
    const status = try client.call("kunaui_status", none);
    try expect(status.object.get("review_required").?.bool);
    const empty = try client.call("get_shared_selection", none);
    try expect(!empty.object.get("available").?.bool and empty.object.get("text") == null);
    try expect(try client.send("rename", alias) == null);
    try expect(try client.session.finishEdit(client.alloc, w) == null);
    t.settle(0.2);
    try expect(t.hasText("AI 请求编辑") and w.book.at(0x1000).alias.len == 0 and w.mcp.history.len == 0);
    try click(&t, "拒绝");
    try equal("UserRejected", try finish(&client, &t, true));
    try expect(!w.book.dirty and w.mcp.history.len == 0 and w.mcp.approval == null);
    try expect(try client.send("rename", alias) == null);
    t.settle(0.2);
    try click(&t, "允许编辑");
    const result = try std.json.parseFromSliceLeaky(std.json.Value, client.alloc, try finish(&client, &t, false), .{});
    try equal(alias.name, result.object.get("name").?.string);
    try equal(alias.name, w.book.at(0x1000).alias);
    try expect(w.mcp.history.len == 1);
    try expect(!(try client.call("rename", alias)).object.get("changed").?.bool and w.mcp.approval == null);
    try expect(try client.send("undo_edit", none) == null);
    t.settle(0.2);
    try expect(t.hasText("AI 请求撤销"));
    try equal(alias.name, w.mcp.approval.?.rows[0].before);
    try equal("joined", w.mcp.approval.?.rows[0].after);
    try click(&t, "拒绝");
    try equal("UserRejected", try finish(&client, &t, true));
    try expect(w.mcp.history.len == 1);
    try expect(try client.send("undo_edit", none) == null);
    t.settle(0.2);
    try click(&t, "允许撤销");
    _ = try finish(&client, &t, false);
    try expect(w.mcp.history.len == 0 and w.book.at(0x1000).alias.len == 0);
}

test "MCP 逐次确认 · 混合批次在批准后验证，保留等待期间本地修改" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    var client = try setup(&state, &t, arena.allocator());
    const w = &state.workspace;
    const batch = .{ .edits = .{
        .{ .name = "set_comment", .arguments = note },
        .{ .name = "rename_variable", .arguments = .{ .address = "0x1000", .variable = "status", .name = "result" } },
    } };
    const seq = w.types.sequence;
    try expect(try client.send("batch_edit", batch) == null);
    t.settle(0.2);
    try expect(w.types.sequence == seq and w.mcp.approval.?.rows.len == 2 and w.mcp.history.len == 0);
    var local = w.book.at(0x100c);
    local.owner = 0x1000;
    local.comment = "用户已修改";
    w.book.put(a, local);
    try click(&t, "允许编辑");
    try equal("EditConflict", try finish(&client, &t, true));
    try equal("用户已修改", w.book.at(0x100c).comment);
    try expect(w.mcp.history.len == 0 and w.types.sequence == seq);
    try expect(try client.send("batch_edit", batch) == null);
    t.settle(0.2);
    try click(&t, "允许编辑");
    _ = try finish(&client, &t, false);
    try equal(note.comment, w.book.at(0x100c).comment);
    try expect(w.mcp.history.len == 1 and std.mem.find(u8, w.page().?.code, "result") != null);
    try expect(try client.send("undo_edit", none) == null);
    t.settle(0.2);
    try click(&t, "允许撤销");
    _ = try finish(&client, &t, false);
    try equal("用户已修改", w.book.at(0x100c).comment);
    try expect(w.mcp.history.len == 0 and std.mem.find(u8, w.page().?.code, "status") != null);
    client.session.allow_source = false;
    try client.reject("batch_edit", batch, "ReadOnly");
    try expect(w.mcp.approval == null);
    try expect(try client.send("set_comment", note) == null);
    try expect(!client.session.cancelled(client.alloc, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":1}}"));
    try expect(client.session.cancelled(client.alloc, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":\"source-test\"}}"));
    w.mcp.deinit(a);
    try expect(w.mcp.approval == null);
    try equal("用户已修改", w.book.at(0x100c).comment);
}
