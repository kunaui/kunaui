const std = @import("std");
const limit = 32;

pub const Program = struct {
    code: [limit]u32 = undefined,
    len: usize = 0,

    pub fn words(p: *const Program) []const u32 {
        return p.code[0..p.len];
    }
};

// 只生成读入一个寄存器、覆盖原目的寄存器的直线代码。保留 NZCV、SP、LR。
const Parser = struct {
    rest: []const u8,
    variable: ?[]const u8,
    src: u5,
    dst: u5,
    wide: bool,
    program: Program = .{},

    fn space(p: *Parser) void {
        p.rest = std.mem.trimStart(u8, p.rest, " \t");
    }

    fn take(p: *Parser, s: []const u8) bool {
        p.space();
        if (!std.mem.startsWith(u8, p.rest, s)) return false;
        p.rest = p.rest[s.len..];
        return true;
    }

    fn number(p: *Parser) !u64 {
        p.space();
        const text = p.rest;
        var n: usize = 0;
        while (n < text.len and std.ascii.isAlphanumeric(text[n])) n += 1;
        if (n == 0 or !std.ascii.isDigit(text[0])) return error.ExpectedInteger;
        const digits = std.mem.trimEnd(u8, text[0..n], "uUlL");
        const suffix = text[digits.len..n];
        for ([_][]const u8{ "", "u", "l", "ll", "ul", "lu", "ull", "llu" }) |ok| {
            if (std.ascii.eqlIgnoreCase(suffix, ok)) break;
        } else return error.ExpectedInteger;
        const base: u8 = if (std.ascii.startsWithIgnoreCase(digits, "0x")) 16 else if (std.ascii.startsWithIgnoreCase(digits, "0b")) 2 else if (digits[0] == '0') 8 else 10;
        const value = std.fmt.parseInt(u64, if (base == 16 or base == 2) digits[2..] else digits, base) catch return error.ExpectedInteger;
        p.rest = text[n..];
        return value;
    }

    fn emit(p: *Parser, word: u32) !void {
        const prog = &p.program;
        if (prog.len == limit) return error.ExpressionTooLong;
        prog.code[prog.len] = word | (@as(u32, @intFromBool(p.wide)) << 31) | p.dst;
        prog.len += 1;
        p.src = p.dst;
    }

    fn literal(p: *Parser, negative: bool) !void {
        const magnitude = try p.number();
        if ((!p.wide and magnitude > std.math.maxInt(u32)) or (negative and magnitude > (if (p.wide) @as(u64, 1) << 63 else @as(u64, 1) << 31))) return error.IntegerOutOfRange;
        const mask: u64 = if (p.wide) std.math.maxInt(u64) else std.math.maxInt(u32);
        const value = (if (negative) 0 -% magnitude else magnitude) & mask;
        const count: usize = if (p.wide) 4 else 2;
        var zeros: usize = 0;
        var ones: usize = 0;
        for (0..count) |i| {
            const part: u16 = @truncate(value >> @intCast(i * 16));
            zeros += @intFromBool(part == 0);
            ones += @intFromBool(part == 0xffff);
        }
        const invert = ones > zeros;
        if (ones == count or zeros == count) return p.emit(if (invert) 0x12800000 else 0x52800000);
        for (0..count) |i| {
            const part: u16 = @truncate(value >> @intCast(i * 16));
            if (part == (if (invert) @as(u16, 0xffff) else 0)) continue;
            const initial = p.program.len == 0;
            const op: u32 = if (!initial) 0x72800000 else if (invert) 0x12800000 else 0x52800000;
            const imm: u32 = if (initial and invert) ~part else part;
            try p.emit(op | (@as(u32, @intCast(i)) << 21) | (imm << 5));
        }
    }

    fn add(p: *Parser, amount: u64, minus: bool) !void {
        if (amount > 0xffffff) return error.IntegerOutOfRange;
        for (0..2) |i| {
            const imm: u32 = @intCast((amount >> @intCast(12 * i)) & 4095);
            if (imm == 0) continue;
            const op: u32 = if (minus) 0x51000000 else 0x11000000;
            try p.emit(op | (@as(u32, @intCast(i)) << 22) | (imm << 10) | (@as(u32, p.src) << 5));
        }
    }

    fn shift(p: *Parser, n: u64, plus: bool) !void {
        const width: u32 = if (p.wide) 64 else 32;
        if (n >= width) return error.IntegerOutOfRange;
        const k: u32 = @intCast(n);
        const src: u32 = p.src;
        if (plus) {
            try p.emit(0x0b000000 | (src << 16) | (k << 10) | (src << 5));
        } else if (k != 0) {
            try p.emit(0x53000000 | (if (p.wide) @as(u32, 1 << 22) else 0) | ((width - k) << 16) | ((width - k - 1) << 10) | (src << 5));
        }
    }

    fn parse(p: *Parser, depth: usize) anyerror!void {
        if (depth > 12) return error.ExpressionTooLong;
        if (p.take("(")) {
            try p.parse(depth + 1);
            if (!p.take(")")) return error.UnsupportedExpression;
        } else if (p.variable != null and p.take(p.variable.?)) {
            if (p.src == 31) return error.UnsupportedExpression;
        } else {
            const negative = p.take("-");
            try p.literal(negative);
        }
        while (p.take("*")) {
            const factor = try p.number();
            if (factor != 0 and std.math.isPowerOfTwo(factor)) {
                try p.shift(@ctz(factor), false);
            } else if (factor > 1 and std.math.isPowerOfTwo(factor - 1)) {
                try p.shift(@ctz(factor - 1), true);
            } else return error.UnsupportedMultiplier;
        }
        while (true) {
            const minus = p.take("-");
            if (!minus and !p.take("+")) break;
            try p.add(try p.number(), minus);
        }
        while (p.take("<<")) try p.shift(try p.number(), false);
    }
};

pub fn compile(input: []const u8, variable: ?[]const u8, src: u5, dst: u5, wide: bool) !Program {
    if (input.len > 256) return error.ExpressionTooLong;
    if (dst == 31 or (variable != null and variable.?.len == 0)) return error.UnsupportedExpression;
    var p: Parser = .{ .rest = input, .variable = variable, .src = src, .dst = dst, .wide = wide };
    try p.parse(0);
    if (p.rest.len != 0) return error.UnsupportedExpression;
    if (p.program.len == 0) try p.emit(0x2a0003e0 | (@as(u32, src) << 16));
    return p.program;
}

pub fn describe(buf: []u8, word: u32) []const u8 {
    if (@import("arm_subscript.zig").describe(buf, word)) |text| return text;
    const reg: u8 = if (word >> 31 == 1) 'x' else 'w';
    const dst = word & 31;
    const src = (word >> 5) & 31;
    const op = word & 0x7f800000;
    const text = switch (op) {
        0x52800000, 0x12800000, 0x72800000 => std.fmt.bufPrint(buf, "{s} {c}{d}, #0x{x}, lsl #{d}", .{ if (op == 0x52800000) "movz" else if (op == 0x12800000) "movn" else "movk", reg, dst, (word >> 5) & 65535, ((word >> 21) & 3) * 16 }),
        0x11000000, 0x51000000 => std.fmt.bufPrint(buf, "{s} {c}{d}, {c}{d}, #{d}", .{ if (op == 0x11000000) "add" else "sub", reg, dst, reg, src, ((word >> 10) & 4095) << (if (word & (1 << 22) != 0) @as(u5, 12) else 0) }),
        0x0b000000 => std.fmt.bufPrint(buf, "add {c}{d}, {c}{d}, {c}{d}, lsl #{d}", .{ reg, dst, reg, src, reg, (word >> 16) & 31, (word >> 10) & 63 }),
        0x53000000 => std.fmt.bufPrint(buf, "lsl {c}{d}, {c}{d}, #{d}", .{ reg, dst, reg, src, (if (reg == 'x') @as(u32, 64) else 32) - ((word >> 16) & 63) }),
        0x2a000000 => std.fmt.bufPrint(buf, "mov {c}{d}, {c}{d}", .{ reg, dst, reg, (word >> 16) & 31 }),
        else => std.fmt.bufPrint(buf, "0x{x}", .{word}),
    };
    return text catch unreachable;
}
