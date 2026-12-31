const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Spec = struct {
    name: []const u8,
    size: u64,
    writable: bool,

    pub fn validate(s: Spec) !void {
        if (s.size == 0 or s.size > 64 * 1024 * 1024) return error.InvalidSegmentSize;
        if (s.name.len == 0 or s.name.len > 8) return error.InvalidSegmentName;
        for (s.name) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '.') return error.InvalidSegmentName;
        }
    }
};

pub const Write = struct { offset: u64, bytes: []const u8 };
pub const Plan = struct {
    address: u64,
    offset: u64,
    file_size: u64,
    writes: []const Write,
};

pub fn read(a: Allocator, io: Io, file: Io.File, offset: u64, len: usize) ![]u8 {
    const data = try a.alloc(u8, len);
    errdefer a.free(data);
    if (try file.readPositionalAll(io, data, offset) != len) return error.InvalidBinary;
    return data;
}

// 只在输出副本中落盘，原始指令的文件偏移保持不变。
pub fn plan(a: Allocator, io: Io, file: Io.File, size: u64, spec: Spec) !Plan {
    try spec.validate();
    var magic: [4]u8 = undefined;
    if (try file.readPositionalAll(io, &magic, 0) != 4) return error.InvalidBinary;
    if (std.mem.eql(u8, &magic, "\x7fELF")) return @import("segment_elf.zig").plan(a, io, file, size, spec);
    if (std.mem.readInt(u32, &magic, .little) == 0xfeedfacf) return @import("segment_macho.zig").plan(a, io, file, size, spec);
    if (std.mem.eql(u8, magic[0..2], "MZ")) return @import("segment_pe.zig").plan(a, io, file, size, spec);
    return error.UnsupportedFormat;
}
