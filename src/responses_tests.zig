const std = @import("std");
const Response = @import("chat_response.zig").Response;
const wire = @import("responses.zig");
const t = std.testing;
const Text = []const u8;
const Value = std.json.Value;

fn decode(reply: *Response, data: Text) !void {
    for (0..data.len) |i| try reply.feed(data[i..][0..1]);
    try reply.finish();
}

fn reject(expected: anyerror, data: Text) !void {
    var buffer: [64]u8 = undefined;
    var reply: Response = .{ .allocator = t.allocator, .answer = &buffer, .responses = .{} };
    defer reply.deinit();
    try t.expectError(expected, decode(&reply, data));
    try t.expectEqual(0, reply.calls.len);
}

fn event(comptime data: Text) Text {
    return "data: " ++ data ++ "\r\n\r\n";
}

fn completed(comptime output: Text) Text {
    return event("{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[" ++ output ++ "]}}");
}

const reasoning =
    \\{"type":"reasoning","id":"rs_42","summary":[{"type":"summary_text","text":"检索"}],"encrypted_content":"opaque+=="}
;
const message =
    \\{"type":"message","status":"completed","role":"assistant","content":[{"type":"output_text","text":"你好"},{"type":"output_text","text":"\uD834\uDD1E"}]}
;
const rename =
    \\{"type":"function_call","status":"completed","id":"fc_1","call_id":"call_a","name":"rename","arguments":"{\"name\":\"测试\"}"}
;
const search =
    \\{"type":"function_call","id":"fc_2","call_id":"call_b","name":"list_functions","arguments":"{}"}
;
const added = event(
    \\{"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"fc_1","call_id":"call_a","name":"rename","status":"in_progress","arguments":""}}
);
const partial = event(
    \\{"type":"response.output_text.delta","delta":"你"}
);

test "Responses 普通请求保留历史、上下文和流设置，关闭服务端存储" {
    const request = try wire.request(t.allocator,
        \\{"model":"model-a","stream":false,"messages":[{"role":"system","content":"分析"},{"role":"user","content":"一"},{"role":"assistant","content":"二"},{"role":"user","content":"附件\n代码"}]}
    );
    defer t.allocator.free(request);
    const decoded = try std.json.parseFromSlice(Value, t.allocator, request, .{});
    defer decoded.deinit();
    const obj = decoded.value.object;
    try t.expectEqualStrings("model-a", obj.get("model").?.string);
    try t.expect(!obj.get("stream").?.bool and !obj.get("store").?.bool);
    try t.expect(!obj.contains("messages") and !obj.contains("tools") and !obj.contains("previous_response_id"));
    const input = obj.get("input").?.array.items;
    try t.expectEqual(4, input.len);
    try t.expectEqualStrings("system", input[0].object.get("role").?.string);
    try t.expectEqualStrings("assistant", input[2].object.get("role").?.string);
    try t.expectEqualStrings("附件\n代码", input[3].object.get("content").?.string);
}

test "Responses 请求 · 推理强度转换为 reasoning.effort" {
    const request = try wire.request(t.allocator,
        \\{"model":"m","stream":true,"reasoning_effort":"high","messages":[{"role":"user","content":"解释"}]}
    );
    defer t.allocator.free(request);
    const decoded = try std.json.parseFromSlice(Value, t.allocator, request, .{});
    defer decoded.deinit();
    const obj = decoded.value.object;
    try t.expectEqualStrings("high", obj.get("reasoning").?.object.get("effort").?.string);
    try t.expect(!obj.contains("reasoning_effort"));
}

test "Responses 展平读写工具并用 call_id 续传结果，空工具正文不生成消息" {
    const request = try wire.request(t.allocator,
        \\{"model":"m","stream":true,"messages":[{"role":"user","content":"修改"},
        \\ {"role":"assistant","content":"","tool_calls":[{"id":"call_x","type":"function","function":{"name":"set_comment","arguments":"{}"}}]},
        \\ {"role":"tool","tool_call_id":"call_x","content":"{\"ok\":true}"}],
        \\ "tools":[{"type":"function","function":{"name":"list_functions","description":"查找","parameters":{"type":"object","properties":{"query":{"type":"string"}}}}},
        \\ {"type":"function","function":{"name":"set_comment","description":"注释","parameters":{"type":"object","required":["address"]}}}]}
    );
    defer t.allocator.free(request);
    const decoded = try std.json.parseFromSlice(Value, t.allocator, request, .{});
    defer decoded.deinit();
    const obj = decoded.value.object;
    try t.expect(obj.get("stream").?.bool);
    try t.expectEqualStrings("reasoning.encrypted_content", obj.get("include").?.array.items[0].string);
    const tools = obj.get("tools").?.array.items;
    try t.expect(!tools[0].object.contains("function"));
    try t.expect(!tools[0].object.get("strict").?.bool);
    try t.expectEqualStrings("set_comment", tools[1].object.get("name").?.string);
    try t.expectEqualStrings("address", tools[1].object.get("parameters").?.object.get("required").?.array.items[0].string);
    const input = obj.get("input").?.array.items;
    try t.expectEqual(3, input.len);
    try t.expectEqualStrings("function_call", input[1].object.get("type").?.string);
    try t.expectEqualStrings("call_x", input[1].object.get("call_id").?.string);
    try t.expectEqualStrings("function_call_output", input[2].object.get("type").?.string);
    try t.expectEqualStrings("call_x", input[2].object.get("call_id").?.string);
    try t.expectEqualStrings("{\"ok\":true}", input[2].object.get("output").?.string);
}

test "Responses JSON 逐字节解码正文和拒绝说明，忽略推理摘要" {
    var buffer: [32]u8 = undefined;
    var reply: Response = .{ .allocator = t.allocator, .answer = &buffer, .responses = .{} };
    defer reply.deinit();
    try decode(&reply, "{\"status\":\"completed\",\"error\":null,\"output\":[" ++ reasoning ++ "," ++ message ++
        \\,{"type":"message","content":[{"type":"refusal","refusal":"抱歉"}]}]}
    );
    try t.expectEqualStrings("你好𝄞抱歉", reply.answer[0..reply.len]);
}

test "Responses SSE 文本增量立即可见，完成快照补齐尾部且不重复" {
    var buffer: [32]u8 = undefined;
    var reply: Response = .{ .allocator = t.allocator, .answer = &buffer, .responses = .{} };
    defer reply.deinit();
    try reply.feed(": ping\r\n\r\nevent: response.output_text.delta\r\n" ++ partial);
    try t.expectEqualStrings("你", reply.answer[0..reply.len]);
    const tail = comptime event(
        \\{"type":"response.output_text.done","text":"你好"}
    ) ++ completed(reasoning ++ "," ++ message);
    try decode(&reply, tail);
    try t.expect(reply.ended);
    try t.expectEqualStrings("你好𝄞", reply.answer[0..reply.len]);
}

test "Responses JSON 工具轮保留加密推理和输出顺序，最终轮无需再提供工具" {
    var buffer: [32]u8 = undefined;
    var reply: Response = .{ .allocator = t.allocator, .answer = &buffer, .responses = .{} };
    defer reply.deinit();
    try decode(&reply, "{\"status\":\"completed\",\"output\":[" ++ reasoning ++ "," ++ message ++ "," ++ rename ++ "]}");
    try t.expectEqual(1, reply.calls.len);
    const call = reply.calls[0];
    try t.expectEqualStrings("call_a", call.id);
    try t.expectEqualStrings("rename", call.name);
    try t.expectEqualStrings("{\"name\":\"测试\"}", call.arguments);
    const assistant = .{ .role = "assistant", .content = reply.answer[0..reply.len], .response_output = call.response_output.? };
    const result = .{ .role = "tool", .tool_call_id = call.id, .content = "ok" };
    const body = try std.json.Stringify.valueAlloc(t.allocator, .{ .model = "m", .stream = true, .messages = .{ assistant, result } }, .{});
    defer t.allocator.free(body);
    const request = try wire.request(t.allocator, body);
    defer t.allocator.free(request);
    const decoded = try std.json.parseFromSlice(Value, t.allocator, request, .{});
    defer decoded.deinit();
    const obj = decoded.value.object;
    try t.expect(!obj.contains("tools") and !obj.contains("previous_response_id"));
    const input = obj.get("input").?.array.items;
    try t.expectEqual(4, input.len);
    try t.expectEqualStrings("rs_42", input[0].object.get("id").?.string);
    try t.expectEqualStrings("opaque+==", input[0].object.get("encrypted_content").?.string);
    try t.expectEqualStrings("检索", input[0].object.get("summary").?.array.items[0].object.get("text").?.string);
    try t.expectEqualStrings("你好𝄞", input[1].object.get("content").?.string);
    try t.expectEqualStrings("fc_1", input[2].object.get("id").?.string);
    try t.expectEqualStrings("call_a", input[2].object.get("call_id").?.string);
    try t.expectEqualStrings("call_a", input[3].object.get("call_id").?.string);
}

test "Responses SSE 交错参数和非连续工具索引，完成后按输出顺序发布" {
    var reply: Response = .{ .allocator = t.allocator, .answer = &.{}, .responses = .{} };
    defer reply.deinit();
    const stream = comptime event(
        \\{"type":"response.output_item.added","output_index":4,"item":{"id":"fc_2","call_id":"call_b","type":"function_call","name":"list_functions","arguments":""}}
    ) ++ event(
        \\{"type":"response.function_call_arguments.delta","output_index":1,"item_id":"fc_1","delta":"{\"name\":\"测"}
    ) ++ event(
        \\{"type":"response.function_call_arguments.done","output_index":4,"item_id":"fc_2","arguments":"{}"}
    ) ++ event(
        \\{"type":"response.function_call_arguments.delta","output_index":1,"item_id":"fc_1","delta":"试\"}"}
    ) ++ event("{\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":" ++ rename ++ "}") ++
        completed(reasoning ++ "," ++ rename ++ "," ++ reasoning ++ "," ++ reasoning ++ "," ++ search);
    for (0..stream.len) |i| try reply.feed(stream[i..][0..1]);
    try t.expectEqual(0, reply.calls.len);
    try reply.finish();
    try t.expectEqual(2, reply.calls.len);
    try t.expectEqualStrings("call_a", reply.calls[0].id);
    try t.expectEqualStrings("{\"name\":\"测试\"}", reply.calls[0].arguments);
    try t.expectEqualStrings("call_b", reply.calls[1].id);
    try t.expectEqualStrings("{}", reply.calls[1].arguments);
}

test "Responses 中断、失败、不完整和未结束的调用均不可执行" {
    try reject(error.Interrupted, partial);
    try reject(error.Interrupted, added ++ "data: [DONE]\n\n");
    try reject(error.Interrupted, comptime added ++ event("{\"type\":\"response.incomplete\"}"));
    try reject(error.ServerError, comptime added ++ event("{\"type\":\"response.failed\"}"));
    try reject(error.ServerError, comptime partial ++ event("{\"type\":\"error\",\"message\":\"bad\"}"));
    try reject(error.ServerError, "{\"status\":\"failed\",\"output\":[" ++ rename ++ "]}");
    try reject(error.ServerError, "{\"status\":\"completed\",\"error\":{},\"output\":[" ++ rename ++ "]}");
    try reject(error.Interrupted, "{\"status\":\"incomplete\",\"output\":[" ++ rename ++ "]}");
    try reject(error.Interrupted, event("{\"type\":\"response.completed\",\"response\":{\"status\":\"incomplete\",\"output\":[" ++ rename ++ "]}}"));
    try reject(error.Interrupted, completed(rename ++ "," ++
        \\{"type":"message","status":"incomplete","content":[]}
    ));
    try reject(error.InvalidReply, "{\"output\":[" ++ rename ++ "]}");
    try reject(error.InvalidCall, comptime added ++ completed(""));
    try reject(error.InvalidCall, comptime added ++ completed(search));
    try reject(error.InvalidCall, comptime added ++ event(
        \\{"type":"response.function_call_arguments.delta","output_index":0,"item_id":"fc_1","delta":"{}"}
    ) ++ completed(rename));
}

test "Responses 拒绝重复调用、缺失 call_id、非法参数和越界文本" {
    try reject(error.InvalidCall, completed(rename ++ "," ++ rename));
    try reject(error.InvalidCall, completed(rename ++ "," ++
        \\{"type":"function_call","id":"fc_1","call_id":"call_b","name":"list_functions","arguments":"{}"}
    ));
    try reject(error.InvalidCall, completed(rename ++ "," ++
        \\{"type":"function_call","id":"fc_2","call_id":"call_a","name":"list_functions","arguments":"{}"}
    ));
    try reject(error.InvalidCall, completed(
        \\{"type":"function_call","id":"fc_1","name":"rename","arguments":"{}"}
    ));
    try reject(error.InvalidCall, completed(
        \\{"type":"function_call","call_id":"call_1","name":"rename","arguments":"[]"}
    ));
    try reject(error.CallLimit, completed(rename ++ "," ++ rename ++ "," ++ rename ++ "," ++ rename ++ "," ++ rename));
    try reject(error.InvalidReply, comptime partial ++ completed(
        \\{"type":"message","content":[{"type":"output_text","text":"错误"}]}
    ));
    var buffer: [4]u8 = undefined;
    var reply: Response = .{ .allocator = t.allocator, .answer = &buffer, .responses = .{} };
    defer reply.deinit();
    try reply.feed(partial);
    try t.expectError(error.AnswerTooLong, reply.feed(partial));
    try t.expectEqualStrings("你", reply.answer[0..reply.len]);
}
