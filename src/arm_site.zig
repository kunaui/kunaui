const std = @import("std");
const kuna = @import("kuna.zig");
const expression = @import("arm_expression.zig");
const regions = @import("arm_region.zig");
const mem = std.mem;

fn trim(s: []const u8) []const u8 {
    return mem.trim(u8, s, " \t\r");
}

pub const Statement = struct {
    lhs: []const u8,
    rhs: []const u8,

    pub fn parse(line: []const u8) !Statement {
        const raw = trim(line);
        const text = trim(if (mem.endsWith(u8, raw, ";")) raw[0 .. raw.len - 1] else raw);
        if (mem.startsWith(u8, text, "return") and text.len > 6 and mem.findScalar(u8, " \t(", text[6]) != null)
            return .{ .lhs = "return", .rhs = trim(text[6..]) };
        const split = mem.findScalar(u8, text, '=') orelse return error.UnsupportedStatement;
        const lhs = trim(text[0..split]);
        if (lhs.len == 0 or std.ascii.isDigit(lhs[0])) return error.UnsupportedStatement;
        for (lhs) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return error.UnsupportedStatement;
        return .{ .lhs = lhs, .rhs = trim(text[split + 1 ..]) };
    }

    fn isReturn(s: Statement) bool {
        return mem.eql(u8, s.lhs, "return");
    }
};

pub const Site = struct {
    address: u64,
    original: [regions.limit]u32 = undefined,
    len: usize = 0,
    src: u5,
    dst: u5,
    wide: bool,
    variable: ?[]const u8,
    statement: Statement,

    pub fn compile(site: *const Site, text: []const u8) !expression.Program {
        const edit = try Statement.parse(text);
        if (!mem.eql(u8, edit.lhs, site.statement.lhs)) return error.ChangedDestination;
        if (mem.eql(u8, edit.rhs, site.statement.rhs)) return error.NoChange;
        return expression.compile(edit.rhs, site.variable, site.src, site.dst, site.wide);
    }
};

pub fn instruction(ins: kuna.Instruction) !u32 {
    if (ins.bytes.len != 8 or ins.address & 3 != 0) return error.InvalidInstruction;
    var buf: [4]u8 = undefined;
    _ = try std.fmt.hexToBytes(&buf, ins.bytes);
    return mem.readInt(u32, &buf, .little);
}

fn entryWords(ins: []const kuna.Instruction, function: kuna.Function, functions: []const kuna.Function, buf: *[regions.limit]u32) ![]const u32 {
    if (ins.len == 0 or ins[0].address != function.address or (function.size != 0 and function.size < 4)) return error.UnknownEntry;
    buf[0] = try instruction(ins[0]);
    if (regions.landing(buf[0..1]) == null) return buf[0..1];
    if (ins.len < 2 or function.size < 8 or ins[1].address != function.address +| 4) return error.ProtectedEntry;
    for (functions) |other| if (other.address == ins[1].address) return error.ProtectedEntry;
    buf[1] = try instruction(ins[1]);
    return buf[0..2];
}

// 基本块按分析顺序返回。只复用从入口可达、无重叠、无空洞的连续指令。
pub fn methodSite(graph: *const kuna.Snapshot, function: kuna.Function, functions: []const kuna.Function, buf: *[regions.limit]u32) ![]const u32 {
    if (graph.request.address != function.address) return error.EntryMismatch;
    var entry: ?kuna.Block = null;
    for (graph.blocks) |block| {
        if (block.start != function.address) continue;
        if (entry != null) return error.AmbiguousEntry;
        entry = block;
    }
    const block = entry orelse return error.UnknownEntry;
    const ins = block.instructions;
    const prefix = try entryWords(ins, function, functions, buf);
    if (graph.truncated or prefix.len == 2) return prefix;
    if (graph.blocks.len > buf.len) return prefix;
    var starts: [regions.limit]?usize = @splat(null);
    var seen: std.StaticBitSet(regions.limit) = .empty;
    var count: usize = 0;
    for (graph.blocks, 0..) |b, j| {
        if (b.start < function.address or b.instructions.len == 0 or b.start != b.instructions[0].address) return prefix;
        const first = (b.start - function.address) / 4;
        if (first >= buf.len or b.instructions.len > buf.len - first) return prefix;
        starts[first] = j;
        for (b.instructions, 0..) |item, i| {
            const slot = first + i;
            if (item.address != function.address +| (4 * slot) or seen.isSet(slot)) return prefix;
            seen.set(slot);
            buf[slot] = try instruction(item);
            count += 1;
        }
        if (b.successors.len == 0 and buf[first + b.instructions.len - 1] != 0xd65f03c0) return prefix;
    }
    if (function.size < count * 4) return prefix;
    for (0..count) |slot| if (!seen.isSet(slot)) return prefix;
    for (functions) |other| if (other.address > function.address and other.address - function.address < count * 4) return prefix;
    var queue: [regions.limit]usize = undefined;
    queue[0] = starts[0].?;
    var reached: std.StaticBitSet(regions.limit) = .empty;
    reached.set(queue[0]);
    var n: usize = 1;
    var next: usize = 0;
    while (next < n) : (next += 1) {
        for (graph.blocks[queue[next]].successors) |edge| {
            const addr = edge.target orelse return prefix;
            if (addr < function.address or addr % 4 != 0 or addr - function.address >= count * 4) return prefix;
            const j = starts[(addr - function.address) / 4] orelse return prefix;
            if (reached.isSet(j)) continue;
            reached.set(j);
            queue[n] = j;
            n += 1;
        }
    }
    return if (n == graph.blocks.len) buf[0..count] else prefix;
}

// 有些编译器用 MOVN、MOV ZR 或多条 MOVK 装入常量。只合并同一目的寄存器的完整定义。
fn constant(words: []const u32, wide: bool, dst: u5) ?u64 {
    const mask: u64 = if (wide) std.math.maxInt(u64) else std.math.maxInt(u32);
    var result: u64 = 0;
    for (words, 0..) |w, i| {
        if ((w >> 31 != 0) != wide or w & 31 != dst) return null;
        if (i == 0 and w & 0x7fffffe0 == 0x2a1f03e0) continue;
        const shift: u6 = @as(u6, @truncate(w >> 21)) << 4;
        if (!wide and shift >= 32) return null;
        const part = @as(u64, (w >> 5) & 0xffff) << shift;
        switch (w & 0x7f800000) {
            0x52800000 => if (i == 0) {
                result = part;
            } else return null,
            0x12800000 => if (i == 0) {
                result = ~part & mask;
            } else return null,
            0x72800000 => if (i != 0) {
                result = (result & ~(@as(u64, 0xffff) << shift)) | part;
            } else return null,
            else => return null,
        }
    }
    return result;
}

fn match(block: kuna.Block, end: usize, line: usize, page: *const kuna.Snapshot, statement: Statement, variable: ?[]const u8) !Site {
    const ins = block.instructions;
    if (end == 0) return error.UnprovenMapping;
    const last = try instruction(ins[end - 1]);
    const dst: u5 = @truncate(last);
    if (dst == 31 or (statement.isReturn() and dst != 0)) return error.UnprovenMapping;
    var first = end - 1;
    while (first > 0 and end - first < regions.limit) {
        const word = try instruction(ins[first]);
        if (word & 0x7f800000 != 0x72800000 or word & 31 != dst) break;
        first -= 1;
    }
    const word = try instruction(ins[first]);
    const src: u5 = if (word & 0x7fe0ffe0 == 0x2a0003e0) @truncate(word >> 16) else @truncate(word >> 5);
    if (variable != null and src == 31) return error.UnprovenMapping;
    var site: Site = .{ .address = ins[first].address, .len = end - first, .src = src, .dst = dst, .wide = word >> 31 != 0, .variable = variable, .statement = statement };
    var linked = false;
    for (ins[first..end], 0..) |item, i| {
        if (item.address != site.address +| (4 * i)) return error.UnprovenMapping;
        site.original[i] = try instruction(item);
        for (page.sourceLinks(item.address)) |link| {
            if (link.line != line) return error.SharedInstruction;
            linked = true;
        }
    }
    if (statement.isReturn()) {
        if (ins[end].address != site.address +| (4 * site.len)) return error.UnprovenMapping;
        if (page.sourceLinks(ins[end].address).len > 1) return error.SharedInstruction;
        linked = linked or page.sourceSlot(line, ins[end].address) != null;
    }
    if (!linked) return error.UnprovenMapping;
    const expected = expression.compile(statement.rhs, variable, src, dst, site.wide) catch return error.UnsupportedStatement;
    const old = site.original[0..site.len];
    if (!mem.eql(u32, old, expected.words())) {
        if (variable != null) return error.UnprovenMapping;
        const value = constant(old, site.wide, dst) orelse return error.UnprovenMapping;
        if (value != (constant(expected.words(), site.wide, dst) orelse return error.UnprovenMapping)) return error.UnprovenMapping;
    }
    return site;
}

/// 反汇编没有控制流边，末尾的 RET 不能证明中间指令没有其他入口。
pub fn assemblySite(assembly: *const kuna.Snapshot, function: kuna.Function, functions: []const kuna.Function, buf: *[regions.limit]u32) ![]const u32 {
    if (assembly.request.address != function.address) return error.EntryMismatch;
    return entryWords(assembly.instructions, function, functions, buf);
}

pub fn resolve(page: *const kuna.Snapshot, graph: *const kuna.Snapshot, line: usize) !Site {
    if (line >= page.lines.len or graph.truncated or graph.request.address != page.request.address) return error.UnprovenMapping;
    const statement = try Statement.parse(page.lines[line]);
    const addresses = page.sourceAddresses(line);
    if (addresses.len == 0) return error.UnprovenMapping;
    var variable: ?[]const u8 = null;
    var lhs = statement.isReturn();
    for (page.index.row(line)) |t| {
        if (t.function != null or t.is("field") or t.is("global")) return error.UnsupportedStatement;
        if (!t.local()) continue;
        if (!lhs) {
            if (!mem.eql(u8, t.text, statement.lhs)) return error.UnsupportedStatement;
            lhs = true;
        } else if (variable != null) return error.UnsupportedStatement else variable = t.text;
    }
    if (!lhs or (!statement.isReturn() and addresses.len != 1)) return error.UnprovenMapping;
    // 部分 F5 返回行只给出 RET 的映射，省略了局部变量 token。
    if (statement.isReturn() and variable == null and statement.rhs.len > 0 and
        (std.ascii.isAlphabetic(statement.rhs[0]) or statement.rhs[0] == '_'))
    {
        for (statement.rhs) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return error.UnprovenMapping;
        variable = statement.rhs;
    }
    var candidate: ?Site = null;
    for (graph.blocks) |block| {
        for (block.instructions, 0..) |ins, i| {
            if (statement.isReturn()) {
                if (i + 1 != block.instructions.len or i == 0 or block.successors.len != 0) continue;
                if (try instruction(ins) != 0xd65f03c0) continue;
                if (page.sourceSlot(line, ins.address) == null and page.sourceSlot(line, block.instructions[i - 1].address) == null) continue;
            } else if (ins.address != addresses[0]) continue;
            if (candidate != null) return error.UnprovenMapping;
            candidate = try match(block, if (statement.isReturn()) i else i + 1, line, page, statement, variable);
        }
    }
    const site = candidate orelse return error.UnprovenMapping;
    const after = std.math.add(u64, site.address, site.len * 4) catch return error.AddressOverflow;
    for (addresses) |addr| if (addr < site.address or addr > after or (addr == after and !statement.isReturn())) return error.UnprovenMapping;
    for (graph.blocks) |block| {
        if (block.start > site.address and block.start < after) return error.SharedInstruction;
        for (block.successors) |edge| {
            const addr = edge.target orelse return error.UnprovenMapping;
            if (addr > site.address and addr < after) return error.SharedInstruction;
        }
    }
    return site;
}
