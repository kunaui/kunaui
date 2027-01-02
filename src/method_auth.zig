const std = @import("std");
const seg = @import("segment.zig");
const compiler = @import("method_compile.zig");
const mem = std.mem;
const m = std.macho;
const Io = std.Io;

// Bits 0..18 mirror the discriminator, address diversity and key in a chained
// auth bind. An unsigned bind is distinct from missing authentication metadata.
pub const unsigned: u20 = 1 << 19;
pub const Stub = struct {
    words: [5]u32 = undefined,
    len: usize,
    address: bool,
};

pub fn stub(mode: u20) !Stub {
    if (mode == unsigned or mode == 0 or mode == 1 << 17) {
        const op: u32 = if (mode == unsigned) 0xd61f0200 else if (mode == 0) 0xd61f0a1f else 0xd61f0e1f;
        return .{ .words = .{ 0x90000010, 0xf9400210, op, 0, 0 }, .len = 3, .address = false };
    }
    if (mode >> 17 > 1) return error.UnknownPointerAuth;
    const addr = mode & 0x10000 != 0;
    const diversity: u32 = mode & 0xffff;
    const branch: u32 = if (mode >> 17 == 0) 0xd71f0a11 else 0xd71f0e11;
    if (!addr) return .{ .words = .{ 0x90000010, 0xf9400210, 0xd2800011 | (diversity << 5), branch, 0 }, .len = 4, .address = false };
    // ptrauth_blend_discriminator places a nonzero constant in the high halfword.
    return .{ .words = .{ 0x90000011, 0x91000231, 0xf9400230, if (diversity == 0) branch else 0xf2e00011 | (diversity << 5), branch }, .len = if (diversity == 0) 4 else 5, .address = true };
}

fn get(comptime T: type, data: []const u8, off: usize) !T {
    if (data.len -| off < @sizeOf(T)) return error.InvalidBinary;
    return mem.readInt(T, data[off..][0..@sizeOf(T)], .little);
}

const Segment = struct { index: usize, addr: u64, off: u64, size: u64 };

fn lookup(io: Io, file: Io.File, data: []const u8, s: Segment, address: u64) !?u20 {
    const starts: usize = try get(u32, data, 4);
    if (s.index >= try get(u32, data, starts)) return error.InvalidBinary;
    const pos = try get(u32, data, starts + 4 + 4 * s.index);
    if (pos == 0) return null;
    const at = starts + pos;
    const len = try get(u32, data, at);
    if (len > data.len -| at) return error.InvalidBinary;
    const info = data[at..][0..len];
    const page = try get(u16, info, 4);
    if (page != 4096 and page != 16384) return error.InvalidBinary;
    const format = try get(u16, info, 6);
    if (format != 1 and format != 9 and format != 12) return null;
    const n = (address - s.addr) / page;
    if (n >= try get(u16, info, 20)) return null;
    const first = try get(u16, info, 22 + n * 2);
    if (first & 0x8000 != 0 or first % 8 != 0) return null;
    const base = n * page;
    var buf: [16384]u8 = undefined;
    const bytes = buf[0..@min(s.size - base, page)];
    if (try file.readPositionalAll(io, bytes, s.off + base) != bytes.len) return error.InvalidBinary;
    var cursor: usize = first;
    const target = address - s.addr - base;
    while (cursor <= target) {
        const raw = try get(u64, bytes, cursor);
        if (cursor == target) {
            if (raw & (1 << 62) == 0) return null;
            const ordinal = raw & @as(u64, if (format == 12) 0xffffff else 0xffff);
            if (ordinal >= try get(u32, data, 16)) return error.InvalidBinary;
            if (raw >> 63 == 0) return unsigned;
            const mode: u19 = @truncate(raw >> 32);
            if (mode >> 17 > 1) return null;
            return mode;
        }
        const next = (raw >> 51) & 0x7ff;
        if (next == 0) break;
        cursor += next * 8;
    }
    return null;
}

pub fn resolve(a: mem.Allocator, io: Io, file: Io.File, total: u64, symbols: []compiler.Symbol) !void {
    for (symbols) |sym| {
        if (sym.kind == .slot) break;
    } else return;
    try seg.checkCode(io, file, total);
    const slice = try @import("macho_fat.zig").select(io, file, total);
    const size = slice.size;
    const hdr = try seg.read(a, io, file, slice.offset, 32);
    var cmds: []const u8 = try seg.read(a, io, file, slice.offset + 32, try get(u32, hdr, 20));
    var segments: std.ArrayList(Segment) = .empty;
    var fixups: ?[]const u8 = null;
    while (cmds.len != 0) {
        const n = try get(u32, cmds, 4);
        if (n < 8 or n > cmds.len) return error.InvalidBinary;
        const cmd = cmds[0..n];
        cmds = cmds[n..];
        switch (try get(u32, cmd, 0)) {
            @backingInt(m.LC.SEGMENT_64) => {
                const off = try get(u64, cmd, 40);
                const len = try get(u64, cmd, 48);
                if (off > size or len > size - off) return error.InvalidBinary;
                try segments.append(a, .{ .index = segments.items.len, .addr = try get(u64, cmd, 24), .off = slice.offset + off, .size = len });
            },
            @backingInt(m.LC.DYLD_CHAINED_FIXUPS) => {
                const off = try get(u32, cmd, 8);
                const len = try get(u32, cmd, 12);
                if (fixups != null or len > size -| off or len > 64 * 1024 * 1024) return error.InvalidBinary;
                fixups = try seg.read(a, io, file, slice.offset + off, len);
            },
            else => {},
        }
    }
    const data = fixups orelse return;
    if (try get(u32, data, 0) != 0) return;
    for (symbols) |*sym| {
        if (sym.kind != .slot) continue;
        for (segments.items) |s| {
            if (sym.address < s.addr or s.size -| (sym.address - s.addr) < 8) continue;
            sym.auth = try lookup(io, file, data, s, sym.address);
            break;
        }
    }
}
