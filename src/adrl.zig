const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const W = @import("workspace.zig").Workspace;
const v = @import("style.zig");
const Ins = kuna.Instruction;
const Page = kuna.Snapshot;

fn word(ins: Ins) ?u32 {
    if (ins.bytes.len != 8) return null;
    var bytes: [4]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, ins.bytes) catch return null;
    return std.mem.readInt(u32, &bytes, .little);
}

// 限于同一 X 寄存器的连续指令，保留临时寄存器有独立用途的情况。
pub fn target(first: Ins, second: Ins) ?u64 {
    if (!std.ascii.eqlIgnoreCase(first.mnemonic, "adrp") or !std.ascii.eqlIgnoreCase(second.mnemonic, "add")) return null;
    if (first.address & 3 != 0 or second.address -| first.address != 4) return null;
    const p = word(first) orelse return null;
    const a = word(second) orelse return null;
    const rd = p & 31;
    if (p & 0x9f000000 != 0x90000000 or a & 0xffc00000 != 0x91000000 or rd == 31 or a & 31 != rd or (a >> 5) & 31 != rd) return null;
    const hi = (p >> 5) & 0x7ffff;
    const lo = (p >> 29) & 3;
    const delta: i21 = @bitCast(@as(u21, @truncate((hi << 2) | lo)));
    const base = (first.address & ~@as(u64, 4095)) +% @as(u64, @bitCast(@as(i64, delta) << 12));
    return base +% ((a >> 10) & 4095);
}

const Pair = struct { index: usize, ins: Ins, addr: u64 };

// 原始配对始终保留。只在定义变更时重算本页仍可合并的配对。
const Filter = struct {
    arena: std.mem.Allocator,
    revision: ?usize = null,
    storage: []Pair = &.{},
    visible: []const Pair = &.{},

    fn update(f: *Filter, w: *const W, all: []const Pair) []const Pair {
        const defs = &w.data_defs;
        if (f.revision == defs.revision) return f.visible;
        f.revision = defs.revision;
        f.visible = all;
        var entries = defs.from(all[0].ins.address);
        var count: usize = 0;
        for (all, 0..) |p, i| {
            const start = p.ins.address;
            while (entries.len > 0 and entries[0].last() < start) entries = entries[1..];
            if (entries.len == 0) {
                if (i == count) return all;
                @memcpy(f.storage[count..][0 .. all.len - i], all[i..]);
                count += all.len - i;
                break;
            }
            if (entries[0].address <= start +| 7) {
                if (i == count) {
                    if (f.storage.len == 0) f.storage = f.arena.alloc(Pair, all.len) catch @panic("OOM");
                    @memcpy(f.storage[0..i], all[0..i]);
                }
                continue;
            }
            if (i != count) f.storage[count] = p;
            count += 1;
        }
        if (count != all.len) f.visible = f.storage[0..count];
        return f.visible;
    }
};

// 只保存折叠点，原始指令仍用于调试、字节定位和汇编编辑。
pub const Index = struct {
    pairs: []const Pair = &.{},
    filter: ?*Filter = null,

    pub fn build(page: *Page) !Index {
        const a = page.arena.allocator();
        var pairs: std.ArrayList(Pair) = .empty;
        const instructions = page.instructions;
        var branches: std.DynamicBitSetUnmanaged = .{};
        for (instructions, 0..) |ins, i| {
            if (i + 1 == instructions.len) break;
            const add = instructions[i + 1];
            const addr = target(ins, add) orelse continue;
            if (page.arrows.edges.len != 0) {
                if (branches.bit_length == 0) {
                    branches = try .initEmpty(a, instructions.len);
                    for (page.arrows.edges) |edge| branches.set(edge.to);
                }
                if (branches.isSet(i + 1)) continue;
            }
            const args = try std.fmt.allocPrint(a, "X{d},0x{x}", .{ word(ins).? & 31, addr });
            try pairs.append(a, .{ .index = i, .addr = addr, .ins = .{
                .address = ins.address,
                .mnemonic = "ADRL",
                .bytes = try std.mem.concat(a, u8, &.{ ins.bytes, add.bytes }),
                .operands = args,
            } });
        }
        if (pairs.items.len == 0) return .{};
        const filter = try a.create(Filter);
        filter.* = .{ .arena = a };
        return .{ .pairs = pairs.items, .filter = filter };
    }

    fn lower(self: Index, value: usize, comptime visible: bool) usize {
        var lo: usize = 0;
        var hi = self.pairs.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.pairs[mid].index - (if (visible) mid else 0) < value) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    pub fn visual(self: Index, i: usize) usize {
        return i - self.lower(i, false);
    }

    pub fn original(self: Index, row: usize) usize {
        return row + self.lower(row, true);
    }

    pub fn pair(self: Index, i: usize) ?Pair {
        const n = self.lower(i, false);
        return if (n < self.pairs.len and self.pairs[n].index == i) self.pairs[n] else null;
    }

    pub fn instruction(self: Index, page: *const Page, i: usize) Ins {
        return if (self.pair(i)) |p| p.ins else page.instructions[i];
    }
};

pub fn index(w: *const W, page: *const Page) Index {
    if (!w.layouts.adrl) return .{};
    const filter = page.adrl.filter orelse return page.adrl;
    if (w.data_defs.entries.items.len == 0) return page.adrl;
    return .{ .pairs = filter.update(w, page.adrl.pairs) };
}

pub fn toggle(w: *W) void {
    w.layouts.adrl = !w.layouts.adrl;
    w.reveal_instruction = true;
    w.operand = null;
    w.panels.scroll = .{};
    for (w.tabs.previews[0..w.tabs.len]) |*preview| preview.reveal = true;
    w.saved = false;
    if (w.layouts.adrl) w.load();
}

pub fn string(w: *const W, addr: u64) ?[]const u8 {
    const page = w.cached(.strings) orelse return null;
    return (@import("strings.zig").lookup(page, addr) orelse return null).text;
}

pub fn caption(w: *const W, c: *ui.Context, p: Pair) void {
    const text = string(w, p.addr) orelse return;
    const area = ui.div(c).row().pl(12).maxW(350).clip().tooltip(text, .{});
    defer area.end();
    var end = @min(120, text.len);
    while (end < text.len and text[end] & 0xc0 == 0x80) end -= 1;
    const visible = text[0..end];
    const clean = if (std.mem.findAny(u8, visible, "\n\r\t") != null) blk: {
        const copy = c.alloc().dupe(u8, visible) catch return;
        for (copy) |*ch| if (std.ascii.isWhitespace(ch.*)) {
            ch.* = ' ';
        };
        break :blk copy;
    } else visible;
    const label = c.print("\"{s}{s}\"", .{ clean, if (end == text.len) "" else "…" });
    ui.text(c, label, .{ .size = 13, .mono = true, .color = v.gold, .truncate = .ellipsis });
}
