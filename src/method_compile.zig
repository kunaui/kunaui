const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const A = mem.Allocator;
const region = @import("arm_region.zig");
const ws = " \t\r\n";
const trim = mem.trim;
const eq = mem.eql;

pub const Diagnostic = struct {
    line: usize = 0,
    column: usize = 0,
    buf: [320]u8 = undefined,
    len: usize = 0,

    pub fn text(d: *const Diagnostic) []const u8 {
        return d.buf[0..d.len];
    }

    fn capture(d: *Diagnostic, stderr: []const u8) void {
        var lines = mem.splitScalar(u8, stderr, '\n');
        while (lines.next()) |line| {
            const start = mem.find(u8, line, "error: ") orelse continue;
            if (mem.startsWith(u8, line, "<stdin>:")) {
                var it = mem.splitScalar(u8, line[8..], ':');
                d.line = std.fmt.parseInt(usize, it.next() orelse "", 10) catch 0;
                d.column = std.fmt.parseInt(usize, it.next() orelse "", 10) catch 0;
            }
            const msg = line[start + 7 ..];
            d.len = @min(msg.len, d.buf.len);
            while (d.len != 0 and !std.unicode.utf8ValidateSlice(msg[0..d.len])) d.len -= 1;
            @memcpy(d.buf[0..d.len], msg[0..d.len]);
            return;
        }
    }
};

pub const Method = struct {
    owner: u64,
    code: []const u8,
    whole: bool,
};

pub const Symbol = struct {
    name: []const u8,
    address: u64,
    kind: enum { function, data, slot } = .function,
    ambiguous: bool = false,
    auth: ?u20 = null,
};

pub const Request = struct {
    force_rebuild: bool = false,
    ios: bool,
    arm64e: bool = false,
    data_delta: u64 = 0,
    previous: []const u8 = "",
    address: u64,
    original: []const u32,
    owner: u64,
    code: []const u8,
    name: []const u8,
    delta: u64,
    symbols: []const Symbol = &.{},
    preamble: []const u8 = "",

    pub fn clone(r: Request, a: A) !Request {
        var copy = r;
        copy.original = try a.dupe(u32, r.original);
        errdefer a.free(copy.original);
        copy.name = try a.dupe(u8, r.name);
        errdefer a.free(copy.name);
        copy.preamble = try a.dupe(u8, r.preamble);
        errdefer a.free(copy.preamble);
        const symbols = try a.alloc(Symbol, r.symbols.len);
        errdefer a.free(symbols);
        var n: usize = 0;
        errdefer for (symbols[0..n]) |sym| a.free(sym.name);
        for (r.symbols, symbols) |sym, *dest| {
            dest.* = sym;
            dest.name = try a.dupe(u8, sym.name);
            n += 1;
        }
        copy.symbols = symbols;
        copy.previous = try a.dupe(u8, r.previous);
        errdefer a.free(copy.previous);
        copy.code = try a.dupe(u8, r.code);
        return copy;
    }

    pub fn deinit(r: Request, a: A) void {
        a.free(r.code);
        a.free(r.previous);
        a.free(r.preamble);
        for (r.symbols) |sym| a.free(sym.name);
        a.free(r.symbols);
        a.free(r.name);
        a.free(r.original);
    }
};

pub const max_code = 512 * 1024;

// Keep the extension surface in sync with the C printer's memory operations.
fn forbidden(word: []const u8) bool {
    if (mem.startsWith(u8, word, "__builtin")) {
        for ([_][]const u8{ "__builtin_alloca", "__builtin_memcpy", "__builtin_memmove", "__builtin_memset" }) |allowed| {
            if (eq(u8, word, allowed)) return false;
        }
        return true;
    }
    return mem.startsWith(u8, word, "__asm") or mem.startsWith(u8, word, "__attribute") or eq(u8, word, "asm") or eq(u8, word, "_Pragma") or eq(u8, word, "__pragma");
}

fn rejected(diag: ?*Diagnostic, code: []const u8, at: usize) error{UnsupportedSource} {
    if (diag) |d| {
        d.line = 1 + mem.countScalar(u8, code[0..at], '\n');
        d.column = at + 1 - (if (mem.findScalarLast(u8, code[0..at], '\n')) |n| n + 1 else 0);
        const line = mem.sliceTo(code[at..], '\n');
        var end = @min(line.len, 48);
        while (end > 0 and !std.unicode.utf8ValidateSlice(line[0..end])) end -= 1;
        const text = std.fmt.bufPrint(&d.buf, "不支持此处的 C 语法或编译扩展  {s}", .{line[0..end]}) catch unreachable;
        d.len = text.len;
    }
    return error.UnsupportedSource;
}

fn preprocessor(code: []const u8, i: usize) !?usize {
    if (code[i] != '#') return null;
    var line = i;
    while (line > 0 and code[line - 1] != '\n') line -= 1;
    if (trim(u8, code[line..i], " \t\r").len != 0) return null;
    const newline = mem.findScalarPos(u8, code, i, '\n') orelse code.len;
    var end = newline;
    if (end > i and code[end - 1] == '\\') return error.UnsupportedSource;
    if (newline < code.len) end += 1;
    var p = i + 1;
    while (p < newline and (code[p] == ' ' or code[p] == '\t' or code[p] == '\r')) p += 1;
    const start = p;
    while (p < newline and (std.ascii.isAlphabetic(code[p]) or code[p] == '_')) p += 1;
    const name = code[start..p];
    if (!mem.eql(u8, name, "define") and !mem.eql(u8, name, "undef") and !mem.eql(u8, name, "if") and !mem.eql(u8, name, "ifdef") and !mem.eql(u8, name, "ifndef") and !mem.eql(u8, name, "elif") and !mem.eql(u8, name, "else") and !mem.eql(u8, name, "endif")) return error.UnsupportedSource;
    var q = i + 1;
    while (q < newline) {
        if (try skip(code, q)) |literal_end| {
            q = literal_end;
            continue;
        }
        if (std.ascii.isAlphabetic(code[q]) or code[q] == '_') {
            const word_start = q;
            while (q < newline and (std.ascii.isAlphanumeric(code[q]) or code[q] == '_')) q += 1;
            if (forbidden(code[word_start..q])) return error.UnsupportedSource;
            continue;
        }
        q += 1;
    }
    return end;
}

pub fn header(code: []const u8) ![]const u8 {
    return headerDiagnostic(code, null);
}

pub fn headerDiagnostic(code: []const u8, diag: ?*Diagnostic) ![]const u8 {
    var start: usize = 0;
    var depth: usize = 0;
    var i: usize = 0;
    var last: u8 = 0;
    while (i < code.len) {
        if (try skip(code, i)) |end| {
            if (depth == 0 and trim(u8, code[start..i], ws).len == 0 and code[i] == '/') start = end;
            i = end;
            continue;
        }
        if (preprocessor(code, i) catch |err| switch (err) {
            error.UnsupportedSource => return rejected(diag, code, i),
            else => return err,
        }) |end| {
            start = end;
            last = 0;
            i = end;
            continue;
        }
        const ch = code[i];
        if (ch == '{') {
            if (depth == 0 and last == ')') return trim(u8, code[start..i], ws);
            depth += 1;
        } else if (ch == '}') {
            if (depth == 0) return error.MissingBody;
            depth -= 1;
        } else if (ch == ';' and depth == 0) start = i + 1;
        if (!std.ascii.isWhitespace(ch)) last = ch;
        i += 1;
    }
    return error.MissingBody;
}

// 跳过字符、字符串和注释，避免把其中的花括号、函数名等当成语法。
pub fn skip(code: []const u8, i: usize) !?usize {
    const quote = code[i];
    if (quote == '\'' or quote == '"') {
        var end = i + 1;
        while (end < code.len) : (end += 1) {
            if (code[end] == quote) return end + 1;
            if (code[end] == '\n') break;
            if (code[end] == '\\') end += 1;
        }
        return error.UnterminatedLiteral;
    }
    if (mem.startsWith(u8, code[i..], "//")) return mem.findScalarPos(u8, code, i, '\n') orelse code.len;
    if (mem.startsWith(u8, code[i..], "/*")) return (mem.findPos(u8, code, i + 2, "*/") orelse return error.MissingBody) + 2;
    return null;
}

// 方法签名与 F5 原文一致，声明、函数指针和 ABI 参数分配由目标 Clang 处理。
pub fn validate(code: []const u8, diag: *Diagnostic) !void {
    if (code.len > max_code) return error.MethodTooLong;
    diag.* = .{};
    const decl = try headerDiagnostic(code, diag);
    if (mem.findScalar(u8, decl, '(') == null) return error.UnsupportedSignature;
    const definition = @intFromPtr(decl.ptr) - @intFromPtr(code.ptr);
    for ([_][]const u8{ "\x00", "\\\n", "\\\r" }) |bad| if (mem.find(u8, code, bad)) |pos| return rejected(diag, code, pos);
    var i: usize = 0;
    var depth: usize = 0;
    var line: usize = 1;
    var ended = false;
    while (i < code.len) {
        const c = code[i];
        diag.line = line;
        if (c == '\n') line += 1;
        if (try skip(code, i)) |end| {
            line += mem.countScalar(u8, code[i..end], '\n');
            i = end;
            continue;
        }
        if (std.ascii.isWhitespace(c)) {
            i += 1;
            continue;
        }
        if (preprocessor(code, i) catch |err| switch (err) {
            error.UnsupportedSource => return rejected(diag, code, i),
            else => return err,
        }) |end| {
            line += mem.countScalar(u8, code[i..end], '\n');
            i = end;
            continue;
        }
        if (!std.ascii.isPrint(c) or mem.findScalar(u8, "#\\\"'@$", c) != null or mem.startsWith(u8, code[i..], "%:")) return rejected(diag, code, i);
        const noinline_attr = "__attribute__((noinline))";
        if (mem.startsWith(u8, code[i..], noinline_attr)) {
            i += noinline_attr.len;
            continue;
        }
        if (std.ascii.isAlphabetic(c) or c == '_') {
            const start = i;
            while (i < code.len and (std.ascii.isAlphanumeric(code[i]) or code[i] == '_')) i += 1;
            if (forbidden(code[start..i])) return rejected(diag, code, start);
            continue;
        }
        if (c == '{') depth += 1;
        if (c == '}') {
            if (depth == 0) return error.MissingBody;
            depth -= 1;
            ended = depth == 0 and i >= definition;
        }
        i += 1;
    }
    if (!ended) return error.MissingBody;
    diag.line = 0;
}

fn send(io: Io, pipe: Io.File, input: []const u8) !void {
    defer pipe.close(io);
    try pipe.writeStreamingAll(io, input);
}

fn invoke(a: A, io: Io, argv: []const []const u8, input: []const u8, diag: *Diagnostic) ![]const u8 {
    var child = try std.process.spawn(io, .{ .argv = argv, .create_no_window = true, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe });
    defer child.kill(io);
    const pipe = child.stdin.?;
    var writer = try io.concurrent(send, .{ io, pipe, input });
    child.stdin = null;
    errdefer writer.cancel(io) catch {};
    var storage: Io.File.MultiReader.Buffer(2) = undefined;
    var streams: Io.File.MultiReader = undefined;
    streams.init(a, io, storage.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer streams.deinit();
    while (streams.fill(4096, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } })) |_| {
        if (streams.reader(0).buffered().len + streams.reader(1).buffered().len > 16 * 1024 * 1024) return error.MethodTooLong;
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => return err,
    }
    try streams.checkAnyError();
    if (!(try child.wait(io)).success()) {
        diag.capture(streams.reader(1).buffered());
        return error.MethodCompileFailed;
    }
    try writer.await(io);
    return a.dupe(u8, streams.reader(0).buffered());
}

// Decode the final relocated words once in the preview worker, including
// instructions introduced by the compiler that aren't in the inline encoder.
pub fn disassemble(a: A, io: Io, words: []const u32) !?[]const u8 {
    const mc = @import("tool_discovery.zig").executable(io, a, "llvm-mc", "KUNA_LLVM_MC") catch return null;
    var input: Io.Writer.Allocating = .init(a);
    for (words) |word| {
        const bytes = region.bytes(word);
        for (bytes) |b| try input.writer.print("0x{x:0>2} ", .{b});
        try input.writer.writeByte('\n');
    }
    var diag: Diagnostic = .{};
    const output = invoke(a, io, &.{ mc, "-triple=aarch64", "-mattr=+v8.5a,+crypto", "-disassemble" }, input.written(), &diag) catch return null;
    var lines = mem.tokenizeScalar(u8, output, '\n');
    var result: Io.Writer.Allocating = .init(a);
    var count: usize = 0;
    while (lines.next()) |line| {
        const text = mem.trim(u8, line, " \t\r");
        if (text.len == 0 or text[0] == '.') continue;
        try result.writer.print("{s}\n", .{text});
        count += 1;
    }
    return if (count == words.len) result.written() else null;
}

pub const Result = struct {
    words: []const u32,
    assembly: []const u8,
    calls: []const region.Call,
    refs: []const @import("method_reloc.zig").Ref,
    pool: []const u32,
    data: []const u32,
    imports: u16,
    pointers: []const @import("method_reloc.zig").Pointer,
    tls: @import("method_tls.zig").Runtime,
    opaque_types: usize = 0,
    adapted: bool = false,
};

pub fn compile(a: A, io: Io, input_request: Request, diag: *Diagnostic) !Result {
    var request = input_request;
    request.code = try @import("method_source.zig").rewriteCppCalls(a, request.code);
    request.previous = (try @import("method_source.zig").abi(request.code)) orelse request.previous;
    try validate(request.code, diag);
    const clang = @import("tool_discovery.zig").executable(io, a, "clang", "KUNA_CLANG") catch return error.NoCompiler;
    const target = if (request.arm64e) "arm64e-apple-ios15.0" else if (request.ios) "arm64-apple-ios15.0" else "aarch64-linux-android26";
    var input = try @import("method_source.zig").prepare(a, request);
    const tls = @import("method_tls.zig");
    if (try tls.detect(request.code, request.ios) != .none) input = try mem.concat(a, u8, &.{ input, tls.support });
    const protected = region.landing(request.original) != null;
    const protection: []const u8 = if (request.arm64e) "-fptrauth-returns" else if (protected) (if (mem.findScalar(u32, request.original, 0xd503237f) != null) "-mbranch-protection=pac-ret+leaf+b-key+bti" else "-mbranch-protection=pac-ret+leaf+bti") else "-mbranch-protection=none";
    const args = [_][]const u8{
        clang,                             "-femulated-tls",                        "-mno-outline-atomics",           "-fno-common",
        "-target",                         target,                                  "-S",                             "-ffunction-sections",
        "-x",                              "c",                                     "-std=c17",                       "-O2",
        "-ffreestanding",                  "-nostdinc",                             "-fno-builtin",                   "-fno-stack-protector",
        "-fno-unwind-tables",              "-fno-asynchronous-unwind-tables",       "-fno-jump-tables",               "-fno-vectorize",
        "-fno-slp-vectorize",              "-fwrapv",                               "-fno-caret-diagnostics",         "-Werror=return-type",
        "-Werror=uninitialized",           "-Werror=implicit-function-declaration", "-ferror-limit=1",                "-fno-optimize-sibling-calls",
        "-fno-strict-aliasing",            "-Werror=incompatible-pointer-types",    "-Werror=int-conversion",         "-fPIC",
        protection,                        "-Werror=implicit-int",                  "-fno-common",                    "-fno-math-errno",
        "-Duint1=unsigned char",           "-Duint2=unsigned short",                "-Dint1=signed char",             "-Dint2=short",
        "-Dfloat4=float",                  "-Dfloat8=double",                       "-Dundefined=unsigned char",      "-Dundefined16=unsigned __int128",
        "-Duint16=unsigned __int128",      "-Dint16=__int128",                      "-Dulonglong=unsigned long long", "-Dlonglong=long long",
        "-fno-trigraphs",                  "-Duint=unsigned int",                   "-Dulong=unsigned long",          "-Dbool=_Bool",
        "-Dtrue=1",                        "-Dfalse=0",                             "-Duint32_t=unsigned int",        "-Dint32_t=int",
        "-Duint64_t=unsigned long long",   "-Dint64_t=long long",                   "-Dsize_t=unsigned long",         "-Dundefined4=unsigned int",
        "-Dundefined8=unsigned long long", "-Duint4=unsigned int",                  "-Duint8=unsigned long long",     "-Dint4=int",
        "-Dint8=long long",                "-DNULL=((void *)0)",                    "-Duintptr_t=unsigned long",      "-Dintptr_t=long",
        "-Duint8_t=unsigned char",         "-Dint8_t=signed char",                  "-Duint16_t=unsigned short",      "-Dint16_t=short",
        "-Dundefined1=unsigned char",      "-Dundefined2=unsigned short",           "-Dbyte=unsigned char",           "-Dushort=unsigned short",
        "-Duchar=unsigned char",           "-o",                                    "-",                              "-",
    };
    var opaque_types: usize = 0;
    const assembly = while (true) {
        break invoke(a, io, &args, input, diag) catch |err| {
            const prefix = "unknown type name '";
            if (err != error.MethodCompileFailed or opaque_types == 8 or !mem.startsWith(u8, diag.text(), prefix)) return err;
            const name = mem.sliceTo(diag.text()[prefix.len..], '\'');
            if (name.len == 0 or std.ascii.isDigit(name[0])) return err;
            for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return err;
            // An incomplete type only supplies pointer identity, never a guessed layout.
            input = try std.fmt.allocPrint(a, "typedef struct {s} {s};\n{s}", .{ name, name, input });
            opaque_types += 1;
            diag.* = .{};
            continue;
        };
    };
    const obj = try invoke(a, io, &.{ clang, "-target", target, "-c", "-x", "assembler", "-o", "-", "-" }, assembly, diag);
    var result = try @import("method_object.zig").link(a, obj, assembly, request, diag);
    result.opaque_types = opaque_types;
    result.adapted = request.previous.len != 0 and !mem.eql(u8, request.previous, try header(request.code));
    return result;
}
