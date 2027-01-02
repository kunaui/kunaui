const std = @import("std");
const mem = std.mem;
const A = mem.Allocator;
const W = @import("workspace.zig").Workspace;
const source = @import("source.zig");
const compiler = @import("method_compile.zig");
const method_source = @import("method_source.zig");
const Snapshot = @import("kuna.zig").Snapshot;
const ws = " \t\n\r";

const Candidate = struct {
    address: ?u64 = null,
    ambiguous: bool = false,
    decl: ?[]const u8 = null,
    data: ?u64 = null,
    data_type: ?[]const u8 = null,
    slot: ?u64 = null,
    slot_conflict: bool = false,

    fn variable(c: *Candidate, address: u64, kind: ?[]const u8) void {
        if (c.data != null and c.data.? != address) c.ambiguous = true;
        c.data = address;
        if (kind) |t| {
            if (t.len != 0) c.data_type = t;
        }
    }

    fn imported(c: *Candidate, address: u64) void {
        if (c.slot != null and c.slot.? != address) c.slot_conflict = true;
        c.slot = address;
    }

    fn offer(c: *Candidate, address: u64) void {
        if (c.slot == address) return;
        if (c.address != null and c.address.? != address) c.ambiguous = true;
        c.address = address;
    }
};
const Names = std.StringHashMapUnmanaged(Candidate);

fn identifiers(a: A, code: []const u8) !Names {
    var names: Names = .empty;
    var i: usize = 0;
    while (i < code.len) {
        if (compiler.skip(code, i) catch break) |end| {
            i = end;
            continue;
        }
        if (code[i] != '_' and !std.ascii.isAlphabetic(code[i])) {
            i += 1;
            continue;
        }
        const start = i;
        while (i < code.len and (code[i] == '_' or std.ascii.isAlphanumeric(code[i]))) i += 1;
        const name = code[start..i];
        if (mem.eql(u8, name, "if") or mem.eql(u8, name, "while") or mem.eql(u8, name, "for") or mem.eql(u8, name, "switch") or mem.eql(u8, name, "return") or mem.eql(u8, name, "sizeof")) continue;
        try names.put(a, name, .{});
        if (method_source.qualifiedCallEnd(code, start)) |name_end| {
            const alias = try method_source.cppAlias(a, code[start..name_end]);
            try names.put(a, alias, .{});
        }
    }
    return names;
}

fn candidate(names: *Names, name: []const u8, ios: bool) ?*Candidate {
    return names.getPtr(name) orelse if (ios and mem.startsWith(u8, name, "_")) names.getPtr(name[1..]) else null;
}

// 和 Kuna printc::func_operator_name 一致，后缀宽度以字节计。
// 仅为未绑定的运算符添加宏，避免覆盖同名的真实函数或手写声明。
fn operation(a: A, out: *std.ArrayList(u8), name: []const u8) !void {
    if (mem.eql(u8, name, "POPCOUNT")) return out.appendSlice(a, "#define POPCOUNT(x) __builtin_popcountg((unsigned _BitInt(sizeof(x)*8))(x))\n");
    if (mem.eql(u8, name, "LZCOUNT")) return out.appendSlice(a, "#define LZCOUNT(x) __builtin_clzg((unsigned _BitInt(sizeof(x)*8))(x), (int)(sizeof(x)*8))\n");
    if (mem.eql(u8, name, "NAN")) return out.appendSlice(a, "#define NAN(x) __builtin_isnan(x)\n");
    if (mem.eql(u8, name, "INFINITY")) return out.appendSlice(a, "#define INFINITY __builtin_inf()\n");
    if (mem.eql(u8, name, "FLOAT_INT2FLOAT")) return out.appendSlice(a, "#define FLOAT_INT2FLOAT(x) ((double)(x))\n");
    inline for (.{ .{ "FLOAT_CEIL", "ceil" }, .{ "FLOAT_FLOOR", "floor" }, .{ "FLOAT_ROUND", "round" }, .{ "FLOAT_TRUNC", "trunc" } }) |op| {
        if (mem.eql(u8, name, op[0])) return out.appendSlice(a, "#define " ++ op[0] ++ "(x) _Generic((x), float: __builtin_" ++ op[1] ++ "f, default: __builtin_" ++ op[1] ++ ")(x)\n");
    }
    if (mem.eql(u8, name, "ABS")) return out.appendSlice(a, "#define ABS(x) __builtin_elementwise_abs(x)\n");
    if (mem.eql(u8, name, "SQRT")) return out.appendSlice(a, "#define SQRT(x) _Generic((x), float: __builtin_sqrtf, default: __builtin_sqrt)(x)\n");
    const prefix = mem.findAny(u8, name, "0123456789") orelse return;
    const op = name[0..prefix];
    const sizes = name[prefix..];
    if (sizes.len > 3) return;
    const signed_add = mem.eql(u8, op, "SCARRY");
    const subtract = mem.eql(u8, op, "SBORROW");
    if (signed_add or subtract or mem.eql(u8, op, "CARRY")) {
        const n = std.fmt.parseInt(u8, sizes, 10) catch return;
        if (n == 0 or n > 16) return;
        const sign = if (signed_add or subtract) "signed" else "unsigned";
        const action = if (subtract) "sub" else "add";
        try out.print(a, "#define {s}(x,y) __builtin_{s}_overflow(({s} _BitInt({d}))(x),({s} _BitInt({d}))(y),&({s} _BitInt({d})){{0}})\n", .{ name, action, sign, n * 8, sign, n * 8, sign, n * 8 });
        return;
    }
    if (sizes.len < 2) return;
    const split: usize = if (sizes.len == 3 and mem.startsWith(u8, sizes, "16")) 2 else 1;
    const left = std.fmt.parseInt(u8, sizes[0..split], 10) catch return;
    const right = std.fmt.parseInt(u8, sizes[split..], 10) catch return;
    if (left == 0 or right == 0 or left > 16 or right > 16) return;
    if (mem.eql(u8, op, "CONCAT") and left + right <= 16) {
        const total = (left + right) * 8;
        try out.print(a, "#define {s}(x,y) ((unsigned _BitInt({d}))((((unsigned _BitInt({d}))(x)) << {d}) | (unsigned _BitInt({d}))(y)))\n", .{ name, total, total, right * 8, right * 8 });
    } else if (mem.eql(u8, op, "SUB") and left >= right) {
        try out.print(a, "#define {s}(x,n) ((unsigned _BitInt({d}))(((unsigned _BitInt({d}))(x)) >> ((n)*8)))\n", .{ name, right * 8, left * 8 });
    } else if ((mem.eql(u8, op, "SEXT") or mem.eql(u8, op, "ZEXT")) and left <= right) {
        const sign = if (op[0] == 'S') "signed" else "unsigned";
        try out.print(a, "#define {s}(x) (({s} _BitInt({d}))(({s} _BitInt({d}))(x)))\n", .{ name, sign, right * 8, sign, left * 8 });
    }
}

fn standard(name: []const u8) ?[]const u8 {
    const known = std.StaticStringMap([]const u8).initComptime(.{
        .{ "strlen", "size_t strlen(const char *)" },                      .{ "strcmp", "int strcmp(const char *, const char *)" },
        .{ "strncmp", "int strncmp(const char *, const char *, size_t)" }, .{ "strnlen", "size_t strnlen(const char *, size_t)" },
        .{ "strchr", "char *strchr(const char *, int)" },                  .{ "strrchr", "char *strrchr(const char *, int)" },
        .{ "strcpy", "char *strcpy(char *, const char *)" },               .{ "strncpy", "char *strncpy(char *, const char *, size_t)" },
        .{ "strcat", "char *strcat(char *, const char *)" },               .{ "strncat", "char *strncat(char *, const char *, size_t)" },
        .{ "strstr", "char *strstr(const char *, const char *)" },         .{ "strtok", "char *strtok(char *, const char *)" },
        .{ "memchr", "void *memchr(const void *, int, size_t)" },          .{ "bcmp", "int bcmp(const void *, const void *, size_t)" },
        .{ "bzero", "void bzero(void *, size_t)" },                        .{ "puts", "int puts(const char *)" },
        .{ "printf", "int printf(const char *, ...)" },                    .{ "memcpy", "void *memcpy(void *, const void *, size_t)" },
        .{ "memmove", "void *memmove(void *, const void *, size_t)" },     .{ "memset", "void *memset(void *, int, size_t)" },
        .{ "memcmp", "int memcmp(const void *, const void *, size_t)" },   .{ "malloc", "void *malloc(size_t)" },
        .{ "free", "void free(void *)" },
    });
    return known.get(name);
}

fn named(code: []const u8, name: []const u8) bool {
    var words = mem.tokenizeAny(u8, code, " \t\r\n,;*()[]{}");
    while (words.next()) |word| if (mem.eql(u8, word, name)) return true;
    return false;
}

fn prototype(w: *const W, address: u64) ?[]const u8 {
    if (w.pages.get(.{ .kind = .pseudocode, .address = address })) |other| {
        if (source.Header.from(other)) |h| return h.line;
    }
    return w.types.managed.data.prototype(address);
}

// 声明只允许类型、字段和原型语法。禁止让数据库中的文本引入编译指令。
fn safe(text: []const u8, is_type: bool) bool {
    if (mem.find(u8, text, "_Pragma") != null or mem.find(u8, text, "__attribute") != null or mem.find(u8, text, "__asm") != null) return false;
    for (text) |c| {
        if (std.ascii.isAlphanumeric(c) or mem.findScalar(u8, " _*\t,", c) != null) continue;
        if (mem.findScalar(u8, if (is_type) "{}[];:=+-()" else "().[]", c) == null) return false;
    }
    return true;
}

fn declaration(a: A, decl: []const u8, name: []const u8) !?[]const u8 {
    const text = mem.trim(u8, decl, ws ++ ";");
    const open = mem.findScalar(u8, text, '(') orelse return null;
    const prefix = mem.trimEnd(u8, text[0..open], ws);
    const end = mem.findLastAny(u8, prefix, ws ++ "*") orelse return null;
    const args = text[open..];
    if (!mem.endsWith(u8, args, ")") or !safe(prefix[0 .. end + 1], false) or !safe(args, false)) return null;
    return try std.mem.concat(a, u8, &.{ prefix[0 .. end + 1], name, args, ";\n" });
}

const Types = struct {
    a: A,
    w: *const W,
    locals: std.StringHashMapUnmanaged([]const u8) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    aliases: std.ArrayList(u8) = .empty,
    definitions: std.ArrayList(u8) = .empty,

    fn edited(t: *Types, text: []const u8) !void {
        var depth: usize = 0;
        var i: usize = 0;
        var start: usize = 0;
        const clean = try t.a.dupe(u8, text);
        while (i < text.len) {
            if (try compiler.skip(text, i)) |end| {
                @memset(clean[i..end], ' ');
                i = end;
                continue;
            }
            const c = text[i];
            i += 1;
            if (c == '{') depth += 1;
            if (c == '}') depth -|= 1;
            if (c != ';' or depth != 0) continue;
            const line = mem.trim(u8, clean[start..i], ws);
            start = i;
            var words = mem.tokenizeAny(u8, line, ws);
            const kind = words.next() orelse continue;
            if (mem.eql(u8, kind, "typedef") or (mem.findScalar(u8, line, '{') != null and (mem.eql(u8, kind, "struct") or mem.eql(u8, kind, "union") or mem.eql(u8, kind, "enum")))) try t.load(line, true);
        }
    }

    fn load(t: *Types, source_text: []const u8, local: bool) !void {
        for (try source.declarations(t.a, source_text)) |line| {
            const entry = if (local) "" else line;
            const head = mem.sliceTo(line, '{');
            var it = mem.tokenizeAny(u8, head, " ;*");
            const first = it.next() orelse continue;
            const typedef = mem.eql(u8, first, "typedef");
            const kind = if (typedef) it.next() orelse continue else first;
            if (mem.eql(u8, kind, "struct") or mem.eql(u8, kind, "union") or mem.eql(u8, kind, "enum")) {
                if (it.next()) |tag| try t.locals.put(t.a, tag, entry);
            }
            if (typedef) {
                const raw = mem.trimEnd(u8, line, " ;");
                if (mem.findLastAny(u8, raw, " *}")) |pos| try t.locals.put(t.a, raw[pos + 1 ..], entry);
            }
        }
    }

    fn include(t: *Types, text: []const u8, depth: usize) anyerror!void {
        var words = mem.tokenizeAny(u8, text, " \t\n\r*(){}[];,=.+-&!<>/|%:");
        while (words.next()) |name| {
            const line = t.locals.get(name) orelse t.w.types.managed.definitions.get(name) orelse continue;
            if (line.len == 0 or (try t.seen.getOrPut(t.a, line)).found_existing) continue;
            if (depth >= 48 or t.seen.count() > 128) return error.LibraryTooLarge;
            if (!safe(line, true)) return error.UnsupportedDeclaration;
            if (mem.startsWith(u8, line, "struct ") or mem.startsWith(u8, line, "union ")) {
                const head = mem.trimEnd(u8, mem.sliceTo(line, '{'), " ;");
                const tag = mem.trimStart(u8, head[6..], " ");
                if (tag.len == 0 or mem.findAny(u8, tag, " *") != null) return error.UnsupportedDeclaration;
                if (!t.locals.contains(tag) or mem.eql(u8, t.locals.get(tag).?, line)) try t.aliases.print(t.a, "typedef {s} {s};\n", .{ head, tag });
            }
            try t.include(line, depth + 1);
            try t.definitions.print(t.a, "{s};\n", .{mem.trimEnd(u8, line, " ;")});
            if (t.definitions.items.len > 32768) return error.LibraryTooLarge;
        }
    }
};

pub const Context = struct { preamble: []const u8, symbols: []const compiler.Symbol };

// 编译线程只持有本次源码引用的符号快照，不访问随导航变化的页面。
pub fn collect(a: A, w: *const W, page: *const Snapshot, code: []const u8, ios: bool) !Context {
    const header = try compiler.header(code);
    const start = @intFromPtr(header.ptr) - @intFromPtr(code.ptr);
    var names = try identifiers(a, code);
    if (names.count() != 0) {
        if (w.cached(.object)) |snapshot| if (snapshot.object) |obj| {
            for (obj.imports) |item| {
                const address = item.address orelse continue;
                const c = candidate(&names, item.name, ios) orelse if (mem.find(u8, item.name, "::")) |colon| blk: {
                    _ = colon;
                    const alias = method_source.cppAlias(a, item.name) catch continue;
                    break :blk names.getPtr(alias) orelse continue;
                } else continue;
                if (item.code) c.offer(address) else if (item.size == 0 or item.size == 8) c.imported(address);
            }
            for (w.explorer.globals.items) |idx| {
                const item = obj.symbols[idx];
                const c = candidate(&names, item.name, ios) orelse continue;
                c.variable(item.address orelse continue, null);
            }
        };
        for (w.functions()) |f| {
            if (names.getPtr(f.name)) |c| c.offer(f.address);
            if (names.getPtr(w.book.name(f))) |c| c.offer(f.address);
            for ([_][]const u8{ f.name, w.book.name(f) }) |name| {
                if (mem.find(u8, name, "::") != null) {
                    const alias = method_source.cppAlias(a, name) catch continue;
                    if (names.getPtr(alias)) |c| c.offer(f.address);
                }
            }
            if (ios and mem.startsWith(u8, f.name, "_")) {
                if (names.getPtr(f.name[1..])) |c| c.offer(f.address);
            }
        }
        for (w.types.globals) |g| {
            if (candidate(&names, g.name, ios)) |c| c.variable(g.address, g.kind);
        }
        for (page.index.tokens) |token| {
            const c = names.getPtr(token.text) orelse if (mem.find(u8, token.text, "::")) |colon| blk: {
                _ = colon;
                const alias = method_source.cppAlias(a, token.text) catch continue;
                break :blk names.getPtr(alias) orelse continue;
            } else continue;
            if (token.data()) |address| {
                const kind = @import("global_types.zig").get(w, address);
                c.variable(address, if (kind.len != 0) kind else token.decl);
            } else if (token.function) |address| {
                if (c.slot != address) c.offer(address);
                if (token.decl) |decl| c.decl = decl;
            }
        }
    }
    var symbols: std.ArrayList(compiler.Symbol) = .empty;
    var prototypes: std.ArrayList(u8) = .empty;
    var it = names.iterator();
    while (it.next()) |item| {
        const c = item.value_ptr;
        const name = item.key_ptr.*;
        const address = c.address orelse c.data orelse c.slot orelse {
            if (!named(code[0 .. start + header.len], name)) {
                if (mem.startsWith(u8, name, "__kuna_cpp_")) try prototypes.print(a, "extern unsigned long {s}();\n", .{name}) else try operation(a, &prototypes, name);
            }
            continue;
        };
        const slot = c.slot == address;
        const data = c.data == address and !slot;
        if (address == 0) continue;
        const ambiguous = c.ambiguous or (slot and c.slot_conflict) or (c.address != null and c.data != null and c.address != c.data);
        try symbols.append(a, .{ .name = name, .address = address, .kind = if (slot) .slot else if (data) .data else .function, .ambiguous = ambiguous });
        if (address == page.request.address or named(code[0..start], name)) continue;
        if (data) {
            const raw = c.data_type orelse continue;
            const kind = mem.trim(u8, raw, ws ++ ";");
            if (kind.len == 0 or !safe(kind, false) or mem.findAny(u8, kind, "(),") != null) continue;
            const base = mem.trimEnd(u8, mem.sliceTo(kind, '['), ws);
            const suffix = if (base.len > name.len and mem.endsWith(u8, base, name) and mem.findScalar(u8, " *", base[base.len - name.len - 1]) != null) "" else name;
            try prototypes.print(a, "extern {s} {s}{s};\n", .{ base, suffix, kind[base.len..] });
            continue;
        }
        const imported = c.slot != null;
        if ((if (imported) standard(name) else null) orelse prototype(w, address) orelse c.decl) |proto| {
            if (try declaration(a, proto, name)) |decl| try prototypes.appendSlice(a, decl);
        } else if (mem.startsWith(u8, name, "__kuna_cpp_")) {
            try prototypes.print(a, "extern unsigned long {s}();\n", .{name});
        }
    }
    var types: Types = .{ .a = a, .w = w };
    try types.load(w.types.text, false);
    try types.edited(code[0..start]);
    if (try @import("method_source.zig").abi(code)) |sig| try types.include(sig, 0);
    try types.include(code, 0);
    try types.include(prototypes.items, 0);
    const preamble = try mem.concat(a, u8, &.{ types.aliases.items, types.definitions.items, prototypes.items });
    if (preamble.len > 32768) return error.LibraryTooLarge;
    return .{ .preamble = preamble, .symbols = symbols.items };
}

test "伪代码补丁 · 常用字符串和内存函数提供受控原型" {
    for ([_][]const u8{ "memchr", "strchr", "strrchr", "strncmp", "strnlen", "strcpy", "strncpy", "strcat", "strncat", "strstr", "strtok", "bcmp", "bzero" }) |name| {
        try std.testing.expect(standard(name) != null);
    }
    try std.testing.expect(standard("memchr").?.len > 0);
}

test "伪代码补丁 · 结构体指针按值依赖、别名、原型和同名冲突" {
    const app = @import("app.zig");
    var state = app.State.init(std.testing.allocator, std.testing.io);
    defer state.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = &state.workspace;
    w.types.text = "struct Count { int value; }; struct Item { struct Count count; };";
    defer w.types.text = "";
    var page: Snapshot = undefined;
    page.request.address = 0x4000;
    page.index = .{ .tokens = &.{ .{ .text = "inc", .kind = "function", .function = 0x1000, .decl = "int inc(int)" }, .{ .text = "inc", .kind = "function", .function = 0x2000 } } };
    const body = "int f(Item *p) { return inc(p->count.value); }";
    const collision = try collect(a, w, &page, body, false);
    var diag: compiler.Diagnostic = .{};
    try std.testing.expectError(error.AmbiguousCall, compiler.compile(a, std.testing.io, .{ .ios = false, .owner = 0x4000, .address = 0x4000, .original = &.{0}, .name = ".comi", .delta = 0, .code = body, .symbols = collision.symbols, .preamble = collision.preamble }, &diag));
    page.index.tokens = page.index.tokens[0..1];
    const ctx = try collect(a, w, &page, body, false);
    const result = try compiler.compile(a, std.testing.io, .{ .ios = false, .owner = 0x4000, .address = 0x4000, .original = &.{0}, .name = ".comi", .delta = 0, .code = body, .symbols = ctx.symbols, .preamble = ctx.preamble }, &diag);
    try std.testing.expectEqual(1, result.calls.len);
    try std.testing.expectEqual(0x1000, result.calls[0].target);
    const operators =
        \\uint4 calculate(void) {
        \\    uint1 byte_value = 0x80;
        \\    uint2 pair = CONCAT11(0x56, byte_value);
        \\    return SUB21(pair,1) == 0x56 && SEXT14(byte_value) == -128 &&
        \\           ZEXT14(byte_value) == 128 && CARRY1(255,1) && SCARRY1(127,1) &&
        \\           SBORROW1(-128,1) && POPCOUNT(byte_value) == 1 && LZCOUNT((uint1)0) == 8 &&
        \\           FLOAT_CEIL(-1.3) == -1 && FLOAT_FLOOR(2.7) == 2 && FLOAT_ROUND(1.8) == 2 &&
        \\           ABS(-3.0) == 3 && SQRT(9.0) == 3 && !NAN(0.0);
        \\}
    ;
    const ops = try collect(a, w, &page, operators, false);
    for ([_]bool{ false, true }) |ios| {
        const output = compiler.compile(a, std.testing.io, .{ .ios = ios, .owner = 0x4000, .address = 0x4000, .original = &.{0}, .name = ".comi", .delta = 0, .code = operators, .preamble = ops.preamble }, &diag) catch |err| {
            std.debug.print("{s}\n", .{diag.text()});
            return err;
        };
        try std.testing.expectEqualSlices(u32, &.{ 0x52800020, 0xd65f03c0 }, output.words);
    }
}

test "伪代码补丁 · Mach-O 导入槽和同名跳板同时列入函数时仍选可执行入口" {
    var c: Candidate = .{};
    c.offer(0x400c);
    c.imported(0x8000);
    c.offer(0x400c);
    c.offer(0x8000);
    try std.testing.expect(!c.ambiguous);
    try std.testing.expectEqual(0x400c, c.address.?);
    c.offer(0x4018);
    try std.testing.expect(c.ambiguous);
}
