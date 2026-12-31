const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const Log = @import("mcp_activity.zig").Log;
const support = @import("test_support.zig");
const a = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";

test "MCP 操作记录覆盖最早的调用，不借用请求内存或回显任意文本" {
    var log = Log{};
    for (0..Log.capacity + 3) |i| log.add("navigate", i, false);
    try expect(log.len == Log.capacity);
    try expect(log.at(0).address == Log.capacity + 2);
    try expect(log.at(log.len - 1).address == 3);
    var name = "get_xrefs".*;
    log.add(&name, 0, true);
    @memset(&name, 'x');
    try equal("get_xrefs", log.at(0).name());
    try expect(log.at(0).failed and log.at(0).address == 0);
    const long: [1024]u8 = @splat('a');
    for ([_][]const u8{ "", "name\nsecret", "{\"args\":42}", "\xff", &long }) |bad| {
        log.add(bad, null, true);
        try equal("未知工具", log.at(0).name());
        try expect(log.at(0).address == null);
    }
}

fn click(t: *ui.Tester, text: []const u8) !void {
    try t.clickText(text);
    t.settle(0.12);
}

test "MCP 操作记录按新到旧排列，窄屏筛选失败和清空不影响连接" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1100, .height = 740, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(sample);
    try support.finish(&state, &t);
    var buf: [40]u8 = undefined;
    try w.mcp.start(try std.fmt.bufPrint(&buf, "activity-{d}", .{std.os.linux.getpid()}));
    w.openDialog(.mcp);
    t.settle(0.15);
    try expect(t.hasText("停止服务"));
    try click(&t, "操作记录");
    try expect(t.hasText("暂无操作记录"));
    const log = &w.mcp.activity;
    log.add("kunaui_status", null, false);
    t.settle(0.12);
    try click(&t, "仅失败");
    try expect(t.hasText("没有失败的调用") and !t.hasText("kunaui_status"));
    log.add("get_pseudocode", 0xfedcba9876543210, true);
    t.settle(0.12);
    try expect(t.hasText("get_pseudocode") and t.hasText("失败"));
    try click(&t, "全部调用");
    try expect(t.hasText("最近 2 条 · 失败 1") and t.hasText("成功"));
    const recent = t.findText("get_pseudocode") orelse return error.MissingLatest;
    const earlier = t.findText("kunaui_status") orelse return error.MissingEarlier;
    const address = t.findText("0xfedcba9876543210") orelse return error.MissingAddress;
    try expect(recent.y < earlier.y and recent.x + recent.w <= address.x);
    t.resize(320, 620);
    t.settle(0.15);
    const compact = t.findText("get_pseudocode") orelse return error.MissingCompactTool;
    const second_line = t.findText("0xfedcba9876543210") orelse return error.MissingCompactAddress;
    try expect(compact.y < second_line.y and second_line.x + second_line.w <= 320);
    try click(&t, "仅失败");
    try expect(t.hasText("get_pseudocode") and !t.hasText("kunaui_status"));
    try click(&t, "清空记录");
    try expect(t.hasText("暂无操作记录") and log.len == 0 and w.mcp.listener >= 0);
    log.add("list_strings", null, false);
    t.settle(0.12);
    try expect(t.hasText("list_strings"));
    t.key(.escape);
    t.settle(0.12);
    w.openDialog(.mcp);
    t.settle(0.12);
    try expect(t.hasText("复制客户端配置") and !t.hasText("list_strings"));
    try click(&t, "操作记录");
    try expect(t.hasText("list_strings"));
    try click(&t, "连接设置");
    try click(&t, "停止服务");
    try expect(log.len == 0 and w.mcp.listener < 0 and w.dialog == null);
}
