const std = @import("std");
const seg = @import("segment.zig");
const elf = @import("segment_elf.zig");
const Elf = std.elf.Elf64;
const Io = std.Io;
const io = std.testing.io;
const expect = std.testing.expect;
const expectError = std.testing.expectError;
const fixtures = @import("config").root ++ "/tests/fixtures/";
const android = fixtures ++ "android-jni/aarch64-linux-android.so";
const gnu = fixtures ++ "android-jni/x86_64-linux-gnu.so";
const stripped = fixtures ++ "elf-export-jumps/mixed-noshdr.so";
const spec: seg.Spec = .{ .name = "kunadata", .size = 0x1011, .writable = true };

fn record(comptime T: type, file: Io.File, offset: u64) !T {
    var value: T = undefined;
    if (try file.readPositionalAll(io, std.mem.asBytes(&value), offset) != @sizeOf(T)) return error.EndOfStream;
    return value;
}

fn exercise(path: []const u8, data: seg.Spec) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try Io.Dir.cwd().copyFile(path, tmp.dir, "output.so", io, .{});
    const file = try tmp.dir.openFile(io, "output.so", .{ .mode = .read_write });
    defer file.close(io);
    const size = (try file.stat(io)).size;
    const before = try seg.read(a, io, file, 0, @intCast(size));
    const old = try record(Elf.Ehdr, file, 0);
    const plan = try elf.plan(a, io, file, size, data);
    try file.setLength(io, plan.file_size);
    for (plan.writes) |w| try file.writePositionalAll(io, w.bytes, w.offset);
    const after = try seg.read(a, io, file, 0, before.len);
    try std.testing.expectEqualSlices(u8, before[old.ehsize..], after[old.ehsize..]);
    const h = try record(Elf.Ehdr, file, 0);
    try expect(h.entry == old.entry and h.phoff >= size and h.shoff >= size);
    const phsize = @as(u64, h.phnum) * h.phentsize;
    var descriptor: ?Elf.Phdr = null;
    var table_mapped = false;
    var data_mapped = false;
    var end: u64 = 0;
    var original: u64 = old.phoff;
    const old_end = old.phoff + @as(u64, old.phentsize) * old.phnum;
    for (0..h.phnum) |i| {
        const p = try record(Elf.Phdr, file, h.phoff + i * h.phentsize);
        if (p.type == .PHDR) {
            try expect(descriptor == null and end == 0 and p.offset == h.phoff);
            try expect(p.filesz == phsize and p.memsz == phsize);
            descriptor = p;
            if ((try record(Elf.Phdr, file, original)).type == .PHDR) original += old.phentsize;
        } else if (original < old_end) {
            const prior = try record(Elf.Phdr, file, original);
            try std.testing.expectEqualSlices(u8, std.mem.asBytes(&prior), std.mem.asBytes(&p));
            original += old.phentsize;
        }
        if (p.type != .LOAD) continue;
        if (p.offset == h.phoff) {
            const phdr = descriptor orelse return error.MissingProgramHeaders;
            try expect(p.vaddr >= end and p.vaddr == phdr.vaddr and p.filesz >= phsize);
            try expect(p.flags.R and !p.flags.W and !p.flags.X);
            table_mapped = true;
        }
        if (p.offset == plan.offset) {
            try expect(p.vaddr >= end and p.vaddr == plan.address and p.offset >= size);
            try expect(p.filesz == data.size and p.memsz == data.size);
            try expect(p.flags.R and p.flags.W == data.writable and p.flags.X == data.executable);
            try expect(p.@"align" >= 4096 and p.offset % p.@"align" == 0 and p.vaddr % p.@"align" == 0);
            data_mapped = true;
        }
        end = @max(end, p.vaddr + p.memsz);
    }
    try expect(original == old_end and table_mapped and data_mapped);
    const section = try record(Elf.Shdr, file, h.shoff + @as(u64, h.shnum - 1) * h.shentsize);
    try expect(section.type == .PROGBITS and section.flags.shf.ALLOC and section.flags.shf.EXECINSTR == data.executable);
    try expect(section.flags.shf.WRITE == data.writable and section.size == data.size);
    try expect(section.addr == plan.address and section.offset == plan.offset);
    const names = try record(Elf.Shdr, file, h.shoff + @as(u64, h.shstrndx) * h.shentsize);
    try expect(names.type == .STRTAB and section.name + data.name.len < names.size);
    const name = try seg.read(a, io, file, names.offset + section.name, data.name.len + 1);
    try std.testing.expectEqualStrings(data.name, std.mem.sliceTo(name, 0));
    const bytes = try seg.read(a, io, file, section.offset, @intCast(section.size));
    for (bytes) |b| try expect(b == 0);
    try expectError(error.DuplicateSegment, elf.plan(a, io, file, plan.file_size, data));
}

test "ELF64 AArch64 程序头紧邻 NOTE，迁移后保留原段并映射可写节" {
    try exercise(android, spec);
    try exercise(android, .{ .name = ".comi", .size = 16, .writable = false, .executable = true });
}

test "ELF64 x86-64 无 PT_PHDR 或无节表时补齐只读映射和节名" {
    const ro: seg.Spec = .{ .name = ".extra", .size = 37, .writable = false };
    try exercise(gnu, ro);
    try exercise(stripped, ro);
}

test "ELF64 拒绝重复节名、越界表、无效加载范围和地址溢出" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try Io.Dir.cwd().copyFile(android, tmp.dir, "bad.so", io, .{});
    const file = try tmp.dir.openFile(io, "bad.so", .{ .mode = .read_write });
    defer file.close(io);
    const size = (try file.stat(io)).size;
    const old = try record(Elf.Ehdr, file, 0);
    try expectError(error.DuplicateSegment, elf.plan(a, io, file, size, .{ .name = ".text", .size = 4, .writable = false }));
    try expectError(error.InvalidBinary, elf.plan(a, io, file, old.ehsize - 1, spec));
    var h = old;
    h.ident.data = .@"2MSB";
    try file.writePositionalAll(io, std.mem.asBytes(&h), 0);
    try expectError(error.UnsupportedFormat, elf.plan(a, io, file, size, spec));
    h = old;
    h.phoff = std.math.maxInt(u64) - 1;
    try file.writePositionalAll(io, std.mem.asBytes(&h), 0);
    try expectError(error.InvalidBinary, elf.plan(a, io, file, size, spec));
    h = old;
    h.shoff = size - 1;
    try file.writePositionalAll(io, std.mem.asBytes(&h), 0);
    try expectError(error.InvalidBinary, elf.plan(a, io, file, size, spec));
    h = old;
    h.shstrndx = h.shnum;
    try file.writePositionalAll(io, std.mem.asBytes(&h), 0);
    try expectError(error.InvalidBinary, elf.plan(a, io, file, size, spec));
    try file.writePositionalAll(io, std.mem.asBytes(&old), 0);
    const names_off = old.shoff + @as(u64, old.shstrndx) * old.shentsize;
    const names = try record(Elf.Shdr, file, names_off);
    var bad_names = names;
    bad_names.offset = size - 1;
    try file.writePositionalAll(io, std.mem.asBytes(&bad_names), names_off);
    try expectError(error.InvalidBinary, elf.plan(a, io, file, size, spec));
    try file.writePositionalAll(io, std.mem.asBytes(&names), names_off);
    const off = old.phoff + old.phentsize;
    var first = try record(Elf.Phdr, file, off);
    try expect(first.type == .LOAD);
    first.memsz = first.filesz - 1;
    try file.writePositionalAll(io, std.mem.asBytes(&first), off);
    try expectError(error.InvalidBinary, elf.plan(a, io, file, size, spec));
    first.memsz = std.math.maxInt(u64);
    try file.writePositionalAll(io, std.mem.asBytes(&first), off);
    try expectError(error.AddressOverflow, elf.plan(a, io, file, size, spec));
}
