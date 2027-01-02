const std = @import("std");
const source = @import("source.zig");
const layout = @import("type_layout.zig");
const Snapshot = @import("kuna.zig").Snapshot;
const offsets = @import("offset_view.zig");
const W = @import("workspace.zig").Workspace;
const Allocator = std.mem.Allocator;
const trim = std.mem.trim;
const ws = " \t";
const eq = std.mem.eql;

pub const Access = struct {
    offset: u64,
    width: ?u64,
    line: usize,
    uses: usize = 1,
    label: ?[]const u8 = null,
    address: ?u64 = null,
    conflict: bool = false,
};

// 星号可能是独立标记。只取声明里紧邻变量的类型。
pub fn declared(page: *const Snapshot, local: source.Local) ?[]const u8 {
    const row = page.index.row(local.line);
    const pos = local.token - page.index.starts[local.line];
    for (row[pos + 1 ..]) |t| {
        if (t.is("whitespace")) continue;
        if (std.mem.startsWith(u8, t.text, "[")) return null;
        break;
    }
    var first = pos;
    while (first > 0) {
        const t = row[first - 1];
        if (!t.is("type") and !t.is("whitespace") and !eq(u8, t.text, "*")) break;
        first -= 1;
    }
    var begin: usize = 0;
    for (row[0..first]) |t| begin += t.text.len;
    var end = begin;
    for (row[first..pos]) |t| end += t.text.len;
    const kind = trim(u8, page.lines[local.line][begin..end], ws);
    return if (layout.validType(kind)) kind else null;
}

fn number(raw: []const u8) ?u64 {
    const digits = std.mem.trimEnd(u8, trim(u8, raw, ws), "uUlL");
    if (digits.len > 1 and digits[0] == '0' and std.ascii.isDigit(digits[1])) return null;
    return layout.parseOffset(digits);
}

fn unary(before: []const u8) bool {
    const s = std.mem.trimEnd(u8, before, ws);
    if (s.len == 0 or eq(u8, s, "return")) return true;
    if (std.mem.endsWith(u8, s, " return")) return true;
    return std.mem.findScalar(u8, "=(,+-*/%!|^<>?:[", s[s.len - 1]) != null;
}

fn pointee(types: *const layout.Types, kind: []const u8) ?u64 {
    const star = std.mem.findScalarLast(u8, kind, '*') orelse return null;
    return (types.resolve(kind[0..star], "") orelse return null).bytes;
}

fn stride(types: *const layout.Types, kind: []const u8) ?u64 {
    if (std.mem.findScalar(u8, kind, '*') == null) return 1;
    var words = std.mem.tokenizeAny(u8, kind, " *");
    while (words.next()) |word| {
        if (eq(u8, word, "void") and std.mem.countScalar(u8, kind, '*') == 1) return 1;
    }
    return pointee(types, kind);
}

// 指针转为等宽整数后按字节加减，不接受截断或浮点转换。
fn addressCast(types: *const layout.Types, kind: []const u8) bool {
    const width = (types.resolve("void *", "") orelse return false).bytes;
    if ((types.resolve(kind, "") orelse return false).bytes != width) return false;
    var words = std.mem.tokenizeAny(u8, kind, ws);
    while (words.next()) |word| {
        for ([_][]const u8{ "int", "long", "signed", "unsigned", "intptr_t", "uintptr_t", "int32_t", "uint32_t", "int64_t", "uint64_t", "size_t", "ptrdiff_t" }) |allowed| {
            if (eq(u8, word, allowed)) break;
        } else return false;
    }
    return true;
}

// 以已定位的变量为中心向外读，强转改变后续步长，不改变已累加的字节偏移。
fn direct(types: *const layout.Types, declared_type: []const u8, before: []const u8, after: []const u8, line: usize) ?Access {
    return parse(types, declared_type, before, after, line, null);
}

pub const Evidence = struct {
    index: ?[]const u8 = null,
    step: u64 = 0,
    indirect: bool = false,
    whole: bool = false,

    fn end(e: *Evidence, before: []const u8, after: []const u8) void {
        e.whole = std.mem.endsWith(u8, std.mem.trimEnd(u8, before, ws), "=") and eq(u8, trim(u8, after, ws), ";");
    }
};

pub fn parse(types: *const layout.Types, declared_type: []const u8, before: []const u8, after: []const u8, line: usize, evidence: ?*Evidence) ?Access {
    var left = std.mem.trimEnd(u8, before, ws);
    var right = std.mem.trimStart(u8, after, ws);
    var kind = declared_type;
    var offset: u64 = 0;
    while (true) {
        if (std.mem.startsWith(u8, right, "[")) {
            const end = std.mem.findScalar(u8, right, ']') orelse return null;
            const index = number(right[1..end]) orelse return null;
            const width = pointee(types, kind) orelse return null;
            const delta = std.math.mul(u64, index, width) catch return null;
            offset = std.math.add(u64, offset, delta) catch return null;
            if (std.mem.endsWith(u8, left, "&")) {
                // *(int *)&p[4] 的步长来自 p，宽度来自外层解引用。
                left = std.mem.trimEnd(u8, left[0 .. left.len - 1], ws);
                right = std.mem.trimStart(u8, right[end + 1 ..], ws);
                continue;
            }
            if (evidence) |e| e.end(left, right[end + 1 ..]);
            return .{ .offset = offset, .width = width, .line = line };
        }
        if (std.mem.startsWith(u8, right, "->field_0x")) {
            const field = right["->field_".len..];
            var end: usize = 0;
            while (end < field.len and (std.ascii.isAlphanumeric(field[end]) or field[end] == '_')) end += 1;
            const delta = layout.parseOffset(field[0..end]) orelse return null;
            if (std.mem.endsWith(u8, left, "&")) return null;
            return .{ .offset = std.math.add(u64, offset, delta) catch return null, .width = null, .line = line };
        }
        if (std.mem.endsWith(u8, left, ")")) {
            if (evidence) |e| {
                if (std.mem.endsWith(u8, left, "))") and std.mem.find(u8, left, "(**)(") != null and std.mem.find(u8, left, "(**(") != null and std.mem.startsWith(u8, right, ")(")) {
                    e.indirect = true;
                    return .{ .offset = offset, .width = (types.resolve("void *", "") orelse return null).bytes, .line = line };
                }
            }
            const opening = std.mem.findScalarLast(u8, left, '(') orelse return null;
            const raw = trim(u8, left[opening + 1 .. left.len - 1], ws);
            if (!layout.validType(raw)) return null;
            if (std.mem.findScalar(u8, raw, '*') == null and !addressCast(types, raw)) return null;
            kind = raw;
            left = std.mem.trimEnd(u8, left[0..opening], ws);
            continue;
        }
        if (std.mem.endsWith(u8, left, "(")) {
            const prefix = std.mem.trimEnd(u8, left[0 .. left.len - 1], ws);
            if (!unary(prefix) and !std.mem.endsWith(u8, prefix, ")")) return null;
            if (std.mem.startsWith(u8, right, "+")) {
                const end = std.mem.findScalar(u8, right, ')') orelse return null;
                const scale = stride(types, kind) orelse return null;
                const count = number(right[1..end]) orelse blk: {
                    const e = evidence orelse return null;
                    if (e.index != null) return null;
                    var terms = std.mem.splitScalar(u8, right[1..end], '+');
                    const first = terms.first();
                    const second = terms.next() orelse return null;
                    if (terms.next() != null) return null;
                    const indexed = if (number(first) != null) second else first;
                    const mul = std.mem.findScalar(u8, indexed, '*') orelse return null;
                    const id = trim(u8, indexed[0..mul], ws);
                    if (!source.identifier(id)) return null;
                    e.index = id;
                    e.step = std.math.mul(u64, scale, number(indexed[mul + 1 ..]) orelse return null) catch return null;
                    break :blk number(first) orelse number(second) orelse return null;
                };
                const delta = std.math.mul(u64, count, scale) catch return null;
                offset = std.math.add(u64, offset, delta) catch return null;
                right = right[end..];
            }
            if (!std.mem.startsWith(u8, right, ")")) return null;
            left = prefix;
            right = std.mem.trimStart(u8, right[1..], ws);
            continue;
        }
        if (!std.mem.endsWith(u8, left, "*") or !unary(left[0 .. left.len - 1])) return null;
        if (std.mem.startsWith(u8, right, "->") or std.mem.startsWith(u8, right, ".") or std.mem.startsWith(u8, right, "(")) return null;
        if (std.mem.findScalar(u8, kind, '*') == null) return null;
        if (evidence) |e| e.end(left[0 .. left.len - 1], right);
        return .{ .offset = offset, .width = pointee(types, kind), .line = line };
    }
}

// 只接受 [寄存器 + 偏移] 或 [寄存器, #偏移]，排除同值的立即数和比例因子。
fn displacement(row: offsets.Row) bool {
    const text = row.saved.operands;
    const left = std.mem.trimEnd(u8, text[0..row.number.start], ws);
    const right = std.mem.trimStart(u8, text[row.number.end..], ws);
    if (!std.mem.startsWith(u8, right, "]")) return false;
    const start = std.mem.findScalarLast(u8, left, '[') orelse return false;
    if (!std.mem.endsWith(u8, left, "+") and !std.mem.endsWith(u8, left, ",")) return false;
    const base = trim(u8, left[start + 1 .. left.len - 1], ws);
    return source.identifier(base) and !std.ascii.eqlIgnoreCase(base, "rip") and !std.ascii.eqlIgnoreCase(base, "eip");
}

// 同行右侧的标量不会占用内存操作数，其他基址则必须能按指令区分。
fn annotation(w: *const W, page: *const Snapshot, access: *Access, token: source.Token, id: usize) void {
    if (w.offset_view.entries.items.len == 0) return;
    const listing = w.cached(.assembly) orelse return;
    const line = page.lines[access.line];
    var exclusive = true;
    var position: usize = 0;
    for (page.index.row(access.line)) |other| {
        const start = position;
        position += other.text.len;
        if (!other.local() or page.index.localId(other) == id) continue;
        const suffix = std.mem.trimStart(u8, line[position..], ws);
        const prefix = std.mem.trimEnd(u8, line[0..start], ws);
        if (std.mem.startsWith(u8, suffix, "[") or std.mem.startsWith(u8, suffix, "->") or
            std.mem.endsWith(u8, prefix, "*") or std.mem.endsWith(u8, prefix, "(") or std.mem.endsWith(u8, prefix, ")"))
        {
            if (other.address == null or other.address == token.address) return;
            exclusive = false;
        }
    }
    for (page.sourceAddresses(access.line)) |addr| {
        if (!exclusive and token.address != addr) continue;
        const i = listing.instructionAt(addr) orelse continue;
        const ins = listing.instructions[i];
        if (ins.address != addr) continue;
        for (offsets.rows(w, ins)) |row| {
            if (!row.active or row.number.value != access.offset or !displacement(row)) continue;
            if (access.label) |old| {
                if (!eq(u8, old, row.saved.label)) access.conflict = true;
            }
            access.label = row.saved.label;
            access.address = addr;
        }
    }
}

fn add(old: *Access, item: Access) void {
    old.uses += 1;
    if (item.width) |width| {
        if (old.width != null and old.width != width) old.conflict = true;
        old.width = width;
    }
    if (item.label) |name| {
        if (old.label) |label| {
            if (!eq(u8, label, name)) old.conflict = true;
        }
        old.label = name;
        old.address = item.address;
        old.line = item.line;
    }
    old.conflict = old.conflict or item.conflict;
}

pub const Observations = struct {
    w: *const W,
    id: usize,
    found: std.array_hash_map.Auto(u64, Access) = .empty,

    pub fn record(self: *Observations, a: Allocator, page: *const Snapshot, token: source.Token, field: Access) !void {
        var item = field;
        annotation(self.w, page, &item, token, self.id);
        const entry = try self.found.getOrPut(a, item.offset);
        if (entry.found_existing) add(entry.value_ptr, item) else entry.value_ptr.* = item;
    }
};

test "指针访问 · 先按原类型或内部强转换算步长，再按外部类型读取" {
    const lp: layout.Types = .{ .abi = .lp64 };
    const llp: layout.Types = .{ .abi = .llp64 };
    const indexed = direct(&lp, "void *", "  return ((long *)", ")[0x3U];", 0).?;
    try std.testing.expect(indexed.offset == 24 and indexed.width == 8);
    const bytes = direct(&llp, "int *", "  *(short *)((long *)", " + 3) = 2;", 0).?;
    try std.testing.expect(bytes.offset == 12 and bytes.width == 2);
    const cast = direct(&lp, "char *", "  return *(int *)&", "[8];", 0).?;
    try std.testing.expect(cast.offset == 8 and cast.width == 4);
    const second = direct(&lp, "char *", "  *(long *)(", " + 0x10) = 0;", 0).?;
    try std.testing.expect(second.offset == 16 and second.width == 8);
    const wide = direct(&lp, "void *", "  *(int *)((long)", " + 0xffc) = 1;", 0).?;
    try std.testing.expect(wide.offset == 0xffc and wide.width == 4);
    try std.testing.expect(direct(&llp, "void *", "  *(int *)((long)", " + 0xffc) = 1;", 0) == null);
    try std.testing.expect(direct(&lp, "void *", "  *(int *)((double)", " + 0xffc) = 1;", 0) == null);
    try std.testing.expect(direct(&lp, "void *", "  (uintptr_t)", " + 0xffc;", 0) == null);
}

test "指针访问 · 不把取址、乘法、动态下标、溢出或间接调用当作证据" {
    const types: layout.Types = .{ .abi = .lp64 };
    try std.testing.expect(direct(&types, "int *", "  return &", "[1];", 0) == null);
    try std.testing.expect(direct(&types, "int *", "  x * ", ";", 0) == null);
    try std.testing.expect(direct(&types, "int *", "  return ", "[0x8 + i];", 0) == null);
    try std.testing.expect(direct(&types, "int *", "  return ", "[0xffffffffffffffff];", 0) == null);
    try std.testing.expect(direct(&types, "int *", "  return *next(", ");", 0) == null);
    try std.testing.expect(direct(&types, "int *", "  return (", " + 4);", 0) == null);
}
