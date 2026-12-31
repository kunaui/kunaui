const std = @import("std");
const Response = @import("chat_response.zig").Response;
const t = std.testing;

const done = "data: [DONE]\n\n";
const finish = "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n";
const first = delta(
    \\{"index":0,"id":"call_0","type":"function","function":{"name":"find_functions","arguments":"{}"}}
);

fn delta(comptime fragments: []const u8) []const u8 {
    return "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" ++ fragments ++ "]}}]}\n\n";
}

fn pair(comptime first_fragment: []const u8, second_fragment: []const u8) []const u8 {
    return delta(first_fragment ++ "," ++ second_fragment);
}

const call_b_fragment =
    \\{"index":1,"id":"call-B","type":"function","function":{"name":"search_strings","arguments":"{\"query\":\""}}
;
const call_a_fragment =
    \\{"index":0,"id":"call_A","type":"function","function":{"name":"find_functions","arguments":""}}
;
const limit_fragment =
    \\{"index":0,"function":{"arguments":"{\"limit\":"}}
;
const tail_fragment =
    \\{"index":1,"id":null,"type":null,"function":{"name":null,"arguments":"你好\"}"}}
;

fn message(comptime calls: []const u8) []const u8 {
    return "{\"choices\":[{\"message\":{\"content\":null,\"tool_calls\":[" ++ calls ++ "]},\"finish_reason\":\"tool_calls\"}]}";
}

fn decode(reply: *Response, input: []const u8) !void {
    try reply.feed(input);
    try reply.finish();
}

fn reject(expected: anyerror, input: []const u8) !void {
    var out: [32]u8 = undefined;
    var reply: Response = .{ .allocator = t.allocator, .answer = &out };
    defer reply.deinit();
    try t.expectError(expected, decode(&reply, input));
    try t.expectEqual(0, reply.calls.len);
}

test "逐字节接收交错调用，按索引发布完整参数" {
    var out: [32]u8 = undefined;
    var reply: Response = .{ .allocator = t.allocator, .answer = &out };
    defer reply.deinit();
    const stream = comptime "data: {\"choices\":[{\"delta\":{\"content\":\"正在查询\"}}]}\n\n" ++ pair(call_b_fragment, call_a_fragment) ++ pair(limit_fragment, tail_fragment) ++ delta(
        \\{"index":0,"function":{"arguments":"2}"}}
    ) ++ finish ++ "data: {\"choices\":[],\"usage\":{}}\n\n" ++ done;
    for (0..stream.len) |i| try reply.feed(stream[i..][0..1]);
    try t.expectEqualStrings("正在查询", out[0..reply.len]);
    try t.expectEqual(0, reply.calls.len);
    try reply.finish();
    try t.expectEqual(2, reply.calls.len);
    try t.expectEqualStrings("call_A", reply.calls[0].id);
    try t.expectEqualStrings("find_functions", reply.calls[0].name);
    try t.expectEqualStrings("{\"limit\":2}", reply.calls[0].arguments);
    try t.expectEqualStrings("call-B", reply.calls[1].id);
    try t.expectEqualStrings("search_strings", reply.calls[1].name);
    try t.expectEqualStrings("{\"query\":\"你好\"}", reply.calls[1].arguments);
}

test "没有正文的流以工具调用原因结束" {
    var reply: Response = .{ .allocator = t.allocator, .answer = &.{} };
    defer reply.deinit();
    try decode(&reply, first ++ finish);
    try t.expectEqual(1, reply.calls.len);
    try t.expectEqualStrings("{}", reply.calls[0].arguments);
}

const a = "{\"id\":\"a\",\"type\":\"function\",\"function\":{\"name\":\"find_functions\",\"arguments\":\"{}\"}}";
const b = "{\"id\":\"b\",\"type\":\"function\",\"function\":{\"name\":\"read_pseudocode\",\"arguments\":\"{}\"}}";
const c = "{\"id\":\"c\",\"type\":\"function\",\"function\":{\"name\":\"search_strings\",\"arguments\":\"{}\"}}";

fn sized(comptime id: []const u8, comptime name: []const u8, comptime arguments: []const u8) []const u8 {
    return "{\"id\":\"" ++ id ++ "\",\"type\":\"function\",\"function\":{\"name\":\"" ++ name ++ "\",\"arguments\":\"" ++ arguments ++ "\"}}";
}

test "非流式调用允许空正文和四个达到字段上限的调用" {
    const id = comptime &@as([128]u8, @splat('x'));
    const name = comptime &@as([64]u8, @splat('y'));
    const spaces = comptime &@as([4095]u8, @splat(' '));
    const args = "{" ++ spaces[0..4094] ++ "}";
    const four = comptime a ++ "," ++ b ++ "," ++ c ++ "," ++ sized(id, name, args);
    var reply: Response = .{ .allocator = t.allocator, .answer = &.{} };
    defer reply.deinit();
    try decode(&reply, message(four));
    try t.expectEqual(4, reply.calls.len);
    try t.expectEqualStrings("read_pseudocode", reply.calls[1].name);
    try t.expectEqualStrings(id, reply.calls[3].id);
    try t.expectEqualStrings(name, reply.calls[3].name);
    try t.expectEqualStrings(args, reply.calls[3].arguments);
    try reject(error.CallLimit, message(four ++ "," ++ sized("e", "x", "{}")));
    try reject(error.CallLimit, message(sized(id ++ "x", name, args)));
    try reject(error.CallLimit, message(sized(id, name ++ "x", args)));
    try reject(error.CallLimit, message(sized(id, name, args ++ " ")));
    try reject(error.CallLimit, comptime first ++ delta("{\"index\":0,\"function\":{\"arguments\":\"" ++ spaces ++ "\"}}") ++ finish);
}

test "不完整或中断的流不发布调用" {
    try reject(error.Interrupted, first);
    try reject(error.Interrupted, first ++ done);
    try reject(error.InvalidCall, first ++ "data: {\"choices\":[{\"finish_reason\":\"length\"}]}\n\n" ++ done);
    try reject(error.InvalidCall, finish ++ done);
    try reject(error.InvalidReply, first ++ finish ++ first ++ done);
    try reject(error.ServerError, first ++ finish ++ "data: {\"error\":\"failed\"}\n\n");
    try reject(error.InvalidCall, comptime first ++ delta(
        \\{"index":1,"id":"call_1","type":"function","function":{"name":"read_pseudocode","arguments":"{"}}
    ) ++ finish ++ done);
}

test "拒绝非法索引、冲突的身份和重复编号" {
    try reject(error.CallLimit, comptime delta("{\"index\":4}") ++ finish);
    for (comptime [_][]const u8{
        delta(a) ++ finish,
        delta("{\"index\":-1}") ++ finish,
        delta("{\"index\":\"0\"}") ++ finish,
        delta("{\"index\":1,\"id\":\"b\",\"function\":{\"name\":\"f\",\"arguments\":\"{}\"}}") ++ finish,
        first ++ delta("{\"index\":0,\"id\":\"other\"}") ++ finish,
        first ++ delta("{\"index\":0,\"function\":{\"name\":\"other\"}}") ++ finish,
        first ++ delta("{\"index\":0,\"function\":{\"arguments\":\" \"}},{\"index\":0,\"function\":{\"arguments\":\" \"}}") ++ finish,
    }) |stream| try reject(error.InvalidCall, stream);
    try reject(error.InvalidCall, message(a ++ "," ++ a));
}

test "拒绝无效编号、名称、类型和非对象参数" {
    for ([_][]const u8{
        message(sized("", "f", "{}")),
        message(sized("bad id", "f", "{}")),
        message(sized("a\\n", "f", "{}")),
        message(sized("a", "", "{}")),
        message(sized("a", "bad.name", "{}")),
        message(sized("a", "f", "[]")),
        message(sized("a", "f", "{}{}")),
        message(sized("a", "f", "{\\\"k\\\":1,\\\"k\\\":2}")),
        message("{\"function\":{\"name\":\"f\",\"arguments\":\"{}\"}}"),
        message("{\"id\":[65],\"function\":{\"name\":\"f\",\"arguments\":\"{}\"}}"),
        message("{\"id\":\"a\",\"type\":\"custom\",\"function\":{\"name\":\"f\",\"arguments\":\"{}\"}}"),
        message("{\"id\":\"a\",\"function\":{\"name\":\"f\",\"arguments\":{}}}"),
    }) |packet| try reject(error.InvalidCall, packet);
}
