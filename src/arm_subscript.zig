const std = @import("std");
const mem = std.mem;
const kuna = @import("kuna.zig");
const Number = @import("literal_format.zig").Number;
const ws = " \t\r";

pub const Edit = struct { address: u64, before: u32, after: u32 };

// Match only scalar loads without base writeback and single-lane SIMD copies.
const Access = struct {
    kind: enum { scaled, unscaled, lane },
    register: u8,
    width: i32,
    offset: i32,

    fn decode(word: u32) ?Access {
        if (word & 0xffe0fc00 == 0x5e000400) {
            const imm = (word >> 16) & 31;
            const width: u32 = switch (@ctz(imm)) {
                2 => 4,
                3 => 8,
                else => return null,
            };
            return .{ .kind = .lane, .register = if (width == 4) 's' else 'd', .width = @intCast(width), .offset = @intCast(imm / (width * 2)) };
        }
        const scaled = word & 0x3fc00000 == 0x3d400000;
        if (!scaled and word & 0x3fe00c00 != 0x3c400000) return null;
        const width: i32 = switch (word >> 30) {
            2 => 4,
            3 => 8,
            else => return null,
        };
        return .{
            .kind = if (scaled) .scaled else .unscaled,
            .register = if (width == 4) 's' else 'd',
            .width = width,
            .offset = if (scaled) @as(i32, @intCast((word >> 10) & 4095)) * width else @as(i9, @bitCast(@as(u9, @truncate(word >> 12)))),
        };
    }

    fn rewrite(access: Access, word: u32, old: i32, new: i32) !u32 {
        if (access.kind == .lane) {
            if (access.offset != old) return error.UnprovenMapping;
            if (new >= @divExact(16, access.width)) return error.IndexOutOfRange;
            const imm: u32 = @intCast((2 * new + 1) * access.width);
            return (word & ~@as(u32, 0x1f0000)) | (imm << 16);
        }
        // The base may include a frame offset. Preserve it and change only the index delta.
        const offset = access.offset + (new - old) * access.width;
        if (access.kind == .scaled) {
            const imm = @divExact(offset, access.width);
            if (imm < 0 or imm > 4095) return error.IndexOutOfRange;
            return (word & ~@as(u32, 0x3ffc00)) | (@as(u32, @intCast(imm)) << 10);
        }
        if (offset < -256 or offset > 255) return error.IndexOutOfRange;
        return (word & ~@as(u32, 0x1ff000)) | ((@as(u32, @bitCast(offset)) & 511) << 12);
    }
};

pub fn describe(buf: []u8, word: u32) ?[]const u8 {
    const access = Access.decode(word) orelse return null;
    const dst = word & 31;
    const base = (word >> 5) & 31;
    if (access.kind == .lane) return std.fmt.bufPrint(buf, "mov {c}{d}, v{d}.{c}[{d}]", .{ access.register, dst, base, access.register, access.offset }) catch unreachable;
    var base_buf: [4]u8 = undefined;
    const name = if (base == 31) "sp" else std.fmt.bufPrint(&base_buf, "x{d}", .{base}) catch unreachable;
    return std.fmt.bufPrint(buf, "{s} {c}{d}, [{s}, #{d}]", .{ if (access.kind == .scaled) "ldr" else "ldur", access.register, dst, name, access.offset }) catch unreachable;
}

fn widthOf(raw: []const u8) ?i32 {
    const name = mem.trim(u8, raw, ws ++ "*");
    if (mem.eql(u8, name, "float")) return 4;
    if (mem.eql(u8, name, "double")) return 8;
    return null;
}

fn elementWidth(page: *const kuna.Snapshot, line: usize, prefix: []const u8) ?i32 {
    const base = mem.trimEnd(u8, prefix, ws);
    if (mem.endsWith(u8, base, ")")) {
        // ((float *)&v) or ((double *)p). Reject nested expressions and extra indirection.
        const cast = mem.findLast(u8, base, "((") orelse return null;
        const body = base[cast + 2 .. base.len - 1];
        const close = mem.findScalar(u8, body, ')') orelse return null;
        const ty = mem.trimEnd(u8, body[0..close], ws);
        if (!mem.endsWith(u8, ty, "*") or mem.countScalar(u8, ty, '*') != 1) return null;
        const operand = mem.trim(u8, body[close + 1 ..], ws);
        const name = if (mem.startsWith(u8, operand, "&")) mem.trimStart(u8, operand[1..], ws) else operand;
        if (!@import("source.zig").identifier(name)) return null;
        return widthOf(ty);
    }
    var end: usize = 0;
    for (page.index.row(line)) |t| {
        end += t.text.len;
        if (end == base.len and t.local()) return widthOf(page.index.typeOf(t));
    }
    return null;
}

fn indexValue(text: []const u8) !i32 {
    const n = Number.parse(.{ .text = text, .kind = "integer" }) orelse return error.UnsupportedStatement;
    if (n.sign.len != 0 or n.value > 4095) return error.IndexOutOfRange;
    return @intCast(n.value);
}

fn mappedWord(page: *const kuna.Snapshot, graph: *const kuna.Snapshot, line: usize, address: u64) !u32 {
    if (graph.request.address != page.request.address or page.sourceSlot(line, address) == null) return error.UnprovenMapping;
    if (page.sourceLinks(address).len != 1) return error.SharedInstruction;
    var word: ?u32 = null;
    for (graph.blocks) |block| {
        for (block.instructions) |ins| {
            if (ins.address != address) continue;
            if (word != null) return error.SharedInstruction;
            word = try @import("arm_site.zig").instruction(ins);
        }
    }
    return word orelse error.UnprovenMapping;
}

// Require an exact token mapping for the edited subscript. A nearby load on the same line
// can be the other operand of a comparison, even when it is the only mapped load.
pub fn resolve(page: *const kuna.Snapshot, graph: *const kuna.Snapshot, line: usize, text: []const u8) !?Edit {
    const raw = page.lines[line];
    const original = mem.trim(u8, raw, ws);
    const diff = mem.findDiff(u8, original, text) orelse return null;
    const open = mem.findScalarLast(u8, original[0..diff], '[') orelse return null;
    const close = mem.findScalarPos(u8, original, open, ']') orelse return null;
    if (diff > close or text.len < open + 1 + original.len - close or !mem.endsWith(u8, text, original[close..])) return null;
    const old = try indexValue(mem.trim(u8, original[open + 1 .. close], ws));
    const new = try indexValue(mem.trim(u8, text[open + 1 .. text.len - (original.len - close)], ws));
    if (new == old) return error.NoChange;
    const start = raw.len - mem.trimStart(u8, raw, ws).len;
    const width = elementWidth(page, line, raw[0 .. start + open]) orelse return error.UnprovenMapping;
    const tokens = page.index.row(line);
    var pos: usize = 0;
    var addr: ?u64 = null;
    for (tokens) |t| {
        defer pos += t.text.len;
        if (pos < start + open or pos + t.text.len > start + close + 1) continue;
        const address = t.address orelse continue;
        if (Number.parse(t) == null and !mem.eql(u8, t.text, "[") and !mem.eql(u8, t.text, "]")) continue;
        if (addr != null and addr.? != address) return error.UnprovenMapping;
        addr = address;
    }
    const address = addr orelse return error.UnprovenMapping;
    pos = 0;
    for (tokens) |t| {
        defer pos += t.text.len;
        if (t.address == address and (pos < start + open or pos > start + close) and
            (Number.parse(t) != null or mem.eql(u8, t.text, "["))) return error.SharedInstruction;
    }
    const word = try mappedWord(page, graph, line, address);
    const access = Access.decode(word) orelse return error.UnprovenMapping;
    if (access.width != width) return error.UnprovenMapping;
    return .{ .address = address, .before = word, .after = try access.rewrite(word, old, new) };
}
