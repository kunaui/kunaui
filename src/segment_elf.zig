const std = @import("std");
const seg = @import("segment.zig");
const Elf = std.elf.Elf64;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Input = struct {
    io: Io,
    file: Io.File,
    size: u64,

    fn check(in: Input, off: u64, len: u64) !void {
        if (off > in.size or len > in.size - off) return error.InvalidBinary;
    }

    fn read(in: Input, off: u64, bytes: []u8) !void {
        try in.check(off, bytes.len);
        if (try in.file.readPositionalAll(in.io, bytes, off) != bytes.len) return error.InvalidBinary;
    }
};

fn add(x: u64, y: u64) !u64 {
    return std.math.add(u64, x, y) catch error.AddressOverflow;
}

fn aligned(x: u64, page: u64) !u64 {
    return (try add(x, page - 1)) & ~(page - 1);
}

fn load(offset: u64, address: u64, size: u64, page: u64, writable: bool) Elf.Phdr {
    return .{
        .type = .LOAD,
        .flags = .{ .R = true, .W = writable },
        .offset = offset,
        .vaddr = address,
        .paddr = address,
        .filesz = size,
        .memsz = size,
        .@"align" = page,
    };
}

const Sections = struct {
    headers: []Elf.Shdr,
    names: []u8,
};

// 保留原节号和字符串偏移，避免破坏符号、重定位及动态链接信息。
fn sections(a: Allocator, in: Input, h: *Elf.Ehdr, name: []const u8) !Sections {
    if (h.shnum == 0) {
        if (h.shoff != 0) return error.UnsupportedFormat; // 扩展节号
        if (h.shstrndx != 0) return error.InvalidBinary;
    } else {
        if (h.shnum >= 0xff00 or h.shstrndx == 0xffff) return error.UnsupportedFormat;
        if (h.shentsize != @sizeOf(Elf.Shdr) or h.shoff < h.ehsize or h.shstrndx >= h.shnum) return error.InvalidBinary;
    }
    const count: usize = @max(1, h.shnum);
    const sh = try a.alloc(Elf.Shdr, count + 2);
    if (h.shnum == 0) {
        @memset(std.mem.asBytes(&sh[0]), 0);
    } else {
        const bytes = std.mem.sliceAsBytes(sh[0..count]);
        try in.read(h.shoff, bytes);
        const phend = h.phoff + @as(u64, h.phnum) * h.phentsize;
        if (h.shoff < phend and h.phoff < h.shoff + bytes.len) return error.InvalidBinary;
        if (sh[0].type != .NULL) return error.InvalidBinary;
    }
    for (sh[1..count]) |s| {
        if (s.type != .NOBITS and s.type != .NULL) try in.check(s.offset, s.size);
    }

    const old = sh[h.shstrndx];
    const has_names = h.shstrndx != 0;
    if (has_names) {
        if (old.type != .STRTAB or old.size == 0) return error.InvalidBinary;
        if (old.flags.shf.COMPRESSED or old.size > 64 * 1024 * 1024) return error.UnsupportedFormat;
    }
    // 已映射的字符串表可能还被动态链接器使用，不能移动。
    const new_table = !has_names or old.flags.shf.ALLOC;
    const total = count + 1 + @as(usize, @intFromBool(new_table));
    if (total >= 0xff00) return error.NoHeaderSpace;
    const prefix: usize = if (has_names) @intCast(old.size) else 1;
    const table_name = ".shstrtab\x00";
    const name_index = prefix + (if (new_table) table_name.len else @as(usize, 0));
    const names = try a.alloc(u8, name_index + name.len + 1);
    if (has_names) {
        try in.read(old.offset, names[0..prefix]);
        if (names[0] != 0 or names[prefix - 1] != 0) return error.InvalidBinary;
    } else names[0] = 0;
    for (sh[0..count]) |s| {
        if (s.name >= prefix) return error.InvalidBinary;
        const tail = names[s.name..prefix];
        if (tail.len > name.len and tail[name.len] == 0 and std.mem.eql(u8, tail[0..name.len], name)) return error.DuplicateSegment;
    }
    if (new_table) {
        @memcpy(names[prefix..name_index], table_name);
        h.shstrndx = @intCast(count);
        @memset(std.mem.asBytes(&sh[count]), 0);
        sh[count].name = @intCast(prefix);
        sh[count].type = .STRTAB;
    }
    @memcpy(names[name_index..][0..name.len], name);
    names[names.len - 1] = 0;
    sh[h.shstrndx].size = names.len;
    sh[h.shstrndx].addralign = 1;
    const data = &sh[total - 1];
    @memset(std.mem.asBytes(data), 0);
    data.type = .PROGBITS;
    data.name = @intCast(name_index);
    h.shentsize = @sizeOf(Elf.Shdr);
    h.shnum = @intCast(total);
    return .{ .headers = sh[0..total], .names = names };
}

pub fn plan(a: Allocator, io: Io, file: Io.File, size: u64, spec: seg.Spec) !seg.Plan {
    if (@import("builtin").cpu.arch.endian() != .little) return error.UnsupportedFormat;
    const in: Input = .{ .io = io, .file = file, .size = size };
    const h = try a.create(Elf.Ehdr);
    try in.read(0, std.mem.asBytes(h));
    if (!std.mem.eql(u8, &h.ident.magic, std.elf.MAGIC)) return error.InvalidBinary;
    if (h.ident.class != .@"64" or h.ident.data != .@"2LSB" or
        (h.machine != .AARCH64 and h.machine != .X86_64) or
        (h.type != .DYN and h.type != .EXEC)) return error.UnsupportedFormat;
    if (h.ident.version != 1 or h.version != 1 or h.ehsize != @sizeOf(Elf.Ehdr) or
        h.phoff < h.ehsize or h.phentsize != @sizeOf(Elf.Phdr) or h.phnum == 0) return error.InvalidBinary;
    if (spec.executable and h.machine != .AARCH64) return error.UnsupportedFormat;
    if (h.phnum == 0xffff) return error.UnsupportedFormat;

    // 表前预留一个 PT_PHDR，表尾分别映射只读程序头和独立数据页。
    const n: usize = h.phnum;
    if (n * @sizeOf(Elf.Phdr) > 65536) return error.NoHeaderSpace;
    const rw = spec.data_size != 0;
    const dynamic = spec.bindings.len != 0 or spec.pointers.len != 0;
    const additional: usize = @as(usize, @intFromBool(rw)) + @as(usize, @intFromBool(dynamic));
    const storage = try a.alloc(Elf.Phdr, n + 3 + additional);
    const original = storage[1..][0..n];
    try in.read(h.phoff, std.mem.sliceAsBytes(original));
    var phdr: ?*Elf.Phdr = null;
    var last_load: ?u64 = null;
    var end: u64 = 0;
    var page: u64 = if (h.machine == .AARCH64) 65536 else 4096;
    for (original) |*p| {
        if (p.type == .NULL) continue;
        if (p.filesz != 0) try in.check(p.offset, p.filesz);
        if (p.type == .PHDR) {
            if (phdr != null or last_load != null or p.offset != h.phoff) return error.InvalidBinary;
            if (p.filesz != n * @sizeOf(Elf.Phdr) or p.memsz < p.filesz) return error.InvalidBinary;
            phdr = p;
        }
        if (p.type != .LOAD) continue;
        if (p.filesz > p.memsz or p.vaddr < (last_load orelse 0)) return error.InvalidBinary;
        const alignment = p.@"align";
        if (alignment > 1 and (!std.math.isPowerOfTwo(alignment) or p.offset % alignment != p.vaddr % alignment)) return error.InvalidBinary;
        page = @max(page, @min(65536, alignment));
        last_load = p.vaddr;
        end = @max(end, try add(p.vaddr, p.memsz));
    }
    if (last_load == null or end == 0) return error.InvalidBinary;
    const table = if (phdr == null) storage else storage[1..];
    const phbytes = std.mem.sliceAsBytes(table);
    if (phbytes.len > 65536) return error.NoHeaderSpace;
    var sh = try sections(a, in, h, spec.name);
    const rx_index = sh.headers.len - 1;
    if (rw) {
        if (h.shnum >= 0xfeff) return error.NoHeaderSpace;
        for (sh.headers) |s| if (std.mem.eql(u8, std.mem.sliceTo(sh.names[s.name..], 0), seg.data_name)) return error.DuplicateSegment;
        sh.headers = try a.realloc(sh.headers, sh.headers.len + 1);
        const data = &sh.headers[rx_index + 1];
        @memset(std.mem.asBytes(data), 0);
        data.name = @intCast(sh.names.len);
        data.type = .PROGBITS;
        data.flags.shf.ALLOC = true;
        data.flags.shf.WRITE = true;
        data.size = spec.data_size;
        data.addralign = page;
        sh.names = try std.mem.concat(a, u8, &.{ sh.names, seg.data_name ++ "\x00" });
        sh.headers[h.shstrndx].size = sh.names.len;
        h.shnum += 1;
    }
    const shbytes = std.mem.sliceAsBytes(sh.headers);
    const rela_name = ".rela.dyn\x00";
    const reserved: usize = if (dynamic) @sizeOf(Elf.Shdr) + rela_name.len else 0;

    // 原表后常紧接 NOTE 等内容，整表移至文件尾，保留所有原映射。
    h.phoff = try aligned(size, page);
    h.phnum = @intCast(table.len);
    const phaddr = try aligned(end, page);
    const metadata = load(h.phoff, phaddr, phbytes.len, page, false);
    const rx = table.len - 1 - additional;
    table[rx - 1] = metadata;
    const descriptor = phdr orelse &table[0];
    descriptor.* = metadata;
    descriptor.type = .PHDR;
    descriptor.@"align" = 8;
    h.shoff = try add(h.phoff, phbytes.len);
    const names_off = try add(h.shoff, shbytes.len);
    sh.headers[h.shstrndx].offset = names_off;
    const offset = try aligned(try add(names_off, sh.names.len + reserved), page);
    const address = try aligned(try add(phaddr, phbytes.len), page);
    _ = try aligned(try add(address, spec.size), page);
    table[rx] = load(offset, address, spec.size, page, spec.writable);
    table[rx].flags.X = spec.executable;
    const data = &sh.headers[rx_index];
    data.flags.shf.ALLOC = true;
    data.flags.shf.WRITE = spec.writable;
    data.flags.shf.EXECINSTR = spec.executable;
    data.addr = address;
    data.offset = offset;
    data.size = spec.size;
    data.addralign = page;

    var end_file = try add(offset, spec.size);
    const writes = try a.alloc(seg.Write, if (dynamic) 6 else 4);
    var plan_out: seg.Plan = .{ .address = address, .offset = offset, .writes = writes, .file_size = undefined };
    if (rw) {
        const section = &sh.headers[rx_index + 1];
        section.addr = try aligned(try add(address, spec.size), page);
        section.offset = try aligned(end_file, page);
        _ = try add(section.addr, spec.data_size);
        plan_out.data_address = section.addr;
        plan_out.data_offset = section.offset;
        table[rx + 1] = load(section.offset, section.addr, spec.data_size, page, true);
        end_file = try add(section.offset, spec.data_size);
        if (dynamic) {
            var appended = std.mem.zeroes(Elf.Shdr);
            end_file = try @import("method_elf.zig").bind(a, io, file, size, original, sh.headers, spec, table[rx].vaddr, &table[rx + 1], &table[rx + 2], writes[4..], &appended);
            if (appended.type == .RELA) {
                if (h.shnum >= 0xfeff) return error.NoHeaderSpace;
                appended.name = @intCast(sh.names.len);
                sh.headers = try a.realloc(sh.headers, sh.headers.len + 1);
                sh.headers[h.shnum] = appended;
                h.shnum += 1;
                sh.names = try std.mem.concat(a, u8, &.{ sh.names, rela_name });
                sh.headers[h.shstrndx].size = sh.names.len;
                sh.headers[h.shstrndx].offset += @sizeOf(Elf.Shdr);
            }
        }
    }
    writes[0] = .{ .offset = 0, .bytes = std.mem.asBytes(h) };
    writes[1] = .{ .offset = h.phoff, .bytes = phbytes };
    writes[2] = .{ .offset = h.shoff, .bytes = std.mem.sliceAsBytes(sh.headers) };
    writes[3] = .{ .offset = sh.headers[h.shstrndx].offset, .bytes = sh.names };
    plan_out.file_size = end_file;
    return plan_out;
}
