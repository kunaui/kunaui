const std = @import("std");
const mem = std.mem;
const elf = std.elf.Elf64;
const mach = std.macho;
const region = @import("arm_region.zig");
const reloc = @import("method_reloc.zig");
const compiler = @import("method_compile.zig");
const Target = reloc.Target;
const A = mem.Allocator;

fn part(data: []const u8, off: u64, len: u64) ![]const u8 {
    if (off > data.len or len > data.len - off) return error.InvalidObject;
    return data[@intCast(off)..][0..@intCast(len)];
}

fn record(comptime T: type, data: []const u8, offset: u64) !T {
    return mem.bytesToValue(T, (try part(data, offset, @sizeOf(T)))[0..@sizeOf(T)]);
}

fn symbolName(strings: []const u8, off: u32) ![]const u8 {
    if (off >= strings.len) return error.InvalidObject;
    const name = mem.sliceTo(strings[off..], 0);
    if (name.len == 0 or name.len == strings.len - off) return error.InvalidObject;
    return name;
}

const Section = struct {
    target: Target,
    start: u64,
    size: u64,

    fn at(s: Section, value: u64, addend: i64) !Target {
        const relative = @as(i128, value) - s.start + addend;
        if (relative < 0 or relative > s.size) return error.InvalidObject;
        return s.target.add(@intCast(relative));
    }
};

const Link = struct {
    a: A,
    symbols: []const compiler.Symbol,
    diagnostic: *compiler.Diagnostic,
    words: std.ArrayList(u32) = .empty,
    pool: std.ArrayList(u32) = .empty,
    data: std.ArrayList(u32) = .empty,
    imports: []const @import("segment.zig").Binding,
    arm64e: bool,
    pointers: std.ArrayList(reloc.Pointer) = .empty,
    refs: std.ArrayList(reloc.Ref) = .empty,
    calls: std.ArrayList(region.Call) = .empty,
    text_len: usize = 0,
    returns: bool = false,
    text_sections: std.StaticBitSet(512) = .empty,

    fn setText(l: *Link, bytes: []const u8, alignment: u64) !Target {
        if (bytes.len == 0 or bytes.len % 4 != 0 or alignment > 16 or !std.math.isPowerOfTwo(@max(4, alignment))) return error.InvalidObject;
        const start = mem.alignForward(usize, l.words.items.len * 4, @intCast(@max(4, alignment)));
        const end = std.math.add(usize, start, bytes.len) catch return error.MethodTooLong;
        if (end > region.max_words * 4) return error.MethodTooLong;
        const old = l.words.items.len;
        try l.words.resize(l.a, end / 4);
        @memset(l.words.items[old .. start / 4], region.nop);
        for (0..bytes.len / 4) |i| {
            l.words.items[start / 4 + i] = mem.readInt(u32, bytes[i * 4 ..][0..4], .little);
        }
        for (l.words.items[start / 4 .. end / 4]) |word| {
            if (word == 0xd65f03c0 or word == 0xd65f0bff or word == 0xd65f0fff) l.returns = true;
        }
        l.text_len = end;
        return .{ .location = .code, .value = start };
    }

    fn storage(l: *Link, writable: bool, size: u64, bytes: []const u8, alignment: u64) !Target {
        if (alignment > 16 or !std.math.isPowerOfTwo(@max(1, alignment))) return error.UnsupportedData;
        const dst = if (writable) &l.data else &l.pool;
        const old = dst.items.len;
        const off = mem.alignForward(usize, old * 4, @intCast(@max(4, alignment)));
        if (size > reloc.max_pool -| off) return error.MethodTooLong;
        try dst.resize(l.a, (off + @as(usize, @intCast(size)) + 3) / 4);
        @memset(dst.items[old..], 0);
        @memcpy(mem.sliceAsBytes(dst.items)[off..][0..bytes.len], bytes);
        return .{ .location = if (writable) .data else .pool, .value = off };
    }

    fn external(l: *Link, name: []const u8, addend: i64, call: bool) !Target {
        for (l.imports) |b| if (mem.eql(u8, name, b.symbol)) {
            if (addend != 0) return error.InvalidCallTarget;
            return .{ .location = .binding, .value = b.offset };
        };
        for (l.symbols) |sym| {
            if (!mem.eql(u8, name, sym.name)) continue;
            if (sym.ambiguous) {
                const d = l.diagnostic;
                const msg: []const u8 = std.fmt.bufPrint(&d.buf, "符号 {s} 对应多个地址，请为目标设置唯一名称。", .{name}) catch "";
                d.len = msg.len;
                return error.AmbiguousCall;
            }
            if (call and sym.kind == .data) return error.InvalidCallTarget;
            if (sym.kind == .function and sym.address % 4 != 0) return error.InvalidCallTarget;
            if (l.arm64e and sym.kind == .slot and (!call or sym.auth == null)) return error.UnknownPointerAuth;
            if (sym.kind == .slot and (addend != 0 or sym.address % 8 != 0)) return error.InvalidCallTarget;
            const target: Target = .{ .location = if (sym.kind == .slot) .slot else .image, .value = sym.address };
            return target.add(addend);
        }
        const d = l.diagnostic;
        const msg: []const u8 = std.fmt.bufPrint(&d.buf, "找不到{s} {s} 的地址。请检查当前映像的函数、全局变量和导入表。", .{ if (call) "函数" else "符号", name }) catch "";
        d.len = msg.len;
        return error.ExternalReference;
    }

    fn pointer(l: *Link, section: Section, off: u64, target: Target, auth: ?u19) !void {
        if (section.target.location != .data or section.size -| off < 8 or target.location == .slot) return error.UnsupportedData;
        const pos = section.target.value + off;
        if (pos % 8 != 0) return error.UnsupportedData;
        @memset(mem.sliceAsBytes(l.data.items)[pos..][0..8], 0);
        try l.pointers.append(l.a, .{ .offset = pos, .target = target, .auth = auth });
    }

    fn reference(l: *Link, index: usize, kind: reloc.Kind, target: Target) !void {
        try l.refs.append(l.a, .{ .index = index, .kind = kind, .target = target });
    }

    fn branch(l: *Link, i: usize, target: Target) !void {
        if (l.words.items[i] != 0x94000000) return error.ExternalReference;
        if (target.location == .code) {
            if (target.value >= l.text_len) return error.InvalidObject;
            l.words.items[i] = (try region.branch(i * 4, target.value)) | 0x80000000;
            return;
        }
        if (target.location == .pool or target.location == .data) return error.InvalidCallTarget;
        var call: region.Call = .{ .index = i, .target = target.value, .imported = target.location == .binding };
        if (target.location == .slot or call.imported) {
            const auth = @import("method_auth.zig");
            if (l.arm64e and !call.imported) {
                for (l.symbols) |sym| if (sym.kind == .slot and sym.address == target.value) {
                    call.auth = sym.auth;
                    break;
                };
                if (call.auth == null) return error.UnknownPointerAuth;
            }
            // 每个导入槽共用一个跳板，遵循 AAPCS64 的 IP0 临时寄存器约定。
            for (l.calls.items) |prev| {
                if (prev.target == target.value and prev.imported == call.imported and prev.stub != null) {
                    call.stub = prev.stub;
                    break;
                }
            }
            if (call.stub == null) {
                const first = l.words.items.len;
                const pattern = try auth.stub(if (!l.arm64e) auth.unsigned else call.auth orelse 0);
                if (first + pattern.len > region.max_words) return error.MethodTooLong;
                try l.words.appendSlice(l.a, pattern.words[0..pattern.len]);
                try l.reference(first, .page, target);
                try l.reference(first + 1, if (pattern.address) .offset else .got, target);
                call.stub = first;
            }
        }
        try l.calls.append(l.a, call);
    }
};

fn elfSection(data: []const u8, h: elf.Ehdr, i: usize) !elf.Shdr {
    if (i >= h.shnum) return error.InvalidObject;
    return record(elf.Shdr, data, h.shoff +| i * h.shentsize);
}

fn readElf(data: []const u8, l: *Link) !void {
    const h = try record(elf.Ehdr, data, 0);
    if (!mem.eql(u8, &h.ident.magic, "\x7fELF") or h.machine != .AARCH64 or h.type != .REL or h.shentsize != @sizeOf(elf.Shdr) or h.shnum > 512) return error.InvalidObject;
    const sections = try l.a.alloc(?Section, h.shnum);
    @memset(sections, null);
    var relocations: std.ArrayList(elf.Shdr) = .empty;
    for (sections, 0..) |*section, i| {
        const s = try elfSection(data, h, i);
        if (s.size == 0) continue;
        if (s.type == .REL) return error.ExternalReference;
        if (s.type == .RELA) {
            try relocations.append(l.a, s);
            continue;
        }
        if (!s.flags.shf.ALLOC or s.type == .NOTE) continue;
        if ((s.type != .PROGBITS and s.type != .NOBITS) or s.flags.shf.TLS or (s.flags.shf.WRITE and s.flags.shf.EXECINSTR)) return error.UnsupportedData;
        const bytes = if (s.type == .NOBITS) "" else try part(data, s.offset, s.size);
        const target: Target = if (s.flags.shf.EXECINSTR) blk: {
            if (i >= l.text_sections.capacity()) return error.InvalidObject;
            l.text_sections.set(i);
            break :blk try l.setText(bytes, s.addralign);
        } else try l.storage(s.flags.shf.WRITE, s.size, bytes, s.addralign);
        section.* = .{ .target = target, .start = s.addr, .size = s.size };
    }
    for (relocations.items) |rel| {
        if (rel.info >= sections.len or rel.entsize != @sizeOf(elf.Rela) or rel.size % rel.entsize != 0) return error.ExternalReference;
        const destination = sections[rel.info] orelse return error.UnsupportedData;
        const tab = try elfSection(data, h, rel.link);
        if (tab.type != .SYMTAB or tab.entsize != @sizeOf(elf.Sym)) return error.InvalidObject;
        const strings = try elfSection(data, h, tab.link);
        const entries = try part(data, rel.offset, rel.size);
        const symbols = try part(data, tab.offset, tab.size);
        for (0..entries.len / @sizeOf(elf.Rela)) |i| {
            const r = try record(elf.Rela, entries, i * @sizeOf(elf.Rela));
            if (r.offset >= destination.size or r.offset % 4 != 0) return error.InvalidObject;
            if (!l.text_sections.isSet(@intCast(rel.info)) and r.info.type != 257) return error.UnsupportedData;
            const sym = try record(elf.Sym, symbols, @as(u64, r.info.sym) * @sizeOf(elf.Sym));
            const call = r.info.type == 283; // R_AARCH64_CALL26
            if (call and r.addend != 0) return error.ExternalReference;
            const target = if (sym.shndx == 0) blk: {
                if (sym.info.bind != .GLOBAL) return error.ExternalReference;
                const name = try symbolName(try part(data, strings.offset, strings.size), sym.name);
                break :blk try l.external(name, r.addend, call);
            } else blk: {
                if (sym.shndx >= sections.len) return error.ExternalReference;
                const section = sections[sym.shndx] orelse return error.InvalidObject;
                break :blk try section.at(sym.value, r.addend);
            };
            if (!l.text_sections.isSet(@intCast(rel.info))) {
                try l.pointer(destination, r.offset, target, null);
                continue;
            }
            const index: usize = @intCast(destination.target.value / 4 + r.offset / 4);
            if (call) {
                try l.branch(index, target);
                continue;
            }
            const kind: reloc.Kind = switch (r.info.type) {
                273 => .literal,
                274 => .adr,
                275, 276, 311 => .page,
                277, 278, 284, 285, 286, 299 => .offset,
                312 => .got,
                else => return error.ExternalReference,
            };
            try l.reference(index, kind, target);
        }
    }
}

fn readMach(data: []const u8, l: *Link) !void {
    const h = try record(mach.mach_header_64, data, 0);
    if (h.magic != mach.MH_MAGIC_64 or h.cputype != mach.CPU_TYPE_ARM64 or h.filetype != mach.MH_OBJECT) return error.InvalidObject;
    var offset: u64 = @sizeOf(mach.mach_header_64);
    var symtab: ?mach.symtab_command = null;
    var relocations: std.ArrayList(struct { s: mach.section_64, dest: Section }) = .empty;
    var sections: std.ArrayList(?Section) = .empty;
    try sections.append(l.a, null);
    for (0..h.ncmds) |_| {
        const cmd = try record(mach.load_command, data, offset);
        const payload = try part(data, offset, cmd.cmdsize);
        if (cmd.cmdsize < 8) return error.InvalidObject;
        offset += cmd.cmdsize;
        if (cmd.cmd == .SYMTAB) symtab = try record(mach.symtab_command, payload, 0);
        if (cmd.cmd != .SEGMENT_64) continue;
        const seg = try record(mach.segment_command_64, payload, 0);
        for (0..seg.nsects) |i| {
            const s = try record(mach.section_64, payload, @sizeOf(mach.segment_command_64) + i * @sizeOf(mach.section_64));
            try sections.append(l.a, null);
            if (s.size == 0) continue;
            const name = mem.sliceTo(&s.sectname, 0);
            const writable = mem.eql(u8, s.segName(), "__DATA") or mem.eql(u8, s.segName(), "__DATA_CONST");
            if (writable) {
                if (!mem.eql(u8, name, "__data") and !mem.eql(u8, name, "__bss") and !mem.eql(u8, name, "__common") and !mem.eql(u8, name, "__const")) return error.UnsupportedData;
            } else if (!mem.eql(u8, s.segName(), "__TEXT")) return error.UnsupportedData;
            const bytes = if (s.isZerofill()) "" else try part(data, s.offset, s.size);
            const target: Target = if (mem.eql(u8, name, "__text")) blk: {
                break :blk try l.setText(bytes, @as(u64, 1) << @intCast(s.@"align"));
            } else blk: {
                if (s.@"align" > 4) return error.UnsupportedData;
                break :blk try l.storage(writable, s.size, bytes, @as(u64, 1) << @intCast(s.@"align"));
            };
            const dest: Section = .{ .target = target, .start = s.addr, .size = s.size };
            sections.items[sections.items.len - 1] = dest;
            if (s.nreloc != 0) try relocations.append(l.a, .{ .s = s, .dest = dest });
        }
    }
    for (relocations.items) |item| {
        const s = item.s;
        const pointer = item.dest.target.location != .code;
        const tab = symtab orelse return error.InvalidObject;
        var extra: ?struct { off: i32, n: i24 } = null;
        for (0..s.nreloc) |i| {
            const r = try record(mach.relocation_info, data, s.reloff + i * 8);
            if (r.r_address < 0 or r.r_address & 3 != 0 or r.r_length != @as(u2, if (pointer) 3 else 2)) return error.InvalidObject;
            const off: usize = @intCast(r.r_address);
            const index: usize = @intCast(item.dest.target.value / 4 + @as(u64, @intCast(r.r_address)) / 4);
            if (off >= s.size) return error.InvalidObject;
            if (pointer and (r.r_pcrel != 0 or (r.r_type != 0 and r.r_type != 11) or s.size - off < 8)) return error.UnsupportedData;
            if (r.r_type == 10) {
                if (extra != null or r.r_extern != 0) return error.InvalidObject;
                extra = .{ .off = r.r_address, .n = @bitCast(r.r_symbolnum) };
                continue;
            }
            var addend: i64 = if (extra) |e| if (e.off == r.r_address) e.n else return error.InvalidObject else 0;
            var auth: ?u19 = null;
            if (pointer) {
                const raw = try record(u64, data, @as(u64, s.offset) + off);
                if (r.r_type == 11) {
                    if (!l.arm64e or raw >> 51 != 0x1000) return error.UnsupportedData;
                    auth = @truncate(raw >> 32);
                    addend = @as(i32, @bitCast(@as(u32, @truncate(raw))));
                } else addend = @bitCast(raw);
            }
            extra = null;
            if (r.r_extern != 1 or r.r_symbolnum >= tab.nsyms) return error.ExternalReference;
            const sym = try record(mach.nlist_64, data, tab.symoff + @as(u64, r.r_symbolnum) * @sizeOf(mach.nlist_64));
            const target = switch (sym.n_type.bits.type) {
                .undf => blk: {
                    const name = try symbolName(try part(data, tab.stroff, tab.strsize), sym.n_strx);
                    if (name[0] != '_' or !sym.n_type.bits.ext) return error.InvalidObject;
                    break :blk try l.external(name[1..], addend, r.r_type == 2);
                },
                .sect => blk: {
                    if (sym.n_sect >= sections.items.len) return error.InvalidObject;
                    const section = sections.items[sym.n_sect] orelse return error.InvalidObject;
                    break :blk try section.at(sym.n_value, addend);
                },
                else => return error.ExternalReference,
            };
            if (pointer) {
                try l.pointer(item.dest, off, target, auth);
                continue;
            }
            switch (r.r_type) {
                2 => if (r.r_pcrel == 1 and addend == 0) try l.branch(index, target) else return error.ExternalReference,
                3, 5 => try l.reference(index, .page, target),
                4 => try l.reference(index, .offset, target),
                6 => try l.reference(index, .got, target),
                else => return error.ExternalReference,
            }
        }
        if (extra != null) return error.InvalidObject;
    }
}

fn earlier(_: void, l: reloc.Pointer, r: reloc.Pointer) bool {
    return l.offset < r.offset;
}

pub fn link(a: A, obj: []const u8, assembly: []const u8, req: compiler.Request, diag: *compiler.Diagnostic) !compiler.Result {
    const tls = @import("method_tls.zig");
    const runtime = try tls.detect(req.code, req.ios);
    const imports = try tls.bindings(a, req.code, 0, runtime);
    var l: Link = .{ .a = a, .symbols = req.symbols, .diagnostic = diag, .imports = imports, .arm64e = req.arm64e };
    if (imports.len != 0) _ = try l.storage(true, imports.len * 8, "", 8);
    if (req.ios) try readMach(obj, &l) else try readElf(obj, &l);
    if (l.text_len == 0 or !l.returns) return if (l.text_len == 0) error.InvalidObject else error.NoReturn;
    mem.sortUnstable(reloc.Pointer, l.pointers.items, {}, earlier);
    return .{ .words = l.words.items, .assembly = assembly, .tls = runtime, .pointers = l.pointers.items, .calls = l.calls.items, .refs = l.refs.items, .pool = l.pool.items, .data = l.data.items, .imports = @intCast(imports.len) };
}
