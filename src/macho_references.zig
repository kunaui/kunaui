const std = @import("std");
const Image = @import("macho_fixups.zig").Image;
const seg = @import("segment.zig");
const mem = std.mem;

fn get(data: []const u8, at: usize) !u32 {
    if (data.len -| at < 4) return error.InvalidBinary;
    return mem.readInt(u32, data[at..][0..4], .little);
}
fn bump(img: *const Image, data: []u8, at: usize) !void {
    const value = try get(data, at);
    if (value == 0) return;
    if (value < img.first or value > img.end) return error.InvalidBinary;
    mem.writeInt(u32, data[at..][0..4], @intCast(value + img.shift), .little);
}

// Offsets into __unwind_info stay put. Compressed pages encode function deltas
// from the first-level index and also stay put. Regular pages store image RVAs.
fn unwind(img: *const Image, data: []u8) !void {
    if (try get(data, 0) != 1) return error.UnsupportedRebuild;
    const personalities: usize = try get(data, 12);
    const count = try get(data, 16);
    for (0..count) |i| try bump(img, data, personalities + 4 * i);
    const index: usize = try get(data, 20);
    const entries = try get(data, 24);
    if (entries > data.len / 12) return error.InvalidBinary;
    for (0..entries) |i| {
        const row = index + i * 12;
        try bump(img, data, row);
        const page: usize = try get(data, row + 4);
        if (i + 1 == entries) break;
        const lsda: usize = try get(data, row + 8);
        const limit = try get(data, row + 20);
        if (limit < lsda or limit > data.len or (limit - lsda) % 8 != 0) return error.InvalidBinary;
        for (0..(limit - lsda) / 8) |j| {
            try bump(img, data, lsda + j * 8);
            try bump(img, data, lsda + j * 8 + 4);
        }
        switch (try get(data, page)) {
            2 => {
                const header = try get(data, page + 4);
                const start = page + (header & 0xffff);
                for (0..header >> 16) |j| try bump(img, data, start + j * 8);
            },
            3 => {},
            else => return error.UnsupportedRebuild,
        }
    }
}

fn instructions(img: *Image, offset: u64, size: u64) !void {
    var buf: [32768 + 4]u8 = undefined;
    var pos: u64 = 0;
    while (pos < size) {
        const bytes = buf[0..@min(buf.len, size - pos)];
        if (try img.file.readPositionalAll(img.io, bytes, img.origin + offset + pos) != bytes.len) return error.InvalidBinary;
        const n = @min(buf.len - 4, bytes.len);
        for (0..n / 4) |i| {
            const w = try get(bytes, i * 4);
            if (w & 0x1f000000 != 0x10000000) continue;
            const pc: i64 = @intCast(offset + pos + i * 4);
            const imm: i21 = @bitCast(@as(u21, @truncate(((w >> 5) & 0x7ffff) << 2 | (w >> 29 & 3))));
            const page = w >> 31 != 0;
            const dest = if (page) (pc & ~@as(i64, 4095)) + @as(i64, imm) * 4096 else pc + imm;
            if (dest < 0 or dest >= img.first) continue;
            if (page) {
                // A page may contain both the header and the first section.
                if (i * 4 + 8 > bytes.len) return error.AmbiguousHeaderReference;
                const next = try get(bytes, i * 4 + 4);
                if ((next >> 5) & 31 != w & 31) return error.AmbiguousHeaderReference;
                const scale: u5 = if (next & 0xffc00000 == 0x91000000) 0 else if (next & 0x3b000000 == 0x39000000) @intCast(next >> 30) else return error.AmbiguousHeaderReference;
                const low = ((next >> 10) & 4095) << scale;
                if (dest + low >= img.first) continue;
                if (low != 0) return error.AmbiguousHeaderReference;
            }
            if (dest != 0) return error.AmbiguousHeaderReference;
            const adjusted = @as(i64, imm) - @as(i64, @intCast(if (page) img.shift / 4096 else img.shift));
            const bits: u21 = @bitCast(std.math.cast(i21, adjusted) orelse return error.TargetOutOfRange);
            const result = try img.a.create(u32);
            result.* = (w & 0x9f00001f) | (@as(u32, bits & 3) << 29) | (@as(u32, bits >> 2) << 5);
            try img.edits.append(img.a, .{ .offset = @as(u64, @intCast(pc)) + img.shift, .bytes = mem.asBytes(result) });
        }
        pos += n;
    }
}

pub fn section(img: *Image, sec: std.macho.section_64) !void {
    if (sec.size == 0 or sec.isZerofill()) return;
    const name = mem.sliceTo(&sec.sectname, 0);
    const flags = @as(u32, @bitCast(sec.flags));
    const offsets = flags & 255 == 0x16;
    if (mem.eql(u8, name, "__unwind_info") or offsets) {
        if (sec.size > 64 * 1024 * 1024 or sec.size % 4 != 0) return error.InvalidBinary;
        const data = try seg.read(img.a, img.io, img.file, img.origin + sec.offset, sec.size);
        if (offsets) {
            for (0..data.len / 4) |i| try bump(img, data, i * 4);
        } else try unwind(img, data);
        try img.edits.append(img.a, .{ .offset = sec.offset + img.shift, .bytes = data });
    } else if (flags & 0x80000400 != 0) {
        try instructions(img, sec.offset, sec.size);
    }
}
