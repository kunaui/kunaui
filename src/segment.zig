const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Binding = struct { library: []const u8, symbol: []const u8, offset: u64, auth: ?u19 = 0 };
pub const data_name = ".kdata";
pub const Spec = struct {
    name: []const u8,
    size: u64,
    writable: bool,
    executable: bool = false,
    force_rebuild: bool = false,
    data_size: u64 = 0,
    bindings: []const Binding = &.{},
    pointers: []const @import("method_reloc.zig").Pointer = &.{},

    pub fn validate(s: Spec) !void {
        if (s.size == 0 or s.size > 64 * 1024 * 1024) return error.InvalidSegmentSize;
        if (s.executable and (s.writable or s.size % 4 != 0)) return error.InvalidCodeSegment;
        if (s.data_size != 0 and (!s.executable or s.data_size > 64 * 1024 * 1024 or std.mem.eql(u8, s.name, data_name))) return error.InvalidCodeSegment;
        if (s.bindings.len > 4096 or s.pointers.len > 131072) return error.TooManyBindings;
        for (s.pointers) |p| if (p.offset % 8 != 0 or s.data_size -| p.offset < 8) return error.InvalidRegion;
        for (s.bindings) |b| if (b.offset % 8 != 0 or s.data_size -| b.offset < 8) return error.InvalidRegion;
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
    data_address: u64 = 0,
    data_offset: u64 = 0,
    writes: []const Write,
    text_padding: bool = false,
    // File coordinates refer to the original slice until export.
    origin: u64 = 0,
    source_end: u64 = 0,
    tail_shift: u64 = 0,
    shift: u64 = 0,
    cut: u64 = 0,
    macho: bool = false,
    padding_size: u64 = 0,
    data_padding: u64 = 0,
};

pub fn read(a: Allocator, io: Io, file: Io.File, offset: u64, len: usize) ![]u8 {
    const data = try a.alloc(u8, len);
    errdefer a.free(data);
    if (try file.readPositionalAll(io, data, offset) != len) return error.InvalidBinary;
    return data;
}

pub fn authenticated(io: Io, file: Io.File) !bool {
    var header: [12]u8 = undefined;
    const slice = try @import("macho_fat.zig").select(io, file, try file.length(io));
    if (try file.readPositionalAll(io, &header, slice.offset) != header.len) return error.InvalidBinary;
    return std.mem.readInt(u32, header[0..4], .little) == std.macho.MH_MAGIC_64 and
        std.mem.readInt(u32, header[4..8], .little) == std.macho.CPU_TYPE_ARM64 and
        std.mem.readInt(u32, header[8..12], .little) & 0xffffff == 2;
}

// 原地替换不要求有空间插入新段，但也要拒绝加密映像和其他架构。
pub fn checkCode(io: Io, file: Io.File, total: u64) !void {
    const slice = try @import("macho_fat.zig").select(io, file, total);
    const size = slice.size;
    var buf: [64]u8 = undefined;
    if (size < buf.len or try file.readPositionalAll(io, &buf, slice.offset) != buf.len) return error.InvalidBinary;
    if (slice.offset == 0 and std.mem.eql(u8, buf[0..6], "\x7fELF\x02\x01")) {
        const kind = std.mem.readInt(u16, buf[16..18], .little);
        if ((kind != 2 and kind != 3) or std.mem.readInt(u16, buf[18..20], .little) != 183) return error.UnsupportedFormat;
        return;
    }
    if (std.mem.readInt(u32, buf[0..4], .little) != std.macho.MH_MAGIC_64 or
        std.mem.readInt(u32, buf[4..8], .little) != std.macho.CPU_TYPE_ARM64) return error.UnsupportedFormat;
    const count = std.mem.readInt(u32, buf[16..20], .little);
    const len = std.mem.readInt(u32, buf[20..24], .little);
    if (len > 4 * 1024 * 1024 or len > size -| 32 or count > len / 8) return error.InvalidBinary;
    var offset: u64 = 32;
    const end = offset + len;
    for (0..count) |_| {
        if (end - offset < 8 or try file.readPositionalAll(io, buf[0..8], slice.offset + offset) != 8) return error.InvalidBinary;
        const cmd = std.mem.readInt(u32, buf[0..4], .little);
        const n = std.mem.readInt(u32, buf[4..8], .little);
        if (n < 8 or n % 8 != 0 or n > end - offset) return error.InvalidBinary;
        if (cmd == @backingInt(std.macho.LC.ENCRYPTION_INFO_64) or cmd == @backingInt(std.macho.LC.ENCRYPTION_INFO)) {
            if (n < 20 or try file.readPositionalAll(io, buf[0..4], slice.offset + offset + 16) != 4) return error.InvalidBinary;
            if (std.mem.readInt(u32, buf[0..4], .little) != 0) return error.EncryptedBinary;
        }
        offset += n;
    }
    if (offset != end) return error.InvalidBinary;
}

// 计划只作用于输出副本，数据库始终使用源文件坐标。
pub fn plan(a: Allocator, io: Io, file: Io.File, size: u64, spec: Spec) !Plan {
    try spec.validate();
    var magic: [4]u8 = undefined;
    if (try file.readPositionalAll(io, &magic, 0) != 4) return error.InvalidBinary;
    if (spec.executable) {
        const slice = try @import("macho_fat.zig").select(io, file, size);
        if (slice.offset != 0) {
            var result = try @import("segment_macho.zig").planAt(a, io, file, slice.offset, slice.size, spec);
            try slice.wrap(a, io, file, size, &result);
            return result;
        }
        if (spec.force_rebuild and std.mem.readInt(u32, &magic, .little) != 0xfeedfacf) return error.UnsupportedFormat;
    }
    if (std.mem.eql(u8, &magic, "\x7fELF")) return @import("segment_elf.zig").plan(a, io, file, size, spec);
    if (std.mem.readInt(u32, &magic, .little) == 0xfeedfacf) return @import("segment_macho.zig").plan(a, io, file, size, spec);
    if (!spec.executable and std.mem.eql(u8, magic[0..2], "MZ")) return @import("segment_pe.zig").plan(a, io, file, size, spec);
    return error.UnsupportedFormat;
}
