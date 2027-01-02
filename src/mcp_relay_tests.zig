const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const config = @import("config");
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };

// 最后一条请求等待用户决定。前两条响应必须能在 stdin 保持打开时送达。
const requests =
    \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}
    \\{"jsonrpc":"2.0","method":"notifications/initialized"}
    \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"get_shared_selection"}}
    \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"rename","arguments":{"address":"0x1000","name":"pending_name"}}}
    \\
;

const cancel_and_retry =
    \\{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":3}}
    \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"rename","arguments":{"address":"0x1000","name":"replacement"}}}
    \\
;

fn waitApproval(state: *State, t: *ui.Tester, name: ?[]const u8) !void {
    for (0..500) |_| {
        t.frame();
        if (state.workspace.mcp.approval) |pending| {
            if (name) |value| if (std.mem.eql(u8, value, pending.rows[0].after)) return;
        } else if (name == null) return;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    return error.ApprovalTimeout;
}

fn checkReplies(out: *std.Io.File.MultiReader) !void {
    const reader = out.reader(0);
    while (std.mem.countScalar(u8, reader.buffered(), '\n') < 2) {
        try out.fill(1024, timeout);
        try expect(reader.bufferedLen() < 8192);
    }
    var lines = std.mem.splitScalar(u8, reader.buffered(), '\n');
    const hello = try std.json.parseFromSlice(std.json.Value, a, lines.next().?, .{});
    defer hello.deinit();
    try expect(hello.value.object.get("id").?.integer == 1);
    try std.testing.expectEqualStrings("2025-06-18", hello.value.object.get("result").?.object.get("protocolVersion").?.string);
    const selection = try std.json.parseFromSlice(std.json.Value, a, lines.next().?, .{});
    defer selection.deinit();
    try expect(selection.value.object.get("id").?.integer == 2);
    const result = selection.value.object.get("result").?.object;
    try expect(!result.get("isError").?.bool);
    const text = result.get("content").?.array.items[0].object.get("text").?.string;
    const data = try std.json.parseFromSlice(std.json.Value, a, text, .{});
    defer data.deinit();
    try expect(!data.value.object.get("available").?.bool);
}

test "MCP 中继 · 客户端退出时撤销待审编辑，同名重连后停止服务能结束中继" {
    if (!@import("mcp.zig").supported) return error.SkipZigTest;
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1024, .height = 760, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.openConfirmed(config.root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so");
    try @import("test_support.zig").finish(&state, &t);
    var nonce: u64 = undefined;
    io.random(std.mem.asBytes(&nonce));
    var buf: [40]u8 = undefined;
    const name = try std.fmt.bufPrint(&buf, "relay-{x}", .{nonce});
    w.mcp.allow_edits = true;
    w.mcp.require_review = true;
    try w.mcp.start(name);
    for ([_]bool{ false, true }) |stop_server| {
        var child = try std.process.spawn(io, .{
            .argv = &.{ config.worker, "--mcp-connect", name },
            .stdin = .pipe,
            .stdout = .pipe,
            .create_no_window = true,
        });
        defer child.kill(io);
        try child.stdin.?.writeStreamingAll(io, requests);
        try waitApproval(&state, &t, "pending_name");
        var storage: std.Io.File.MultiReader.Buffer(1) = undefined;
        var out: std.Io.File.MultiReader = undefined;
        out.init(a, io, storage.toStreams(), &.{child.stdout.?});
        defer out.deinit();
        try checkReplies(&out);
        if (stop_server) {
            try child.stdin.?.writeStreamingAll(io, cancel_and_retry);
            try waitApproval(&state, &t, "replacement");
            w.mcp.deinit(a);
        } else {
            child.stdin.?.close(io);
            child.stdin = null;
            try waitApproval(&state, &t, null);
        }
        try out.fillRemaining(timeout);
        try out.checkAnyError();
        try expect(std.mem.countScalar(u8, out.reader(0).buffered(), '\n') == 2);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
        try expect(!w.book.dirty and w.book.at(0x1000).alias.len == 0);
    }
}

test "MCP 中继 · 不传路径时读取 main 工作区当前数据库" {
    if (!@import("mcp.zig").supported) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const path = try std.fs.path.join(a, &.{ dir, "live.kdb" });
    defer a.free(path);
    var group: @import("windows.zig").Group = .{ .gpa = a, .io = io, .file = null };
    defer group.deinit();
    const state = try group.open(null);
    var tester: ui.Tester = undefined;
    try tester.init(a, state.content(), .{ .width = 1024, .height = 760, .scale = 1 });
    defer tester.deinit();
    const w = &state.workspace;
    w.openConfirmed(config.root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so");
    try @import("test_support.zig").finish(state, &tester);
    try expect(tester.shortcut(.{ .key = 'n', .ctrl = true, .shift = true }));
    tester.settle(0.12);
    const current = w.host.?.current();
    try expect(current != state);
    current.workspace.openConfirmed(config.root ++ "/tests/fixtures/field-offset-pointers/fields_x86_64.so");
    try @import("test_support.zig").finish(current, &tester);
    current.workspace.save(path);
    try @import("test_support.zig").finish(current, &tester);
    w.mcp.start("main") catch |err| if (err == error.ChannelInUse) return error.SkipZigTest else return err;
    var child = try std.process.spawn(io, .{ .argv = &.{ config.worker, "--mcp" }, .stdin = .pipe, .stdout = .pipe, .create_no_window = true });
    defer child.kill(io);
    try child.stdin.?.writeStreamingAll(io,
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}
        \\{"jsonrpc":"2.0","method":"notifications/initialized"}
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_databases"}}
        \\
    );
    for (0..500) |_| {
        tester.frame();
        if (w.mcp.activity.len != 0) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    } else return error.RelayTimeout;
    for (0..5) |_| tester.frame();
    var storage: std.Io.File.MultiReader.Buffer(1) = undefined;
    var out: std.Io.File.MultiReader = undefined;
    out.init(a, io, storage.toStreams(), &.{child.stdout.?});
    defer out.deinit();
    while (std.mem.countScalar(u8, out.reader(0).buffered(), '\n') < 2) try out.fill(1024, timeout);
    var lines = std.mem.splitScalar(u8, out.reader(0).buffered(), '\n');
    _ = lines.next();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const response = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), lines.next().?, .{});
    const content = response.object.get("result").?.object.get("content").?.array.items[0].object.get("text").?.string;
    const entries = (try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), content, .{})).array.items;
    try expect(!entries[0].object.get("selected").?.bool and entries[1].object.get("selected").?.bool);
    try std.testing.expectEqualStrings("live.kdb", entries[1].object.get("name").?.string);
    w.mcp.deinit(a);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
}
