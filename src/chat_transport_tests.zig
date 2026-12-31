const std = @import("std");
const transport = @import("chat_transport.zig");
const Response = @import("chat_response.zig").Response;
const t = std.testing;

test "聊天接口只接受 HTTPS 或本机 HTTP" {
    for ([_][]const u8{
        "https://chat.example/v1/chat/completions",
        "https://[2001:db8::a]:443/v1",
        "http://LOCALHOST:11434/v1/chat/completions",
        "http://127.0.0.1",
        "http://127.1.2.3:8080/v1",
        "http://[::1]:8000/v1",
    }) |url| try t.expect(transport.validEndpoint(url));
    for ([_][]const u8{
        "",
        "https:///v1",
        "file:///tmp/chat",
        "https://@host/v1",
        "https://user:pass@host/v1",
        "https://host/v1?key=ignored",
        "https://host/#fragment",
        "https://host:0",
        "https://host:65536",
        "https://host:4_43",
        "https://host:443:443",
        "https://host\r\nX:ignored",
        "https://host\x00.example",
        "https://host\\@other",
        "http://chat.example/v1",
        "http://localhost.example",
        "http://localhost@host",
        "http://localhost%2eexample",
        "http://127.0.0.1.example",
        "http://127.0.0.999",
        "http://127.1",
        "http://[::1].example:80",
        "http://[::2]",
        "http://[::1%25lo]",
    }) |url| try t.expect(!transport.validEndpoint(url));
}

const first = "data: {\"choices\":[{\"delta\":{\"content\":\"你好\"}}]}\r\n\r\n";
const done = "data: [DONE]\n\n";

test "SSE 按字节分片，支持跨行数据、心跳和空增量" {
    var out: [64]u8 = undefined;
    var reply: Response = .{ .allocator = t.allocator, .answer = &out };
    defer reply.deinit();
    const stream = ": ping\r\n\r\nevent: message\n" ++
        "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\",\"content\":null}}]}\n\n" ++
        first ++ "id: 2\rdata:{\"choices\":[\rdata: {\"delta\":{\"content\":\"\\n世界\"}}]}\r\r" ++
        "data: {\"choices\":[],\"usage\":{\"total_tokens\":42}}\n\n" ++ done ++ first;
    for (0..stream.len) |i| try reply.feed(stream[i..][0..1]);
    try reply.finish();
    try t.expectEqualStrings("你好\n世界", out[0..reply.len]);
}

test "SSE 逐事件显示，兼容以 finish_reason 结束的流" {
    var out: [64]u8 = undefined;
    var reply: Response = .{ .allocator = t.allocator, .answer = &out };
    defer reply.deinit();
    try reply.feed(first);
    try t.expectEqualStrings("你好", out[0..reply.len]);
    try reply.feed("data: {\"choices\":[{\"index\":1,\"delta\":{\"content\":\"忽略\"}},{\"index\":0,\"delta\":{\"content\":\"！\"},\"finish_reason\":\"stop\"}]}");
    try reply.finish();
    try t.expectEqualStrings("你好！", out[0..reply.len]);
}

test "非流式 JSON 支持分块、缩进和转义" {
    var out: [64]u8 = undefined;
    var reply: Response = .{ .allocator = t.allocator, .answer = &out };
    defer reply.deinit();
    try reply.feed("  \r\n");
    try reply.feed("{\n  \"choices\": [{\"message\": {\"content\": \"\\u4");
    try reply.feed("f60\\u597d\\nOK\"}}],\n  \"model\": \"chat\"\n}");
    try reply.finish();
    try t.expectEqualStrings("你好\nOK", out[0..reply.len]);
}

fn decode(input: []const u8) !void {
    var out: [64]u8 = undefined;
    var reply: Response = .{ .allocator = t.allocator, .answer = &out };
    defer reply.deinit();
    try reply.feed(input);
    try reply.finish();
}

test "区分空回复、服务错误、无效 JSON 和中断的流" {
    try t.expectError(error.EmptyReply, decode(" \n"));
    try t.expectError(error.EmptyReply, decode(done));
    try t.expectError(error.ServerError, decode("{\"error\":{\"message\":\"sensitive\"}}"));
    try t.expectError(error.ServerError, decode(first ++ "data: {\"error\":\"failed\"}\n\n"));
    try t.expectError(error.InvalidReply, decode("{\"choices\":"));
    try t.expectError(error.InvalidReply, decode("{\"choices\":[{\"message\":{\"content\":[65]}}]}"));
    try t.expectError(error.InvalidReply, decode("data: broken\n\n" ++ done));
    try t.expectError(error.Interrupted, decode(first));
}

test "答案容量按字节限制，超长增量不破坏已有 UTF-8 文本" {
    var out: [7]u8 = undefined;
    var reply: Response = .{ .allocator = t.allocator, .answer = &out };
    defer reply.deinit();
    try reply.feed(first);
    try t.expectError(error.AnswerTooLong, reply.feed(first));
    try t.expectEqualStrings("你好", out[0..reply.len]);
}

test "未换行的事件也有大小上限" {
    var out: [64]u8 = undefined;
    var reply: Response = .{ .allocator = t.allocator, .answer = &out };
    defer reply.deinit();
    try reply.feed("data: ");
    const chunk: [4096]u8 = @splat('x');
    for (0..127) |_| try reply.feed(&chunk);
    try t.expectError(error.PacketTooLarge, reply.feed(&chunk));
}
