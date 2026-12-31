const std = @import("std");
const kuna = @import("kuna.zig");
const Cache = @import("project.zig").Cache;
const Allocator = std.mem.Allocator;
const Function = kuna.Function;
const Digest = kuna.Digest;

pub const Basis = enum {
    address,
    symbol,
    bytes,

    pub fn label(self: Basis) []const u8 {
        return switch (self) {
            .address => "同一文件",
            .symbol => "唯一符号",
            .bytes => "缓存字节",
        };
    }
};

pub const Pair = struct { index: usize, basis: Basis, identical: bool };
const Evidence = struct {
    // 只接收覆盖完整函数的连续指令。
    fn fingerprint(f: Function, lines: []const kuna.Instruction) ?Digest {
        if (f.size < 8 or lines.len < 2) return null;
        var hash = std.crypto.hash.Blake3.init(.{});
        var offset: u64 = 0;
        for (lines) |ins| {
            if (ins.address < f.address or ins.address - f.address != offset or ins.bytes.len == 0 or ins.bytes.len % 2 != 0) return null;
            for (ins.bytes) |ch| if (!std.ascii.isHex(ch)) return null;
            hash.update(ins.bytes);
            offset += ins.bytes.len / 2;
        }
        if (offset != f.size) return null;
        var digest: Digest = undefined;
        hash.final(&digest);
        return digest;
    }

    fn named(name: []const u8) bool {
        if (name.len == 0 or name[0] == '<' or std.ascii.startsWithIgnoreCase(name, "0x")) return false;
        for ([_][]const u8{ "sub_", "fun_", "func_", "fcn.", "loc_", "thunk_", "unknown_" }) |prefix| {
            if (!std.ascii.startsWithIgnoreCase(name, prefix)) continue;
            const tail = name[prefix.len..];
            _ = std.fmt.parseInt(u64, if (std.ascii.startsWithIgnoreCase(tail, "0x")) tail[2..] else tail, 16) catch continue;
            return false;
        }
        return true;
    }
};

// 同一键出现两次后永久标为歧义，不按遍历顺序认领。
fn unique(map: anytype, a: Allocator, key: anytype, value: usize) !void {
    const result = try map.getOrPut(a, key);
    result.value_ptr.* = if (result.found_existing) null else value;
}

pub const Code = std.AutoHashMapUnmanaged(u64, []const kuna.Instruction);
pub fn snapshot(a: Allocator, pages: *const Cache) !Code {
    var result: Code = .empty;
    var it = pages.ofKind(.assembly);
    while (it.next()) |p| {
        const page = p.*;
        if (!page.truncated) try result.put(a, page.request.address, page.instructions);
    }
    return result;
}

const Index = struct {
    addresses: std.AutoHashMapUnmanaged(u64, ?usize) = .empty,
    symbols: std.StringHashMapUnmanaged(?usize) = .empty,
    hashes: std.AutoHashMapUnmanaged(Digest, ?usize) = .empty,
    code: std.AutoHashMapUnmanaged(usize, Digest) = .empty,

    fn build(a: Allocator, functions: []const Function, pages: Code, same: bool) !Index {
        var result: Index = .{};
        for (functions, 0..) |f, i| {
            try unique(&result.addresses, a, f.address, i);
            if (same) continue;
            if (Evidence.named(f.name)) try unique(&result.symbols, a, f.name, i);
            const lines = pages.get(f.address) orelse continue;
            const hash = Evidence.fingerprint(f, lines) orelse continue;
            try result.code.put(a, i, hash);
            try unique(&result.hashes, a, hash, i);
        }
        return result;
    }
};

pub const Alignment = struct {
    pairs: []?Pair,
    used: []bool,
    addresses: std.AutoHashMapUnmanaged(u64, ?usize),
    symbols: usize = 0,
    bytes: usize = 0,
    moved: usize = 0,

    pub fn match(self: *const Alignment, address: u64) ?Pair {
        const idx = (self.addresses.get(address) orelse null) orelse return null;
        return self.pairs[idx];
    }
};

// 两轮匹配保证唯一原始符号优先于机器码。
pub fn compare(a: Allocator, old: []const Function, new: []const Function, left: Code, right: Code, same: bool) !Alignment {
    const lhs = try Index.build(a, old, left, same);
    const rhs = try Index.build(a, new, right, same);
    const pairs = try a.alloc(?Pair, old.len);
    @memset(pairs, null);
    const used = try a.alloc(bool, new.len);
    @memset(used, false);
    var out: Alignment = .{ .pairs = pairs, .used = used, .addresses = lhs.addresses };
    for (old, 0..) |f, i| {
        if ((lhs.addresses.get(f.address) orelse null) != i) continue;
        const idx = if (same) rhs.addresses.get(f.address) else rhs.symbols.get(f.name);
        const j = (idx orelse null) orelse continue;
        if (!same and (lhs.symbols.get(f.name) orelse null) != i) continue;
        if ((rhs.addresses.get(new[j].address) orelse null) != j) continue;
        const hash = lhs.code.get(i);
        const identical = same or (hash != null and std.meta.eql(hash, rhs.code.get(j)));
        pairs[i] = .{ .index = j, .basis = if (same) .address else .symbol, .identical = identical };
        used[j] = true;
        if (!same) out.symbols += 1;
        if (f.address != new[j].address) out.moved += 1;
    }
    if (same) return out;
    var it = lhs.code.iterator();
    while (it.next()) |item| {
        const i = item.key_ptr.*;
        const hash = item.value_ptr.*;
        if (pairs[i] != null or (lhs.hashes.get(hash) orelse null) != i) continue;
        const j = (rhs.hashes.get(hash) orelse null) orelse continue;
        if (used[j] or (lhs.addresses.get(old[i].address) orelse null) != i or (rhs.addresses.get(new[j].address) orelse null) != j) continue;
        pairs[i] = .{ .index = j, .basis = .bytes, .identical = true };
        used[j] = true;
        out.bytes += 1;
        if (old[i].address != new[j].address) out.moved += 1;
    }
    return out;
}
