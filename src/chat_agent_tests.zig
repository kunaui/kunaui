const std = @import("std");
const ui = @import("nanoui").ui;
const App = @import("app.zig").State;
const W = @import("workspace.zig").Workspace;
const kuna = @import("kuna.zig");
const agent = @import("chat_agent.zig");
const Call = @import("chat_transport.zig").Call;
const t = std.testing;
const a = t.allocator;

fn sample(w: *W) !void {
    w.inventory = try kuna.Snapshot.restore(a, .{ .kind = .functions, .path = "private.so" },
        \\{"functions":[{"name":"helper","address":4096,"size":8}]}
    );
    const asm_page = try kuna.Snapshot.restore(a, .{ .kind = .assembly, .address = 4096, .path = "private.so" },
        \\{"instructions":[{"address":4096,"bytes":"1f2003d5","mnemonic":"NOP","operands":""}]}
    );
    try w.pages.put(a, .{ .kind = .assembly, .address = 4096 }, asm_page);
    const calls_page = try kuna.Snapshot.restore(a, .{ .kind = .calls, .path = "private.so" },
        \\{"calls":[{"from":4096,"to":8192,"site":4100},{"from":8192,"to":12288,"site":8196}],"switches":[]}
    );
    try w.pages.put(a, .{ .kind = .calls, .address = 0 }, calls_page);
    w.offline = true;
    w.filter();
    w.navigate(.{ .kind = .assembly, .symbol = 0, .address = 4096 });
}

const lookup: Call = .{ .id = "first", .name = "list_functions", .arguments = "{\"query\":\"help\"}" };
const read: Call = .{ .id = "read", .name = "get_disassembly", .arguments = "{\"address\":\"0x1000\"}" };

test "Agent 关联多工具编号，失败可见，检索名称不能授权建议，最后一轮只能回答" {
    var w = W.init(a, t.io);
    defer w.deinit();
    try sample(&w);
    const run = try agent.Run.create(&w, 4096);
    defer run.destroy();
    const trace = run.trace;
    defer trace.deinit(a);
    const denied: Call = .{ .id = "other", .name = "rename", .arguments = "{\"address\":\"0x1000\",\"name\":\"changed\"}" };
    try run.begin(&.{ lookup, denied }, "先查询名称");
    try t.expect(!try run.advance());
    try t.expect(try run.advance());
    try t.expect(!trace.reviewed and !w.book.dirty and trace.count == 2);
    try t.expectEqualStrings("help", trace.steps[0].query);
    try t.expectEqualStrings("已拒绝", trace.steps[1].failure.?);
    const payload = try run.payload(a, "local");
    defer a.free(payload);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, payload, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try t.expect(std.mem.find(u8, payload, "\"lookup_funcs\"") != null);
    try t.expect(std.mem.find(u8, payload, "\"name\":\"set_comment\"") == null);
    const messages = obj.get("messages").?.array.items;
    try t.expectEqualStrings("先查询名称", messages[0].object.get("content").?.string);
    try t.expectEqualStrings("first", messages[1].object.get("tool_call_id").?.string);
    try t.expect(std.mem.find(u8, messages[1].object.get("content").?.string, "helper") != null);
    try t.expectEqualStrings("other", messages[2].object.get("tool_call_id").?.string);
    try t.expect(std.mem.find(u8, messages[2].object.get("content").?.string, "UnknownTool") != null);
    try run.begin(&.{.{ .id = "xref", .name = "get_xrefs", .arguments = read.arguments }}, "");
    try t.expect(try run.advance());
    try t.expectEqualStrings("离线缺页", trace.steps[2].failure.?);
    try t.expect(!trace.reviewed);
    try run.begin(&.{read}, "");
    try t.expect(try run.advance());
    try t.expect(trace.reviewed and trace.steps[3].count.? == 1);
    const final = try run.payload(a, "local");
    defer a.free(final);
    try t.expect(std.mem.find(u8, final, "\"tools\"") == null);
    try t.expectError(error.TooManyCalls, run.begin(&.{read}, ""));
}

test "Agent 自主追踪 · 有限深度调用链返回节点和调用点" {
    var w = W.init(a, t.io);
    defer w.deinit();
    try sample(&w);
    const run = try agent.Run.create(&w, 4096);
    defer run.destroy();
    defer run.trace.deinit(a);
    const trace_call: Call = .{ .id = "trace", .name = "trace_code", .arguments = "{\"address\":\"0x1000\",\"depth\":2}" };
    try run.begin(&.{trace_call}, "沿调用链追踪");
    try t.expect(try run.advance());
    try t.expectEqual(@as(usize, 3), run.trace.steps[0].count.?);
    try t.expect(std.mem.find(u8, run.messages[1].content, "0x2000") != null);
    try t.expect(std.mem.find(u8, run.messages[1].content, "0x1004") != null);
}

test "Agent 综合分析 · 返回已缓存证据并标记缺失页面" {
    var w = W.init(a, t.io);
    defer w.deinit();
    try sample(&w);
    var reader: @import("chat_reads.zig").Reader = .{};
    defer reader.deinit(&w);
    var frame = std.heap.ArenaAllocator.init(a);
    defer frame.deinit();
    const frame_a = frame.allocator();
    const json = (try reader.read(&w, frame_a, "analyze_code", "{\"address\":\"0x1000\"}")).?;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, frame_a, json, .{});
    const object = parsed.object;
    try t.expect(object.get("disassembly").? != .null);
    try t.expect(object.get("callgraph").? != .null);
    try t.expect(object.get("missing").?.array.items.len >= 1);
    const run = try agent.Run.create(&w, 4096);
    defer run.destroy();
    defer run.trace.deinit(a);
    try run.begin(&.{.{ .id = "combined", .name = "analyze_code", .arguments = "{\"address\":\"0x1000\",\"limit\":100}" }}, "");
    try t.expect(try run.advance());
    try t.expect(run.trace.reviewed and run.trace.steps[0].count.? == 1);
    try run.begin(&.{.{ .id = "batch", .name = "lookup_funcs", .arguments = "{\"queries\":[\"helper\",\"absent\"]}" }}, "");
    try t.expect(try run.advance());
    try t.expect(run.trace.steps[1].count.? == 1 and !run.trace.steps[1].write);
    try run.begin(&.{.{ .id = "named", .name = "disasm", .arguments = "{\"addr\":\"helper\"}" }}, "");
    try t.expect(try run.advance());
    try t.expect(run.trace.steps[2].address.? == 4096 and run.trace.steps[2].count.? == 1);
}
test "Agent 请求 · 开启思考后携带 reasoning_effort" {
    var w = W.init(a, t.io);
    defer w.deinit();
    try sample(&w);
    const run = try agent.Run.create(&w, 4096);
    defer run.destroy();
    defer run.trace.deinit(a);
    run.thinking_enabled = true;
    run.thinking_effort = "low";
    const payload = try run.payload(a, "local");
    defer a.free(payload);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, payload, .{});
    defer parsed.deinit();
    try t.expectEqualStrings("low", parsed.value.object.get("reasoning_effort").?.string);
}

test "Agent 默认关闭，窄屏可切换，地址记录可返回代码，清空会话撤销授权" {
    var app = App.init(a, t.io);
    defer app.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(a, .init(&app, App.view), .{ .width = 390, .height = 680, .scale = 1 });
    defer tester.deinit();
    const w = &app.workspace;
    try sample(w);
    const s = &w.chat;
    s.visible = true;
    s.initialized = true;
    s.url.set("http://localhost:11434/v1/chat/completions");
    s.model.set("local");
    tester.settle(0.15);
    try t.expect(!s.agent_mode);
    try tester.clickText("Agent");
    tester.settle(0.15);
    try t.expect(s.agent_mode and tester.containsText("查询结果会发送"));
    try tester.clickText("梳理当前函数");
    try t.expect(std.mem.find(u8, s.draft.text(), "伪代码") != null and s.job == null);
    const run = try agent.Run.create(w, 8192);
    defer run.destroy();
    s.turns[0] = .{ .prompt = try a.dupe(u8, "test"), .buffer = try a.dupe(u8, "result"), .len = 6, .trace = run.trace, .context = null };
    s.count = 1;
    try run.begin(&.{read}, "");
    try t.expect(try run.advance());
    try t.expect(!run.trace.reviewed);
    tester.settle(0.2);
    try tester.clickText("只读查询 · 1");
    tester.settle(0.1);
    try t.expect(!tester.hasText("0x1000"));
    try tester.clickText("只读查询 · 1");
    tester.settle(0.1);
    try tester.clickText("0x1000");
    tester.settle(0.15);
    try t.expect(!s.visible and tester.hasText("00001000"));
    s.clear(a);
    try t.expect(!s.agent_mode);
}
