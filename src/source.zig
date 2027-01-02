const std = @import("std");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const convention = @import("convention.zig");

pub const Token = struct {
    text: []const u8,
    kind: []const u8,
    decl: ?[]const u8 = null,
    address: ?u64 = null,
    function: ?u64 = null,
    // address 是指令地址，global 才是数据地址。
    global: ?u64 = null,
    variable: ?usize = null,

    pub fn data(t: Token) ?u64 {
        return if (t.is("global")) t.global else null;
    }

    pub fn is(t: Token, kind: []const u8) bool {
        return eql(u8, t.kind, kind);
    }

    pub fn local(t: Token) bool {
        return t.is("parameter") or (t.is("variable") and (t.variable != null or t.decl != null));
    }

    pub fn same(t: Token, other: Token) bool {
        if (t.data()) |addr| return other.data() == addr;
        if (t.function) |addr| return other.function == addr;
        if (t.variable) |id| {
            if (other.variable) |rhs| return id == rhs;
        }
        return t.local() and other.local() and eql(u8, t.kind, other.kind) and eql(u8, t.text, other.text);
    }
};

pub const Member = struct {
    token: usize,
    line: usize,
    column: usize,
};

pub const Local = struct {
    token: usize,
    line: usize,
    uses: usize = 0,
    type_name: []const u8,
    addresses: []const u64 = &.{},
};

// 变量和逻辑对象可复用同一偏移，按原始身份分别保留。
pub const StackSlot = struct {
    pub const Use = struct { address: u64, slot: usize, type: []const u8 };

    name: []const u8 = "",
    type: ?[]const u8 = null,
    kind: []const u8 = "",
    stack_offset: ?i64 = null,
    size: ?u64 = null,
    variable: ?usize = null,
    arg_index: ?usize = null,
    addresses: ?[]const u64 = null,
    id: ?[]const u8 = null,
    defined: ?bool = null,
    uses: ?[]const Use = null,

    // 先记下原始编号，再移除非栈变量。旧库缺少元数据时保留 null。
    pub fn collect(a: Allocator, variables: ?[]StackSlot, objects: ?[]StackSlot) !?[]const StackSlot {
        if (variables == null and objects == null) return null;
        const vars: []StackSlot = variables orelse &.{};
        var n: usize = 0;
        for (vars, 0..) |item, i| {
            if (item.stack_offset == null and !eql(u8, item.kind, "stack")) continue;
            vars[n] = item;
            vars[n].variable = i;
            if (item.addresses) |addresses| if (addresses.len == 0) {
                vars[n].addresses = null;
            };
            n += 1;
        }
        const extra = objects orelse return vars[0..n];
        for (extra) |*item| item.kind = "object";
        if (n == 0) return extra;
        if (extra.len == 0) return vars[0..n];
        return try std.mem.concat(a, StackSlot, &.{ vars[0..n], extra });
    }

    pub fn localId(slot: *const StackSlot, index: *const Index) ?usize {
        const id = slot.variable orelse return null;
        if (index.ids.get(id)) |local| return if (local == ambiguous) null else local;
        // 参数标记可能仅带显示名 a0，用明确的形参序号关联。
        const arg = slot.arg_index orelse return null;
        if (arg >= index.locals.len) return null;
        const token = index.tokens[index.locals[arg].token];
        if (!token.is("parameter") or token.variable != null or index.localId(token) != arg) return null;
        return arg;
    }
};

const ambiguous = std.math.maxInt(usize);

pub const Index = struct {
    tokens: []const Token = &.{},
    starts: []const usize = &.{},
    members: []const Member = &.{},
    globals: []const Member = &.{},
    locals: []const Local = &.{},
    ids: std.AutoHashMapUnmanaged(usize, usize) = .empty,
    params: std.StringHashMapUnmanaged(usize) = .empty,

    // 仅在标记和源码逐行一致时启用精确定位。
    pub fn build(a: Allocator, page: anytype, tokens: []const Token) !Index {
        const lines = page.lines;
        if (tokens.len == 0) return .{};
        const starts = try a.alloc(usize, lines.len + 1);
        var members: std.ArrayList(Member) = .empty;
        var globals: std.ArrayList(Member) = .empty;
        var i: usize = 0;
        for (lines, 0..) |line, n| {
            starts[n] = i;
            var pos: usize = 0;
            while (i < tokens.len and !tokens[i].is("newline")) : (i += 1) {
                if (!std.mem.startsWith(u8, line[pos..], tokens[i].text)) return .{};
                // 同行读写分别记录，不能按地址合并。
                if (tokens[i].is("field")) try members.append(a, .{ .token = i, .line = n, .column = pos });
                if (tokens[i].data() != null) try globals.append(a, .{ .token = i, .line = n, .column = pos });
                pos += tokens[i].text.len;
            }
            if (pos != line.len) return .{};
            if (i < tokens.len) i += 1;
        }
        if (i != tokens.len) return .{};
        starts[lines.len] = i;
        var index: Index = .{ .tokens = tokens, .starts = starts, .members = members.items, .globals = globals.items };
        try index.indexLocals(a, page);
        return index;
    }

    // 优先用变量编号，缺少编号的参数按唯一名称匹配。
    fn indexLocals(index: *Index, a: Allocator, page: anytype) !void {
        var locals: std.ArrayList(Local) = .empty;
        for (0..page.lines.len) |line| {
            for (index.row(line), index.starts[line]..) |t, pos| {
                if (t.decl == null or !t.local()) continue;
                const id = locals.items.len;
                if (t.variable) |key| {
                    const entry = try index.ids.getOrPut(a, key);
                    entry.value_ptr.* = if (entry.found_existing) ambiguous else id;
                }
                if (t.is("parameter")) {
                    const entry = try index.params.getOrPut(a, t.text);
                    entry.value_ptr.* = if (entry.found_existing) ambiguous else id;
                }
                try locals.append(a, .{ .token = pos, .line = line, .type_name = index.typeBefore(pos) });
            }
        }
        if (locals.items.len == 0) return;
        index.locals = locals.items;
        // 先计数再分段填充，未映射的使用只参与计数。
        var total: usize = 0;
        const ends = try a.alloc(usize, locals.items.len);
        defer a.free(ends);
        @memset(ends, 0);
        for (0..page.lines.len) |line| {
            for (index.row(line)) |t| {
                if (t.decl != null) continue;
                const id = index.localId(t) orelse continue;
                locals.items[id].uses += 1;
                if (t.address == null or page.sourceSlot(line, t.address.?) == null) continue;
                ends[id] += 1;
                total += 1;
            }
        }
        if (total == 0) return;
        const addresses = try a.alloc(u64, total);
        var base: usize = 0;
        for (ends, locals.items) |*end, *local| {
            const next = base + end.*;
            local.addresses = addresses[base..next];
            end.* = base;
            base = next;
        }
        for (0..page.lines.len) |line| {
            for (index.row(line)) |t| {
                if (t.decl != null or t.address == null) continue;
                const id = index.localId(t) orelse continue;
                if (page.sourceSlot(line, t.address.?) == null) continue;
                addresses[ends[id]] = t.address.?;
                ends[id] += 1;
            }
        }
        for (locals.items, ends) |local, end| {
            std.mem.sortUnstable(u64, addresses[end - local.addresses.len .. end], {}, std.sort.asc(u64));
        }
    }

    pub fn localId(index: *const Index, t: Token) ?usize {
        if (!t.local()) return null;
        const id = if (t.variable) |key| index.ids.get(key) else if (t.is("parameter")) index.params.get(t.text) else null;
        return if (id == ambiguous) null else id;
    }

    pub fn localFor(index: *const Index, t: Token) ?Local {
        return index.locals[index.localId(t) orelse return null];
    }

    fn previous(index: Index, pos: usize) ?usize {
        var i = pos;
        while (i > 0) {
            i -= 1;
            const t = index.tokens[i];
            if (!t.is("whitespace") and !t.is("newline")) return i;
        }
        return null;
    }

    // a[i].x 的类型来自 a，跳过整个下标表达式。
    pub fn receiver(index: Index, field: usize) ?usize {
        const op = index.previous(field) orelse return null;
        const t = index.tokens[op];
        if (!t.is("operator") or !(eql(u8, t.text, ".") or eql(u8, t.text, "->"))) return null;
        var i = index.previous(op) orelse return null;
        while (eql(u8, index.tokens[i].text, "]")) {
            var depth: usize = 1;
            while (depth != 0) {
                i = index.previous(i) orelse return null;
                const part = index.tokens[i].text;
                if (eql(u8, part, "]")) depth += 1;
                if (eql(u8, part, "[")) depth -= 1;
            }
            i = index.previous(i) orelse return null;
        }
        return i;
    }

    pub fn row(index: Index, line: usize) []const Token {
        if (index.starts.len == 0) return &.{};
        const list = index.tokens[index.starts[line]..index.starts[line + 1]];
        return if (list.len > 0 and list[list.len - 1].is("newline")) list[0 .. list.len - 1] else list;
    }

    pub fn declaration(index: Index, token: Token) ?usize {
        if (index.localFor(token)) |local| return local.token;
        for (index.tokens, 0..) |t, i| {
            if (t.decl != null and token.same(t)) return i;
        }
        return null;
    }

    pub fn typeOf(index: Index, token: Token) []const u8 {
        if (index.localFor(token)) |local| return local.type_name;
        return index.typeBefore(index.declaration(token) orelse return "");
    }

    fn typeBefore(index: *const Index, pos: usize) []const u8 {
        var i = pos;
        while (i > 0) {
            i -= 1;
            const t = index.tokens[i];
            if (t.is("type")) return t.text;
            if (t.is("newline") or eql(u8, t.text, ",") or eql(u8, t.text, "(")) break;
        }
        return "";
    }
};

pub const Edit = struct {
    kind: enum { name, type, prototype, split, merge, local_name },
    line: ?usize = null,
    site: ?u64 = null,
    target: []const u8 = "",
    value: []const u8,
    parameter: bool = false,
    // 指针链上还需要送给反编译器的结构体声明。
    related: []const []const u8 = &.{},

    pub fn valid(e: Edit) bool {
        if (e.related.len > 7 or (e.related.len != 0 and e.kind != .type)) return false;
        for (e.related) |tag| if (!identifier(tag)) return false;
        if (e.value.len == 0 or e.value.len > 1024) return false;
        for (e.value) |ch| if (ch < 32 or ch == 127 or ch == '@' or ch == ';' or ch == '{' or ch == '}') return false;
        if (e.kind == .split or e.kind == .merge or e.kind == .local_name) {
            return !e.parameter and identifier(e.target) and identifier(e.value) and !eql(u8, e.target, e.value) and
                (if (e.kind == .split) e.line != null and e.site != null else e.line == null and e.site == null);
        }
        if (e.line != null or e.site != null) return false;
        if (e.kind == .prototype) return e.target.len == 0 and !e.parameter;
        return identifier(e.target) and (e.kind != .name or identifier(e.value));
    }

    pub fn clone(a: Allocator, edits: []const Edit) ![]const Edit {
        try validate(edits);
        const result = try a.dupe(Edit, edits);
        for (result) |*e| {
            e.target = try a.dupe(u8, e.target);
            e.value = try a.dupe(u8, e.value);
            if (e.related.len != 0) {
                const tags = try a.alloc([]const u8, e.related.len);
                for (tags, e.related) |*tag, name| tag.* = try a.dupe(u8, name);
                e.related = tags;
            }
        }
        return result;
    }
};

pub const limit = 64;

pub fn validate(edits: []const Edit) !void {
    if (edits.len > limit) return error.TooManyEdits;
    for (edits) |e| if (!e.valid()) return error.InvalidEdit;
}

pub fn identifier(name: []const u8) bool {
    if (name.len == 0 or name.len > 128 or std.ascii.isDigit(name[0])) return false;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return false;
    return true;
}

fn nameStart(prefix: []const u8) usize {
    var start = prefix.len;
    while (start > 0 and std.mem.findScalar(u8, " *\t", prefix[start - 1]) == null) start -= 1;
    return start;
}

// 伪代码不打印调用约定。只补回最近一次原型的约定，保留后续参数修改。
fn savedModel(edits: []const Edit) convention.Model {
    var i = edits.len;
    while (i != 0) {
        i -= 1;
        const edit = edits[i];
        if (edit.kind != .prototype) continue;
        const end = std.mem.findScalar(u8, edit.value, '(') orelse break;
        const prefix = std.mem.trimEnd(u8, edit.value[0..end], " \t");
        const head = convention.parse(prefix[0..nameStart(prefix)]) catch break;
        return head.model;
    }
    return .automatic;
}

pub const Header = struct {
    line: []const u8,
    position: usize,
    insert: []const u8,

    pub fn from(page: anytype) ?Header {
        if (page.lines.len == 0) return null;
        const first = page.lines[0];
        const end = std.mem.findScalarLast(u8, first, ')') orelse return null;
        const line = std.mem.trimStart(u8, first[0 .. end + 1], " \t");
        const paren = std.mem.findScalar(u8, line, '(') orelse return null;
        const pos = nameStart(std.mem.trimEnd(u8, line[0..paren], " \t"));
        const model = savedModel(page.request.edits);
        return .{ .line = line, .position = pos, .insert = if (model == .automatic or convention.contains(line[0..pos])) "" else model.token() };
    }

    pub fn matches(self: Header, text: []const u8) bool {
        if (text.len != self.line.len + self.insert.len) return false;
        return eql(u8, text[0..self.position], self.line[0..self.position]) and
            std.mem.startsWith(u8, text[self.position..], self.insert) and
            eql(u8, text[self.position + self.insert.len ..], self.line[self.position..]);
    }
};

pub const Signature = struct {
    address: ?u64,
    name: []const u8,
    value: []const u8,
    model: convention.Model,

    // 地址只用于定位，不传入 C 声明。
    pub fn parse(a: Allocator, input: []const u8) !Signature {
        const ws = " \t\r\n";
        var raw = std.mem.trim(u8, input, ws);
        var address: ?u64 = null;
        if (std.ascii.startsWithIgnoreCase(raw, "0x")) {
            const end = std.mem.findScalar(u8, raw, ':') orelse return error.InvalidAddress;
            const digits = std.mem.trimEnd(u8, raw[2..end], ws);
            for (digits) |ch| if (!std.ascii.isHex(ch)) return error.InvalidAddress;
            address = std.fmt.parseInt(u64, digits, 16) catch return error.InvalidAddress;
            raw = std.mem.trimStart(u8, raw[end + 1 ..], ws);
        }
        if (raw.len > 1024) return error.SignatureTooLong;
        var value = raw;
        if (std.mem.findAny(u8, raw, "\r\n\t") != null) {
            const line = try a.dupe(u8, raw);
            for (line) |*ch| {
                if (ch.* == '\r' or ch.* == '\n' or ch.* == '\t') ch.* = ' ';
            }
            value = line;
        }
        if (std.mem.findAny(u8, value, "#/:=") != null) return error.InvalidSignature;
        if (!(Edit{ .kind = .prototype, .value = value }).valid()) return error.InvalidSignature;
        const paren = std.mem.findScalar(u8, value, '(') orelse return error.InvalidSignature;
        const prefix = std.mem.trimEnd(u8, value[0..paren], " ");
        const start = nameStart(prefix);
        const name = prefix[start..];
        if (start == 0 or !identifier(name)) return error.InvalidSignature;
        for (prefix[0..start]) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '*' and ch != ' ') return error.InvalidSignature;
        }
        var depth: usize = 0;
        for (value[paren..], paren..) |ch, i| switch (ch) {
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if (depth == 0 and i + 1 != value.len) return error.InvalidSignature;
            },
            else => {},
        };
        if (depth != 0) return error.InvalidSignature;
        const head = try convention.parse(prefix[0..start]);
        if (convention.misplaced(value[paren + 1 .. value.len - 1])) return error.InvalidConvention;
        return .{ .address = address, .name = name, .value = value, .model = head.model };
    }
};

// 外层分号切分声明，结构体字段保留在同一条指令中。
pub fn declarations(a: Allocator, text: []const u8) ![]const []const u8 {
    if (text.len > 32768) return error.LibraryTooLarge;
    if (text.len == 0) return &.{};
    var result: std.ArrayList([]const u8) = .empty;
    const clean = try a.dupe(u8, text);
    var start: usize = 0;
    var depth: usize = 0;
    for (clean, 0..) |*ch, i| {
        switch (ch.*) {
            '\n', '\r', '\t' => ch.* = ' ',
            '{' => depth += 1,
            '}' => if (depth == 0) return error.InvalidBraces else {
                depth -= 1;
            },
            ';' => if (depth == 0) {
                const decl = std.mem.trim(u8, clean[start .. i + 1], " ");
                const first = decl[0 .. std.mem.findScalar(u8, decl, ' ') orelse return error.InvalidDeclaration];
                if (!eql(u8, first, "struct") and !eql(u8, first, "typedef") and !eql(u8, first, "enum") and !eql(u8, first, "union")) return error.InvalidDeclaration;
                if (result.items.len >= 128) return error.TooManyDeclarations;
                try result.append(a, decl);
                start = i + 1;
            },
            '@', '#', '/', 0...8, 11, 12, 14...31, 127 => return error.InvalidDeclaration,
            else => {},
        }
    }
    if (depth != 0) return error.InvalidBraces;
    if (std.mem.trim(u8, clean[start..], " ").len > 0) return error.MissingSemicolon;
    return result.items;
}

pub const Global = struct { address: u64, name: []const u8, kind: []const u8 };
pub const Declarations = struct {
    text: []const u8 = "",
    globals: []const Global = &.{},
    managed: ?*const @import("il2cpp_structs.zig").Catalog = null,
    automatic: ?[]const u8 = null,
    abi: ?@import("type_layout.zig").Abi = null,

    pub fn prepared(lib: Declarations, address: u64, edits: []const Edit, stamp: *?u64) Declarations {
        stamp.* = null;
        const hash = if (lib.managed) |catalog| catalog.layout_hash else 0;
        const signature = if (lib.managed) |catalog| catalog.data.prototype(address) else null;
        const proto = signature orelse {
            if (edits.len != 0) return lib;
            const models = if (lib.managed) |catalog| catalog.models.abi else null;
            const abi = lib.abi orelse models orelse return lib;
            if (models != null or std.mem.find(u8, lib.text, "struct ") != null) {
                stamp.* = std.hash.Wyhash.hash(hash ^ (0x53545200 + @as(u64, @backingInt(abi))), lib.text);
            }
            return lib;
        };
        for (edits) |edit| {
            if (edit.kind == .prototype) return lib;
            if (edit.parameter and !std.mem.startsWith(u8, edit.target, "__") and !std.mem.startsWith(u8, edit.target, "arg")) return lib;
        }
        var next = lib;
        next.automatic = proto;
        stamp.* = std.hash.Wyhash.hash(hash, proto);
        return next;
    }
};

// 新签名取代之前的参数修改，撤销时仍可重放原记录。
pub fn arguments(a: Allocator, exe: []const u8, path: []const u8, addr: []const u8, extent: ?u64, edits: []const Edit, library: Declarations) ![]const []const u8 {
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(a, &.{ exe, "--kuna-worker", "decompile", path, addr, "--addr", "--json", "--tokens", "--assert-strict" });
    if (extent) |size| {
        const end = try std.math.add(u64, try std.fmt.parseInt(u64, addr, 0), size);
        try args.appendSlice(a, &.{ "--define-function", try std.fmt.allocPrint(a, "{s}-0x{x}", .{ addr, end }) });
    }
    const local = try declarations(a, library.text);
    if (library.managed) |catalog| if (catalog.text.len != 0) {
        try @import("il2cpp_structs.zig").arguments(a, &args, catalog, local, library, edits);
    };
    for (local) |decl| {
        try args.appendSlice(a, &.{ "--assert", try std.fmt.allocPrint(a, "typedef {s}", .{decl}) });
    }
    for (library.globals) |g| {
        try args.appendSlice(a, &.{ "--assert", try std.fmt.allocPrint(a, "data 0x{x} {s} {s}", .{ g.address, g.kind, g.name }) });
    }
    var prototype: ?usize = null;
    for (edits, 0..) |e, i| {
        if (e.kind == .prototype) prototype = i;
    }
    const signature = if (prototype) |i| edits[i].value else library.automatic;
    if (signature) |value| try args.appendSlice(a, &.{ "--assert", try std.fmt.allocPrint(a, "prototype {s} {s}", .{ addr, value }) });
    for (edits, 0..) |e, i| {
        if ((e.kind != .name and e.kind != .type) or (e.parameter and i < (prototype orelse 0))) continue;
        try args.appendSlice(a, &.{ "--assert", try std.fmt.allocPrint(a, "{s} {s} {s}", .{ @tagName(e.kind), e.target, e.value }) });
    }
    return args.items;
}
