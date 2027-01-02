const std = @import("std");
const seg = @import("segment.zig");
const uleb = @import("macho_exports.zig").uleb;
const Segment = std.macho.segment_command_64;
const mem = std.mem;

fn get(comptime T: type, data: []const u8, off: usize) !T {
    if (data.len -| off < @sizeOf(T)) return error.InvalidBinary;
    return mem.readInt(T, data[off..][0..@sizeOf(T)], .little);
}

pub const Image = struct {
    a: mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    origin: u64,
    base: u64,
    shift: u64,
    first: u64,
    end: u64,
    segments: []const Segment,
    edits: std.ArrayList(seg.Write) = .empty,
    cache: [16384]u8 = undefined,
    start: u64 = std.math.maxInt(u64),
    count: usize = 0,
    visits: usize = 0,

    pub fn target(self: *const Image, addr: u64) !u64 {
        if (addr == self.base) return addr;
        if (addr < self.base or addr - self.base < self.first or addr - self.base > self.end) return error.UnsupportedRebuild;
        return std.math.add(u64, addr, self.shift) catch error.AddressOverflow;
    }

    fn read(self: *Image, off: u64) !u64 {
        self.visits += 1;
        if (self.visits > 4 * 1024 * 1024) return error.UnsupportedRebuild;
        if (off < self.start or self.count -| (off - self.start) < 8) {
            self.start = off;
            self.count = try self.file.readPositionalAll(self.io, &self.cache, self.origin + off);
        }
        return get(u64, self.cache[0..self.count], off - self.start);
    }

    fn save(self: *Image, off: u64, value: u64) !void {
        const word = try self.a.create(u64);
        word.* = value;
        try self.edits.append(self.a, .{ .offset = off + self.shift, .bytes = mem.asBytes(word) });
    }

    fn segment(self: *Image, index: usize) !Segment {
        if (index >= self.segments.len) return error.InvalidBinary;
        const s = self.segments[index];
        if (s.fileoff == 0 or mem.eql(u8, s.segName(), "__LINKEDIT")) return error.UnsupportedRebuild;
        return s;
    }

    // The segment ordinal and offsets into non-__TEXT segments do not change.
    pub fn rebase(self: *Image, stream: []const u8) !void {
        var pos: usize = 0;
        var current: ?Segment = null;
        var off: u64 = 0;
        var pointer = false;
        while (pos < stream.len) {
            const op = stream[pos];
            pos += 1;
            const imm: u64 = op & 15;
            var step: u64 = 8;
            const count: u64 = switch (op >> 4) {
                0 => return,
                1 => {
                    pointer = imm == 1;
                    continue;
                },
                2 => {
                    current = try self.segment(imm);
                    off = try uleb(stream, &pos);
                    continue;
                },
                3, 4 => {
                    off +|= if (op >> 4 == 3) try uleb(stream, &pos) else imm * 8;
                    continue;
                },
                5 => imm,
                6 => try uleb(stream, &pos),
                7, 8 => blk: {
                    const n = if (op >> 4 == 7) 1 else try uleb(stream, &pos);
                    step +|= try uleb(stream, &pos);
                    break :blk n;
                },
                else => return error.UnsupportedRebuild,
            };
            const s = current orelse return error.InvalidBinary;
            if (!pointer) return error.UnsupportedRebuild;
            if (count > s.filesize / 8) return error.InvalidBinary;
            for (0..count) |_| {
                if (s.filesize -| off < 8) return error.InvalidBinary;
                const addr = try self.read(s.fileoff + off);
                const updated = try self.target(addr);
                if (updated != addr) try self.save(s.fileoff + off, updated);
                off +|= step;
            }
        }
        return error.InvalidBinary;
    }

    pub fn binds(self: *Image, stream: []const u8) !void {
        var pos: usize = 0;
        while (pos < stream.len) {
            const op = stream[pos];
            pos += 1;
            switch (op >> 4) {
                0, 1, 3, 5, 9, 11 => {},
                4 => pos = (mem.findScalarPos(u8, stream, pos, 0) orelse return error.InvalidBinary) + 1,
                7 => {
                    _ = try self.segment(op & 15);
                    _ = try uleb(stream, &pos);
                },
                2, 8, 10, 12 => {
                    _ = try uleb(stream, &pos);
                    if (op >> 4 == 12) _ = try uleb(stream, &pos);
                },
                6 => {
                    const start = pos;
                    while (pos < stream.len and stream[pos] >= 128) pos += 1;
                    if (pos == stream.len or pos - start >= 10) return error.InvalidBinary;
                    pos += 1;
                },
                else => return error.UnsupportedRebuild,
            }
        }
    }

    fn chain(self: *Image, format: u16, page: u64, size: u64, start: u16) !void {
        const arm = format == 1 or format == 9 or format == 12;
        if (!arm and format != 2 and format != 6) return error.UnsupportedRebuild;
        var at: u64 = start;
        while (true) {
            if (size -| at < 8) return error.InvalidBinary;
            const word = try self.read(page + at);
            const bind = if (arm) word >> 62 & 1 != 0 else word >> 63 != 0;
            if (!bind) {
                const auth = arm and word >> 63 != 0;
                const relative = auth or (format != 1 and format != 2);
                const mask: u64 = if (auth) 0xffffffff else if (arm) 0x7ffffffffff else 0xfffffffff;
                const value = word & mask;
                const base = if (relative) self.base else 0;
                const old = std.math.add(u64, value, base) catch return error.AddressOverflow;
                const updated = try self.target(old) - base;
                if (updated > mask) return error.AddressOverflow;
                if (updated != value) try self.save(page + at, word & ~mask | updated);
            }
            const next = word >> 51 & @as(u64, if (arm) 0x7ff else 0xfff);
            if (next == 0) break;
            at += next * @as(u64, if (arm) 8 else 4);
        }
    }

    pub fn chained(self: *Image, data: []u8) !void {
        const starts = try get(u32, data, 4);
        const imports = try get(u32, data, 8);
        if (starts < 28 or starts >= imports or imports > data.len) return error.InvalidBinary;
        const table = data[starts..imports];
        if (try get(u32, table, 0) != self.segments.len) return error.UnsupportedRebuild;
        for (0..self.segments.len) |idx| {
            const entry = try get(u32, table, 4 + idx * 4);
            if (entry == 0) continue;
            const s = try self.segment(idx);
            const len = try get(u32, table, entry);
            if (len > table.len - entry or len < 22) return error.InvalidBinary;
            const record = table[entry..][0..len];
            const page_size = try get(u16, record, 4);
            const format = try get(u16, record, 6);
            const offset = try get(u64, record, 8);
            if (page_size != 4096 and page_size != 16384) return error.UnsupportedRebuild;
            if (s.vmaddr < self.base or offset != s.vmaddr - self.base) return error.InvalidBinary;
            mem.writeInt(u64, record[8..16], offset + self.shift, .little);
            const pages = try get(u16, record, 20);
            for (0..pages) |i| {
                const first = try get(u16, record, 22 + i * 2);
                if (first == 0xffff) continue;
                const page = i * page_size;
                const size = @min(page_size, s.filesize -| page);
                if (size < 8) return error.InvalidBinary;
                if (first & 0x8000 == 0) {
                    try self.chain(format, s.fileoff + page, size, first);
                } else {
                    var j: usize = first & 0x7fff;
                    if (j < pages) return error.InvalidBinary;
                    while (true) : (j += 1) {
                        const start = try get(u16, record, 22 + j * 2);
                        try self.chain(format, s.fileoff + page, size, start & 0x7fff);
                        if (start & 0x8000 != 0) break;
                    }
                }
            }
        }
    }
};
