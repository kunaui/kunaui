const std = @import("std");
const kuna = @import("kuna.zig");
const Target = @import("convention.zig").Target;
const Ins = kuna.Instruction;
const eq = std.ascii.eqlIgnoreCase;

// 记录寄存器里的地址和从该地址读出的指针，两者不能混用。
const Value = struct {
    address: u64,
    source: usize,
    loaded: bool = false,

    fn offset(v: Value, delta: u64, load: bool) ?Value {
        if (v.loaded) return null;
        return .{ .address = v.address +% delta, .source = v.source, .loaded = load };
    }
};

const limit = 12;
const Registers = struct {
    values: [32]Value = undefined,
    known: u32 = 0,
    stores: [limit]u64 = undefined,
    count: usize = 0,

    fn put(r: *Registers, dst: u8, value: ?Value) void {
        const mask = @as(u32, 1) << @intCast(dst);
        if (value) |v| {
            r.values[dst] = v;
            r.known |= mask;
        } else r.known &= ~mask;
    }

    fn get(r: *const Registers, reg: u8) ?Value {
        return if ((r.known >> @intCast(reg)) & 1 != 0) r.values[reg] else null;
    }

    fn store(r: *Registers, dest: ?Value) void {
        const addr = dest orelse return;
        r.stores[r.count] = addr.address;
        r.count += 1;
    }
};

fn signed(n: anytype) u64 {
    return @bitCast(@as(i64, n));
}

fn armWord(ins: Ins) ?u32 {
    if (ins.bytes.len != 8 or ins.address & 3 != 0) return null;
    var b: [4]u8 = undefined;
    _ = std.fmt.hexToBytes(&b, ins.bytes) catch return null;
    return std.mem.readInt(u32, &b, .little);
}

fn armStep(r: *Registers, ins: Ins, i: usize) bool {
    const op = armWord(ins) orelse return false;
    const dst: u8 = @intCast(op & 31);
    const rn: u8 = @intCast((op >> 5) & 31);
    if (op == 0xd503201f) return true;
    if (dst == 31) return false;
    if (op & 0x1f000000 == 0x10000000) {
        // ADR、ADRP 的 immlo 位于指令高两位附近。
        const imm: i21 = @bitCast(@as(u21, @truncate(((op >> 5) & 0x7ffff) << 2 | ((op >> 29) & 3))));
        const page = op >> 31 != 0;
        const addr = if (page) (ins.address & ~@as(u64, 4095)) +% (signed(imm) << 12) else ins.address +% signed(imm);
        r.put(dst, .{ .address = addr, .source = i });
    } else if (op & 0xff800000 == 0x91000000) {
        const delta: u64 = (op >> 10) & 4095;
        r.put(dst, if (r.get(rn)) |v| v.offset(if (op & 0x400000 != 0) delta << 12 else delta, false) else null);
    } else if (op & 0xff800000 == 0xf9000000) {
        const load = op & 0x400000 != 0;
        const value = if (r.get(rn)) |v| v.offset(((op >> 10) & 4095) * 8, load) else null;
        if (load) r.put(dst, value) else r.store(value);
    } else if (op & 0xff000000 == 0x58000000) {
        const delta: i19 = @bitCast(@as(u19, @truncate(op >> 5)));
        r.put(dst, .{ .address = ins.address +% (signed(delta) << 2), .source = i, .loaded = true });
    } else if (op & 0xffe0ffe0 == 0xaa0003e0) {
        r.put(dst, r.get(@intCast((op >> 16) & 31)));
    } else if (op & 0x7f800000 == 0x52800000 or op & 0xff800000 == 0xf2800000) {
        // MOVZ 建立常量，MOVK 只能替换已知常量中的半字。
        const shift: u6 = @intCast(((op >> 21) & 3) * 16);
        if (op >> 31 == 0 and shift >= 32) return false;
        const part = @as(u64, (op >> 5) & 65535) << shift;
        if (op & 0x20000000 == 0) {
            r.put(dst, .{ .address = part, .source = i });
        } else if (r.get(dst)) |v| {
            const addr = (v.address & ~(@as(u64, 65535) << shift)) | part;
            r.put(dst, if (!v.loaded) .{ .address = addr, .source = v.source } else null);
        }
    } else return false;
    return true;
}

const X86 = struct {
    body: []const u8,
    rex: u8,
    next: u64,
    narrow: bool,
    unsupported: bool,

    fn decode(ins: Ins, target: Target, buf: *[15]u8) ?X86 {
        if (ins.bytes.len > buf.len * 2 or ins.bytes.len % 2 != 0) return null;
        const bytes = std.fmt.hexToBytes(buf, ins.bytes) catch return null;
        const narrow = target == .win32 or target == .sysv32;
        var pos: usize = 0;
        var unsupported = false;
        while (pos < bytes.len) : (pos += 1) switch (bytes[pos]) {
            0x3e, 0xf2 => {}, // NOTRACK、BND
            0x26, 0x2e, 0x36, 0x64, 0x65, 0x66, 0x67, 0xf0, 0xf3 => unsupported = true,
            else => break,
        };
        var rex: u8 = 0;
        if (!narrow and pos < bytes.len and bytes[pos] & 0xf0 == 0x40) {
            rex = bytes[pos];
            pos += 1;
        }
        if (pos + 2 > bytes.len) return null;
        return .{ .body = bytes[pos..], .rex = rex, .next = ins.address +% bytes.len, .narrow = narrow, .unsupported = unsupported };
    }

    fn rm(x: X86) u8 {
        return x.body[1] & 7 | (x.rex & 1) * 8;
    }

    // 不把变址寄存器、段基址或 SIB 无基址编码当成 RIP 相对地址。
    fn memory(x: X86, r: *const Registers, i: usize, load: bool) ?Value {
        const mod = x.body[1] >> 6;
        const base = x.rm();
        if (mod == 3 or base & 7 == 4) return null;
        if (mod == 0 and base & 7 == 5) {
            if (x.body.len != 6) return null;
            const disp = std.mem.readInt(u32, x.body[2..6], .little);
            const addr = if (x.narrow) disp else x.next +% signed(@as(i32, @bitCast(disp)));
            return .{ .address = addr, .source = i, .loaded = load };
        }
        const delta: u64 = switch (mod) {
            0 => if (x.body.len == 2) 0 else return null,
            1 => if (x.body.len == 3) signed(@as(i8, @bitCast(x.body[2]))) else return null,
            2 => if (x.body.len == 6) signed(std.mem.readInt(i32, x.body[2..6], .little)) else return null,
            else => return null,
        };
        const value = (r.get(base) orelse return null).offset(delta, load) orelse return null;
        if (x.narrow and value.address > std.math.maxInt(u32)) return null;
        return value;
    }
};

fn x86Step(r: *Registers, ins: Ins, target: Target, i: usize) bool {
    if (eq(ins.bytes, "90")) return true;
    var buf: [15]u8 = undefined;
    const x = X86.decode(ins, target, &buf) orelse return false;
    if (x.unsupported) return false;
    const b = x.body;
    const wide = x.rex & 8 != 0;
    const reg = (b[1] >> 3) & 7 | (x.rex & 4) * 2;
    const mod = b[1] >> 6;
    switch (b[0]) {
        0xb8...0xbf => {
            const addr: u64 = if (wide and b.len == 9) std.mem.readInt(u64, b[1..9], .little) else if (!wide and b.len == 5) std.mem.readInt(u32, b[1..5], .little) else return false;
            r.put((b[0] & 7) | (x.rex & 1) * 8, .{ .address = addr, .source = i });
        },
        0xc7 => {
            if (mod != 3 or reg != 0 or b.len != 6) return false;
            const imm = std.mem.readInt(u32, b[2..6], .little);
            r.put(x.rm(), .{ .address = if (wide) signed(@as(i32, @bitCast(imm))) else imm, .source = i });
        },
        0x8b, 0x89, 0x8d => {
            if (mod == 3) {
                if (b.len != 2 or b[0] == 0x8d) return false;
                const dst = if (b[0] == 0x89) x.rm() else reg;
                const src = if (b[0] == 0x89) reg else x.rm();
                r.put(dst, if (wide or x.narrow) r.get(src) else null);
            } else if (b[0] == 0x89) {
                r.store(x.memory(r, i, false));
            } else {
                r.put(reg, if (wide or x.narrow) x.memory(r, i, b[0] == 0x8b) else null);
            }
        },
        0x31, 0x33 => {
            if (mod != 3 or b.len != 2) return false;
            r.put(if (b[0] == 0x31) x.rm() else reg, null);
        },
        else => return false,
    }
    return true;
}

pub const Call = struct {
    value: ?Value = null,
    overwritten: bool = false,
};

/// 只在调用点的直线前缀内追踪。合流、间断、未知写入和其他调用会截断传播。
pub fn trace(page: *const kuna.Snapshot, target: Target, i: usize, first_code: usize) ?Call {
    const ins = page.instructions[i];
    const arm = target == .arm64 or target == .win_arm64;
    var buf: [15]u8 = undefined;
    var x: X86 = undefined;
    var reg: ?u8 = null;
    if (arm) {
        if (eq(ins.mnemonic, "blraa") or eq(ins.mnemonic, "blrab") or eq(ins.mnemonic, "blraaz") or eq(ins.mnemonic, "blrabz")) return .{};
        if (!eq(ins.mnemonic, "blr")) return null;
        const op = armWord(ins) orelse return .{};
        if (op & 0xfffffc1f != 0xd63f0000) return .{};
        reg = @intCast((op >> 5) & 31);
    } else {
        if (!eq(ins.mnemonic, "call") and !eq(ins.mnemonic, "callq") and !eq(ins.mnemonic, "callf")) return null;
        x = X86.decode(ins, target, &buf) orelse return null;
        if (x.body[0] != 0xff or x.body[1] & 0x30 != 0x10) return null;
        if (x.unsupported or x.body[1] & 8 != 0) return .{};
        if (x.body[1] >> 6 == 3) {
            if (x.body.len != 2) return .{};
            reg = x.rm();
        }
    }
    var first = @max(i -| limit, first_code);
    for (page.arrows.visible(first, i + 1).edges) |edge| {
        if (edge.to <= i) first = @max(first, edge.to);
    }
    var r: Registers = .{};
    for (page.instructions[first..i], first..) |prev, j| {
        if (prev.bytes.len == 0 or page.instructions[j + 1].address -| prev.address != prev.bytes.len / 2) {
            r.known = 0;
            continue;
        }
        if (!(if (arm) armStep(&r, prev, j) else x86Step(&r, prev, target, j))) r.known = 0;
    }
    const value = (if (reg) |rn| r.get(rn) else x.memory(&r, i, true)) orelse return .{};
    return .{ .value = value, .overwritten = value.loaded and std.mem.findScalar(u64, r.stores[0..r.count], value.address) != null };
}
