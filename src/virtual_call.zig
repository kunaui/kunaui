const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const kuna = @import("kuna.zig");
const browser = @import("vtables.zig");
const Target = @import("convention.zig").Target;
const v = @import("style.zig");
const Ins = kuna.Instruction;
const Position = kuna.VPosition;
const eq = std.ascii.eqlIgnoreCase;

// 指针链只接受两次加载，期间 this 必须仍在调用约定指定的寄存器内。
const Chain = struct {
    receiver: u8,
    vptr: ?u8 = null,
    method: ?u8 = null,
    displacement: u32 = 0,

    fn load(s: *Chain, dst: u8, base: u8, offset: u32) bool {
        if (dst == s.receiver or s.method != null) return false;
        if (s.vptr) |reg| {
            if (base != reg) return false;
            s.method = dst;
            s.displacement = offset;
        } else {
            if (base != s.receiver or offset != 0) return false;
            s.vptr = dst;
        }
        return true;
    }
};

fn armOffset(instructions: []const Ins) ?u32 {
    var chain = Chain{ .receiver = 0 };
    for (instructions, 0..) |ins, i| {
        if (ins.address & 3 != 0 or ins.bytes.len != 8) return null;
        var bytes: [4]u8 = undefined;
        _ = std.fmt.hexToBytes(&bytes, ins.bytes) catch return null;
        const op = std.mem.readInt(u32, &bytes, .little);
        const rn: u8 = @intCast((op >> 5) & 31);
        if (i == instructions.len - 1) {
            const branch: u32 = if (eq(ins.mnemonic, "blr")) 0xd63f0000 else 0xd61f0000;
            if (op & 0xfffffc1f != branch or chain.method != rn) return null;
            return chain.displacement;
        }
        if (instructions[i + 1].address -| ins.address != 4) return null;
        // BTI、返回地址签名、栈帧建立、向栈中保存寄存器。
        switch (op) {
            0xd503245f, 0xd503233f, 0xd503237f, 0xd503201f => continue,
            else => {},
        }
        if (op & 0xffc003ff == 0xd10003ff or op & 0xffc003ff == 0x910003fd) continue;
        if (op & 0xff4003e0 == 0xa90003e0) continue;
        // LDR Xt, [Xn, #imm] 的无符号立即数以 8 字节为单位。
        const rt: u8 = @intCast(op & 31);
        if (op & 0xffc00000 != 0xf9400000 or rt >= 29) return null;
        if (!chain.load(rt, rn, ((op >> 10) & 4095) * 8)) return null;
    }
    return null;
}

fn x86Prologue(bytes: []const u8, wide: bool) bool {
    if (bytes.len == 1) return switch (bytes[0]) {
        0x50...0x57, 0x90 => true,
        else => false,
    };
    if (wide and bytes.len == 2 and bytes[0] == 0x41 and bytes[1] >= 0x50 and bytes[1] <= 0x57) return true;
    if (std.mem.eql(u8, bytes, if (wide) "\xf3\x0f\x1e\xfa" else "\xf3\x0f\x1e\xfb")) return true;
    if (wide and bytes[0] != 0x48) return false;
    const body = if (wide) bytes[1..] else bytes;
    return std.mem.eql(u8, body, "\x89\xe5") or std.mem.eql(u8, body, "\x8b\xec") or
        (body.len == 3 and body[0] == 0x83 and body[1] == 0xec) or
        (body.len == 6 and body[0] == 0x81 and body[1] == 0xec);
}

// 只接受单个基址寄存器加非负常量，排除 SIB、RIP 相对寻址和段前缀。
fn x86Offset(instructions: []const Ins, target: Target) ?u32 {
    var chain = Chain{ .receiver = if (target == .sysv64) 7 else 1 };
    const wide = target != .win32;
    for (instructions, 0..) |ins, i| {
        var buf: [15]u8 = undefined;
        if (ins.bytes.len == 0 or ins.bytes.len > 2 * buf.len) return null;
        const bytes = std.fmt.hexToBytes(&buf, ins.bytes) catch return null;
        const last = i == instructions.len - 1;
        if (!last) {
            if (instructions[i + 1].address -| ins.address != bytes.len) return null;
            if (x86Prologue(bytes, wide)) continue;
        }
        const rex: u8 = if (wide and bytes[0] & 0xf0 == 0x40) bytes[0] else 0;
        const body = if (rex != 0) bytes[1..] else bytes;
        if (body.len < 2) return null;
        const mode = body[1] >> 6;
        const reg = (body[1] >> 3) & 7;
        const rm = body[1] & 7;
        const base = rm + (rex & 1) * 8;
        if (last) {
            const call = eq(ins.mnemonic, "call") or eq(ins.mnemonic, "callq");
            if (body[0] != 0xff or reg != @as(u8, if (call) 2 else 4)) return null;
            if (mode == 3) {
                if (body.len != 2 or chain.method != base) return null;
                return chain.displacement;
            }
            if (chain.method != null or chain.vptr != base) return null;
        } else if (body[0] != 0x8b or (wide and rex & 8 == 0)) return null;
        if (rm == 4 or (mode == 0 and rm == 5)) return null;
        const offset: u32 = switch (mode) {
            0 => if (body.len == 2) 0 else return null,
            1 => if (body.len == 3 and body[2] < 128) body[2] else return null,
            2 => if (body.len == 6 and body[5] < 128) std.mem.readInt(u32, body[2..6], .little) else return null,
            else => return null,
        };
        if (last) return offset;
        const dst = reg + (rex & 4) * 2;
        if (dst == 4 or dst == 5 or !chain.load(dst, base, offset)) return null;
    }
    return null;
}

// Kuna 按地址点升序导出虚表。只在间接调用指向已知槽地址时查表。
fn tableAt(tables: []const kuna.VTable, address: u64) ?usize {
    var lo: usize = 0;
    var hi = tables.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (tables[mid].address <= address) lo = mid + 1 else hi = mid;
    }
    if (lo == 0) return null;
    if (lo >= 2) {
        const prev = tables[lo - 2];
        if (prev.address == tables[lo - 1].address or (prev.slots.len != 0 and prev.slots[prev.slots.len - 1].address >= address)) return null;
    }
    return lo - 1;
}

fn position(table: kuna.VTable, target: Target, index: usize, offset: u64) ?Position {
    const width: u64 = switch (target) {
        .sysv64, .win64, .arm64, .win_arm64 => 8,
        .sysv32, .win32 => 4,
        else => return null,
    };
    const windows = target == .win32 or target == .win64 or target == .win_arm64;
    if (!eq(table.abi, if (windows) "MSVC" else "Itanium")) return null;
    const n = offset / width;
    if (offset % width != 0 or n >= table.slots.len or table.slots[0].address != table.address) return null;
    const slot = table.slots[@intCast(n)];
    if (slot.address < table.address or slot.address - table.address != offset or (slot.target orelse 0) == 0) return null;
    return .{ .table = @intCast(index), .slot = @intCast(n) };
}

/// 从已解码的指针加载地址定位槽，不能用函数地址反查。
pub fn slotAt(obj: kuna.Object, address: u64) ?Position {
    const tables = obj.vtables orelse return null;
    const index = tableAt(tables, address) orelse return null;
    const table = tables[index];
    return position(table, Target.detect(obj.format, obj.arch), index, address - table.address);
}

/// 只标注已知槽地址，或能从唯一虚方法入口连续跟踪到调用点的 this。
pub fn candidate(object: *const kuna.Snapshot, page: *const kuna.Snapshot, i: usize) ?Position {
    const obj = object.object orelse return null;
    const target = Target.detect(obj.format, obj.arch);
    if (@import("indirect_scan.zig").trace(page, target, i, 0)) |call| {
        if (call.value) |value| return if (value.loaded and !call.overwritten) slotAt(obj, value.address) else null;
    }
    return receiverSlot(object, page, target, i);
}

/// 普通间接调用无法确定地址时，检查入口 this 指针的连续加载链。
pub fn receiverSlot(object: *const kuna.Snapshot, page: *const kuna.Snapshot, target: Target, i: usize) ?Position {
    if (i == 0 or i > 12 or target == .sysv32 or page.instructions[0].address != page.request.address) return null;
    const tables = object.object.?.vtables orelse return null;
    const arm = target == .arm64 or target == .win_arm64;
    const op = page.instructions[i].mnemonic;
    if (arm) {
        if (!eq(op, "blr") and !eq(op, "br")) return null;
    } else if (!eq(op, "call") and !eq(op, "callq") and !eq(op, "jmp")) return null;
    const pos = object.virtual_methods.get(page.request.address) orelse return null;
    if (pos.count != 1) return null;
    // 跳转按区间起点排序，拒绝任何穿入或离开这段前缀的控制流。
    if (page.arrows.edges.len != 0) {
        const edge = page.arrows.edges[0];
        if (@min(edge.from, edge.to) <= i) return null;
    }
    const prefix = page.instructions[0 .. i + 1];
    const offset = (if (arm) armOffset(prefix) else x86Offset(prefix, target)) orelse return null;
    const slot = position(tables[pos.table], target, pos.table, offset) orelse return null;
    if (tableAt(tables, tables[pos.table].slots[slot.slot].address) != pos.table) return null;
    return slot;
}

/// 单独查看伪代码时，只为有行映射且已有虚表的函数补取汇编。
pub fn needsAssembly(w: *const W) bool {
    if (w.current.kind != .pseudocode or w.current.data_only or w.offline or w.panels.failed.get(.assembly) or w.cached(.assembly) != null) return false;
    const code = w.cached(.pseudocode) orelse return false;
    const object = w.cached(.object) orelse return false;
    if (code.links.len == 0 or object.virtual_methods.count() == 0) return false;
    return switch (Target.current(w)) {
        .sysv64, .win64, .sysv32, .win32, .arm64, .win_arm64 => true,
        else => false,
    };
}

pub const Note = struct { site: u64, pos: Position };

/// 点击候选时保留确切表和槽，不按可能共享的实现地址反查。
pub fn caption(w: *W, c: *ui.Context, note: Note) void {
    const object = w.cached(.object) orelse return;
    const pos = note.pos;
    const table = object.object.?.vtables.?[pos.table];
    const slot = table.slots[pos.slot];
    const name = browser.label(w, slot);
    const tip = c.print("调用点 0x{x} · {s} · 虚表 0x{x}\n#{d}  0x{x} → 0x{x} · {s} · 查看虚表", .{ note.site, w.vtables.aliases.name(table), table.address, pos.slot, slot.address, slot.target.?, name });
    ui.key(c, "virtual-call");
    const box = ui.div(c).row().pl(12).gap(6).itemsCenter().control().tooltip(tip, .{});
    defer box.end();
    const color = if (box.interaction().hovered) v.ink else v.mint;
    const title = c.print("虚调用候选 #{d}", .{pos.slot});
    c.addA11y(box.index, .button, c.print("{s} {s}", .{ title, name }), tip, false, true);
    v.text(c, title, 12, color);
    const label = ui.div(c).row().maxW(140).clip();
    ui.text(c, name, .{ .size = 12, .color = color, .mono = true, .truncate = .ellipsis });
    label.end();
    if (box.clicked()) {
        w.openDialog(.vtables);
        if (w.dialog == .vtables) w.vtables.pending = pos;
    }
}
