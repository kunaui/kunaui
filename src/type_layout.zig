const std = @import("std");
const source = @import("source.zig");
const Allocator = std.mem.Allocator;
const trim = std.mem.trim;
const eql = std.mem.eql;
const ws = " \t\r\n";

pub const Member = struct { kind: []const u8, name: []const u8 };

pub fn parseOffset(text: []const u8) ?u64 {
    const raw = trim(u8, text, ws);
    const hex = std.ascii.startsWithIgnoreCase(raw, "0x");
    const digits = if (hex) raw[2..] else raw;
    if (digits.len == 0) return null;
    for (digits) |ch| if (!std.ascii.isHex(ch)) return null;
    return std.fmt.parseInt(u64, digits, if (hex) 16 else 10) catch null;
}

// 只拆分简单成员，复杂声明留在源码中完整保留。
pub fn member(raw: []const u8) ?Member {
    const text = trim(u8, raw, ws);
    var i = text.len;
    if (std.mem.findScalar(u8, text, '[')) |pos| {
        if (!std.mem.endsWith(u8, text, "]")) return null;
        i = trim(u8, text[0..pos], ws).len;
    }
    while (i > 0 and (std.ascii.isAlphanumeric(text[i - 1]) or text[i - 1] == '_')) i -= 1;
    const kind = trim(u8, text[0..i], ws);
    const name = text[i..];
    if (!validType(kind) or !validName(name)) return null;
    return .{ .kind = kind, .name = name };
}

pub fn validType(text: []const u8) bool {
    if (text.len == 0 or !std.ascii.isAlphabetic(text[0]) and text[0] != '_') return false;
    for (text) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != ' ' and ch != '*') return false;
    return true;
}

pub fn fieldName(text: []const u8) []const u8 {
    return trim(u8, text[0 .. std.mem.findScalar(u8, text, '[') orelse text.len], ws);
}

pub fn validName(text: []const u8) bool {
    if (!source.identifier(fieldName(text))) return false;
    const bracket = std.mem.findScalar(u8, text, '[') orelse return true;
    if (text[text.len - 1] != ']') return false;
    const len = std.fmt.parseInt(u64, text[bracket + 1 .. text.len - 1], 10) catch return false;
    return len != 0;
}

pub const Structure = struct {
    name: []const u8,
    body: []const u8,
    count: usize,

    pub fn parse(decl: []const u8) ?Structure {
        if (!std.mem.startsWith(u8, decl, "struct ")) return null;
        const open = std.mem.findScalar(u8, decl, '{') orelse return null;
        const close = std.mem.findScalarLast(u8, decl, '}') orelse return null;
        if (close <= open or !eql(u8, trim(u8, decl[close + 1 ..], ws), ";")) return null;
        const name = trim(u8, decl[7..open], ws);
        if (!source.identifier(name)) return null;
        const body = trim(u8, decl[open + 1 .. close], ws);
        if (body.len != 0 and body[body.len - 1] != ';') return null;
        var it = std.mem.tokenizeScalar(u8, body, ';');
        var count: usize = 0;
        while (it.next()) |line| {
            _ = member(line) orelse return null;
            count += 1;
        }
        return .{ .name = name, .body = body, .count = count };
    }
};

// 目标文件只描述平台，预览按该平台的默认 C 对齐估算。
pub const Abi = enum {
    lp64,
    llp64,
    ilp32,
    i386_sysv,

    pub fn detect(format: []const u8, arch: []const u8) ?Abi {
        const elf = eql(u8, format, "Elf");
        const macho = eql(u8, format, "MachO");
        const pe = eql(u8, format, "Pe") or eql(u8, format, "Coff");
        if (!elf and !macho and !pe) return null;
        if (eql(u8, arch, "X86_64") or eql(u8, arch, "Aarch64")) return if (pe) .llp64 else .lp64;
        if (eql(u8, arch, "I386")) return if (pe) .ilp32 else .i386_sysv;
        if (eql(u8, arch, "Arm")) return if (macho) .i386_sysv else .ilp32;
        if (eql(u8, arch, "Aarch64_Ilp32") and !pe) return .ilp32;
        if (elf) {
            if (eql(u8, arch, "Riscv64") or eql(u8, arch, "PowerPc64") or eql(u8, arch, "S390x")) return .lp64;
            if (eql(u8, arch, "Riscv32") or eql(u8, arch, "X86_64_X32")) return .ilp32;
        }
        return null;
    }

    pub fn label(abi: Abi) []const u8 {
        return switch (abi) {
            .lp64 => "LP64",
            .llp64 => "LLP64",
            .ilp32, .i386_sysv => "ILP32",
        };
    }

    fn pointerSize(abi: Abi) u8 {
        return if (abi == .lp64 or abi == .llp64) 8 else 4;
    }

    fn limit(abi: Abi) u64 {
        return if (abi.pointerSize() == 8) std.math.maxInt(u64) else std.math.maxInt(u32);
    }

    fn scalar(abi: Abi, size: u8) Size {
        return .{ .bytes = size, .alignment = if (abi == .i386_sysv) @min(size, 4) else size };
    }
};

pub const Size = struct { bytes: u64, alignment: u8 };
pub const Slot = struct {
    offset: u64,
    size: Size,
    padding: u8,

    pub fn contains(slot: Slot, byte: u64) bool {
        return byte >= slot.offset and byte - slot.offset < slot.size.bytes;
    }
};
pub const Summary = struct { size: Size, padding: u64, tail: u8 };

fn padding(bytes: u64, alignment: u8) u8 {
    return @intCast((0 -% bytes) & (alignment - 1));
}

pub const Layout = struct {
    end: u64 = 0,
    alignment: u8 = 1,
    gaps: u64 = 0,
    known: usize = 0,
    stopped: bool = false,

    // 无法确定一个成员后，后续偏移也不再可知。
    pub fn add(l: *Layout, types: *const Types, kind: []const u8, name: []const u8) ?Slot {
        if (l.stopped) return null;
        l.stopped = true;
        const size = types.resolve(kind, name) orelse return null;
        const gap = padding(l.end, size.alignment);
        if (gap > types.abi.limit() - l.end) return null;
        const offset = l.end + gap;
        if (size.bytes > types.abi.limit() - offset) return null;
        l.end = offset + size.bytes;
        l.gaps += gap;
        l.alignment = @max(l.alignment, size.alignment);
        l.known += 1;
        l.stopped = false;
        return .{ .offset = offset, .size = size, .padding = gap };
    }

    pub fn finish(l: Layout, abi: Abi) ?Summary {
        if (l.stopped or l.known == 0) return null;
        const tail = padding(l.end, l.alignment);
        if (tail > abi.limit() - l.end) return null;
        return .{
            .size = .{ .bytes = l.end + tail, .alignment = l.alignment },
            .padding = l.gaps + tail,
            .tail = tail,
        };
    }
};

fn oneOf(word: []const u8, comptime names: []const []const u8) bool {
    inline for (names) |name| if (eql(u8, word, name)) return true;
    return false;
}

fn qualifier(word: []const u8) bool {
    return oneOf(word, &.{ "const", "volatile", "restrict" });
}

// 按字段保存范围，长数组不按字节展开。
pub const Offsets = struct {
    slots: std.StringHashMapUnmanaged(Slot) = .empty,
    end: u64 = 0,
    total: ?u64 = null,

    pub const Position = union(enum) {
        field: struct { name: []const u8, start: u64 },
        padding,
        tail,
        outside,
        unknown,
    };

    pub fn at(offsets: *const Offsets, byte: u64) Position {
        if (byte >= offsets.end) {
            const total = offsets.total orelse return .unknown;
            return if (byte < total) .tail else .outside;
        }
        var it = offsets.slots.iterator();
        while (it.next()) |entry| {
            const slot = entry.value_ptr.*;
            if (slot.contains(byte)) return .{ .field = .{ .name = entry.key_ptr.*, .start = slot.offset } };
        }
        return .padding;
    }
};

pub const Records = std.StringHashMapUnmanaged(Offsets);

pub fn index(arena: Allocator, abi: Abi, text: []const u8) !Records {
    var records: Records = .empty;
    _ = try Types.scan(arena, abi, text, &records);
    return records;
}

pub fn indexLibrary(arena: Allocator, abi: Abi, library: anytype) !Records {
    var records: Records = .empty;
    var types = try Types.scan(arena, abi, library.text, &records);
    var lines = std.mem.tokenizeScalar(u8, library.managed.text, '\n');
    while (lines.next()) |line| {
        const record = Structure.parse(line) orelse continue;
        if (types.tags.contains(record.name) or types.aliases.contains(record.name)) continue;
        const size = try types.structure(arena, &records, record.name, record.body);
        try types.tags.put(arena, record.name, size);
    }
    return records;
}
pub const Types = struct {
    abi: Abi,
    tags: std.StringHashMapUnmanaged(?Size) = .empty,
    aliases: std.StringHashMapUnmanaged(?Size) = .empty,

    // 按声明顺序折叠值类型。指针无需解析所指类型，不递归展开。
    pub fn init(arena: Allocator, abi: Abi, prefix: []const u8) !Types {
        return scan(arena, abi, prefix, null);
    }

    fn scan(arena: Allocator, abi: Abi, prefix: []const u8, records: ?*Records) !Types {
        var types = Types{ .abi = abi };
        for (try source.declarations(arena, prefix)) |decl| {
            if (Structure.parse(decl)) |record| {
                const size = try types.structure(arena, records, record.name, record.body);
                try define(arena, &types.tags, record.name, size);
            } else if (std.mem.startsWith(u8, decl, "typedef ")) {
                const def = trim(u8, decl[8 .. decl.len - 1], ws);
                if (member(def)) |m| {
                    try define(arena, &types.aliases, fieldName(m.name), types.resolve(m.kind, m.name));
                } else if (std.mem.startsWith(u8, def, "struct ")) {
                    const open = std.mem.findScalar(u8, def, '{') orelse continue;
                    const close = std.mem.findScalarLast(u8, def, '}') orelse continue;
                    const tag = trim(u8, def[7..open], ws);
                    const alias = trim(u8, def[close + 1 ..], ws);
                    if (!source.identifier(alias) or (tag.len != 0 and !source.identifier(tag))) continue;
                    const size = try types.structure(arena, records, if (tag.len > 0) tag else alias, def[open + 1 .. close]);
                    if (tag.len > 0) try define(arena, &types.tags, tag, size);
                    try define(arena, &types.aliases, alias, size);
                }
            }
        }
        return types;
    }

    fn define(arena: Allocator, table: *std.StringHashMapUnmanaged(?Size), name: []const u8, size: ?Size) !void {
        const entry = try table.getOrPut(arena, name);
        entry.value_ptr.* = if (entry.found_existing) null else size;
    }

    fn structure(types: *const Types, arena: Allocator, records: ?*Records, name: []const u8, body: []const u8) !?Size {
        const text = trim(u8, body, ws);
        if (!std.mem.endsWith(u8, text, ";")) return null;
        var it = std.mem.tokenizeScalar(u8, text, ';');
        var l: Layout = .{};
        var offsets: Offsets = .{};
        while (it.next()) |line| {
            const m = member(line) orelse return null;
            const slot = l.add(types, m.kind, m.name);
            if (records == null) {
                if (slot == null) return null;
                continue;
            }
            // 未知字段之后仍检查重名，避免把同名访问归给前面的字段。
            const id = fieldName(m.name);
            if (slot) |s| {
                const entry = try offsets.slots.getOrPut(arena, id);
                if (entry.found_existing) return null;
                entry.value_ptr.* = s;
            } else if (offsets.slots.contains(id)) return null;
        }
        const summary = l.finish(types.abi);
        if (records) |table| {
            offsets.end = l.end;
            offsets.total = if (summary) |s| s.size.bytes else null;
            const entry = try table.getOrPut(arena, name);
            entry.value_ptr.* = if (entry.found_existing) .{} else offsets;
        }
        return if (summary) |s| s.size else null;
    }

    pub fn resolve(types: *const Types, raw: []const u8, raw_name: []const u8) ?Size {
        const kind = trim(u8, raw, ws);
        if (!validType(kind)) return null;
        var size = types.base(kind) orelse return null;
        const name = trim(u8, raw_name, ws);
        if (name.len != 0 and !source.identifier(fieldName(name))) return null;
        if (std.mem.findScalar(u8, name, '[')) |start| {
            if (name.len < start + 3 or name[name.len - 1] != ']') return null;
            const digits = name[start + 1 .. name.len - 1];
            for (digits) |ch| if (!std.ascii.isDigit(ch)) return null;
            const n = std.fmt.parseInt(u64, digits, if (digits[0] == '0') 8 else 10) catch return null;
            if (n == 0 or n > types.abi.limit() / size.bytes) return null;
            size.bytes *= n;
        }
        return size;
    }

    fn base(types: *const Types, kind: []const u8) ?Size {
        const abi = types.abi;
        if (std.mem.findScalar(u8, kind, '*')) |first| {
            var suffix = std.mem.tokenizeAny(u8, kind[first..], " *");
            while (suffix.next()) |word| if (!qualifier(word)) return null;
            return abi.scalar(abi.pointerSize());
        }
        var words: [4][]const u8 = undefined;
        var count: usize = 0;
        var it = std.mem.tokenizeScalar(u8, kind, ' ');
        while (it.next()) |word| {
            if (qualifier(word)) continue;
            if (count == words.len) return null;
            words[count] = word;
            count += 1;
        }
        if (count == 0) return null;
        if (count == 2 and eql(u8, words[0], "struct")) return types.tags.get(words[1]) orelse null;
        if (count == 1) {
            const word = words[0];
            if (types.aliases.get(word)) |size| return size;
            if (oneOf(word, &.{ "bool", "_Bool", "int8_t", "uint8_t" })) return abi.scalar(1);
            if (oneOf(word, &.{ "int16_t", "uint16_t" })) return abi.scalar(2);
            if (oneOf(word, &.{ "int32_t", "uint32_t", "float" })) return abi.scalar(4);
            if (oneOf(word, &.{ "int64_t", "uint64_t", "intmax_t", "uintmax_t", "double" })) return abi.scalar(8);
            if (oneOf(word, &.{ "size_t", "ssize_t", "ptrdiff_t", "intptr_t", "uintptr_t" })) return abi.scalar(abi.pointerSize());
        }
        var sign = false;
        var short = false;
        var longs: usize = 0;
        var integer = false;
        for (words[0..count]) |word| {
            if (oneOf(word, &.{ "signed", "unsigned" }) and !sign) {
                sign = true;
            } else if (eql(u8, word, "short") and !short and longs == 0) {
                short = true;
            } else if (eql(u8, word, "long") and !short and longs < 2) {
                longs += 1;
            } else if (eql(u8, word, "int") and !integer) {
                integer = true;
            } else if (count == 1 or (count == 2 and (sign or oneOf(words[1], &.{ "signed", "unsigned" })))) {
                if (oneOf(word, &.{ "char", "__int8" })) return abi.scalar(1);
                if (eql(u8, word, "__int16")) return abi.scalar(2);
                if (eql(u8, word, "__int32")) return abi.scalar(4);
                if (eql(u8, word, "__int64")) return abi.scalar(8);
                return null;
            } else return null;
        }
        if (short) return abi.scalar(2);
        if (longs == 2 or (longs == 1 and abi == .lp64)) return abi.scalar(8);
        return abi.scalar(4);
    }
};
