const std = @import("std");
const seg = @import("segment.zig");
const m = std.macho;
const Header = m.mach_header_64;
const Segment = m.segment_command_64;
const Section = m.section_64;
const header_size = @sizeOf(Header);
const extra = @sizeOf(Segment) + @sizeOf(Section);
const chain_growth = 16; // 保留后续表和签名的对齐。
const zeros: [16384]u8 = @splat(0);

fn value(comptime T: type, bytes: []const u8) T {
    return std.mem.bytesToValue(T, bytes[0..@sizeOf(T)]);
}

fn field(comptime T: type, bytes: []u8) *align(1) T {
    return std.mem.bytesAsValue(T, bytes[0..@sizeOf(T)]);
}

fn add(x: u64, y: u64) !u64 {
    return std.math.add(u64, x, y) catch error.AddressOverflow;
}

fn aligned(x: u64, page: u64) !u64 {
    return (try add(x, page - 1)) & ~(page - 1);
}

fn small(x: u64) !u32 {
    return std.math.cast(u32, x) orelse error.AddressOverflow;
}

fn command(bytes: []u8) ![]u8 {
    if (bytes.len < @sizeOf(m.load_command)) return error.InvalidBinary;
    const len = value(m.load_command, bytes).cmdsize;
    if (len < 8 or len % 8 != 0 or len > bytes.len) return error.InvalidBinary;
    return bytes[0..len];
}

const Layout = struct {
    vm_end: u64 = 0,
    file_end: u64 = 0,
    text_end: u64 = 0,
    text_base: u64 = 0,
    text_used: u64 = 0,
    rx: bool = false,
    first_section: ?u64 = null,
    segments: u32 = 0,
    link_at: ?usize = null,
    chains: ?[]u8 = null,

    fn inspect(layout: *Layout, cmd: []u8, at: usize, size: u64, name: []const u8) !void {
        if (cmd.len < @sizeOf(Segment)) return error.InvalidBinary;
        const s = value(Segment, cmd);
        if (cmd.len != @sizeOf(Segment) + @as(u64, s.nsects) * @sizeOf(Section)) return error.InvalidBinary;
        if (std.mem.eql(u8, s.segName(), name)) return error.DuplicateSegment;
        if (layout.link_at != null) return error.UnsupportedFormat;
        if (s.filesize > s.vmsize or s.fileoff > size or s.filesize > size - s.fileoff) return error.InvalidBinary;
        if (s.vmaddr < layout.vm_end or (s.filesize != 0 and s.fileoff < layout.file_end)) return error.InvalidBinary;
        layout.vm_end = try add(s.vmaddr, s.vmsize);
        if (s.filesize != 0) layout.file_end = s.fileoff + s.filesize;
        layout.segments += 1;
        if (std.mem.eql(u8, s.segName(), "__LINKEDIT")) {
            // 不移动尾随私有数据，也不把任意大的符号表读入内存。
            if (s.nsects != 0 or s.fileoff + s.filesize != size or s.filesize > 64 * 1024 * 1024) return error.UnsupportedFormat;
            layout.link_at = at;
            return;
        }
        const text = std.mem.eql(u8, s.segName(), "__TEXT");
        if (text) {
            if (s.fileoff != 0 or layout.text_end != 0) return error.UnsupportedFormat;
            layout.text_end = s.filesize;
            layout.text_base = s.vmaddr;
            layout.rx = s.initprot.EXEC and s.initprot.READ and !s.initprot.WRITE;
        }
        for (0..s.nsects) |i| {
            const sec = value(Section, cmd[@sizeOf(Segment) + i * @sizeOf(Section) ..]);
            if (sec.addr < s.vmaddr or try add(sec.addr, sec.size) > layout.vm_end) return error.InvalidBinary;
            if (text) layout.text_used = @max(layout.text_used, sec.addr - s.vmaddr + sec.size);
            if (sec.isZerofill()) continue;
            if (sec.offset < s.fileoff or sec.offset > layout.file_end or sec.size > layout.file_end - sec.offset) return error.InvalidBinary;
            if (sec.addr - s.vmaddr != sec.offset - s.fileoff) return error.InvalidBinary;
            if (text) layout.first_section = @min(layout.first_section orelse sec.offset, sec.offset);
        }
    }
};

fn inspectCommands(cmds: []u8, count: u32, size: u64, name: []const u8) !Layout {
    var layout: Layout = .{};
    var at: usize = 0;
    for (0..count) |_| {
        const cmd = try command(cmds[at..]);
        switch (value(m.LC, cmd)) {
            .SEGMENT_64 => try layout.inspect(cmd, at, size, name),
            .DYLD_CHAINED_FIXUPS => {
                if (cmd.len != 16 or layout.chains != null) return error.InvalidBinary;
                layout.chains = cmd;
            },
            else => {},
        }
        at += cmd.len;
    }
    if (at != cmds.len) return error.InvalidBinary;
    // 全零也可能是代码或数据，必须有文件节边界证明这里是头部填充。
    if (header_size + cmds.len > (layout.first_section orelse return error.NoHeaderSpace)) return error.InvalidBinary;
    return layout;
}

// __LINKEDIT 始终位于末尾。原有段和节的序号保持不变，只有它的段号加一。
const Move = struct {
    start: u64,
    end: u64,
    span: u64,
    cut: ?u64 = null,
    growth: u64 = 0,
    added: u32 = 1,
    header_growth: usize = extra,

    fn range(self: Move, offset: u64, len: u64) !void {
        if (offset < self.start or offset > self.end or len > self.end - offset) return error.InvalidBinary;
    }

    fn stream(self: Move, bytes: []const u8, pair: []u8) ![]const u8 {
        const len = value(u32, pair[4..]);
        const first = if (len == 0) self.start else value(u32, pair);
        try self.range(first, len);
        @memset(pair, 0);
        return bytes[first - self.start ..][0..len];
    }

    fn adjust(self: Move, pair: []u8, unit: u32) !void {
        const offset = field(u32, pair);
        const len = @as(u64, value(u32, pair[4..])) * unit;
        if (offset.* == 0 and len == 0) return;
        try self.range(offset.*, len);
        var delta = self.span;
        if (self.cut) |cut| {
            if (offset.* >= cut) {
                delta += self.growth;
            } else if (offset.* + len > cut) return error.InvalidBinary;
        }
        offset.* = try small(offset.* + delta);
    }

    // dyld 要求每个段都有 starts 表项。仅扩展 v0 表，不改链内的指针。
    fn expandChains(self: *Move, bytes: []u8, cmd: []u8, segments: u32) !void {
        const off = field(u32, cmd[8..]);
        const len = field(u32, cmd[12..]);
        try self.range(off.*, len.*);
        if (len.* < 28) return error.InvalidBinary;
        const base: usize = @intCast(off.* - self.start);
        const data = bytes[base..][0..len.*];
        if (value(u32, data) != 0 or value(u32, data[24..]) != 0) return error.UnsupportedFormat;
        const starts = value(u32, data[4..]);
        const imports = field(u32, data[8..]);
        const symbols = field(u32, data[12..]);
        if (starts < 28 or starts > len.* - 4 or imports.* > symbols.* or symbols.* > len.*) return error.InvalidBinary;
        const stride: u64 = switch (value(u32, data[20..])) {
            1 => 4,
            2 => 8,
            3 => 16,
            else => return error.UnsupportedFormat,
        };
        if (stride * value(u32, data[16..]) > symbols.* - imports.*) return error.InvalidBinary;
        if (value(u32, data[starts..]) != segments) return error.UnsupportedFormat;
        const entries_size = (segments + 1) * 4;
        if (imports.* < starts or imports.* - starts < entries_size) return error.InvalidBinary;
        for (0..segments) |index| {
            const entry = field(u32, data[starts + 4 + index * 4 ..]);
            if (entry.* == 0) continue;
            if (index + 1 == segments) return error.UnsupportedFormat;
            if (entry.* < entries_size or entry.* > imports.* - starts) return error.InvalidBinary;
            const record = data[starts + entry.* .. imports.*];
            if (record.len < 22) return error.InvalidBinary;
            const record_size = value(u32, record);
            if (record_size > record.len or record_size < 22 + @as(u32, value(u16, record[20..])) * 2) return error.InvalidBinary;
            entry.* += chain_growth;
        }
        const cut = base + starts + entries_size;
        self.cut = self.start + cut;
        self.growth = chain_growth;
        @memmove(bytes[cut + chain_growth ..], bytes[cut .. bytes.len - chain_growth]);
        @memset(bytes[cut..][0..chain_growth], 0);
        field(u32, data[starts..]).* += self.added;
        imports.* += chain_growth;
        symbols.* += chain_growth;
        off.* = try small(off.* + self.span);
        len.* += chain_growth;
    }

    fn replace(self: *Move, a: std.mem.Allocator, bytes: *[]u8, pos: usize, old_len: usize, content: []const u8) !void {
        if (content.len < old_len or pos > bytes.len or old_len > bytes.len - pos) return error.InvalidBinary;
        if (self.cut == null) self.cut = self.start + pos;
        const growth = content.len - old_len;
        self.growth += growth;
        const len = bytes.len;
        bytes.* = try a.realloc(bytes.*, len + growth);
        @memmove(bytes.*[pos + content.len ..], bytes.*[pos + old_len .. len]);
        @memcpy(bytes.*[pos..][0..content.len], content);
    }

    fn update(self: Move, cmds: []u8, text_end: u64, page: u64) !void {
        var remaining = cmds;
        while (remaining.len != 0) {
            const cmd = try command(remaining);
            remaining = remaining[cmd.len..];
            switch (value(m.LC, cmd)) {
                .SEGMENT_64 => {
                    const s = value(Segment, cmd);
                    if (std.mem.eql(u8, s.segName(), "__LINKEDIT")) {
                        const link = field(Segment, cmd);
                        link.fileoff += self.span;
                        link.vmaddr = try add(s.vmaddr, self.span);
                        link.filesize += self.growth;
                        link.vmsize = @max(s.vmsize, try aligned(link.filesize, page));
                        _ = try add(link.vmaddr, link.vmsize);
                    }
                    for (0..s.nsects) |i| {
                        const sec = cmd[@sizeOf(Segment) + i * @sizeOf(Section) ..];
                        try self.adjust(sec[@offsetOf(Section, "reloff")..], 8);
                    }
                },
                .SYMTAB => {
                    if (cmd.len != 24) return error.InvalidBinary;
                    try self.adjust(cmd[8..], 16);
                    try self.adjust(cmd[16..], 1);
                },
                .DYSYMTAB => {
                    if (cmd.len != 80) return error.InvalidBinary;
                    for ([_]u32{ 8, 56, 4, 4, 8, 8 }, 0..) |unit, i| try self.adjust(cmd[32 + i * 8 ..], unit);
                },
                .DYLD_INFO, .DYLD_INFO_ONLY => {
                    if (cmd.len != 48) return error.InvalidBinary;
                    for (0..5) |i| try self.adjust(cmd[8 + i * 8 ..], 1);
                },
                .TWOLEVEL_HINTS => {
                    if (cmd.len != 16) return error.InvalidBinary;
                    try self.adjust(cmd[8..], 4);
                },
                .DYLD_CHAINED_FIXUPS => {}, // expandChains 已更新。
                .CODE_SIGNATURE, .DYLD_EXPORTS_TRIE, .FUNCTION_STARTS, .DATA_IN_CODE, .SEGMENT_SPLIT_INFO, .DYLIB_CODE_SIGN_DRS, .LINKER_OPTIMIZATION_HINT => {
                    if (cmd.len != 16) return error.InvalidBinary;
                    // 只移动原字节，修改映像后原签名会失效。
                    try self.adjust(cmd[8..], 1);
                },
                .MAIN => {
                    if (cmd.len != 24) return error.InvalidBinary;
                    const entry = value(u64, cmd[8..]);
                    if (entry < header_size + cmds.len + self.header_growth or entry >= text_end) return error.InvalidBinary;
                },
                .ENCRYPTION_INFO_64 => {
                    if (cmd.len != 24) return error.InvalidBinary;
                    if (value(u32, cmd[16..]) != 0) return error.UnsupportedFormat;
                    const off = value(u32, cmd[8..]);
                    const len = value(u32, cmd[12..]);
                    if (len > 0 and (off < header_size + cmds.len + self.header_growth or off > text_end or len > text_end - off)) return error.UnsupportedFormat;
                },
                .UUID, .BUILD_VERSION, .VERSION_MIN_MACOSX, .VERSION_MIN_IPHONEOS, .VERSION_MIN_TVOS, .VERSION_MIN_WATCHOS, .SOURCE_VERSION, .UNIXTHREAD, .THREAD, .ROUTINES_64, .RPATH, .LOAD_DYLINKER, .DYLD_ENVIRONMENT, .LOAD_DYLIB, .ID_DYLIB, .LOAD_WEAK_DYLIB, .REEXPORT_DYLIB, .LAZY_LOAD_DYLIB, .LOAD_UPWARD_DYLIB, .SUB_FRAMEWORK, .SUB_UMBRELLA, .SUB_CLIENT, .SUB_LIBRARY, .LINKER_OPTION => {},
                else => return error.UnsupportedFormat,
            }
        }
    }
};

fn padding(a: std.mem.Allocator, io: std.Io, file: std.Io.File, origin: u64, size: u64, spec: seg.Spec, layout: Layout, cmds: []u8) !seg.Plan {
    if (!spec.executable or spec.bindings.len != 0 or spec.pointers.len != 0 or !layout.rx or layout.text_used == 0) return error.NoHeaderSpace;
    var data_off: u64 = 0;
    var data_addr: u64 = 0;
    const off = try aligned(layout.text_used, 16);
    if (layout.text_end -| off < spec.size) return error.NoHeaderSpace;
    var remaining = cmds;
    while (remaining.len != 0) {
        const cmd = try command(remaining);
        remaining = remaining[cmd.len..];
        switch (value(m.LC, cmd)) {
            .SEGMENT_64 => if (spec.data_size != 0) {
                const s = value(Segment, cmd);
                if (!std.mem.eql(u8, s.segName(), "__DATA") or s.nsects == 0 or !s.initprot.WRITE or !s.initprot.READ or s.initprot.EXEC) continue;
                var used: u64 = 0;
                for (0..s.nsects) |i| {
                    const sec = value(Section, cmd[@sizeOf(Segment) + i * @sizeOf(Section) ..]);
                    used = @max(used, sec.addr - s.vmaddr + sec.size);
                }
                const delta = try aligned(used, 16);
                if (used == 0 or s.filesize -| delta < spec.data_size) continue;
                data_off = s.fileoff + delta;
                data_addr = s.vmaddr + delta;
            },
            .MAIN => if (cmd.len != 24 or value(u64, cmd[8..]) >= off) return error.NoHeaderSpace,
            .ENCRYPTION_INFO_64 => if (cmd.len != 24 or value(u32, cmd[16..]) != 0) return error.UnsupportedFormat,
            .UNIXTHREAD, .THREAD => return error.NoHeaderSpace,
            else => {},
        }
    }
    if (spec.data_size != 0 and (data_off == 0 or !std.mem.allEqual(u8, try seg.read(a, io, file, origin + data_off, spec.data_size), 0))) return error.NoHeaderSpace;
    const bytes = try seg.read(a, io, file, origin + off, spec.size);
    if (!std.mem.allEqual(u8, bytes, 0)) return error.NoHeaderSpace;
    return .{ .address = try add(layout.text_base, off), .offset = off, .file_size = size, .writes = &.{}, .text_padding = true, .padding_size = spec.size, .data_address = data_addr, .data_offset = data_off, .data_padding = spec.data_size };
}

fn insert(cmds: []u8, at: usize, spec: seg.Spec, addr: u64, off: u64, span: u64, length: u32) !void {
    @memmove(cmds[at + length ..], cmds[at .. cmds.len - length]);
    var name: [16]u8 = @splat(0);
    @memcpy(name[0..spec.name.len], spec.name);
    const prot = m.vm_prot_t{ .READ = true, .WRITE = spec.writable, .EXEC = spec.executable };
    field(Segment, cmds[at..]).* = .{
        .cmdsize = length,
        .segname = name,
        .vmaddr = addr,
        .vmsize = span,
        .fileoff = off,
        .filesize = span,
        .maxprot = prot,
        .initprot = prot,
        .nsects = @intFromBool(length == extra),
    };
    if (length != extra) return;
    field(Section, cmds[at + @sizeOf(Segment) ..]).* = .{
        .sectname = name,
        .segname = name,
        .addr = addr,
        .size = spec.size,
        .offset = try small(off),
        .@"align" = 4,
        .flags = if (spec.executable) m.S_ATTR_PURE_INSTRUCTIONS | m.S_ATTR_SOME_INSTRUCTIONS else m.S_REGULAR,
    };
}

pub fn plan(a: std.mem.Allocator, io: std.Io, file: std.Io.File, size: u64, spec: seg.Spec) !seg.Plan {
    return planAt(a, io, file, 0, size, spec);
}

pub fn planAt(a: std.mem.Allocator, io: std.Io, file: std.Io.File, origin: u64, size: u64, spec: seg.Spec) !seg.Plan {
    if (@import("builtin").cpu.arch.endian() != .little) return error.UnsupportedFormat;
    if (size > std.math.maxInt(u32)) return error.AddressOverflow;
    const hdr = try seg.read(a, io, file, origin, header_size);
    const h = field(Header, hdr);
    if (h.magic != m.MH_MAGIC_64 or h.flags & m.MH_DYLIB_IN_CACHE != 0) return error.UnsupportedFormat;
    if (h.filetype != m.MH_EXECUTE and h.filetype != m.MH_DYLIB and h.filetype != m.MH_BUNDLE) return error.UnsupportedFormat;
    if (spec.executable and h.cputype != m.CPU_TYPE_ARM64) return error.UnsupportedFormat;
    const page: u64 = switch (h.cputype) {
        m.CPU_TYPE_ARM64 => 16384,
        m.CPU_TYPE_X86_64 => 4096,
        else => return error.UnsupportedFormat,
    };
    if (h.sizeofcmds > 4 * 1024 * 1024) return error.UnsupportedFormat;
    if (h.ncmds > h.sizeofcmds / 8 or header_size + h.sizeofcmds > size) return error.InvalidBinary;
    const old = try seg.read(a, io, file, origin + header_size, h.sizeofcmds);
    const layout = try inspectCommands(old, h.ncmds, size, spec.name);
    const rw = spec.data_size != 0;
    var imports = try @import("method_macho.zig").Imports.init(a, old, spec, value(u32, hdr[8..]) & 0xffffff == 2);
    if (rw) _ = try inspectCommands(old, h.ncmds, size, seg.data_name);
    const added: u32 = if (rw) 2 else 1;
    const available = layout.first_section.? - header_size - old.len;
    const cut = header_size + old.len;
    const full = added * extra + imports.commands.items.len;
    var length: u32 = if (spec.executable and full > available) @sizeOf(Segment) else extra;
    var header_growth = added * length + imports.commands.items.len;
    var shift: u64 = 0;
    const rebuild = @import("macho_rebuild.zig");
    var rebuilt: ?rebuild.Result = null;
    if (spec.force_rebuild or header_growth > available or !std.mem.allEqual(u8, try seg.read(a, io, file, origin + cut, header_growth), 0)) {
        if (!spec.executable) return error.NoHeaderSpace;
        if (!spec.force_rebuild) {
            if (padding(a, io, file, origin, size, spec, layout, old)) |p| return p else |err| if (err != error.NoHeaderSpace) return err;
        }
        if (!layout.rx or full + old.len > 4 * 1024 * 1024) return error.UnsupportedRebuild;
        length = extra;
        header_growth = full;
        shift = try aligned(full, page);
        rebuilt = try rebuild.prepare(a, io, file, origin, old, layout.text_base, layout.first_section.?, shift, layout.link_at);
        if (spec.pointers.len != 0) {
            const pointers = try a.dupe(@import("method_reloc.zig").Pointer, spec.pointers);
            for (pointers) |*p| {
                if (p.target.location == .image and p.target.value != layout.text_base) p.target.value = try add(p.target.value, shift);
            }
            imports.pointers = pointers;
        }
    }
    const code_span = try aligned(spec.size, page);
    const data_span = try aligned(spec.data_size, page);
    const span = code_span + data_span;
    var move: Move = .{ .start = size, .end = size, .span = span, .added = added, .header_growth = header_growth };
    const fixups = spec.bindings.len + spec.pointers.len;
    const edits: []const seg.Write = if (rebuilt) |r| r.edits else &.{};
    const writes = try a.alloc(seg.Write, 5 + fixups + edits.len);
    var slots: usize = 0;
    const Stream = struct { off: u32, len: u32 };
    var legacy: ?Stream = null;
    var rebases: ?Stream = null;
    var addr: u64 = undefined;
    var off: u64 = undefined;
    var link_bytes: []u8 = &.{};
    if (layout.link_at) |at| {
        const link = value(Segment, old[at..]);
        addr = link.vmaddr;
        off = link.fileoff;
        if (off % page != 0 or addr % page != 0) return error.UnsupportedFormat;
        move.start = off;
        const len: usize = @intCast(link.filesize);
        const growth: usize = if (layout.chains != null) chain_growth else 0;
        link_bytes = try a.alloc(u8, len + growth);
        move.end = off + len;
        if (rebuilt) |r| {
            @memcpy(link_bytes[0..len], r.link);
        } else if (try file.readPositionalAll(io, link_bytes[0..len], origin + off) != len) return error.InvalidBinary;
        imports.rx = addr;
        if (layout.chains) |c| {
            try move.expandChains(link_bytes, c, layout.segments);
            if (fixups != 0) {
                const pos = value(u32, c[8..]) - off - span;
                const len_old = value(u32, c[12..]);
                const extended = try imports.chained(link_bytes[pos..][0..len_old], layout.segments, addr + code_span, off + code_span, data_span, writes);
                try move.replace(a, &link_bytes, pos, len_old, extended);
                field(u32, c[12..]).* = try small(extended.len);
                slots = fixups;
            }
        } else if (fixups != 0) {
            // Prefix the new streams together. All original linkedit offsets shift by one delta.
            var streams: std.ArrayList(u8) = .empty;
            if (spec.pointers.len != 0) {
                const pair = imports.rebase orelse return error.UnsupportedLinker;
                const source = try move.stream(link_bytes, pair);
                const extended = try imports.rebases(source, layout.segments, addr + code_span, off + code_span, writes);
                try streams.appendSlice(a, extended);
                rebases = .{ .off = try small(off + span), .len = try small(extended.len) };
                slots = spec.pointers.len;
            }
            if (spec.bindings.len != 0) {
                const pair = imports.legacy orelse return error.UnsupportedLinker;
                const source = try move.stream(link_bytes, pair);
                const extended = try imports.classic(source, layout.segments);
                legacy = .{ .off = try small(off + span + streams.items.len), .len = try small(extended.len) };
                try streams.appendSlice(a, extended);
                while (streams.items.len % 16 != 0) try streams.append(a, 0);
            }
            try move.replace(a, &link_bytes, 0, 0, streams.items);
        }
    } else {
        if (fixups != 0 or layout.chains != null or layout.file_end != size) return error.UnsupportedFormat;
        addr = try aligned(try add(layout.vm_end, shift), page);
        off = try aligned(try add(size, shift), page);
    }
    _ = try add(addr, span);
    const file_size = try small(try add(try add(off, span), link_bytes.len));
    try move.update(old, layout.text_end + shift, page);
    if (rebases) |stream| {
        field(u32, imports.rebase.?).* = stream.off;
        field(u32, imports.rebase.?[4..]).* = stream.len;
    }
    if (legacy) |stream| {
        field(u32, imports.legacy.?).* = stream.off;
        field(u32, imports.legacy.?[4..]).* = stream.len;
    }
    const combined = try a.alloc(u8, old.len + header_growth);
    @memcpy(combined[0..old.len], old);
    const at = layout.link_at orelse old.len;
    try insert(combined[0 .. old.len + length], at, spec, addr, off, code_span, length);
    if (rw) try insert(combined[0 .. old.len + length * 2], at + length, .{ .name = seg.data_name, .size = spec.data_size, .writable = true }, addr + code_span, off + code_span, data_span, length);
    @memcpy(combined[old.len + added * length ..], imports.commands.items);
    h.ncmds += added + imports.count;
    h.sizeofcmds = try small(combined.len);
    @memcpy(writes[slots..][0..edits.len], edits);
    var n = slots + edits.len;
    writes[n] = .{ .offset = 16, .bytes = hdr[16..24] };
    n += 1;
    writes[n] = .{ .offset = header_size, .bytes = if (rebuilt != null) rebuild.stripSignature(h, combined) else combined };
    n += 1;
    if (link_bytes.len != 0) {
        if (rw and code_span > spec.size) {
            writes[n] = .{ .offset = off + spec.size, .bytes = zeros[0 .. code_span - spec.size] };
            n += 1;
        }
        const used = if (rw) code_span + spec.data_size else spec.size;
        const tail = if (rebuilt != null) 0 else @min(span, size - off) -| used;
        if (tail != 0) {
            writes[n] = .{ .offset = off + used, .bytes = zeros[0..tail] };
            n += 1;
        }
        writes[n] = .{ .offset = off + span, .bytes = link_bytes };
        n += 1;
    }
    return .{ .macho = true, .shift = shift, .cut = cut, .source_end = size, .address = addr, .offset = off, .file_size = file_size, .writes = writes[0..n], .data_address = if (rw) addr + code_span else 0, .data_offset = if (rw) off + code_span else 0 };
}
