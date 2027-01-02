const std = @import("std");
const seg = @import("segment.zig");
const m = std.macho;
const mem = std.mem;
const A = mem.Allocator;
const List = std.ArrayList(u8);
fn get(comptime T: type, b: []const u8) T {
    return mem.readInt(T, b[0..@sizeOf(T)], .little);
}
fn put(comptime T: type, b: []u8, v: T) void {
    mem.writeInt(T, b[0..@sizeOf(T)], v, .little);
}
fn pad(a: A, l: *List, n: usize) !void {
    try l.appendNTimes(a, 0, mem.alignForward(usize, l.items.len, n) - l.items.len);
}
fn uleb(a: A, l: *List, value: u64) !void {
    var v = value;
    while (v >= 128) : (v >>= 7) try l.append(a, @as(u8, @truncate(v)) | 128);
    try l.append(a, @intCast(v));
}

pub const Imports = struct {
    a: A,
    list: []const seg.Binding,
    ordinals: []u8,
    commands: List = .empty,
    count: u32 = 0,
    legacy: ?[]u8 = null,
    rebase: ?[]u8 = null,
    pointers: []const @import("method_reloc.zig").Pointer,
    rx: u64 = 0,
    auth: bool,
    text: u64 = 0,

    // 原有库的序号不变，只在命令末尾追加缺少的依赖。
    pub fn init(a: A, cmds: []u8, spec: seg.Spec, auth: bool) !Imports {
        const bindings = spec.bindings;
        var result: Imports = .{ .a = a, .list = bindings, .ordinals = try a.alloc(u8, bindings.len), .auth = auth, .pointers = spec.pointers };
        if (bindings.len == 0 and spec.pointers.len == 0) return result;
        var libs: std.StringHashMapUnmanaged(u8) = .empty;
        var ordinal: u32 = 0;
        var rest = cmds;
        while (rest.len > 0) {
            const b = rest[0..get(u32, rest[4..])];
            rest = rest[b.len..];
            switch (@as(m.LC, @fromBackingInt(@intCast(get(u32, b))))) {
                .LOAD_DYLIB, .LOAD_WEAK_DYLIB, .REEXPORT_DYLIB, .LOAD_UPWARD_DYLIB, .LAZY_LOAD_DYLIB => {
                    ordinal += 1;
                    if (ordinal > 240 or b.len < 24) return error.UnsupportedLinker;
                    const start = get(u32, b[8..]);
                    if (start >= b.len) return error.InvalidBinary;
                    try libs.put(a, mem.sliceTo(b[start..], 0), @intCast(ordinal));
                },
                .SEGMENT_64 => if (mem.eql(u8, mem.sliceTo(b[8..24], 0), "__TEXT")) {
                    result.text = get(u64, b[24..]);
                },
                .DYLD_INFO, .DYLD_INFO_ONLY => {
                    if (b.len != 48) return error.InvalidBinary;
                    result.legacy = b[16..24];
                    result.rebase = b[8..16];
                },
                else => {},
            }
        }
        for (bindings, result.ordinals) |binding, *o| {
            const library = binding.library;
            const slot = try libs.getOrPut(a, library);
            if (!slot.found_existing) {
                ordinal += 1;
                if (ordinal > 240) return error.TooManyBindings;
                slot.value_ptr.* = @intCast(ordinal);
                const size = mem.alignForward(usize, 25 + library.len, 8);
                const pos = result.commands.items.len;
                try result.commands.appendNTimes(a, 0, size);
                const cmd = result.commands.items[pos..];
                put(u32, cmd, @backingInt(m.LC.LOAD_DYLIB));
                put(u32, cmd[4..], @intCast(size));
                put(u32, cmd[8..], 24);
                @memcpy(cmd[24..][0..library.len], library);
                result.count += 1;
            }
            o.* = slot.value_ptr.*;
        }
        return result;
    }

    pub fn classic(x: Imports, old: []const u8, segment: u32) ![]const u8 {
        if (x.auth or segment > 15) return error.UnsupportedLinker;
        const a = x.a;
        var buf: List = .empty;
        // 插在旧流前，随后恢复初始绑定状态。旧流仍须显式设置段和符号。
        for (x.list, x.ordinals) |b, o| {
            try buf.append(a, 0x20);
            try uleb(a, &buf, o);
            try buf.appendSlice(a, "\x40_");
            try buf.appendSlice(a, b.symbol);
            try buf.appendSlice(a, &.{ 0, 0x51, 0x70 | @as(u8, @intCast(segment)) });
            try uleb(a, &buf, b.offset);
            try buf.append(a, 0x90);
        }
        try buf.appendSlice(a, &.{ 0x30, 0x51 });
        try buf.appendSlice(a, old);
        try buf.append(a, 0);
        while ((buf.items.len - old.len) % 16 != 0) try buf.append(a, 0);
        return buf.items;
    }

    pub fn rebases(x: Imports, old: []const u8, segment: u32, rw: u64, off: u64, writes: []seg.Write) ![]const u8 {
        if (x.auth or segment > 15) return error.UnsupportedLinker;
        var buf: List = .empty;
        const ptrs = try x.a.alloc(u64, x.pointers.len);
        try buf.append(x.a, 0x11);
        for (x.pointers, ptrs, writes[0..ptrs.len]) |p, *v, *w| {
            if (p.auth != null) return error.UnsupportedData;
            try buf.append(x.a, 0x20 | @as(u8, @intCast(segment)));
            try uleb(x.a, &buf, p.offset);
            try buf.append(x.a, 0x51);
            v.* = try p.address(x.rx, rw);
            w.* = .{ .offset = off + p.offset, .bytes = mem.asBytes(v) };
        }
        try buf.appendSlice(x.a, old);
        try buf.append(x.a, 0);
        try pad(x.a, &buf, 16);
        return buf.items;
    }

    // v0 chained fixups。原有链、序号、加数与字符串索引均原样保留。
    pub fn chained(x: Imports, old: []const u8, segment: u32, base: u64, offset: u64, span: u64, writes: []seg.Write) ![]const u8 {
        const a = x.a;
        const starts = get(u32, old[4..]);
        const imports = get(u32, old[8..]);
        const symbols = get(u32, old[12..]);
        const count = get(u32, old[16..]);
        const stride: usize = switch (get(u32, old[20..])) {
            1 => 4,
            2 => 8,
            3 => 16,
            else => return error.UnsupportedLinker,
        };
        if (count + x.list.len > 65535 or base < x.text or span % 16384 != 0) return error.UnsupportedLinker;
        var format: u16 = if (x.auth) 9 else 6;
        for (0..segment) |i| {
            const at = get(u32, old[starts + 4 + i * 4 ..]);
            if (at == 0) continue;
            format = get(u16, old[starts + at + 6 ..]);
            if (if (x.auth) (format != 1 and format != 9 and format != 12) else (format != 2 and format != 6)) return error.UnsupportedLinker;
            break;
        }
        var data: List = .empty;
        try data.appendSlice(a, old[0..imports]);
        try pad(a, &data, 8);
        const pos = data.items.len;
        put(u32, data.items[starts + 4 + segment * 4 ..], @intCast(pos - starts));
        const pages = span / 16384;
        try data.appendNTimes(a, 0, 22);
        try data.appendNTimes(a, 255, pages * 2);
        const info = data.items[pos..];
        put(u32, info, @intCast(info.len));
        put(u16, info[4..], 16384);
        put(u16, info[6..], format);
        put(u64, info[8..], base - x.text);
        put(u16, info[20..], @intCast(pages));
        const ptrs = try a.alloc(u64, x.list.len + x.pointers.len);
        const Item = struct {
            index: usize,
            off: u64,
            fn less(_: void, l: @This(), r: @This()) bool {
                return l.off < r.off;
            }
        };
        const sorted = try a.alloc(Item, ptrs.len);
        for (x.list, 0..) |b, i| sorted[i] = .{ .index = i, .off = b.offset };
        for (x.pointers, x.list.len..) |p, i| sorted[i] = .{ .index = i, .off = p.offset };
        mem.sortUnstable(Item, sorted, {}, Item.less);
        for (sorted, 0..) |item, i| {
            const page = item.off / 16384;
            if (i == 0 or sorted[i - 1].off / 16384 != page) put(u16, info[22 + page * 2 ..], @intCast(item.off % 16384));
            const delta = if (i + 1 < sorted.len and sorted[i + 1].off / 16384 == page) sorted[i + 1].off - item.off else 0;
            const next = delta / @as(u64, if (x.auth) 8 else 4);
            if (i != 0 and sorted[i - 1].off == item.off) return error.InvalidRegion;
            const high: u64 = 1 << 63;
            const value: u64 = if (item.index < x.list.len) blk: {
                const b = x.list[item.index];
                const kind: u64 = if (!x.auth) high else (1 << 62) | (if (b.auth) |auth| high | (@as(u64, auth) << 32) else @as(u64, 0));
                break :blk kind | (count + item.index);
            } else blk: {
                const p = x.pointers[item.index - x.list.len];
                const addr = try p.address(x.rx, base);
                if (addr < x.text) return error.UnsupportedData;
                if (p.auth) |auth| {
                    if (!x.auth or addr - x.text > 0xffffffff) return error.UnsupportedData;
                    break :blk high | (@as(u64, auth) << 32) | (addr - x.text);
                }
                const target = if (format == 1 or format == 2) addr else addr - x.text;
                if (target >= @as(u64, 1) << @as(u6, if (x.auth) 43 else 36)) return error.UnsupportedData;
                break :blk target;
            };
            ptrs[i] = (next << 51) | value;
            writes[i] = .{ .offset = offset + item.off, .bytes = mem.asBytes(&ptrs[i]) };
        }
        try pad(a, &data, 8);
        put(u32, data.items[8..], @intCast(data.items.len));
        try data.appendSlice(a, old[imports..][0 .. count * stride]);
        var names: List = .empty;
        try names.appendSlice(a, old[symbols..]);
        for (x.list, x.ordinals) |b, ordinal| {
            const p = data.items.len;
            try data.appendNTimes(a, 0, stride);
            if (stride == 16) {
                put(u64, data.items[p..], ordinal | (@as(u64, names.items.len) << 32));
            } else {
                if (names.items.len >= 1 << 23) return error.UnsupportedLinker;
                put(u32, data.items[p..], ordinal | (@as(u32, @intCast(names.items.len)) << 9));
            }
            try names.append(a, '_');
            try names.appendSlice(a, b.symbol);
            try names.append(a, 0);
        }
        put(u32, data.items[12..], @intCast(data.items.len));
        put(u32, data.items[16..], @intCast(count + x.list.len));
        try data.appendSlice(a, names.items);
        if (data.items.len < old.len) try data.appendNTimes(a, 0, old.len - data.items.len);
        while ((data.items.len - old.len) % 16 != 0) try data.append(a, 0);
        return data.items;
    }
};
