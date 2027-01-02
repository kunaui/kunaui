const std = @import("std");
const mem = std.mem;
const A = mem.Allocator;
const compiler = @import("method_compile.zig");
const Binding = @import("segment.zig").Binding;
const ws = " \r\t\n";

fn identifier(s: []const u8) bool {
    if (s.len == 0 or std.ascii.isDigit(s[0])) return false;
    for (s) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return false;
    return true;
}

pub fn cppAlias(a: A, qualified: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "__kuna_cpp_");
    for (qualified) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '_') try out.append(a, ch) else if (ch == ':') try out.append(a, '_') else return error.UnsupportedSource;
    }
    if (out.items.len > 192) return error.UnsupportedSource;
    return out.items;
}

pub fn qualifiedCallEnd(code: []const u8, start: usize) ?usize {
    var p = start;
    while (true) {
        while (p < code.len and (std.ascii.isAlphanumeric(code[p]) or code[p] == '_')) p += 1;
        if (p + 1 >= code.len or code[p] != ':' or code[p + 1] != ':') return null;
        p += 2;
        if (p >= code.len or (!std.ascii.isAlphabetic(code[p]) and code[p] != '_')) return null;
        var name_end = p;
        while (name_end < code.len and (std.ascii.isAlphanumeric(code[name_end]) or code[name_end] == '_')) name_end += 1;
        p = name_end;
        if (p + 1 < code.len and code[p] == ':' and code[p + 1] == ':') continue;
        while (p < code.len and std.ascii.isWhitespace(code[p])) p += 1;
        return if (p < code.len and code[p] == '(') name_end else null;
    }
}

pub fn rewriteCppCalls(a: A, code: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    var i: usize = 0;
    while (i < code.len) {
        if (try compiler.skip(code, i)) |end| {
            i = end;
            continue;
        }
        if ((std.ascii.isAlphabetic(code[i]) or code[i] == '_') and (i == 0 or (!std.ascii.isAlphanumeric(code[i - 1]) and code[i - 1] != '_'))) {
            if (qualifiedCallEnd(code, i)) |name_end| {
                const qualified_end = blk: {
                    var p = name_end;
                    while (p < code.len and std.ascii.isWhitespace(code[p])) p += 1;
                    break :blk p;
                };
                try out.appendSlice(a, code[copied..i]);
                const alias = try cppAlias(a, code[i..name_end]);
                try out.appendSlice(a, alias);
                copied = name_end;
                i = name_end;
                _ = qualified_end;
                continue;
            }
        }
        i += 1;
    }
    if (copied == 0) return code;
    try out.appendSlice(a, code[copied..]);
    return out.items;
}

// 只解释文件开头的行注释，不从字符串、函数体或多行注释中读取指令。
fn directives(code: []const u8) mem.SplitIterator(u8, .scalar) {
    var lines = mem.splitScalar(u8, code, '\n');
    while (lines.next()) |line| {
        const text = mem.trim(u8, line, ws);
        if (text.len == 0 or mem.startsWith(u8, text, "//")) continue;
        return mem.splitScalar(u8, code[0 .. @intFromPtr(line.ptr) - @intFromPtr(code.ptr)], '\n');
    }
    return mem.splitScalar(u8, code, '\n');
}

pub fn bindings(a: A, code: []const u8, base: u64) ![]const Binding {
    var lines = directives(code);
    var list: std.ArrayList(Binding) = .empty;
    while (lines.next()) |line| {
        var tokens = mem.tokenizeAny(u8, mem.trim(u8, line, ws), ws);
        if (!mem.eql(u8, tokens.next() orelse continue, "//") or !mem.eql(u8, tokens.next() orelse continue, "@import")) continue;
        const lib = tokens.next() orelse return error.InvalidBinding;
        const sym = tokens.next() orelse return error.InvalidBinding;
        if (tokens.next() != null or lib.len > 1024 or sym.len > 512 or !identifier(sym) or mem.find(u8, lib, "..") != null) return error.InvalidBinding;
        for (lib) |ch| if (!std.ascii.isAlphanumeric(ch) and mem.findScalar(u8, "_-+.@/", ch) == null) return error.InvalidBinding;
        if (list.items.len >= 256) return error.TooManyBindings;
        for (list.items) |b| if (mem.eql(u8, sym, b.symbol)) return error.InvalidBinding;
        try list.append(a, .{ .library = lib, .symbol = sym, .offset = base + 8 * list.items.len });
    }
    return list.items;
}

pub fn abi(code: []const u8) !?[]const u8 {
    var lines = directives(code);
    var result: ?[]const u8 = null;
    while (lines.next()) |line| {
        const text = mem.trim(u8, line, ws);
        if (!mem.startsWith(u8, text, "// @abi ")) continue;
        const s = mem.trim(u8, text[8..], ws);
        if (result != null or s.len == 0 or mem.findAny(u8, s, "/;{}") != null) return error.UnsupportedSignature;
        result = s;
    }
    return result;
}

const Signature = struct {
    name: []const u8,
    result: []const u8,
    args: []const []const u8,
    variadic: bool,

    fn parse(a: A, s: []const u8) !Signature {
        const open = mem.findScalar(u8, s, '(') orelse return error.UnsupportedSignature;
        if (!mem.endsWith(u8, s, ")")) return error.UnsupportedSignature;
        const prefix = mem.trimEnd(u8, s[0..open], ws);
        const pos = mem.findLastAny(u8, prefix, ws ++ "*") orelse return error.UnsupportedSignature;
        const name = prefix[pos + 1 ..];
        if (!identifier(name)) return error.UnsupportedSignature;
        const params = mem.trim(u8, s[open + 1 .. s.len - 1], ws);
        var args: std.ArrayList([]const u8) = .empty;
        var variadic = false;
        if (params.len != 0 and !mem.eql(u8, params, "void")) {
            var depth: usize = 0;
            var start: usize = 0;
            for (params, 0..) |ch, i| {
                if (ch == '(' or ch == '[') depth += 1;
                if (ch == ')' or ch == ']') depth = std.math.sub(usize, depth, 1) catch return error.UnsupportedSignature;
                if (depth != 0 or (ch != ',' and i + 1 != params.len)) continue;
                const arg = mem.trim(u8, params[start..if (ch == ',') i else i + 1], ws);
                if (mem.eql(u8, arg, "...")) {
                    if (i + 1 != params.len or args.items.len == 0) return error.UnsupportedSignature;
                    variadic = true;
                    break;
                }
                if (arg.len == 0) return error.UnsupportedSignature;
                const token = if (mem.find(u8, arg, "(*")) |fp| mem.trim(u8, mem.sliceTo(arg[fp + 2 ..], ')'), ws) else blk: {
                    const normal = mem.trimEnd(u8, mem.sliceTo(arg, '['), ws);
                    const last = mem.findLastAny(u8, normal, ws ++ "*") orelse return error.UnsupportedSignature;
                    break :blk normal[last + 1 ..];
                };
                if (!identifier(token)) return error.UnsupportedSignature;
                try args.append(a, token);
                start = i + 1;
            }
            if (depth != 0) return error.UnsupportedSignature;
        }
        return .{ .name = name, .result = mem.trim(u8, prefix[0 .. pos + 1], ws), .args = args.items, .variadic = variadic };
    }
};

// Kuna 的 v._偏移_长度_ 是小端字节视图。打包位域同时支持非对齐读写，
// 宽度由标记给出，不能用 sizeof(_BitInt(N)) 推断访问长度。
fn partial(a: A, code: []const u8) ![]const u8 {
    if (mem.find(u8, code, "._") == null) return code;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var copied: usize = 0;
    while (i < code.len) {
        if (try compiler.skip(code, i)) |end| {
            i = end;
            continue;
        }
        if (!std.ascii.isAlphabetic(code[i]) and code[i] != '_') {
            i += 1;
            continue;
        }
        const start = i;
        while (i < code.len and (std.ascii.isAlphanumeric(code[i]) or code[i] == '_')) i += 1;
        if (start > 0 and mem.findScalar(u8, ".>", code[start - 1]) != null) continue;
        while (i < code.len) {
            const dot = i;
            if (code[i] == '.') i += 1 else if (mem.startsWith(u8, code[i..], "->")) i += 2 else break;
            const field = i;
            while (i < code.len and (std.ascii.isAlphanumeric(code[i]) or code[i] == '_')) i += 1;
            const name = code[field..i];
            if (code[dot] != '.' or name.len < 5 or name[0] != '_' or name[name.len - 1] != '_') continue;
            const split = mem.findScalarPos(u8, name, 1, '_') orelse continue;
            if (split == name.len - 1) continue;
            const off = std.fmt.parseInt(u32, name[1..split], 10) catch continue;
            const width = std.fmt.parseInt(u8, name[split + 1 .. name.len - 1], 10) catch continue;
            if (width == 0 or width > 16) return error.UnsupportedData;
            try out.appendSlice(a, code[copied..start]);
            try out.print(a, "(((struct __attribute__((packed,may_alias)) {{ _Static_assert(sizeof({s}) >= {d}, \"partial field outside object\"); unsigned __int128 v:{d}; }} *)((unsigned char *)&({s})+{d}))->v)", .{ code[start..dot], @as(u64, off) + width, width * 8, code[start..dot], off });
            copied = i;
            break;
        }
    }
    if (copied == 0) return code;
    try out.appendSlice(a, code[copied..]);
    return out.items;
}

// 用户定义的新方法保持自己的签名。只导出一个旧 ABI 入口，间接调用者也经过它。
pub fn prepare(a: A, req: compiler.Request) ![]const u8 {
    const hdr = try compiler.header(req.code);
    const adapted = req.previous.len != 0 and !mem.eql(u8, req.previous, hdr);
    var out: std.ArrayList(u8) = .empty;
    const code = try partial(a, req.code);
    for ([_]usize{ 3, 5, 6, 7, 9, 10, 11, 12, 13, 14, 15 }) |n| {
        try out.print(a, "#define undefined{d} unsigned _BitInt({d})\n#define uint{d} unsigned _BitInt({d})\n#define int{d} _BitInt({d})\n", .{ n, n * 8, n, n * 8, n, n * 8 });
    }
    try out.appendSlice(a,
        \\typedef __builtin_va_list va_list;
        \\#define va_start(ap,last) __builtin_va_start(ap,last)
        \\#define va_copy(dst,src) __builtin_va_copy(dst,src)
        \\#define va_arg(ap,T) __builtin_va_arg(ap,T)
        \\#define va_end(ap) __builtin_va_end(ap)
        \\#define thread_local _Thread_local
        \\#define ssize_t long
        \\#define ptrdiff_t long
        \\#define wchar_t int
        \\
    );
    try out.appendSlice(a, req.preamble);
    try out.appendSlice(a, "\n#line 1 \"<stdin>\"\n");
    if (!adapted) {
        try out.appendSlice(a, code);
        return out.items;
    }
    var diag: compiler.Diagnostic = .{};
    try compiler.validate(try mem.concat(a, u8, &.{ req.previous, " {}" }), &diag);
    const before = try Signature.parse(a, req.previous);
    const after = try Signature.parse(a, hdr);
    const void_old = mem.eql(u8, before.result, "void");
    if (!void_old and mem.eql(u8, after.result, "void")) return error.MissingReturnValue;
    var args: std.ArrayList(u8) = .empty;
    var lines = directives(req.code);
    var specified = false;
    while (lines.next()) |line| {
        const text = mem.trim(u8, line, ws);
        if (!mem.startsWith(u8, text, "// @args ")) continue;
        if (specified) return error.InvalidArguments;
        specified = true;
        const values = text[9..];
        for (values) |ch| if (!std.ascii.isAlphanumeric(ch) and mem.findScalar(u8, "_, .+-*", ch) == null) return error.InvalidArguments;
        try args.appendSlice(a, values);
    }
    if (!specified) {
        if (after.args.len > before.args.len) return error.InvalidArguments;
        const used = try a.alloc(bool, before.args.len);
        @memset(used, false);
        for (after.args, 0..) |name, i| {
            const index = for (before.args, 0..) |old, j| {
                if (mem.eql(u8, old, name)) break j;
            } else i;
            if (used[index]) return error.InvalidArguments;
            used[index] = true;
            if (i != 0) try args.appendSlice(a, ",");
            try args.appendSlice(a, before.args[index]);
        }
    }
    const start = @intFromPtr(hdr.ptr) - @intFromPtr(req.code.ptr);
    try out.appendSlice(a, req.code[0..start]);
    const forward = before.variadic and after.variadic;
    if (forward) try out.appendSlice(a, "\n#undef va_start\n#define va_start(ap,last) __builtin_va_copy(ap,__kuna_args)\n");
    try out.print(a, "\n#define {s} __kunaui_edited\n#line {d} \"<stdin>\"\nstatic ", .{ after.name, 1 + mem.countScalar(u8, req.code[0..start], '\n') });
    const rewritten = try compiler.header(code);
    const at = @intFromPtr(rewritten.ptr) - @intFromPtr(code.ptr);
    if (forward) {
        const dots = mem.findLast(u8, rewritten, "...") orelse return error.UnsupportedSignature;
        try out.appendSlice(a, rewritten[0..dots]);
        try out.appendSlice(a, "va_list __kuna_args)");
        try out.appendSlice(a, code[at + rewritten.len ..]);
    } else try out.appendSlice(a, code[at..]);
    try out.print(a, "\n#undef {s}\n#line 1 \"<ABI>\"\n{s} {{ ", .{ after.name, req.previous });
    if (forward) {
        try out.print(a, "va_list __kuna_ap; __builtin_va_start(__kuna_ap,{s}); ", .{before.args[before.args.len - 1]});
        try args.appendSlice(a, ",__kuna_ap");
        if (!void_old) try out.print(a, "{s} __kuna_result = ", .{before.result});
    } else if (!void_old) try out.appendSlice(a, "return ");
    try out.print(a, "__kunaui_edited({s}); ", .{args.items});
    if (forward) {
        try out.appendSlice(a, "__builtin_va_end(__kuna_ap); ");
        if (!void_old) try out.appendSlice(a, "return __kuna_result;");
    }
    try out.appendSlice(a, "}\n");
    return out.items;
}
