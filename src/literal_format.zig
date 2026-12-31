const std = @import("std");
const Allocator = std.mem.Allocator;
const Page = @import("kuna.zig").Snapshot;
const Token = @import("source.zig").Token;
const enums = @import("enum_display.zig");

pub const Format = enum { hex, decimal, binary, character, original, enum_display };
// 符号、前缀、64 位二进制和 ULL 后缀。
pub const Buffer = [1 + 2 + 64 + 3]u8;

pub const Number = struct {
    original: []const u8,
    sign: []const u8,
    suffix: []const u8,
    value: u64,

    pub fn parse(t: Token) ?Number {
        if (t.function != null or !(t.is("constant") or t.is("number") or t.is("integer") or t.is("numeric") or t.is("literal"))) return null;
        const text = t.text;
        if (text.len == 0) return null;
        const sign = text[0..@intFromBool(text[0] == '-' or text[0] == '+')];
        const body = text[sign.len..];
        if (body.len == 0 or !std.ascii.isDigit(body[0])) return null;
        const digits = std.mem.trimEnd(u8, body, "uUlL");
        const suffix = body[digits.len..];
        if (suffix.len != 0) {
            const valid = for ([_][]const u8{ "u", "l", "ll", "ul", "lu", "ull", "llu" }) |s| {
                if (std.ascii.eqlIgnoreCase(suffix, s)) break true;
            } else false;
            if (!valid or std.mem.find(u8, suffix, "lL") != null or std.mem.find(u8, suffix, "Ll") != null) return null;
        }
        const base: u8 = if (std.ascii.startsWithIgnoreCase(digits, "0x")) 16 else if (std.ascii.startsWithIgnoreCase(digits, "0b")) 2 else if (digits[0] == '0') 8 else 10;
        const magnitude = if (base == 16 or base == 2) digits[2..] else digits;
        if (std.mem.findAny(u8, magnitude, "+-_") != null) return null;
        const value = std.fmt.parseInt(u64, magnitude, base) catch return null;
        return .{ .original = text, .sign = sign, .suffix = suffix, .value = value };
    }

    pub fn render(n: Number, format: Format, buf: *Buffer) ?[]const u8 {
        return switch (format) {
            .original => n.original,
            .enum_display => null,
            .hex => std.fmt.bufPrint(buf, "{s}0x{x}{s}", .{ n.sign, n.value, n.suffix }) catch unreachable,
            .decimal => std.fmt.bufPrint(buf, "{s}{d}{s}", .{ n.sign, n.value, n.suffix }) catch unreachable,
            .binary => std.fmt.bufPrint(buf, "{s}0b{b}{s}", .{ n.sign, n.value, n.suffix }) catch unreachable,
            .character => blk: {
                if (n.value < 32 or n.value > 126 or std.mem.eql(u8, n.sign, "-")) return null;
                const ch: u8 = @intCast(n.value);
                const escape = if (ch == '\'' or ch == '\\') "\\" else "";
                break :blk std.fmt.bufPrint(buf, "'{s}{c}'", .{ escape, ch }) catch unreachable;
            },
        };
    }
};

const Position = struct {
    function: u64,
    line: usize = 0,
    token: usize = 0,

    fn order(pos: Position, entry: Entry) std.math.Order {
        const other = entry.target.pos;
        if (pos.function != other.function) return std.math.order(pos.function, other.function);
        if (pos.line != other.line) return std.math.order(pos.line, other.line);
        return std.math.order(pos.token, other.token);
    }
};

// 不持有快照中的切片。重新反编译后，同一位置也要核对原行、标记和来源地址。
pub const Target = struct {
    pos: Position,
    address: ?u64,
    fingerprint: u64,

    fn identify(page: *const Page, line: usize, token: usize, t: Token) Target {
        const hash = std.hash.Wyhash.hash;
        return .{
            .pos = .{ .function = page.request.address, .line = line, .token = token },
            .address = t.address,
            .fingerprint = hash(hash(hash(0, page.lines[line]), t.kind), t.text),
        };
    }

    pub fn at(page: *const Page, line: usize, token: usize) ?Target {
        const row = page.index.row(line);
        const t = row[token];
        _ = Number.parse(t) orelse return null;
        // 拒绝被拆开的浮点数、标识符和字面量后缀。
        if (token > 0) {
            const prev = row[token - 1].text;
            if (prev.len > 0 and joined(prev[prev.len - 1])) return null;
        }
        if (token + 1 < row.len) {
            const next = row[token + 1].text;
            if (next.len > 0 and joined(next[0])) return null;
        }
        return identify(page, line, token, t);
    }

    fn joined(ch: u8) bool {
        return std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '.';
    }

    pub fn resolve(self: Target, page: *const Page) ?Number {
        const pos = self.pos;
        if (page.request.address != pos.function or pos.line >= page.lines.len) return null;
        const row = page.index.row(pos.line);
        if (pos.token >= row.len) return null;
        const t = row[pos.token];
        if (!std.meta.eql(self, identify(page, pos.line, pos.token, t))) return null;
        return Number.parse(t);
    }
};

pub const Entry = struct {
    target: Target,
    format: Format,

    // 按枚举名和成员名保存，不依赖声明顺序或类型库的生命周期。
    enum_key: ?[]const u8 = null,

    pub fn text(entry: Entry, page: *const Page, buf: *Buffer, index: *const enums.State) ?[]const u8 {
        const n = entry.target.resolve(page) orelse return null;
        if (entry.enum_key) |key| return index.name(key, n);
        return n.render(entry.format, buf);
    }

    fn copy(entry: Entry, a: Allocator) !Entry {
        var result = entry;
        if (entry.enum_key) |key| result.enum_key = try a.dupe(u8, key);
        return result;
    }

    fn free(entry: Entry, a: Allocator) void {
        if (entry.enum_key) |key| a.free(key);
    }
};

pub const Saved = struct { entries: []const Entry = &.{} };

pub const State = struct {
    entries: std.ArrayList(Entry) = .empty,

    pub fn deinit(self: *State, a: Allocator) void {
        for (self.entries.items) |entry| entry.free(a);
        self.entries.deinit(a);
        self.* = .{};
    }

    fn clone(a: Allocator, entries: []const Entry) ![]Entry {
        const result = try a.alloc(Entry, entries.len);
        var copied: usize = 0;
        errdefer {
            for (result[0..copied]) |entry| entry.free(a);
            a.free(result);
        }
        for (entries, result) |entry, *dest| {
            dest.* = try entry.copy(a);
            copied += 1;
        }
        return result;
    }

    pub fn save(self: *const State, a: Allocator) !Saved {
        return .{ .entries = try clone(a, self.entries.items) };
    }

    pub fn restore(self: *State, a: Allocator, data: Saved) !void {
        for (data.entries, 0..) |entry, i| {
            if (entry.format == .original) return error.InvalidDatabase;
            if ((entry.format == .enum_display) != (entry.enum_key != null)) return error.InvalidDatabase;
            if (entry.enum_key) |key| if (!enums.validKey(key)) return error.InvalidDatabase;
            if (i > 0 and entry.target.pos.order(data.entries[i - 1]) != .gt) return error.InvalidDatabase;
        }
        const entries = try clone(a, data.entries);
        self.deinit(a);
        self.entries = .fromOwnedSlice(entries);
    }

    fn index(self: *const State, pos: Position) usize {
        return std.sort.lowerBound(Entry, self.entries.items, pos, Position.order);
    }

    fn find(self: *const State, target: Target) ?Entry {
        const i = self.index(target.pos);
        if (i == self.entries.items.len or !std.meta.eql(self.entries.items[i].target, target)) return null;
        return self.entries.items[i];
    }

    pub fn get(self: *const State, target: Target) Format {
        return (self.find(target) orelse return .original).format;
    }

    pub fn enumName(self: *const State, target: Target, n: Number, library: *const enums.State) ?[]const u8 {
        const entry = self.find(target) orelse return null;
        return library.name(entry.enum_key orelse return null, n);
    }

    pub fn set(self: *State, a: Allocator, target: Target, format: Format) bool {
        if (format == .enum_display) return false;
        return self.put(a, .{ .target = target, .format = format });
    }

    pub fn setEnum(self: *State, a: Allocator, target: Target, key: []const u8) bool {
        if (!enums.validKey(key)) return false;
        return self.put(a, .{ .target = target, .format = .enum_display, .enum_key = key });
    }

    fn put(self: *State, a: Allocator, entry: Entry) bool {
        const pos = entry.target.pos;
        const i = self.index(pos);
        if (i < self.entries.items.len and pos.order(self.entries.items[i]) == .eq) {
            const old = self.entries.items[i];
            if (old.format == entry.format and std.meta.eql(old.target, entry.target) and
                std.mem.eql(u8, old.enum_key orelse "", entry.enum_key orelse "")) return false;
            if (entry.format == .original) {
                _ = self.entries.orderedRemove(i);
            } else self.entries.items[i] = entry.copy(a) catch @panic("OOM");
            old.free(a);
        } else {
            if (entry.format == .original) return false;
            self.entries.insert(a, i, entry.copy(a) catch @panic("OOM")) catch @panic("OOM");
        }
        return true;
    }

    pub fn has(self: *const State, function: u64) bool {
        const i = self.index(.{ .function = function });
        return i < self.entries.items.len and self.entries.items[i].target.pos.function == function;
    }

    pub fn row(self: *const State, function: u64, line: usize) []const Entry {
        const start = self.index(.{ .function = function, .line = line });
        const remaining = self.entries.items[start..];
        for (remaining, 0..) |entry, i| {
            if (entry.target.pos.function != function or entry.target.pos.line != line) return remaining[0..i];
        }
        return remaining;
    }

    // 只计算有格式记录的行，避免长二进制数被水平滚动范围截断。
    pub fn columns(self: *const State, page: *const Page, library: *const enums.State) usize {
        var max = page.columns;
        if (page.request.kind != .pseudocode or self.entries.items.len == 0) return max;
        const start = self.index(.{ .function = page.request.address });
        var previous: ?usize = null;
        var width: usize = 0;
        for (self.entries.items[start..]) |entry| {
            const pos = entry.target.pos;
            if (pos.function != page.request.address) break;
            var buf: Buffer = undefined;
            const text = entry.text(page, &buf, library) orelse continue;
            if (previous != pos.line) {
                previous = pos.line;
                width = page.lines[pos.line].len + 2;
            }
            width = width - page.index.row(pos.line)[pos.token].text.len + text.len;
            max = @max(max, width);
        }
        return max;
    }
};
