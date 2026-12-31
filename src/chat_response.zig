const std = @import("std");
const mem = std.mem;
const Stream = @import("responses_stream.zig").Stream;

pub const limit = 64 * 1024;
// 允许完整的 JSON 转义和附带的用量统计，同时限制未换行的事件。
const packet_limit = 8 * limit;

pub const Call = struct {
    id: []const u8,
    name: []const u8,
    arguments: []const u8,
    // 首个调用携带本轮 Responses 的无状态续传数据。
    response_output: ?[]const u8 = null,
};
pub const max_calls = 4;
pub const max_arguments = 4096;
const Value = std.json.Value;
const Fragment = struct {
    index: ?Value = null,
    id: ?Value = null,
    type: ?Value = null,
    function: ?struct { name: ?Value = null, arguments: ?Value = null } = null,
};
const Message = struct {
    content: ?Value = null,
    tool_calls: ?[]const Fragment = null,
};
const Choice = struct {
    index: Value = .{ .integer = 0 },
    delta: ?Message = null,
    message: ?Message = null,
    finish_reason: ?Value = null,
};
const Packet = struct {
    choices: ?[]const Choice = null,
    @"error": ?std.json.Value = null,
};

// 仅收到工具调用时分配。每个索引独立累积，事件解析后不再借用其字符串。
const CallStorage = struct {
    buffers: [max_calls]struct { id: [128]u8, name: [64]u8, arguments: [max_arguments]u8 } = undefined,
    items: [max_calls]Call = @splat(.{ .id = "", .name = "", .arguments = "" }),
    len: usize = 0,

    fn identifier(dest: *[]const u8, buffer: []u8, value: Value) !void {
        if (value != .string or value.string.len == 0) return error.InvalidCall;
        const text = value.string;
        if (text.len > buffer.len) return error.CallLimit;
        for (text) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return error.InvalidCall;
        if (dest.*.len != 0) {
            if (!mem.eql(u8, dest.*, text)) return error.InvalidCall;
            return;
        }
        @memcpy(buffer[0..text.len], text);
        dest.* = buffer[0..text.len];
    }

    fn append(self: *CallStorage, fragments: []const Fragment, streaming: bool) !void {
        if (fragments.len > max_calls) return error.CallLimit;
        var seen: [max_calls]bool = @splat(false);
        for (fragments, 0..) |part, position| {
            var i = position;
            if (part.index) |index| {
                if (index != .integer or index.integer < 0) return error.InvalidCall;
                if (index.integer >= max_calls) return error.CallLimit;
                i = @intCast(index.integer);
                if (!streaming and i != position) return error.InvalidCall;
            } else if (streaming) return error.InvalidCall;
            if (seen[i]) return error.InvalidCall;
            seen[i] = true;
            self.len = @max(self.len, i + 1);
            const call = &self.items[i];
            const buf = &self.buffers[i];
            if (part.type) |kind| {
                if (kind != .null and (kind != .string or !mem.eql(u8, kind.string, "function"))) return error.InvalidCall;
            }
            if (part.id) |id| {
                if (id != .null) try identifier(&call.id, &buf.id, id);
            }
            if (part.function) |function| {
                if (function.name) |name| {
                    if (name != .null) try identifier(&call.name, &buf.name, name);
                }
                if (function.arguments) |args| {
                    if (args == .null) continue;
                    if (args != .string) return error.InvalidCall;
                    const start = call.arguments.len;
                    if (args.string.len > buf.arguments.len - start) return error.CallLimit;
                    @memcpy(buf.arguments[start..][0..args.string.len], args.string);
                    call.arguments = buf.arguments[0 .. start + args.string.len];
                }
            } else if (part.id == null or part.id.? == .null) return error.InvalidCall;
        }
    }

    fn validate(self: *const CallStorage, allocator: mem.Allocator) ![]const Call {
        const calls = self.items[0..self.len];
        for (calls, 0..) |call, i| {
            if (call.id.len == 0 or call.name.len == 0) return error.InvalidCall;
            for (calls[0..i]) |previous| if (mem.eql(u8, previous.id, call.id)) return error.InvalidCall;
            const args = std.json.parseFromSlice(Value, allocator, call.arguments, .{ .parse_numbers = false }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidCall,
            };
            defer args.deinit();
            if (args.value != .object) return error.InvalidCall;
        }
        return calls;
    }
};

/// 由工作线程独占，已写入的答案前缀不再改动。
pub const Response = struct {
    allocator: mem.Allocator,
    answer: []u8,
    len: usize = 0,
    ended: bool = false,
    finished_choice: bool = false,
    responses: ?Stream = null,
    storage: ?*CallStorage = null,
    calls: []const Call = &.{},
    mode: enum { unknown, json, sse } = .unknown,
    pending: std.ArrayList(u8) = .empty,
    data_len: usize = 0,
    skip_lf: bool = false,

    pub fn deinit(self: *Response) void {
        self.pending.deinit(self.allocator);
        if (self.responses) |*stream| stream.deinit(self.allocator);
        if (self.storage) |storage| self.allocator.destroy(storage);
    }

    pub fn feed(self: *Response, bytes: []const u8) !void {
        var rest = bytes;
        if (self.mode == .unknown) {
            rest = mem.trimStart(u8, rest, " \t\r\n");
            if (rest.len == 0) return;
            self.mode = if (rest[0] == '{') .json else .sse;
        }
        if (self.mode == .json) return self.buffer(rest);
        while (!self.ended and rest.len != 0) {
            if (self.skip_lf) {
                self.skip_lf = false;
                if (rest[0] == '\n') rest = rest[1..];
            }
            const end = mem.findAny(u8, rest, "\r\n") orelse return self.buffer(rest);
            try self.buffer(rest[0..end]);
            self.skip_lf = rest[end] == '\r';
            rest = rest[end + 1 ..];
            try self.line();
        }
    }

    pub fn finish(self: *Response) !void {
        switch (self.mode) {
            .unknown => return error.EmptyReply,
            .json => try self.packet(self.pending.items),
            .sse => {
                if (self.pending.items.len > self.data_len) try self.line();
                if (self.data_len != 0) try self.dispatch();
                if (!self.ended and !self.finished_choice) return error.Interrupted;
            },
        }
        if (self.storage) |storage| {
            // [DONE] 不能替代工具调用的完成原因，所有参数通过校验后才一起发布。
            if (self.mode == .sse and !self.finished_choice) return error.Interrupted;
            if (self.responses) |*stream| storage.items[0].response_output = stream.replay;
            self.calls = try storage.validate(self.allocator);
        } else if (self.len == 0) return error.EmptyReply;
    }

    fn buffer(self: *Response, bytes: []const u8) !void {
        if (bytes.len > packet_limit - self.pending.items.len) return error.PacketTooLarge;
        try self.pending.appendSlice(self.allocator, bytes);
    }

    // 缓冲区前段是事件数据，后段是当前行。只保留 data 字段。
    fn line(self: *Response) !void {
        const text = self.pending.items[self.data_len..];
        if (text.len == 0) return self.dispatch();
        if (mem.startsWith(u8, text, "data:")) {
            var data = text[5..];
            if (data.len != 0 and data[0] == ' ') data = data[1..];
            if (self.data_len != 0) {
                self.pending.items[self.data_len] = '\n';
                self.data_len += 1;
            }
            mem.copyForwards(u8, self.pending.items[self.data_len..][0..data.len], data);
            self.data_len += data.len;
        }
        self.pending.items.len = self.data_len;
    }

    fn dispatch(self: *Response) !void {
        const data = mem.trim(u8, self.pending.items, " \t\r\n");
        if (mem.eql(u8, data, "[DONE]")) {
            if (self.responses != null and !self.finished_choice) return error.Interrupted;
            self.ended = true;
        } else if (data.len != 0) {
            try self.packet(data);
        }
        self.pending.clearRetainingCapacity();
        self.data_len = 0;
    }

    pub fn appendText(self: *Response, content: []const u8) !void {
        if (content.len > self.answer.len - self.len) return error.AnswerTooLong;
        @memcpy(self.answer[self.len..][0..content.len], content);
        self.len += content.len;
    }

    fn callStorage(self: *Response) !*CallStorage {
        if (self.storage == null) {
            self.storage = try self.allocator.create(CallStorage);
            self.storage.?.* = .{};
        }
        return self.storage.?;
    }

    pub fn appendCall(self: *Response, id: []const u8, name: []const u8, arguments: []const u8) !void {
        const storage = try self.callStorage();
        try storage.append(&.{.{
            .index = .{ .integer = @intCast(storage.len) },
            .id = .{ .string = id },
            .function = .{ .name = .{ .string = name }, .arguments = .{ .string = arguments } },
        }}, true);
    }

    fn packet(self: *Response, json: []const u8) !void {
        if (self.responses) |*stream| {
            if (try stream.packet(self, json, self.mode == .sse)) {
                self.finished_choice = true;
                self.ended = true;
            }
            return;
        }
        const parsed = std.json.parseFromSlice(Packet, self.allocator, json, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidReply,
        };
        defer parsed.deinit();
        if (parsed.value.@"error" != null) return error.ServerError;
        const choices = parsed.value.choices orelse return error.InvalidReply;
        // 流末的用量统计可以带空 choices。只展示首个候选项。
        var seen = false;
        for (choices) |choice| {
            if (choice.index != .integer or choice.index.integer < 0) return error.InvalidReply;
            if (choice.index.integer != 0) continue;
            if (seen or self.finished_choice or (choice.delta != null and choice.message != null)) return error.InvalidReply;
            seen = true;
            if (choice.delta orelse choice.message) |message| {
                if (message.tool_calls) |fragments| {
                    if (fragments.len != 0) {
                        const streaming = self.mode == .sse;
                        if (streaming != (choice.delta != null)) return error.InvalidCall;
                        const storage = try self.callStorage();
                        try storage.append(fragments, streaming);
                    }
                }
                if (message.content) |value| {
                    if (value != .string) return error.InvalidReply;
                    try self.appendText(value.string);
                }
            } else if (choice.finish_reason == null) return error.InvalidReply;
            if (choice.finish_reason) |reason| {
                if (reason != .string) return error.InvalidReply;
                if (mem.eql(u8, reason.string, "error")) return error.ServerError;
                if (mem.eql(u8, reason.string, "tool_calls") != (self.storage != null)) return error.InvalidCall;
                self.finished_choice = true;
            }
        }
    }
};

test {
    _ = @import("responses_tests.zig");
}
