const std = @import("std");
const seg = @import("segment.zig");
const tables = @import("macho_exports.zig");
const Image = @import("macho_fixups.zig").Image;
const m = std.macho;
const mem = std.mem;
const Segment = m.segment_command_64;
const Section = m.section_64;
const A = mem.Allocator;

fn field(comptime T: type, bytes: []u8, at: usize) *align(1) T {
    return mem.bytesAsValue(T, bytes[at..][0..@sizeOf(T)]);
}
fn word(b: []u8, at: usize) u32 {
    return field(u32, b, at).*;
}
fn add(comptime T: type, p: *align(1) T, delta: u64) !void {
    p.* = std.math.cast(T, @as(u128, p.*) + delta) orelse return error.AddressOverflow;
}
const Commands = struct {
    remaining: []u8,
    // The caller has already validated every command and section boundary.
    fn next(it: *Commands) ?[]u8 {
        if (it.remaining.len == 0) return null;
        const cmd = it.remaining[0..word(it.remaining, 4)];
        it.remaining = it.remaining[cmd.len..];
        return cmd;
    }
};
const Replacement = struct { at: usize, old: usize, bytes: []const u8, span: usize };
const Link = struct {
    start: u64,
    data: []u8,
    changes: [2]Replacement = undefined,
    count: usize = 0,
    signature: ?usize = null,

    fn stream(l: *Link, pair: []u8, stride: u64) ![]u8 {
        const at = word(pair, 0);
        const len = word(pair, 4) * stride;
        if (len == 0) return &.{};
        if (at < l.start or len > l.data.len -| (at - l.start)) return error.InvalidBinary;
        return l.data[at - l.start ..][0..len];
    }
    fn replace(l: *Link, pair: []u8, bytes: []const u8) !void {
        if (l.count == 2) return error.UnsupportedRebuild;
        const old: usize = word(pair, 4);
        const at = word(pair, 0) - l.start;
        const span = old + mem.alignForward(usize, bytes.len -| old, 16);
        l.changes[l.count] = .{ .at = at, .old = old, .bytes = bytes, .span = span };
        l.count += 1;
        field(u32, pair, 4).* = @intCast(span);
        if (l.count == 2 and l.changes[0].at > l.changes[1].at) mem.swap(Replacement, &l.changes[0], &l.changes[1]);
    }
    fn adjust(l: *Link, pair: []u8, delta: u64) !void {
        const off = field(u32, pair, 0);
        if (off.* == 0) return;
        if (off.* < l.start) return error.InvalidBinary;
        const pos = off.* - l.start;
        for (l.changes[0..l.count]) |c| {
            if (pos <= c.at) break;
            if (pos < c.at + c.old) return error.InvalidBinary;
            try add(u32, off, c.span - c.old);
        }
        try add(u32, off, delta);
    }
    fn finish(l: *Link, a: A) ![]u8 {
        const limit = l.signature orelse l.data.len;
        if (l.count == 0) return l.data[0..limit];
        var size = limit;
        for (l.changes[0..l.count]) |c| size += c.span - c.old;
        if (size > 64 * 1024 * 1024) return error.UnsupportedRebuild;
        const out = try a.alloc(u8, size);
        var start: usize = 0;
        var dest: usize = 0;
        for (l.changes[0..l.count]) |c| {
            if (c.at < start or c.at + c.old > limit) return error.InvalidBinary;
            @memcpy(out[dest..][0 .. c.at - start], l.data[start..c.at]);
            dest += c.at - start;
            @memcpy(out[dest..][0..c.bytes.len], c.bytes);
            @memset(out[dest + c.bytes.len .. dest + c.span], 0);
            dest += c.span;
            start = c.at + c.old;
        }
        @memcpy(out[dest..], l.data[start..limit]);
        return out;
    }
};

fn metadata(img: *Image, link: *Link, b: []u8) !void {
    const kind = field(m.LC, b, 0).*;
    switch (kind) {
        .SEGMENT_64 => {
            const s = field(Segment, b, 0);
            const name = mem.sliceTo(&s.segname, 0);
            if (mem.eql(u8, name, "__TEXT")) {
                try add(u64, &s.filesize, img.shift);
                try add(u64, &s.vmsize, img.shift);
            } else if (!mem.eql(u8, name, "__PAGEZERO")) {
                try add(u64, &s.vmaddr, img.shift);
                try add(u64, &s.fileoff, img.shift);
            }
            for (0..s.nsects) |i| {
                const sec = field(Section, b, 72 + i * 80);
                if (sec.nreloc != 0 or sec.@"align" > @ctz(img.shift)) return error.UnsupportedRebuild;
                const original = sec.*;
                try @import("macho_references.zig").section(img, original);
                try add(u64, &sec.addr, img.shift);
                if (!original.isZerofill()) try add(u32, &sec.offset, img.shift);
            }
        },
        .MAIN => {
            if (b.len != 24 or field(u64, b, 8).* < img.first) return error.InvalidBinary;
            try add(u64, field(u64, b, 8), img.shift);
        },
        .ROUTINES_64 => {
            if (b.len != 72) return error.InvalidBinary;
            const addr = field(u64, b, 8);
            if (addr.* != 0) addr.* = try img.target(addr.*);
        },
        .UNIXTHREAD, .THREAD => {
            if (b.len != 288 or word(b, 8) != 6 or word(b, 12) != 68) return error.UnsupportedRebuild;
            const pc = field(u64, b, 16 + 32 * 8);
            pc.* = try img.target(pc.*);
        },
        .ENCRYPTION_INFO_64 => {
            if (b.len != 24) return error.InvalidBinary;
            if (word(b, 16) != 0) return error.EncryptedBinary;
            if (word(b, 8) != 0) try add(u32, field(u32, b, 8), img.shift);
        },
        .SYMTAB => {
            if (b.len != 24) return error.InvalidBinary;
            const data = try link.stream(b[8..], 16);
            for (0..data.len / 16) |i| {
                const sym = data[i * 16 ..];
                if (sym[4] & 0xe0 != 0) return error.UnsupportedRebuild;
                if (sym[4] & 0x0e != 0x0e) continue;
                const addr = field(u64, sym, 8);
                addr.* = try img.target(addr.*);
            }
        },
        .DYSYMTAB => {
            if (b.len != 80) return error.InvalidBinary;
            for ([_]usize{ 36, 44, 52, 68, 76 }) |i| if (word(b, i) != 0) return error.UnsupportedRebuild;
        },
        .DYLD_INFO, .DYLD_INFO_ONLY, .DYLD_EXPORTS_TRIE, .FUNCTION_STARTS, .DATA_IN_CODE, .DYLD_CHAINED_FIXUPS, .CODE_SIGNATURE => {
            const legacy = kind == .DYLD_INFO or kind == .DYLD_INFO_ONLY;
            if (b.len != @as(usize, if (legacy) 48 else 16)) return error.InvalidBinary;
            if (legacy) {
                const stream = try link.stream(b[8..], 1);
                if (stream.len != 0) try img.rebase(stream);
                for ([_]usize{ 16, 24, 32 }) |i| try img.binds(try link.stream(b[i..], 1));
            }
            const pair = b[if (legacy) @as(usize, 40) else 8..];
            const data = try link.stream(pair, 1);
            if (data.len == 0) return;
            switch (kind) {
                .FUNCTION_STARTS => try link.replace(pair, try tables.functions(img.a, data, img.shift, img.first, img.end)),
                .DYLD_CHAINED_FIXUPS => try img.chained(data),
                .CODE_SIGNATURE => {
                    if (word(pair, 0) + @as(u64, data.len) != link.start + link.data.len) return error.UnsupportedRebuild;
                    link.signature = link.data.len - data.len;
                },
                .DATA_IN_CODE => {
                    if (data.len % 8 != 0) return error.InvalidBinary;
                    for (0..data.len / 8) |i| try add(u32, field(u32, data, 8 * i), img.shift);
                },
                else => try link.replace(pair, try tables.exports(img.a, data, img.shift, img.first, img.end)),
            }
        },
        .SEGMENT_SPLIT_INFO, .LINKER_OPTIMIZATION_HINT, .DYLIB_CODE_SIGN_DRS => return error.UnsupportedRebuild,
        else => {}, // Move.update enforces the shared command allowlist.
    }
}

pub const Result = struct { link: []u8, edits: []const seg.Write };
pub fn prepare(a: A, io: std.Io, file: std.Io.File, origin: u64, cmds: []u8, base: u64, first: u64, shift: u64, link_at: ?usize) !Result {
    var segments: std.ArrayList(Segment) = .empty;
    var it: Commands = .{ .remaining = cmds };
    while (it.next()) |cmd| if (field(m.LC, cmd, 0).* == .SEGMENT_64) {
        try segments.append(a, field(Segment, cmd, 0).*);
    };
    const last = segments.items[segments.items.len - 1];
    const end = if (link_at != null) last.vmaddr else last.vmaddr + last.vmsize;
    if (end <= base or end - base > 0xffffffff - shift or last.fileoff + last.filesize + shift > 0xffffffff) return error.AddressOverflow;
    var link: Link = if (link_at != null) .{ .start = last.fileoff, .data = try seg.read(a, io, file, origin + last.fileoff, last.filesize) } else .{ .start = last.fileoff + last.filesize, .data = &.{} };
    var img: Image = .{ .a = a, .io = io, .file = file, .origin = origin, .base = base, .shift = shift, .first = first, .end = end - base, .segments = segments.items };
    it.remaining = cmds;
    while (it.next()) |cmd| try metadata(&img, &link, cmd);
    const updated = try link.finish(a);
    if (link_at) |at| field(Segment, cmds, at).filesize = updated.len;
    it.remaining = cmds;
    while (it.next()) |b| {
        switch (field(m.LC, b, 0).*) {
            .SYMTAB => {
                try link.adjust(b[8..], shift);
                try link.adjust(b[16..], shift);
            },
            .DYSYMTAB => for (0..6) |i| try link.adjust(b[32 + 8 * i ..], shift),
            .DYLD_INFO, .DYLD_INFO_ONLY => for (0..5) |i| try link.adjust(b[8 + 8 * i ..], shift),
            .FUNCTION_STARTS, .DATA_IN_CODE, .DYLD_EXPORTS_TRIE, .DYLD_CHAINED_FIXUPS, .TWOLEVEL_HINTS => {
                if (b.len != 16) return error.InvalidBinary;
                try link.adjust(b[8..], shift);
            },
            .CODE_SIGNATURE => @memset(b[8..], 0),
            else => {},
        }
    }
    return .{ .link = updated, .edits = img.edits.items };
}

pub fn stripSignature(h: *align(1) m.mach_header_64, cmds: []u8) []u8 {
    var it: Commands = .{ .remaining = cmds };
    var end: usize = 0;
    while (it.next()) |b| {
        if (field(m.LC, b, 0).* == .CODE_SIGNATURE) {
            h.ncmds -= 1;
            h.sizeofcmds -= @intCast(b.len);
        } else {
            @memmove(cmds[end..][0..b.len], b);
            end += b.len;
        }
    }
    return cmds[0..end];
}
