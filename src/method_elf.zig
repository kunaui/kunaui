const std = @import("std");
const seg = @import("segment.zig");
const E = std.elf.Elf64;
const mem = std.mem;
const Dyn = extern struct { tag: u64, value: u64 };
const Symbol = extern struct { name: u32, info: u8 = 0x10, other: u8 = 0, section: u16 = 0, value: u64 = 0, size: u64 = 0 };
const Rela = extern struct { offset: u64, info: u64, addend: i64 = 0 };
const A = mem.Allocator;
const List = std.ArrayList(u8);

fn get(entries: []Dyn, tag: u64) ?*u64 {
    for (entries) |*entry| if (entry.tag == tag) return &entry.value;
    return null;
}
fn need(entries: []Dyn, tag: u64) !*u64 {
    return get(entries, tag) orelse error.UnsupportedLinker;
}
fn put(a: A, list: *std.ArrayList(Dyn), tag: u64, val: u64) !void {
    if (get(list.items, tag)) |v| v.* = val else try list.append(a, .{ .tag = tag, .value = val });
}
fn find(sections: []E.Shdr, address: u64, kind: u32) !*E.Shdr {
    for (sections) |*s| if (s.addr == address and @backingInt(s.type) == kind and s.flags.shf.ALLOC) return s;
    return error.UnsupportedLinker;
}
const Image = struct {
    a: A,
    io: std.Io,
    file: std.Io.File,
    size: u64,
    fn read(im: Image, s: *E.Shdr) !List {
        if (s.size > 32 * 1024 * 1024 or s.size > im.size -| s.offset) return error.UnsupportedLinker;
        return .fromOwnedSlice(try seg.read(im.a, im.io, im.file, s.offset, s.size));
    }
};
const Tables = struct {
    a: A,
    base: *E.Phdr,
    bytes: List = .empty,
    fn move(t: *Tables, s: *E.Shdr, buf: []const u8) !u64 {
        while (t.bytes.items.len % 8 != 0) try t.bytes.append(t.a, 0);
        const addr = try std.math.add(u64, t.base.vaddr, t.bytes.items.len);
        s.addr = addr;
        s.offset = t.base.offset + t.bytes.items.len;
        s.size = buf.len;
        try t.bytes.appendSlice(t.a, buf);
        return addr;
    }
};
fn appendString(a: A, table: *List, s: []const u8) !u32 {
    const pos: u32 = @intCast(table.items.len);
    try table.appendSlice(a, s);
    try table.append(a, 0);
    return pos;
}

// 保留所有已有符号编号，追加未定义的全局符号，不将它们加入导出哈希桶。
pub fn bind(a: A, io: std.Io, file: std.Io.File, size: u64, original: []E.Phdr, sections: []E.Shdr, spec: seg.Spec, rx: u64, rw: *E.Phdr, ro: *E.Phdr, writes: []seg.Write, appended: *E.Shdr) !u64 {
    const bindings = spec.bindings;
    const im: Image = .{ .a = a, .io = io, .file = file, .size = size };
    const dyn = for (original) |*p| {
        if (p.type == .DYNAMIC) break p;
    } else return error.UnsupportedLinker;
    const dynamic = try find(sections, dyn.vaddr, 6);
    if (dynamic.offset != dyn.offset or dyn.filesz != dynamic.size or dyn.filesz > 1024 * 1024 or dyn.filesz % 16 != 0) return error.UnsupportedLinker;
    var list: std.ArrayList(Dyn) = .empty;
    const orig = try im.read(dynamic);
    for (mem.bytesAsSlice(Dyn, orig.items)) |entry| {
        if (entry.tag == 0) break;
        try list.append(a, entry);
    } else return error.InvalidBinary;
    if ((try need(list.items, 11)).* != 24 or get(list.items, 17) != null) return error.UnsupportedLinker;
    const strings = try find(sections, (try need(list.items, 5)).*, 3);
    const symbols = try find(sections, (try need(list.items, 6)).*, 11);
    if (symbols.entsize != 24 or symbols.size % 24 != 0 or strings.size != (try need(list.items, 10)).*) return error.UnsupportedLinker;
    const count = symbols.size / 24;
    var names = try im.read(strings);
    var syms = try im.read(symbols);
    const rela = if (get(list.items, 7)) |ptr| try find(sections, ptr.*, 4) else null;
    if (rela) |r| if (r.size != (try need(list.items, 8)).* or r.size % 24 != 0 or (try need(list.items, 9)).* != 24) return error.UnsupportedLinker;
    var rels: List = if (rela) |s| try im.read(s) else .empty;
    var libs: std.StringHashMapUnmanaged(void) = .empty;
    for (list.items) |item| if (item.tag == 1) {
        if (item.value >= strings.size) return error.InvalidBinary;
        // 使用原文件中的名字副本，避免后续扩容使键失效。
        try libs.put(a, try a.dupe(u8, mem.sliceTo(names.items[item.value..], 0)), {});
    };
    for (spec.pointers) |p| {
        if (p.auth != null) return error.UnsupportedData;
        const r: Rela = .{ .offset = rw.vaddr + p.offset, .info = 1027, .addend = @bitCast(try p.address(rx, rw.vaddr)) };
        try rels.appendSlice(a, mem.asBytes(&r));
    }
    for (bindings, 0..) |b, i| {
        if (!(try libs.getOrPut(a, b.library)).found_existing) try list.append(a, .{ .tag = 1, .value = try appendString(a, &names, b.library) });
        const sym: Symbol = .{ .name = try appendString(a, &names, b.symbol) };
        try syms.appendSlice(a, mem.asBytes(&sym));
        const r: Rela = .{ .offset = rw.vaddr + b.offset, .info = ((count + i) << 32) | 1025 };
        try rels.appendSlice(a, mem.asBytes(&r));
    }
    try put(a, &list, 7, 0);
    try put(a, &list, 8, rels.items.len);
    try put(a, &list, 9, 24);
    try list.append(a, .{ .tag = 0, .value = 0 });
    const delta = mem.alignForward(u64, rw.filesz, 8);
    const bytes = mem.sliceAsBytes(list.items);
    dyn.offset = rw.offset + delta;
    dyn.vaddr = try std.math.add(u64, rw.vaddr, delta);
    dyn.paddr = dyn.vaddr;
    dyn.filesz = bytes.len;
    dyn.memsz = bytes.len;
    dyn.@"align" = 8;
    dynamic.offset = dyn.offset;
    dynamic.addr = dyn.vaddr;
    dynamic.size = bytes.len;
    rw.filesz = delta + bytes.len;
    rw.memsz = rw.filesz;
    const span = mem.alignForward(u64, rw.filesz, rw.@"align");
    ro.* = rw.*;
    ro.offset += span;
    ro.vaddr = try std.math.add(u64, rw.vaddr, span);
    ro.paddr = ro.vaddr;
    ro.flags.W = false;
    var tables: Tables = .{ .a = a, .base = ro };
    (try need(list.items, 5)).* = try tables.move(strings, names.items);
    (try need(list.items, 10)).* = names.items.len;
    (try need(list.items, 6)).* = try tables.move(symbols, syms.items);
    if (rela == null) {
        appended.type = .RELA;
        appended.flags.shf.ALLOC = true;
        appended.addralign = 8;
        appended.entsize = @sizeOf(Rela);
        appended.link = @intCast((@intFromPtr(symbols) - @intFromPtr(sections.ptr)) / @sizeOf(E.Shdr));
    }
    (try need(list.items, 7)).* = try tables.move(rela orelse appended, rels.items);
    if (get(list.items, 0x6ffffff0)) |ptr| {
        const versions = try find(sections, ptr.*, 0x6fffffff);
        if (versions.size != count * 2) return error.UnsupportedLinker;
        var v = try im.read(versions);
        for (bindings) |_| try v.appendSlice(a, &.{ 1, 0 });
        ptr.* = try tables.move(versions, v.items);
    }
    if (get(list.items, 4)) |ptr| {
        const hash = try find(sections, ptr.*, 5);
        var h = try im.read(hash);
        if (h.items.len < 8 or mem.readInt(u32, h.items[4..8], .little) != count or h.items.len != (2 + count + mem.readInt(u32, h.items[0..4], .little)) * 4) return error.UnsupportedLinker;
        mem.writeInt(u32, h.items[4..8], @intCast(count + bindings.len), .little);
        try h.appendNTimes(a, 0, bindings.len * 4);
        ptr.* = try tables.move(hash, h.items);
    }
    ro.filesz = tables.bytes.items.len;
    ro.memsz = ro.filesz;
    _ = try std.math.add(u64, ro.vaddr, ro.memsz);
    writes[0] = .{ .offset = dyn.offset, .bytes = bytes };
    writes[1] = .{ .offset = ro.offset, .bytes = tables.bytes.items };
    return ro.offset + ro.filesz;
}
