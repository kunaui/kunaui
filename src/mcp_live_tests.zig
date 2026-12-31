const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const Client = @import("mcp_source_tests.zig").Client;
const support = @import("test_support.zig");
const a = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";
const nav = .{ .address = "0x1000", .view = "pseudocode", .message = "检查状态返回值" };

fn start(state: *State, t: *ui.Tester, alloc: std.mem.Allocator) !Client {
    const w = &state.workspace;
    w.openConfirmed(sample);
    try support.finish(state, t);
    var buf: [40]u8 = undefined;
    try w.mcp.start(try std.fmt.bufPrint(&buf, "live-{d}", .{std.os.linux.getpid()}));
    w.mcp.allow_edits = true;
    w.mcp.allow_source = true;
    return .{ .state = state, .alloc = alloc, .session = .{ .phase = .ready, .allow_edits = true, .allow_source = true } };
}

fn click(t: *ui.Tester, text: []const u8) !void {
    try t.clickText(text);
    t.settle(0.16);
}

test "MCP 动态 · 展示实际结果，读取不抢焦点，暂停跳转仍能定位和恢复" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    var client = try start(&state, &t, arena.allocator());
    const w = &state.workspace;
    const log = &w.mcp.activity;
    _ = try client.call("navigate", nav);
    try support.finish(&state, &t);
    try expect(t.hasText(nav.message));
    _ = try client.call("get_pseudocode", .{ .limit = 2 });
    try expect(log.at(0).address == 0x1000 and log.at(0).detail.count == 2);
    w.openAt(0x102c, .assembly);
    try support.finish(&state, &t);
    _ = try client.call("list_variables", .{ .address = "0x1000", .offset = 999 });
    t.settle(0.15);
    try expect(t.hasText("0 条") and w.current.address == 0x102c);
    try click(&t, "暂停跳转");
    try client.reject("navigate", nav, "NavigationPaused");
    const status = try client.call("kunaui_status", struct {}{});
    try expect(status.object.get("navigation_paused").?.bool and w.current.address == 0x102c);
    try click(&t, "AI 动态");
    try expect(t.hasText("已暂停 AI 跳转") and t.hasText("读取伪代码"));
    try click(&t, "读取伪代码");
    try expect(w.current.address == 0x1000 and w.current.kind == .pseudocode);
    try equal("get_pseudocode", log.marked().?.name());
    try click(&t, "清除定位");
    try expect(log.marked() == null);
    try click(&t, "恢复跳转");
    try expect(!w.mcp.paused);
    const long: [65]u8 = @splat('a');
    try std.testing.expectError(error.ProtocolError, client.call("navigate", .{ .address = "0x1000", .message = &long }));
    _ = try client.call("navigate", nav);
    try equal(nav.message, log.at(0).detail.text());
    for (0..64) |_| _ = try client.call("kunaui_status", struct {}{});
    try expect(log.marked() == null);
}

test "MCP 动态 · 窄屏混合批次验证后才显示，点击撤销保留本地冲突" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    var client = try start(&state, &t, arena.allocator());
    const w = &state.workspace;
    const log = &w.mcp.activity;
    _ = try client.call("navigate", nav);
    try support.finish(&state, &t);
    const batch = .{ .edits = .{
        .{ .name = "rename", .arguments = .{ .address = "0x1000", .name = "check_state" } },
        .{ .name = "rename_variable", .arguments = .{ .address = "0x1000", .variable = "status", .name = "result" } },
    } };
    try expect(try client.send("batch_edit", batch) == null);
    try expect(log.len == 1 and w.mcp.history.len == 0);
    try support.finish(&state, &t);
    _ = try client.read(try client.session.finishEdit(client.alloc, w), false);
    t.settle(0.2);
    try expect(t.hasText("批量编辑") and t.hasText("2 项编辑"));
    try equal("joined → check_state", log.at(0).detail.text());
    try expect(std.mem.find(u8, w.page().?.code, "result") != null);
    try click(&t, "撤销上次编辑");
    try support.finish(&state, &t);
    try expect(w.mcp.history.len == 0 and w.book.at(0x1000).alias.len == 0);
    try expect(std.mem.find(u8, w.page().?.code, "status") != null);
    try equal("undo_edit", log.at(0).name());
    _ = try client.call("set_comment", .{ .address = "0x100c", .comment = "检查结果" });
    var note = w.book.at(0x100c);
    note.comment = "用户修改";
    w.book.put(a, note);
    t.settle(0.2);
    try click(&t, "撤销上次编辑");
    try equal("用户修改", w.book.at(0x100c).comment);
    try expect(t.hasText("本地内容已修改") and w.mcp.history.len == 1);
}

test "MCP 动态 · 核对混合批次净变更、逐项定位与复制，后续编辑不改变核对目标" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    var client = try start(&state, &t, arena.allocator());
    const w = &state.workspace;
    const server = &w.mcp;
    _ = try client.call("navigate", nav);
    try support.finish(&state, &t);
    const batch = .{ .edits = .{
        .{ .name = "rename", .arguments = .{ .address = "0x1000", .name = "check_state" } },
        .{ .name = "set_comment", .arguments = .{ .address = "0x100c", .comment = "检查" } },
        .{ .name = "set_comment", .arguments = .{ .address = "0x100c", .comment = "返回值", .append = true } },
        .{ .name = "rename_variable", .arguments = .{ .address = "0x1000", .variable = "status", .name = "result" } },
        .{ .name = "set_variable_type", .arguments = .{ .address = "0x1000", .variable = "result", .type = "unsigned int" } },
        .{ .name = "create_struct", .arguments = .{ .name = "Pair", .fields = .{.{ .name = "x", .type = "int" }} } },
    } };
    try expect(try client.send("batch_edit", batch) == null);
    try support.finish(&state, &t);
    _ = try client.read(try client.session.finishEdit(client.alloc, w), false);
    t.settle(0.2);
    try expect(t.hasText("5 项编辑") and server.history.len == 1);
    try expect(server.activity.at(0).detail.batch_id == server.history.batch(0).id);
    try click(&t, "明细");
    try expect(t.hasText("第 1 批 · 5 项"));
    try click(&t, "复制差异");
    for ([_][]const u8{ "- joined\n+ check_state", "+ 检查\n返回值", "- status\n+ result", "- int\n+ unsigned int", "struct Pair" }) |part| try expect(std.mem.find(u8, t.clipboard.items, part) != null);
    try click(&t, "地址注释");
    try expect(w.selected_address == 0x100c);
    try click(&t, "变量名称");
    try expect(w.current.kind == .pseudocode);
    try equal("result", w.source.selected(w.page().?).?.text);
    _ = try client.call("set_comment", .{ .address = "0x100c", .comment = "更新后的注释" });
    t.resize(390, 680);
    t.settle(0.2);
    try expect(t.hasText("第 1 批 · 5 项") and !t.hasText("撤销上次编辑"));
    try click(&t, "最新");
    try expect(t.hasText("第 2 批 · 1 项"));
    try click(&t, "复制差异");
    try equal("地址注释 0x100c\n- 检查\n返回值\n+ 更新后的注释\n", t.clipboard.items);
    try click(&t, "撤销上次编辑");
    try equal("检查\n返回值", w.book.at(0x100c).comment);
    try expect(!t.hasText("第 2 批 · 1 项"));
    try click(&t, "查看变更");
    try expect(t.hasText("第 1 批 · 5 项"));
}

test "MCP 动态 · 撤销后批次身份不复用，清空调用记录仍可查看，淘汰后退出核对" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    var client = try start(&state, &t, arena.allocator());
    const server = &state.workspace.mcp;
    _ = try client.call("set_comment", .{ .address = "0x1000", .comment = "第一条" });
    const old = server.activity.at(0).detail.batch_id;
    _ = try client.call("undo_edit", struct {}{});
    _ = try client.call("set_comment", .{ .address = "0x1000", .comment = "第二条" });
    try expect(server.history.indexOf(old) == null);
    server.activity = .{};
    t.settle(0.2);
    try click(&t, "查看变更");
    try expect(t.hasText("第二条"));
    for (0..16) |i| {
        var buf: [16]u8 = undefined;
        _ = try client.call("set_comment", .{ .address = "0x1000", .comment = try std.fmt.bufPrint(&buf, "row-{d}", .{i}) });
    }
    t.settle(0.2);
    try expect(server.review.id == 0 and !t.hasText("第二条"));
    try click(&t, "查看变更");
    try expect(t.hasText("row-14") and t.hasText("row-15"));
}
