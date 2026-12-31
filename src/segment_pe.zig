const std = @import("std");
const seg = @import("segment.zig");
const Io = std.Io;

fn u32At(bytes: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, bytes[off..][0..4], .little);
}

fn put(bytes: []u8, off: usize, value: u64) !void {
    const v = std.math.cast(u32, value) orelse return error.AddressOverflow;
    std.mem.writeInt(u32, bytes[off..][0..4], v, .little);
}

pub fn plan(a: std.mem.Allocator, io: Io, file: Io.File, size: u64, spec: seg.Spec) !seg.Plan {
    if (size > std.math.maxInt(u32)) return error.AddressOverflow;
    const dos = try seg.read(a, io, file, 0, 64);
    const pe: u64 = u32At(dos, 60);
    if (pe < 64) return error.InvalidBinary;
    const coff = try seg.read(a, io, file, pe, 24);
    if (!std.mem.eql(u8, coff[0..4], "PE\x00\x00")) return error.UnsupportedFormat;
    const count = std.mem.readInt(u16, coff[6..8], .little);
    const opt_size = std.mem.readInt(u16, coff[20..22], .little);
    if (count == 0 or opt_size < 96) return error.InvalidBinary;
    if (count >= 96) return error.NoHeaderSpace;
    const opt = try seg.read(a, io, file, pe + 24, opt_size);
    const magic = std.mem.readInt(u16, opt[0..2], .little);
    const base: u64 = switch (magic) {
        0x10b => u32At(opt, 28),
        0x20b => if (opt_size >= 112) std.mem.readInt(u64, opt[24..32], .little) else return error.InvalidBinary,
        else => return error.UnsupportedFormat,
    };
    const va_align: u64 = u32At(opt, 32);
    const raw_align: u64 = u32At(opt, 36);
    if (!std.math.isPowerOfTwo(va_align) or !std.math.isPowerOfTwo(raw_align) or raw_align < 512 or raw_align > 65536 or va_align < raw_align or va_align < 4096) return error.UnsupportedFormat;
    const header_size = u32At(opt, 60);
    if (header_size > size) return error.InvalidBinary;
    const table = pe + 24 + opt_size;
    const next = table + count * 40;
    if (next + 40 > header_size) return error.NoHeaderSpace;
    const rows = try seg.read(a, io, file, table, (count + 1) * 40);
    var end: u64 = u32At(opt, 56);
    for (0..count) |i| {
        const row = rows[i * 40 ..][0..40];
        if (std.mem.eql(u8, std.mem.sliceTo(row[0..8], 0), spec.name)) return error.DuplicateSegment;
        const raw: u64 = u32At(row, 20);
        const len = u32At(row, 16);
        if (len != 0 and (raw < header_size or raw + len > size)) return error.InvalidBinary;
        const rva: u64 = u32At(row, 12);
        end = @max(end, rva + @max(len, u32At(row, 8)));
    }
    // 保留原有节、覆盖数据与文件偏移，只使用空白节表项。
    const section = rows[count * 40 ..][0..40];
    if (!std.mem.allEqual(u8, section, 0)) return error.NoHeaderSpace;
    const dirs: usize = if (magic == 0x10b) 96 else 112;
    const n = u32At(opt, dirs - 4);
    if (n > (opt.len - dirs) / 8) return error.InvalidBinary;
    for (0..n) |i| {
        const rva: u64 = u32At(opt, dirs + i * 8);
        const len = u32At(opt, dirs + i * 8 + 4);
        if (len > 0 and rva < next + 40 and rva + len > next) return error.NoHeaderSpace;
    }
    const address = std.mem.alignForward(u64, end, va_align);
    const offset = std.mem.alignForward(u64, size, raw_align);
    const raw_size = std.mem.alignForward(u64, spec.size, raw_align);
    if (offset + raw_size > std.math.maxInt(u32)) return error.AddressOverflow;
    const image_size = std.mem.alignForward(u64, address + spec.size, va_align);
    if ((if (magic == 0x10b) @as(u64, std.math.maxInt(u32)) else std.math.maxInt(u64)) - base < image_size) return error.AddressOverflow;
    @memcpy(section[0..spec.name.len], spec.name);
    try put(section, 8, spec.size);
    try put(section, 12, address);
    try put(section, 16, raw_size);
    try put(section, 20, offset);
    try put(section, 36, if (spec.writable) 0xc0000040 else 0x40000040);
    std.mem.writeInt(u16, coff[6..8], count + 1, .little);
    try put(opt, 8, u32At(opt, 8) + raw_size);
    try put(opt, 56, image_size);
    try put(opt, 64, 0);
    const writes = try a.alloc(seg.Write, 4);
    writes[0] = .{ .offset = pe + 6, .bytes = coff[6..8] };
    writes[1] = .{ .offset = pe + 24 + 8, .bytes = opt[8..12] };
    writes[2] = .{ .offset = pe + 24 + 56, .bytes = opt[56..68] };
    writes[3] = .{ .offset = next, .bytes = section };
    return .{ .address = base + address, .offset = offset, .file_size = offset + raw_size, .writes = writes };
}
