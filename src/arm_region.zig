const std = @import("std");
const seg = @import("segment.zig");
const Entry = @import("arm_patch.zig").Entry;
const reloc = @import("method_reloc.zig");
const Allocator = std.mem.Allocator;

pub const nop = 0xd503201f;
pub const limit = 256;
pub const max_words = 65536;

// PACIASP/PACIBSP 也可充当间接调用落点。移出序言时保留 BTI，签名只在新函数内执行一次。
pub fn landing(original: []const u32) ?u32 {
    if (original.len == 0) return null;
    const word = original[0];
    if (word & 0xffffff1f == 0xd503241f) return word;
    return if (word == 0xd503233f or word == 0xd503237f) 0xd503245f else null;
}

pub fn bytes(word: u32) [4]u8 {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, word, .little);
    return b;
}

// B 不修改 LR。两端均按实际 VA 检查，不能截断超出范围的位移。
pub fn branch(from: u64, to: u64) !u32 {
    if ((from | to) & 3 != 0) return error.UnalignedTarget;
    const displacement = @divExact(@as(i128, to) - from, 4);
    const imm = std.math.cast(i26, displacement) orelse return error.TargetOutOfRange;
    return 0x14000000 | @as(u32, @as(u26, @bitCast(imm)));
}

// 一个表达式始终作为一条数据库记录提交或撤销。保存相对段偏移，
// 删除前面的记录不会改变其余跳转的目标，也无需重写其他补丁。
pub const Call = struct { index: usize, target: u64, stub: ?usize = null, imported: bool = false, auth: ?u20 = null };

pub const Region = struct {
    original: []const u32,
    words: []const u32,
    name: []const u8 = "",
    delta: u64 = 0,
    method: ?@import("method_compile.zig").Method = null,
    calls: []const Call = &.{},
    refs: []const reloc.Ref = &.{},
    pool: []const u32 = &.{},
    data: []const u32 = &.{},
    data_delta: u64 = 0,
    imports: u16 = 0,
    tls: @import("method_tls.zig").Runtime = .none,
    pointers: []const reloc.Pointer = &.{},
    arm64e: bool = false,
    force_rebuild: bool = false,

    pub fn dataEnd(r: Region) u64 {
        return r.data_delta + r.data.len * 4;
    }

    pub fn whole(r: Region) bool {
        return if (r.method) |m| m.whole else false;
    }

    pub fn bodyLen(r: Region) usize {
        return r.words.len + @as(usize, @intFromBool(!r.whole()));
    }

    pub fn clone(r: Region, a: Allocator) !Region {
        const old = try a.dupe(u32, r.original);
        errdefer a.free(old);
        const new = try a.dupe(u32, r.words);
        errdefer a.free(new);
        const name = try a.dupe(u8, r.name);
        errdefer a.free(name);
        var copy = r;
        copy.original = old;
        copy.words = new;
        copy.name = name;
        copy.calls = try a.dupe(Call, r.calls);
        errdefer a.free(copy.calls);
        copy.refs = try a.dupe(reloc.Ref, r.refs);
        errdefer a.free(copy.refs);
        copy.pool = try a.dupe(u32, r.pool);
        errdefer a.free(copy.pool);
        copy.data = try a.dupe(u32, r.data);
        errdefer a.free(copy.data);
        copy.pointers = try a.dupe(reloc.Pointer, r.pointers);
        errdefer a.free(copy.pointers);
        if (copy.method) |*m| m.code = try a.dupe(u8, m.code);
        return copy;
    }

    pub fn deinit(r: Region, a: Allocator) void {
        a.free(r.original);
        a.free(r.words);
        a.free(r.name);
        a.free(r.calls);
        a.free(r.refs);
        a.free(r.pool);
        a.free(r.data);
        a.free(r.pointers);
        if (r.method) |m| a.free(m.code);
    }

    pub fn moved(r: Region) bool {
        return r.force_rebuild or r.words.len > r.original.len or r.pool.len != 0 or r.data.len != 0 or (r.whole() and landing(r.original) != null);
    }

    pub fn poolOffset(r: Region) u64 {
        const tail = r.delta + r.bodyLen() * 4;
        return if (r.pool.len == 0) tail else std.mem.alignForward(u64, tail, 16);
    }

    pub fn end(r: Region) u64 {
        return r.poolOffset() + r.pool.len * 4;
    }

    pub fn validate(r: Region, address: u64) !void {
        if (r.method) |m| {
            if (m.code.len == 0 or m.code.len > @import("method_compile.zig").max_code or m.owner % 4 != 0 or
                !std.unicode.utf8ValidateSlice(m.code) or std.mem.findScalar(u8, m.code, 0) != null) return error.InvalidRegion;
        }
        if (r.original.len == 0 or r.words.len == 0 or r.original.len > limit or r.words.len > max_words or
            address > std.math.maxInt(u64) - r.original.len * 4 or address & 3 != 0) return error.InvalidRegion;
        if (r.pool.len > reloc.max_pool / 4 or (r.pool.len != 0 and !r.whole())) return error.InvalidRegion;
        if (r.data.len > reloc.max_pool / 4 or r.data_delta > 64 * 1024 * 1024 or r.data_delta % 16 != 0 or
            (r.data.len == 0 and r.data_delta != 0) or @as(usize, r.imports) * 2 > r.data.len or
            ((r.data.len != 0 or r.arm64e) and !r.whole())) return error.InvalidRegion;
        var previous: u64 = @as(u64, r.imports) * 8;
        for (r.pointers) |p| {
            if (p.offset < previous or p.offset % 8 != 0 or (r.data.len * 4 -| p.offset) < 8 or (p.auth != null and !r.arm64e)) return error.InvalidRegion;
            previous = p.offset + 8;
            switch (p.target.location) {
                .data => if (p.target.value > r.data.len * 4) return error.InvalidRegion,
                .code => if (p.target.value > r.words.len * 4) return error.InvalidRegion,
                .pool => if (r.pool.len == 0 or p.target.value > r.pool.len * 4) return error.InvalidRegion,
                .binding => if (p.target.value % 8 != 0 or p.target.value / 8 >= r.imports) return error.InvalidRegion,
                .slot => return error.InvalidRegion,
                .image => {},
            }
        }
        if (r.moved()) {
            if (r.delta > 64 * 1024 * 1024 or r.delta & 3 != 0) return error.InvalidRegion;
            try r.spec().validate();
        } else if (r.name.len != 0 or r.delta != 0) return error.InvalidRegion;
        if (r.calls.len != 0 or r.refs.len != 0) {
            if (!r.whole() or r.calls.len > r.words.len or r.refs.len > r.words.len) return error.InvalidRegion;
            var seen: std.StaticBitSet(max_words) = .empty;
            for (r.calls) |call| {
                if (call.index >= r.words.len or seen.isSet(call.index) or r.words[call.index] != 0x94000000 or call.target % 4 != 0) return error.InvalidRegion;
                if (call.imported and (call.stub == null or call.target / 8 >= r.imports)) return error.InvalidRegion;
                if (call.stub) |stub| {
                    const auth = @import("method_auth.zig");
                    const mode: u20 = if (!r.arm64e) auth.unsigned else if (call.imported) 0 else call.auth orelse return error.UnknownPointerAuth;
                    const pattern = try auth.stub(mode);
                    if (r.words.len -| stub < pattern.len or !std.mem.eql(u32, r.words[stub..][0..pattern.len], pattern.words[0..pattern.len]) or call.target % 8 != 0) return error.InvalidRegion;
                }
                seen.set(call.index);
            }
            for (r.refs) |ref| {
                if (ref.index >= r.words.len or seen.isSet(ref.index)) return error.InvalidRegion;
                switch (ref.target.location) {
                    .pool => if (r.pool.len == 0 or ref.target.value > r.pool.len * 4) return error.InvalidRegion,
                    .code => if (ref.target.value > r.words.len * 4) return error.InvalidRegion,
                    .slot => if (ref.target.value % 8 != 0) return error.InvalidRegion,
                    .data => if (r.data.len == 0 or ref.target.value > r.data.len * 4) return error.InvalidRegion,
                    .binding => if (ref.target.value % 8 != 0 or ref.target.value / 8 >= r.imports) return error.InvalidRegion,
                    .image => {},
                }
                seen.set(ref.index);
            }
            return;
        }
        for (r.original, 0..) |word, i| {
            if (i >= r.words.len or r.words[i] != word) return;
        }
        if (!r.moved()) return error.NoChange;
    }

    pub fn spec(r: Region) seg.Spec {
        return .{ .name = r.name, .size = r.end(), .data_size = r.dataEnd(), .writable = false, .executable = true, .force_rebuild = r.force_rebuild };
    }

    pub fn placed(r: Region, a: Allocator, address: u64, base: u64, data_base: u64) !Placement {
        var p: Placement = .{ .body = if (r.moved()) try a.alloc(u32, r.bodyLen()) else &.{} };
        errdefer a.free(p.body);
        if (r.data.len != 0 and data_base == 0) return error.InvalidRegion;
        if (r.moved()) {
            const target = std.math.add(u64, base, r.delta) catch return error.AddressOverflow;
            const tail = std.math.add(u64, target, r.words.len * 4) catch return error.AddressOverflow;
            if (if (r.whole()) landing(r.original) else null) |bti| {
                if (r.original.len < 2) return error.ProtectedEntry;
                p.site[0] = bti;
                p.site[1] = try branch(address + 4, target);
            } else p.site[0] = try branch(address, target);
            for (r.words, 0..) |word, i| p.body[i] = word;
            if (!r.whole()) p.body[r.words.len] = try branch(tail, address + r.original.len * 4);
        } else @memcpy(p.site[0..r.words.len], r.words);
        const code_address = if (r.moved()) base + r.delta else address;
        for (r.calls) |call| {
            const pc = code_address + call.index * 4;
            const destination = if (call.stub) |stub| code_address + stub * 4 else call.target;
            const bl = (try branch(pc, destination)) | 0x80000000;
            if (r.moved()) p.body[call.index] = bl else p.site[call.index] = bl;
        }
        const pool = if (r.pool.len == 0) 0 else std.math.add(u64, base, r.poolOffset()) catch return error.AddressOverflow;
        const words = if (r.moved()) p.body[0..r.words.len] else p.site[0..r.words.len];
        const data = std.math.add(u64, data_base, r.data_delta) catch return error.AddressOverflow;
        for (r.refs) |ref| try ref.apply(words, code_address, pool, data);
        return p;
    }
};

pub const Placement = struct {
    site: [limit]u32 = @splat(nop),
    body: []u32,

    pub fn write(p: *const Placement, file: std.Io.File, io: std.Io, offset: u64, base: u64, data_offset: u64, r: Region) !void {
        try writeWords(file, io, offset, p.site[0..r.original.len]);
        if (r.moved()) try writeWords(file, io, base + r.delta, p.body[0..r.bodyLen()]);
        if (r.pool.len != 0) try file.writePositionalAll(io, std.mem.sliceAsBytes(r.pool), base + r.poolOffset());
        const skip = @as(usize, r.imports) * 2;
        if (skip < r.data.len) try file.writePositionalAll(io, std.mem.sliceAsBytes(r.data[skip..]), data_offset + r.data_delta + skip * 4);
    }
};

fn writeWords(file: std.Io.File, io: std.Io, offset: u64, words: []const u32) !void {
    try file.writePositionalAll(io, std.mem.sliceAsBytes(words), offset);
}

// 数据库可来自另一台机器。检查段内偏移，不能只检查原文件范围。
pub fn checkSlots(a: Allocator, rows: []const Entry) !void {
    const Slot = struct {
        start: u64,
        end: u64,
        fn less(_: void, x: @This(), y: @This()) bool {
            return x.start < y.start;
        }
    };
    var writable: std.ArrayList(Slot) = .empty;
    defer writable.deinit(a);
    var slots: std.ArrayList(Slot) = .empty;
    defer slots.deinit(a);
    for (rows) |e| {
        const r = e.region orelse continue;
        try r.validate(e.address);
        if (r.moved()) try slots.append(a, .{ .start = r.delta, .end = r.end() });
        if (r.data.len != 0) try writable.append(a, .{ .start = r.data_delta, .end = r.dataEnd() });
    }
    for ([_][]Slot{ slots.items, writable.items }) |items| {
        if (items.len < 2) continue;
        std.mem.sortUnstable(Slot, items, {}, Slot.less);
        for (items[1..], 0..) |slot, prev| if (slot.start < items[prev].end) return error.OverlappingPatches;
    }
}

pub fn addition(rows: []const Entry) !?seg.Spec {
    var result: ?seg.Spec = null;
    for (rows) |entry| {
        const r = entry.region orelse continue;
        if (!r.moved()) continue;
        if (result) |*s| {
            if (!std.mem.eql(u8, s.name, r.name)) return error.SegmentConflict;
            s.size = @max(s.size, r.end());
            s.force_rebuild = s.force_rebuild or r.force_rebuild;
            s.data_size = @max(s.data_size, r.dataEnd());
        } else result = r.spec();
    }
    return result;
}

pub fn overlaps(a: Entry, b: Entry) bool {
    if (a.offset < b.offset + b.size() and b.offset < a.offset + a.size()) return true;
    if (a.address -| b.address < b.size() and b.address -| a.address < a.size()) return true;
    const x = a.region orelse return false;
    const y = b.region orelse return false;
    if (x.data.len != 0 and y.data.len != 0 and x.data_delta < y.dataEnd() and y.data_delta < x.dataEnd()) return true;
    return x.moved() and y.moved() and x.delta < y.end() and y.delta < x.end();
}
