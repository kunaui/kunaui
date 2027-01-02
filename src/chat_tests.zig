const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const kuna = @import("kuna.zig");
const chat = @import("chat.zig");
const a = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;

fn setup(state: *State, t: *ui.Tester) !void {
    try t.init(a, .init(state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    errdefer t.deinit();
    const w = &state.workspace;
    w.inventory = try kuna.Snapshot.restore(a, .{ .path = "private.so", .kind = .functions },
        \\{"functions":[{"name":"decode","address":4096,"size":8}]}
    );
    const p = try kuna.Snapshot.restore(a, .{ .path = "private.so", .kind = .assembly, .address = 4096 },
        \\{"instructions":[{"address":4096,"bytes":"1f2003d5","mnemonic":"NOP","operands":""},{"address":4100,"bytes":"214c1791","mnemonic":"ADD","operands":"X1,X1,#0x5d3"}]}
    );
    try w.pages.put(a, .{ .kind = .assembly, .address = 4096 }, p);
    w.offline = true;
    w.filter();
    w.navigate(.{ .address = 4096, .symbol = 0, .kind = .assembly });
    w.chat.initialized = true;
    w.chat.url.set("http://127.0.0.1:11434/v1/chat/completions");
    w.chat.model.set("local");
    t.settle(0.15);
}

test "AI 对话 · 输入不触发快捷键，附件只在显式选择后发送，窄屏可返回代码" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t);
    defer t.deinit();
    const w = &state.workspace;
    const s = &w.chat;
    try expect(t.shortcut(.{ .key = 'k', .ctrl = true, .shift = true }));
    t.settle(0.15);
    try expect(t.hasText("AI 对话") and t.hasText("00001000") and s.context == null);
    t.typeText("g x n y");
    t.settle(0.15);
    try equal("g x n y", s.draft.text());
    try expect(w.dialog == null and w.current.kind == .assembly);
    const plain = try s.payload(a, s.draft.text(), null);
    defer a.free(plain);
    try expect(std.mem.find(u8, plain, "private.so") == null and std.mem.find(u8, plain, "0x5d3") == null);
    try t.clickText("当前函数");
    t.settle(0.15);
    try equal("0x1000\tNOP\n0x1004\tADD X1,X1,#0x5d3", s.context.?.text);
    try expect(!w.mcp.shared.available());
    try t.clickText("函数 · 0x1000 · 2 行");
    t.resize(390, 680);
    t.settle(0.2);
    const send = t.findText("发送") orelse return error.SendMissing;
    try expect(s.preview and send.x >= 0 and send.x + send.w <= 390 and send.y + send.h <= 680);
    try t.clickText("AI");
    t.settle(0.2);
    try expect(!s.visible and t.hasText("00001000"));
    w.clearPages(.close);
    try expect(s.context == null and s.draft.text().len == 0 and s.count == 0);
}

test "AI 对话 · 无需 MCP 连接，右键提问只附加选中的字符" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t);
    defer t.deinit();
    const w = &state.workspace;
    const r = t.findText("X1,X1,#0x5d3") orelse return error.NoOperands;
    const y = r.y + r.h / 2;
    t.drag(r.x + r.w - 1, y, r.x + r.w * 7 / 12, y);
    t.settle(0.1);
    t.rightClick(r.x + r.w - 4, y);
    try t.clickText("用选区提问");
    t.settle(0.15);
    const s = &w.chat;
    try expect(s.visible and !s.context.?.whole and s.job == null);
    try equal("0x5d3", s.context.?.text);
    const body = try s.payload(a, "value?", s.context);
    defer a.free(body);
    try expect(std.mem.find(u8, body, "0x5d3") != null and std.mem.find(u8, body, "X1") == null);
    try t.clickText("建议变量名");
    try expect(s.job == null and std.mem.find(u8, s.draft.text(), "变量名") != null);
}

test "AI 思考设置 · 关闭时省略参数，开启时发送强度" {
    var s: chat.State = .{};
    defer s.deinit(a);
    s.model.set("local");
    const plain = try s.payload(a, "hello", null);
    defer a.free(plain);
    const without = try std.json.parseFromSlice(std.json.Value, a, plain, .{});
    defer without.deinit();
    try expect(!without.value.object.contains("reasoning_effort"));

    s.thinking_enabled = true;
    s.thinking_level = 2;
    const enabled = try s.payload(a, "hello", null);
    defer a.free(enabled);
    const with_reasoning = try std.json.parseFromSlice(std.json.Value, a, enabled, .{});
    defer with_reasoning.deinit();
    try equal("high", with_reasoning.value.object.get("reasoning_effort").?.string);
}

test "AI 对话 · 底栏显示思考等级和上下文大小" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t);
    defer t.deinit();
    const s = &state.workspace.chat;
    s.visible = true;
    s.thinking_enabled = true;
    s.thinking_level = 2;
    t.settle(0.15);
    try t.screenshot(".zig-cache/chat-footer-preview.png");
    try expect(t.hasText("思考·高"));
    try expect(t.hasText("Agent"));
    try expect(s.contextEstimate() > 0);
    try t.clickText("思考·高");
    t.settle(0.1);
    try expect(!s.thinking_enabled and t.hasText("思考"));
}

test "Magpie 切换模型后清空历史，立即输入只进入新对话" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t);
    defer t.deinit();
    const s = &state.workspace.chat;
    s.visible = true;
    s.route.blocked = true;
    s.turns[0] = .{ .prompt = try a.dupe(u8, "old"), .buffer = try a.dupe(u8, "answer"), .len = 6, .context = null };
    s.count = 1;
    t.settle(0.2);
    try expect(!t.hasText("发送"));
    try t.clickText("清空并开始新对话");
    t.settle(0.15);
    t.typeText("g");
    try equal("g", s.draft.text());
    try expect(s.count == 0 and !s.route.blocked and state.workspace.dialog == null);
}

test "AI 对话 · 仅携带最近四轮完整回答，失败请求和过期附件不外发" {
    var s: chat.State = .{};
    defer s.deinit(a);
    s.model.set("local");
    for ([_][]const u8{ "expired", "one", "two", "failed", "three", "four" }, 0..) |prompt, i| {
        s.turns[i] = .{
            .prompt = try a.dupe(u8, prompt),
            .context = null,
            .buffer = try a.dupe(u8, "answer"),
            .len = 6,
            .problem = if (i == 3) "中止" else null,
        };
        s.count += 1;
    }
    const body = try s.payload(a, "new", null);
    defer a.free(body);
    const result = try std.json.parseFromSlice(std.json.Value, a, body, .{});
    defer result.deinit();
    const rows = result.value.object.get("messages").?.array.items;
    try expect(rows.len == 10 and result.value.object.get("stream").?.bool);
    try equal("system", rows[0].object.get("role").?.string);
    for ([_][]const u8{ "one", "two", "three", "four", "new" }, 0..) |q, i| {
        try equal(q, rows[2 * i + 1].object.get("content").?.string);
    }
}
