const std = @import("std");
const chat = @import("chat_response.zig");
const wire = @import("responses.zig");
const A = std.mem.Allocator;
const Value = std.json.Value;
const Text = []const u8;

fn eq(a: Text, b: Text) bool {
    return std.mem.eql(u8, a, b);
}

fn field(obj: Value, key: Text) ?Value {
    if (obj != .object) return null;
    const v = obj.object.get(key) orelse return null;
    return if (v == .null) null else v;
}

fn optional(obj: Value, key: Text) !?Text {
    const v = field(obj, key) orelse return null;
    if (v != .string) return error.InvalidReply;
    return v.string;
}

fn text(obj: Value, key: Text) !Text {
    return try optional(obj, key) orelse error.InvalidReply;
}

fn checkStatus(obj: Value, required: bool) !void {
    if (field(obj, "error") != null) return error.ServerError;
    if (field(obj, "incomplete_details") != null) return error.Interrupted;
    const status = try optional(obj, "status") orelse {
        if (required) return error.InvalidReply;
        return;
    };
    if (eq(status, "failed")) return error.ServerError;
    if (!eq(status, "completed")) return error.Interrupted;
}

// output_index 包含推理项和正文，不能直接当作四个工具槽位的下标。
const Draft = struct {
    index: usize,
    item_id: ?Text = null,
    call_id: ?Text = null,
    name: ?Text = null,
    args: std.ArrayList(u8) = .empty,
    args_done: bool = false,
    item_done: bool = false,

    fn deinit(d: *Draft, a: A) void {
        if (d.item_id) |s| a.free(s);
        if (d.call_id) |s| a.free(s);
        if (d.name) |s| a.free(s);
        d.args.deinit(a);
    }

    fn identity(a: A, saved: *?Text, value: ?Text, max: usize) !void {
        const s = value orelse return;
        if (s.len == 0) return error.InvalidCall;
        if (s.len > max) return error.CallLimit;
        if (saved.*) |old| {
            if (!eq(old, s)) return error.InvalidCall;
        } else saved.* = try a.dupe(u8, s);
    }

    fn arguments(d: *Draft, a: A, bytes: Text, snapshot: bool) !void {
        if (snapshot and (d.args.items.len != 0 or d.args_done)) {
            if (!eq(d.args.items, bytes)) return error.InvalidCall;
        } else {
            if (d.args_done) return error.InvalidCall;
            if (bytes.len > chat.max_arguments - d.args.items.len) return error.CallLimit;
            try d.args.appendSlice(a, bytes);
        }
        d.args_done = snapshot;
    }

    fn check(d: *const Draft, id: ?Text, call_id: Text, name: Text, args: Text) !void {
        if (d.item_id) |old| if (id != null and !eq(old, id.?)) return error.InvalidCall;
        if (d.call_id) |old| if (!eq(old, call_id)) return error.InvalidCall;
        if (d.name) |old| if (!eq(old, name)) return error.InvalidCall;
        if ((d.args.items.len > 0 or d.args_done) and !eq(d.args.items, args)) return error.InvalidCall;
    }
};

pub const Stream = struct {
    drafts: [chat.max_calls]Draft = undefined,
    count: usize = 0,
    part_start: usize = 0,
    replay: ?[]u8 = null,

    pub fn deinit(s: *Stream, a: A) void {
        for (s.drafts[0..s.count]) |*draft| draft.deinit(a);
        if (s.replay) |items| a.free(items);
    }

    fn find(s: *Stream, index: usize) ?*Draft {
        for (s.drafts[0..s.count]) |*draft| if (draft.index == index) return draft;
        return null;
    }

    fn callEvent(s: *Stream, a: A, event: Value, kind: Text) !void {
        const item = field(event, "item");
        if (item) |output| {
            if (eq(kind, "response.output_item.done")) try checkStatus(output, false);
            if (!eq(try text(output, "type"), "function_call")) return;
        }
        const pos = field(event, "output_index") orelse return error.InvalidCall;
        if (pos != .integer or pos.integer < 0) return error.InvalidCall;
        const index = std.math.cast(usize, pos.integer) orelse return error.InvalidCall;
        const draft = s.find(index) orelse blk: {
            if (s.count == chat.max_calls) return error.CallLimit;
            const d = &s.drafts[s.count];
            d.* = .{ .index = index };
            s.count += 1;
            break :blk d;
        };
        if (draft.item_done) return error.InvalidCall;
        try Draft.identity(a, &draft.item_id, try optional(event, "item_id"), 128);
        if (item) |output| {
            const done = eq(kind, "response.output_item.done");
            try Draft.identity(a, &draft.item_id, try optional(output, "id"), 128);
            try Draft.identity(a, &draft.call_id, try optional(output, "call_id"), 128);
            try Draft.identity(a, &draft.name, try optional(output, "name"), 64);
            if (try optional(output, "arguments")) |args| try draft.arguments(a, args, done);
            draft.item_done = done;
        } else if (eq(kind, "response.function_call_arguments.delta")) {
            try draft.arguments(a, try text(event, "delta"), false);
        } else if (eq(kind, "response.function_call_arguments.done")) {
            try Draft.identity(a, &draft.name, try optional(event, "name"), 64);
            try draft.arguments(a, try text(event, "arguments"), true);
        } else return error.InvalidCall;
    }

    pub fn packet(s: *Stream, reply: *chat.Response, json: Text, streaming: bool) !bool {
        var arena = std.heap.ArenaAllocator.init(reply.allocator);
        defer arena.deinit();
        const tmp = arena.allocator();
        const packet_value = std.json.parseFromSliceLeaky(Value, tmp, json, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidReply,
        };
        if (field(packet_value, "error") != null) return error.ServerError;
        if (!streaming) {
            try s.complete(reply, tmp, packet_value, true);
            return true;
        }
        const kind = try text(packet_value, "type");
        if (eq(kind, "error") or eq(kind, "response.failed") or eq(kind, "response.error")) return error.ServerError;
        if (eq(kind, "response.incomplete") or eq(kind, "response.cancelled")) return error.Interrupted;
        if (eq(kind, "response.completed")) {
            const result = field(packet_value, "response") orelse return error.InvalidReply;
            try s.complete(reply, tmp, result, false);
            return true;
        }
        if (eq(kind, "response.output_text.delta") or eq(kind, "response.refusal.delta")) {
            try reply.appendText(try text(packet_value, "delta"));
        } else if (eq(kind, "response.output_text.done") or eq(kind, "response.refusal.done")) {
            const snapshot = try text(packet_value, if (eq(kind, "response.refusal.done")) "refusal" else "text");
            try reconcile(reply, s.part_start, snapshot);
            if (snapshot.len != reply.len - s.part_start) return error.InvalidReply;
            s.part_start = reply.len;
        } else if (eq(kind, "response.output_item.added") or eq(kind, "response.output_item.done") or
            eq(kind, "response.function_call_arguments.delta") or eq(kind, "response.function_call_arguments.done"))
        {
            try s.callEvent(reply.allocator, packet_value, kind);
        }
        return false;
    }

    // 已发布的 UTF-8 前缀不可改写，完成事件只补回尚未收到的后缀。
    fn reconcile(reply: *chat.Response, offset: usize, snapshot: Text) !void {
        const common = @min(reply.len - offset, snapshot.len);
        if (!eq(reply.answer[offset..][0..common], snapshot[0..common])) return error.InvalidReply;
        try reply.appendText(snapshot[common..]);
    }

    fn complete(s: *Stream, reply: *chat.Response, tmp: A, result: Value, require_status: bool) !void {
        if (result != .object) return error.InvalidReply;
        try checkStatus(result, require_status);
        const output = field(result, "output") orelse {
            if (s.count != 0) return error.InvalidCall;
            if (try optional(result, "output_text")) |snapshot| {
                try reconcile(reply, 0, snapshot);
                if (snapshot.len != reply.len) return error.InvalidReply;
            }
            if (reply.len == 0) return error.EmptyReply;
            return;
        };
        if (output != .array) return error.InvalidReply;
        const items = output.array.items;
        var calls: usize = 0;
        var replay_required = false;
        for (items) |item| {
            try checkStatus(item, false);
            const kind = try text(item, "type");
            if (eq(kind, "function_call")) {
                calls += 1;
                if (calls > chat.max_calls) return error.CallLimit;
            } else if (eq(kind, "reasoning") or field(item, "phase") != null or calls > 0) replay_required = true;
        }
        // 常规对话不保留解析树。仅在需要原始顺序或推理项时保存续传内容。
        const replay = if (calls != 0 and replay_required) try tmp.alloc(wire.Input, items.len) else null;
        var call_items: [chat.max_calls]Text = undefined;
        var item_count: usize = 0;
        var matched: usize = 0;
        var offset: usize = 0;
        var message_seen = false;
        for (items, 0..) |item, index| {
            const kind = try text(item, "type");
            const id = try optional(item, "id");
            if (eq(kind, "function_call")) {
                if (id) |item_id| {
                    if (item_id.len == 0) return error.InvalidCall;
                    for (call_items[0..item_count]) |previous| if (eq(item_id, previous)) return error.InvalidCall;
                    call_items[item_count] = item_id;
                    item_count += 1;
                }
                const call_id = try optional(item, "call_id") orelse return error.InvalidCall;
                const name = try optional(item, "name") orelse return error.InvalidCall;
                const args = try optional(item, "arguments") orelse return error.InvalidCall;
                if (s.find(index)) |d| {
                    try d.check(id, call_id, name, args);
                    matched += 1;
                }
                try reply.appendCall(call_id, name, args);
                if (replay) |parts| parts[index] = .{ .type = kind, .id = id, .call_id = call_id, .name = name, .arguments = args };
            } else if (eq(kind, "message")) {
                if (try optional(item, "role")) |role| if (!eq(role, "assistant")) return error.InvalidReply;
                const content = field(item, "content") orelse return error.InvalidReply;
                if (content != .array) return error.InvalidReply;
                message_seen = true;
                const start = offset;
                for (content.array.items) |part| {
                    const typ = try text(part, "type");
                    const value = if (eq(typ, "output_text")) try text(part, "text") else if (eq(typ, "refusal")) try text(part, "refusal") else return error.InvalidReply;
                    try reconcile(reply, offset, value);
                    offset += value.len;
                }
                if (replay) |parts| parts[index] = .{ .type = kind, .role = "assistant", .content = reply.answer[start..offset], .phase = try optional(item, "phase") };
            } else if (eq(kind, "reasoning")) {
                if (replay) |parts| parts[index] = try reasoning(tmp, item, id);
            } else return error.InvalidReply;
        }
        if (matched != s.count) return error.InvalidCall;
        if (message_seen and offset != reply.len) return error.InvalidReply;
        if (replay) |parts| s.replay = try std.json.Stringify.valueAlloc(reply.allocator, parts, .{ .emit_null_optional_fields = false });
    }

    fn reasoning(tmp: A, item: Value, id: ?Text) !wire.Input {
        var out: wire.Input = .{
            .type = "reasoning",
            .id = id,
            .encrypted_content = try optional(item, "encrypted_content"),
            .summary = &.{},
        };
        if (field(item, "summary")) |summary| {
            if (summary != .array) return error.InvalidReply;
            const parts = try tmp.alloc(wire.Summary, summary.array.items.len);
            for (summary.array.items, parts) |entry, *part| {
                if (!eq(try text(entry, "type"), "summary_text")) return error.InvalidReply;
                part.* = .{ .text = try text(entry, "text") };
            }
            out.summary = parts;
        }
        return out;
    }
};
