const std = @import("std");
const A = std.mem.Allocator;
const Text = []const u8;
const Value = std.json.Value;

const Function = struct { name: Text, arguments: Text };
const Invocation = struct { id: Text, type: Text, function: Function };
const Message = struct {
    role: Text,
    content: ?Text = null,
    tool_calls: ?[]const Invocation = null,
    tool_call_id: ?Text = null,
    response_output: ?Text = null,
};
const Tool = struct {
    type: Text,
    function: struct {
        name: Text,
        description: ?Text = null,
        parameters: Value,
        strict: bool = false,
    },
};
const Request = struct {
    model: Text,
    stream: bool,
    messages: []const Message,
    tools: ?[]const Tool = null,
    reasoning_effort: ?Text = null,
};

const Reasoning = struct { effort: Text };

// 只回传本轮所需的推理项、助手消息和调用。工具结果单独按 call_id 配对。
pub const Summary = struct { type: Text = "summary_text", text: Text };
pub const Input = struct {
    type: Text,
    role: ?Text = null,
    content: ?Text = null,
    phase: ?Text = null,
    id: ?Text = null,
    summary: ?[]const Summary = null,
    encrypted_content: ?Text = null,
    call_id: ?Text = null,
    name: ?Text = null,
    arguments: ?Text = null,
    output: ?Text = null,
};

const Tools = struct {
    list: []const Tool,

    pub fn jsonStringify(tools: Tools, writer: *std.json.Stringify) !void {
        try writer.beginArray();
        for (tools.list) |tool| {
            const f = tool.function;
            // 保留可选参数，避免 Responses 默认的严格模式把它们改成必填项。
            try writer.write(.{ .type = tool.type, .name = f.name, .description = f.description, .parameters = f.parameters, .strict = f.strict });
        }
        try writer.endArray();
    }
};

pub fn request(a: A, body: Text) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();
    const source = try std.json.parseFromSliceLeaky(Request, tmp, body, .{});
    var input = try std.ArrayList(Input).initCapacity(tmp, source.messages.len);
    for (source.messages) |message| {
        if (message.response_output) |items| {
            const output = try std.json.parseFromSliceLeaky([]const Input, tmp, items, .{});
            try input.appendSlice(tmp, output);
            continue;
        }
        if (std.mem.eql(u8, message.role, "tool")) {
            try input.append(tmp, .{
                .type = "function_call_output",
                .call_id = message.tool_call_id orelse return error.InvalidCall,
                .output = message.content orelse return error.InvalidCall,
            });
            continue;
        }
        const text = message.content orelse "";
        if (text.len != 0 or message.tool_calls == null) {
            try input.append(tmp, .{ .type = "message", .role = message.role, .content = text });
        }
        for (message.tool_calls orelse &.{}) |call| {
            try input.append(tmp, .{ .type = "function_call", .call_id = call.id, .name = call.function.name, .arguments = call.function.arguments });
        }
    }
    const tools: ?Tools = if (source.tools) |list| .{ .list = list } else null;
    const include: ?[]const Text = if (tools != null) &.{"reasoning.encrypted_content"} else null;
    const reasoning: ?Reasoning = if (source.reasoning_effort) |effort| .{ .effort = effort } else null;
    return std.json.Stringify.valueAlloc(a, .{
        .model = source.model,
        .stream = source.stream,
        .store = false,
        .input = input.items,
        .tools = tools,
        .include = include,
        .reasoning = reasoning,
    }, .{ .emit_null_optional_fields = false });
}
