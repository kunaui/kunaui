const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const Session = @import("mcp_rpc.zig").Session;
const mcp = @import("mcp.zig");
const support = @import("test_support.zig");
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const a = std.testing.allocator;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";
const init =
    \\{"jsonrpc":"2.0","method":"initialize","id":"open","params":{"protocolVersion":"2025-06-18","clientInfo":{"name":"test","version":"1"},"capabilities":{}}}
;
const ready =
    \\{"jsonrpc":"2.0","method":"notifications/initialized"}
;
const list =
    \\{"jsonrpc":"2.0","method":"tools/list","id":7}
;

fn response(s: *Session, alloc: std.mem.Allocator, state: *State, line: []const u8) !std.json.Value {
    const raw = try s.request(alloc, &state.workspace, line) orelse return error.MissingResponse;
    try expect(std.mem.countScalar(u8, raw, '\n') == 1 and raw[raw.len - 1] == '\n');
    return std.json.parseFromSliceLeaky(std.json.Value, alloc, raw, .{});
}

test {
    _ = @import("mcp_windows_tests.zig");
    _ = @import("mcp_tool_tests.zig");
    _ = @import("mcp_analysis_tests.zig");
    _ = @import("mcp_source_tests.zig");
    _ = @import("mcp_activity_tests.zig");
    _ = @import("mcp_live_tests.zig");
    _ = @import("mcp_approval_tests.zig");
    _ = @import("mcp_approval_ui_tests.zig");
    _ = @import("mcp_selection_tests.zig");
    _ = @import("chat_tests.zig");
    _ = @import("chat_call_tests.zig");
    _ = @import("chat_reads_tests.zig");
    _ = @import("chat_agent_tests.zig");
    _ = @import("chat_write_tests.zig");
    _ = @import("chat_targets_tests.zig");
    _ = @import("chat_queue_tests.zig");
    _ = @import("chat_queue_persistence_tests.zig");
    _ = @import("ai_evidence_tests.zig");
    _ = @import("selection_explain_tests.zig");
    _ = @import("chat_edit_tests.zig");
    _ = @import("agent_marks_tests.zig");
    _ = @import("chat_review_tests.zig");
    _ = @import("chat_review_ui_tests.zig");
    _ = @import("chat_transport_tests.zig");
    _ = @import("chat_answer_tests.zig");
    _ = @import("mcp_struct_tests.zig");
    _ = @import("mcp_batch_tests.zig");
}
test "MCP · 握手、通知隔离、工具发现和协议错误" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    var s = Session{};
    const bad = try response(&s, alloc, &state, "{");
    try expect(bad.object.get("error").?.object.get("code").?.integer == -32700);
    const early = try response(&s, alloc, &state, list);
    try expect(early.object.get("error").?.object.get("code").?.integer == -32002);
    const handshake = try response(&s, alloc, &state, init);
    try equal("open", handshake.object.get("id").?.string);
    try equal("2025-06-18", handshake.object.get("result").?.object.get("protocolVersion").?.string);
    try expect(try s.request(alloc, &state.workspace, ready) == null);
    const catalog = try response(&s, alloc, &state, list);
    try expect(catalog.object.get("id").?.integer == 7);
    const tools = catalog.object.get("result").?.object.get("tools").?.array.items;
    var nav = false;
    for (tools) |tool| {
        const schema = tool.object.get("inputSchema").?;
        try equal("object", schema.object.get("type").?.string);
        if (std.mem.eql(u8, tool.object.get("name").?.string, "navigate")) nav = true;
    }
    try expect(nav);
    const invalid = try response(&s, alloc, &state,
        \\{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"navigate","arguments":[]}}
    );
    try expect(invalid.object.get("error").?.object.get("code").?.integer == -32602);
    const method = try response(&s, alloc, &state,
        \\{"jsonrpc":"2.0","id":9,"method":"unknown"}
    );
    try expect(method.object.get("error").?.object.get("code").?.integer == -32601);
}

test "MCP · 窄屏授权、复制配置、重名、停止和切换项目自动断开" {
    if (!mcp.supported) return error.SkipZigTest;
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(sample);
    try support.finish(&state, &t);
    try expect(t.shortcut(.{ .key = 'm', .ctrl = true, .alt = true, .shift = true }));
    t.settle(0.2);
    try expect(w.dialog == .mcp and w.mcp.listener < 0);
    try expect(!w.mcp.allow_edits);
    try t.clickText("允许标注");
    t.settle(0.1);
    try expect(w.mcp.allow_edits);
    w.input.set("bad/name");
    try t.clickText("开启服务");
    t.settle(0.1);
    try expect(w.mcp.listener < 0 and w.dialog_error != null);
    var buf: [40]u8 = undefined;
    const name = try std.fmt.bufPrint(&buf, "test-{d}", .{std.Thread.getCurrentId()});
    w.input.set(name);
    try t.clickText("开启服务");
    t.settle(0.2);
    try expect(w.mcp.listener >= 0 and t.hasText("等待客户端"));
    try expect(t.hasText("允许标注") and t.hasText("MCP 可标注"));
    var second = mcp.Server{};
    defer second.deinit(a);
    try std.testing.expectError(error.ChannelInUse, second.start(name));
    try t.clickText("复制客户端配置");
    const data = try std.json.parseFromSlice(std.json.Value, a, t.clipboard.items, .{});
    defer data.deinit();
    const server = data.value.object.get("mcpServers").?.object.get("kunaui").?.object;
    const path = try std.process.executablePathAlloc(std.testing.io, a);
    defer a.free(path);
    try equal(path, server.get("command").?.string);
    const args = server.get("args").?.array.items;
    try equal("--mcp-connect", args[0].string);
    try equal(name, args[1].string);
    try t.clickText("停止服务");
    try expect(w.dialog == null and w.mcp.listener < 0);
    try expect(!w.mcp.allow_edits);
    try w.mcp.start(name);
    w.open(@import("config").root ++ "/tests/fixtures/field-offset-pointers/fields_x86_64.so");
    try support.finish(&state, &t);
    try expect(w.mcp.listener < 0);
    try second.start(name);
}

test "MCP 命名管道 · 只读拒绝远程编辑，取消通知精确匹配待审批请求" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const pipe = @import("mcp_windows.zig");
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1024, .height = 720, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.openConfirmed(sample);
    try support.finish(&state, &t);
    var buf: [40]u8 = undefined;
    const name = try std.fmt.bufPrint(&buf, "review-{d}", .{std.Thread.getCurrentId()});
    const edit = init ++ "\n" ++ ready ++ "\n" ++
        \\{"jsonrpc":"2.0","id":"edit","method":"tools/call","params":{"name":"rename","arguments":{"address":"0x1000","name":"unsafe_edit"}}}
        \\
    ;
    for ([_]bool{ false, true }) |allow| {
        w.mcp.allow_edits = allow;
        w.mcp.require_review = allow;
        try w.mcp.start(name);
        defer w.mcp.deinit(a);
        const client = try pipe.connect(name, false);
        defer std.os.windows.CloseHandle(client);
        try expect(try pipe.write(client, edit) == edit.len);
        t.frame();
        try expect(w.mcp.client >= 0);
        if (allow) {
            try expect(w.mcp.approval != null);
            const unrelated =
                \\{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":9}}
                \\
            ;
            try expect(try pipe.write(client, unrelated) == unrelated.len);
            t.frame();
            try expect(w.mcp.approval != null);
            const cancel =
                \\{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"edit"}}
                \\
            ;
            try expect(try pipe.write(client, cancel) == cancel.len);
            t.frame();
            try expect(w.mcp.approval == null and !w.mcp.editing());
            try expect(w.mcp.activity.len == 1 and w.mcp.activity.at(0).detail.problem.? == error.EditCancelled);
        } else {
            try expect(w.mcp.approval == null and w.mcp.activity.len == 1 and w.mcp.activity.at(0).detail.problem.? == error.ReadOnly);
        }
        try expect(!w.book.dirty and w.book.at(0x1000).alias.len == 0);
    }

    // 请求和取消在同一批输入中。后台验证开始后缓冲区会移动，仍要按原始 ID 取消。
    w.openAt(0x1000, .pseudocode);
    try support.finish(&state, &t);
    w.mcp.allow_edits = true;
    w.mcp.allow_source = true;
    try w.mcp.start(name);
    const client = try pipe.connect(name, false);
    defer std.os.windows.CloseHandle(client);
    const queued = init ++ "\n" ++ ready ++ "\n" ++
        \\{"jsonrpc":"2.0","id":"job","method":"tools/call","params":{"name":"rename_variable","arguments":{"address":"0x1000","variable":"status","name":"result"}}}
        \\{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"job"}}
        \\
    ;
    try expect(try pipe.write(client, queued) == queued.len);
    t.frame();
    try expect(w.mcp.activity.len == 1 and w.mcp.activity.at(0).detail.problem.? == error.EditCancelled);
    try expect(!w.mcp.editing() and w.types.batch == null and !w.book.dirty);
}

test "MCP · 只读会话不能绕过工具列表，允许标注时不能远程保存界面项目" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    var s = Session{ .phase = .ready };
    const read_only = try response(&s, alloc, &state, list);
    for (read_only.object.get("result").?.object.get("tools").?.array.items) |tool| {
        const name = tool.object.get("name").?.string;
        try expect(!std.mem.eql(u8, name, "rename") and !std.mem.eql(u8, name, "set_comment"));
    }
    const bad = try response(&s, alloc, &state,
        \\{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"rename","arguments":{"address":"0x1000","name":"no"}}}
    );
    try expect(bad.object.get("result").?.object.get("isError").?.bool);
    s.allow_edits = true;
    const save = try response(&s, alloc, &state,
        \\{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"save_database","arguments":{}}}
    );
    try expect(save.object.get("error").?.object.get("code").?.integer == -32602);
}
