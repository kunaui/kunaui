const std = @import("std");

pub const max_pool = 1024 * 1024;
pub const Kind = enum { page, offset, got, adr, literal };
pub const Location = enum { image, pool, code, slot, data, binding };
pub const Target = struct {
    location: Location,
    value: u64,

    pub fn add(t: Target, delta: i64) !Target {
        return .{ .location = t.location, .value = std.math.cast(u64, @as(i128, t.value) + delta) orelse return error.AddressOverflow };
    }
};

pub const Pointer = struct {
    offset: u64,
    target: Target,
    auth: ?u19 = null,

    pub fn address(p: Pointer, rx: u64, rw: u64) !u64 {
        const base: u64 = switch (p.target.location) {
            .code, .pool => rx,
            .data => rw,
            .image => 0,
            else => return error.UnsupportedData,
        };
        return std.math.add(u64, base, p.target.value) catch return error.AddressOverflow;
    }
};

pub const Ref = struct {
    index: usize,
    kind: Kind,
    target: Target,

    pub fn resolve(r: Ref, code: u64, pool: u64, data: u64) !u64 {
        const base: u64 = switch (r.target.location) {
            .pool => pool,
            .data, .binding => data,
            .code => code,
            .slot, .image => 0,
        };
        return std.math.add(u64, base, r.target.value) catch return error.AddressOverflow;
    }

    pub fn apply(r: Ref, words: []u32, code: u64, pool: u64, data: u64) !void {
        if (r.index >= words.len) return error.InvalidRegion;
        const pc = code + r.index * 4;
        const dst = try r.resolve(code, pool, data);
        const low: u32 = @truncate(dst & 4095);
        const w = words[r.index];
        const out = &words[r.index];
        switch (r.kind) {
            .page, .adr => {
                const page = r.kind == .page;
                const op: u32 = if (page) 0x90000000 else 0x10000000;
                if (w & 0x9f000000 != op) return error.InvalidRegion;
                const shift: u7 = if (page) 12 else 0;
                const diff = (@as(i128, dst) >> shift) - (@as(i128, pc) >> shift);
                const imm: u21 = @bitCast(std.math.cast(i21, diff) orelse return error.TargetOutOfRange);
                out.* = op | (w & 31) | (@as(u32, imm & 3) << 29) | (@as(u32, imm >> 2) << 5);
            },
            .literal => {
                if (w & 0x3b000000 != 0x18000000 or dst % 4 != 0) return error.InvalidRegion;
                const imm: u19 = @bitCast(std.math.cast(i19, @divExact(@as(i128, dst) - pc, 4)) orelse return error.TargetOutOfRange);
                out.* = (w & 0xff00001f) | (@as(u32, imm) << 5);
            },
            .got, .offset => {
                // 已知本地符号可把 GOT 取址改为同寄存器 ADD。导入槽必须保留 LDR。
                if (r.kind == .got) {
                    if (w & 0xffc00000 != 0xf9400000) return error.InvalidRegion;
                    if (r.target.location != .slot and r.target.location != .binding) {
                        out.* = 0x91000000 | (w & 0x3ff) | (low << 10);
                        return;
                    }
                }
                const scale: u5 = if (w & 0xffc00000 == 0x91000000) 0 else if (w & 0x3b000000 == 0x39000000)
                    (if (w & 0x04800000 == 0x04800000) 4 else @intCast(w >> 30))
                else
                    return error.InvalidRegion;
                if ((low >> scale) << scale != low) return error.UnalignedTarget;
                out.* = (w & 0xffc003ff) | ((low >> scale) << 10);
            },
        }
    }
};
