const std = @import("std");
const Allocator = std.mem.Allocator;

pub const max_breakpoints = 128;
pub const max_watch_rows = 16;
pub const max_watch_expression = 256;
pub const max_watch_value = 256;
pub const max_error_message = 256;
const max_expression = max_watch_expression;
const invalid = error.InvalidWatchExpression;

// 只把寄存器名和数值传给 LLDB。
const Address = struct {
    reg: []const u8 = "",
    offset: i128 = 0,
};

fn number(text: []const u8) !u64 {
    const hex = std.ascii.startsWithIgnoreCase(text, "0x");
    const digits = if (hex) text[2..] else text;
    if (digits.len == 0) return invalid;
    for (digits) |ch| if (!std.ascii.isHex(ch)) return invalid;
    return std.fmt.parseInt(u64, digits, if (hex) 16 else 10) catch return invalid;
}

fn register(name: []const u8) bool {
    for ([_][]const u8{ "sp", "pc", "fp", "lr", "ip", "rip", "eip", "rsp", "esp", "rbp", "ebp", "rax", "rbx", "rcx", "rdx", "rdi", "rsi", "eax", "ebx", "ecx", "edx", "edi", "esi" }) |reg| {
        if (std.ascii.eqlIgnoreCase(name, reg)) return true;
    }
    if (name.len < 2 or name.len > 3 or (name.len == 3 and name[1] == '0')) return false;
    const n = number(name[1..]) catch return false;
    return switch (std.ascii.toLower(name[0])) {
        'r' => n <= 15,
        'x', 'w' => n <= 30,
        else => false,
    };
}

fn parse(text: []const u8) !Address {
    if (text.len == 0) return invalid;
    if (text.len > max_expression) return error.WatchExpressionTooLong;
    if (std.ascii.isDigit(text[0])) return .{ .offset = try number(text) };
    const start: usize = @intFromBool(text[0] == '$');
    var end = start;
    while (end < text.len and std.ascii.isAlphanumeric(text[end])) end += 1;
    const reg = text[start..end];
    if (!register(reg)) return invalid;
    const tail = std.mem.trimStart(u8, text[end..], " \t");
    if (tail.len == 0) return invalid;
    if (tail[0] != '+' and tail[0] != '-') return invalid;
    const delta: i128 = try number(std.mem.trimStart(u8, tail[1..], " \t"));
    return .{ .reg = reg, .offset = if (tail[0] == '-') -delta else delta };
}

const Expression = struct {
    bytes: [max_expression]u8,
    len: u16,

    fn text(self: *const Expression) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const Watches = struct {
    rows: [max_watch_rows]Expression = undefined,
    len: usize = 0,
    revision: u64 = 0,

    pub fn expression(s: *const Watches, index: usize) []const u8 {
        return s.rows[0..s.len][index].text();
    }

    pub fn add(s: *Watches, input: []const u8) !void {
        if (s.len == max_watch_rows) return error.TooManyWatches;
        const text = std.mem.trim(u8, input, " \t");
        const addr = try parse(text);
        for (s.rows[0..s.len]) |*row| {
            const other = parse(row.text()) catch unreachable;
            if (other.offset == addr.offset and std.ascii.eqlIgnoreCase(other.reg, addr.reg)) return error.DuplicateWatch;
        }
        const row = &s.rows[s.len];
        @memcpy(row.bytes[0..text.len], text);
        row.len = @intCast(text.len);
        s.len += 1;
        s.revision +%= 1;
    }

    pub fn remove(s: *Watches, index: usize) void {
        std.debug.assert(index < s.len);
        s.len -= 1;
        std.mem.copyForwards(Expression, s.rows[index..s.len], s.rows[index + 1 ..][0 .. s.len - index]);
        s.revision +%= 1;
    }

    pub fn snapshot(s: *const Watches, a: Allocator) ![]const []const u8 {
        const result = try a.alloc([]const u8, s.len);
        errdefer a.free(result);
        for (result, 0..) |*item, i| {
            errdefer for (result[0..i]) |prev| a.free(prev);
            item.* = try a.dupe(u8, s.expression(i));
        }
        return result;
    }

    pub fn restore(s: *Watches, items: []const []const u8) !void {
        var next: Watches = .{};
        for (items) |item| try next.add(item);
        next.revision = s.revision +% 1;
        s.* = next;
    }

    pub fn request(s: *const Watches, a: Allocator) ![]const u8 {
        var addresses: [max_watch_rows]Address = undefined;
        for (addresses[0..s.len], 0..) |*addr, i| addr.* = parse(s.expression(i)) catch unreachable;
        return std.json.Stringify.valueAlloc(a, addresses[0..s.len], .{});
    }
};

pub fn validate(items: []const []const u8) !void {
    var watches: Watches = .{};
    for (items) |item| try watches.add(item);
}
