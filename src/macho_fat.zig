const std = @import("std");
const mem = std.mem;
const seg = @import("segment.zig");
const Io = std.Io;

fn read(comptime T: type, b: []const u8, off: usize, endian: std.builtin.Endian) T {
    return mem.readInt(T, b[off..][0..@sizeOf(T)], endian);
}
fn number(b: []const u8, off: usize, wide: bool, endian: std.builtin.Endian) u64 {
    return if (wide) read(u64, b, off, endian) else read(u32, b, off, endian);
}
fn write(b: []u8, off: usize, value: u64, wide: bool, endian: std.builtin.Endian) !void {
    if (wide) mem.writeInt(u64, b[off..][0..8], value, endian) else mem.writeInt(u32, b[off..][0..4], std.math.cast(u32, value) orelse return error.AddressOverflow, endian);
}

pub const Slice = struct {
    offset: u64 = 0,
    size: u64,
    wide: bool = false,
    endian: std.builtin.Endian = .big,
    count: usize = 0,
    alignment: u64 = 1,

    pub fn wrap(s: Slice, a: mem.Allocator, io: Io, file: Io.File, size: u64, p: *seg.Plan) !void {
        if (s.offset == 0) return;
        const stride: usize = if (s.wide) 32 else 20;
        const table = try seg.read(a, io, file, 8, s.count * stride);
        const delta = mem.alignForward(u64, p.file_size -| s.size, s.alignment);
        const total = std.math.add(u64, size, delta) catch return error.AddressOverflow;
        for (0..s.count) |i| {
            const row = table[i * stride ..];
            const off = number(row, 8, s.wide, s.endian);
            if (off == s.offset) try write(row, if (s.wide) 16 else 12, p.file_size, s.wide, s.endian);
            if (off > s.offset) try write(row, 8, off + delta, s.wide, s.endian);
        }
        const writes = try a.alloc(seg.Write, p.writes.len + 1);
        for (p.writes, 0..) |w, i| writes[i] = .{ .offset = w.offset + s.offset, .bytes = w.bytes };
        writes[p.writes.len] = .{ .offset = 8, .bytes = table };
        p.writes = writes;
        p.offset += s.offset;
        if (p.data_offset != 0) p.data_offset += s.offset;
        p.origin = s.offset;
        p.source_end = s.offset + s.size;
        p.file_size = total;
        p.tail_shift = delta;
    }
};

pub fn select(io: Io, file: Io.File, size: u64) !Slice {
    var header: [8]u8 = undefined;
    if (try file.readPositionalAll(io, &header, 0) != 8) return error.InvalidBinary;
    const endian: std.builtin.Endian = switch (read(u32, &header, 0, .big)) {
        0xcafebabe, 0xcafebabf => .big,
        0xbebafeca, 0xbfbafeca => .little,
        else => return .{ .size = size },
    };
    const wide = read(u32, &header, 0, endian) == 0xcafebabf;
    const count = read(u32, &header, 4, endian);
    if (count == 0 or count > 128) return error.InvalidBinary;
    const stride: usize = if (wide) 32 else 20;
    var table: [128 * 32]u8 = undefined;
    if (try file.readPositionalAll(io, table[0 .. count * stride], 8) != count * stride) return error.InvalidBinary;
    var result: Slice = .{ .size = 0, .wide = wide, .count = count, .endian = endian };
    for (0..count) |i| {
        const row = table[i * stride ..];
        const off = number(row, 8, wide, endian);
        const len = number(row, if (wide) 16 else 12, wide, endian);
        const bits = read(u32, row, if (wide) 24 else 16, endian);
        if (bits > 30 or off < 8 + count * stride or size -| off < len or len < 32) return error.InvalidBinary;
        const alignment = @as(u64, 1) << @intCast(bits);
        if (off % alignment != 0) return error.InvalidBinary;
        result.alignment = @max(result.alignment, alignment);
        for (0..i) |j| {
            const prev = table[j * stride ..];
            const begin = number(prev, 8, wide, endian);
            if (off + len > begin and off < begin + number(prev, if (wide) 16 else 12, wide, endian)) return error.InvalidBinary;
        }
        if (read(u32, row, 0, endian) != std.macho.CPU_TYPE_ARM64) continue;
        if (result.offset != 0) return error.AmbiguousMapping;
        result.offset = off;
        result.size = len;
    }
    if (result.offset == 0) return error.UnsupportedArchitecture;
    return result;
}
