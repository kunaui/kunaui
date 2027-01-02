const std = @import("std");
const A = std.mem.Allocator;
const Bytes = std.ArrayList(u8);

pub fn uleb(data: []const u8, pos: *usize) !u64 {
    var n: u64 = 0;
    var shift: u8 = 0;
    while (shift < 64 and pos.* < data.len) : (shift += 7) {
        const b = data[pos.*];
        pos.* += 1;
        if (shift == 63 and b > 1) return error.InvalidBinary;
        n |= @as(u64, b & 127) << @intCast(shift);
        if (b < 128) return n;
    }
    return error.InvalidBinary;
}

fn emit(a: A, out: *Bytes, value: u64) !void {
    var n = value;
    while (n >= 128) : (n >>= 7) try out.append(a, @as(u8, @truncate(n)) | 128);
    try out.append(a, @intCast(n));
}

pub fn functions(a: A, data: []const u8, shift: u64, first: u64, end: u64) ![]const u8 {
    var pos: usize = 0;
    var address: u64 = 0;
    var out: Bytes = .empty;
    while (true) {
        const delta = try uleb(data, &pos);
        if (delta == 0) break;
        if (delta >= end - address or address + delta < first) return error.InvalidBinary;
        try emit(a, &out, if (address == 0) delta + shift else delta);
        address += delta;
    }
    try out.append(a, 0);
    return out.items;
}

// Addresses grow across ULEB boundaries. Reserve a fixed-width ULEB for each
// edge so child offsets can be backpatched without invalidating earlier nodes.
const Trie = struct {
    a: A,
    src: []const u8,
    out: Bytes = .empty,
    offsets: std.AutoHashMapUnmanaged(usize, u32) = .empty,
    shift: u64,
    first: u64,
    end: u64,

    fn address(t: *Trie, data: []const u8, pos: *usize, body: *Bytes) !void {
        const n = try uleb(data, pos);
        if (n > t.end or (n != 0 and n < t.first)) return error.UnsupportedRebuild;
        try emit(t.a, body, if (n == 0) 0 else n + t.shift);
    }

    fn edge(data: []const u8, pos: *usize) ![]const u8 {
        const start = pos.*;
        const last = std.mem.findScalarPos(u8, data, start, 0) orelse return error.InvalidBinary;
        if (last == start) return error.InvalidBinary;
        pos.* = last + 1;
        return data[start..pos.*];
    }

    fn node(t: *Trie, start: usize, depth: usize) anyerror!u32 {
        if (depth > 256 or start >= t.src.len or t.out.items.len > 64 * 1024 * 1024) return error.InvalidBinary;
        const entry = try t.offsets.getOrPut(t.a, start);
        if (entry.found_existing) {
            if (entry.value_ptr.* == 0xffffffff) return error.InvalidBinary;
            return entry.value_ptr.*;
        }
        entry.value_ptr.* = 0xffffffff;
        const here: u32 = @intCast(t.out.items.len);
        var pos = start;
        const size = try uleb(t.src, &pos);
        if (size >= t.src.len - pos) return error.InvalidBinary;
        const term = t.src[pos..][0..size];
        pos += size;
        if (size == 0) {
            try t.out.append(t.a, 0);
        } else {
            var cur: usize = 0;
            const flags = try uleb(term, &cur);
            if (flags & 8 != 0 or flags & 3 == 2) {
                // Reexports and absolute symbols have no image-relative address.
                try emit(t.a, &t.out, size);
                try t.out.appendSlice(t.a, term);
            } else {
                if (flags & ~@as(u64, 0x15) != 0) return error.UnsupportedRebuild;
                var storage: [32]u8 = undefined;
                var body: Bytes = .initBuffer(&storage);
                try emit(t.a, &body, flags);
                try t.address(term, &cur, &body);
                if (flags & 16 != 0) try t.address(term, &cur, &body);
                if (cur != term.len) return error.InvalidBinary;
                try emit(t.a, &t.out, body.items.len);
                try t.out.appendSlice(t.a, body.items);
            }
        }
        const count = t.src[pos];
        pos += 1;
        try t.out.append(t.a, count);
        var next = pos;
        var fix = t.out.items.len;
        for (0..count) |_| {
            try t.out.appendSlice(t.a, try edge(t.src, &pos));
            _ = try uleb(t.src, &pos);
            try t.out.appendNTimes(t.a, 0, 5);
        }
        for (0..count) |_| {
            fix += (try edge(t.src, &next)).len;
            var off = try t.node(@intCast(try uleb(t.src, &next)), depth + 1);
            for (0..5) |i| {
                t.out.items[fix + i] = @as(u8, @intCast(off & 127)) | (if (i == 4) @as(u8, 0) else 128);
                off >>= 7;
            }
            fix += 5;
        }
        t.offsets.getPtr(start).?.* = here;
        return here;
    }
};

pub fn exports(a: A, data: []const u8, shift: u64, first: u64, end: u64) ![]const u8 {
    var trie: Trie = .{ .a = a, .src = data, .shift = shift, .first = first, .end = end };
    defer trie.offsets.deinit(a);
    _ = try trie.node(0, 0);
    return trie.out.items;
}
