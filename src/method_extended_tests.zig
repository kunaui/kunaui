const std = @import("std");
const m = @import("method_compile.zig");
const seg = @import("segment.zig");
const patch = @import("arm_patch.zig");
const regions = @import("arm_region.zig");
const kuna = @import("kuna.zig");
const scan = @import("byte_scan.zig");
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const bad = std.testing.expectError;
const fixtures = @import("config").root ++ "/tests/fixtures/";
const data_code =
    \\int total=7;
    \\int f(int delta) {static int calls; total+=delta; return ++calls + total;}
;
fn request(ios: bool, code: []const u8) m.Request {
    return .{ .address = 0x1000, .owner = 0x1000, .original = &.{regions.nop}, .ios = ios, .name = ".comi", .delta = 0, .code = code };
}
fn compile(arena: std.mem.Allocator, req: m.Request) !m.Result {
    var diag: m.Diagnostic = .{};
    return m.compile(arena, io, req, &diag) catch |err| {
        std.debug.print("{s}\n", .{diag.text()});
        return err;
    };
}
test "伪代码补丁 · 跨越 256 条的长方法和原 ABI 参数适配" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(alloc, "int f(volatile int *p) {\n");
    for (0..2000) |_| try source.appendSlice(alloc, " *p += 3; /* keep volatile accesses */\n");
    try source.appendSlice(alloc, "return *p;}");
    const long = source.items;
    var diag: m.Diagnostic = .{};
    for ([_]bool{ false, true }) |ios| {
        const out = try compile(alloc, request(ios, long));
        try expect(out.words.len > 256);
        const r: regions.Region = .{ .original = &.{regions.nop}, .name = ".comi", .words = out.words, .method = .{ .owner = 0x1000, .code = long, .whole = true } };
        try r.validate(0x1000);
        const p = try r.placed(alloc, 0x1000, 0x20000, 0);
        try std.testing.expectEqualSlices(u32, out.words, p.body);
        var req = request(ios, "long f(int y,int x){return x-y;}");
        req.previous = "int f(int x, int y)";
        const reordered = try compile(alloc, req);
        try expect(reordered.adapted);
        try equal(0x4b010000, reordered.words[0]);
        req.code = "int f(int x,int y,int z){return x+y+z;}";
        try bad(error.InvalidArguments, m.compile(alloc, io, req, &diag));
        req.code = "// @args x, y, 13\nint f(int x,int y,int z){return x+y+z;}";
        const added = try compile(alloc, req);
        try expect(std.mem.findScalar(u32, added.words, 0x11003400) != null or std.mem.find(u8, added.assembly, "#13") != null);
    }
}

test "伪代码补丁 · 同一源码单元的辅助函数和本地调用" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const code =
        \\int helper(int);
        \\int f(int x) { return helper(x) + 1; }
        \\int helper(int x) { if (x <= 0) return 0; return helper(x - 1) + 1; }
    ;
    for ([_]bool{ false, true }) |ios| {
        var diag: m.Diagnostic = .{};
        const result = try m.compile(arena.allocator(), io, request(ios, code), &diag);
        try expect(result.words.len > 4);
    }
}

test "伪代码补丁 · C++ 限定调用映射到已有 ARM64 函数" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const code =
        \\int f(unsigned long a0) {
        \\    std::__1::basic_string::replace(a0, 1, 2, 3, 4);
        \\    return 0;
        \\}
    ;
    const symbols = &[_]m.Symbol{.{ .name = "__kuna_cpp_std____1__basic_string__replace", .address = 0x2000 }};
    var req = request(false, code);
    req.symbols = symbols;
    req.preamble = "extern unsigned long __kuna_cpp_std____1__basic_string__replace();\n";
    var diag: m.Diagnostic = .{};
    const result = try m.compile(arena.allocator(), io, req, &diag);
    try expect(result.calls.len == 1);
    try equal(0x2000, result.calls[0].target);
    var unresolved = request(false, "int f(void){ std::__1::missing::call(); return 0; }");
    unresolved.preamble = "extern unsigned long __kuna_cpp_std____1__missing__call();\n";
    try bad(error.ExternalReference, m.compile(arena.allocator(), io, unresolved, &diag));
    try bad(error.MethodCompileFailed, m.compile(arena.allocator(), io, request(false, "int f(void){ std::__1::missing::call(); return 0; }"), &diag));
}

test "伪代码补丁 · 受控预处理和字符常量跨双平台编译" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const code =
        \\#define ADD(x) ((x) + 3)
        \\#if defined(__aarch64__)
        \\int f(int x) { return ADD(x) + 'A'; }
        \\#endif
    ;
    for ([_]bool{ false, true }) |ios| {
        var diag: m.Diagnostic = .{};
        const result = try m.compile(arena.allocator(), io, request(ios, code), &diag);
        try expect(result.words.len >= 2);
    }
}

test "伪代码补丁 · 非标准宽度字段、非对齐写回和越界诊断" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    for ([_]bool{ false, true }) |ios| {
        const result = try compile(arena.allocator(), request(ios,
            \\uint4 f(void){
            \\    undefined7 data = 0;
            \\    data._1_3_ = 0x123456;
            \\    const char *s = "data._1_3_";
            \\    return data._3_1_ + s[0];
            \\}
        ));
        try std.testing.expectEqualSlices(u32, &.{ 0x52800ec0, 0xd65f03c0 }, result.words);
        var diag: m.Diagnostic = .{};
        try bad(error.MethodCompileFailed, m.compile(arena.allocator(), io, request(ios, "int f(int x){return x._3_2_;}"), &diag));
        try expect(std.mem.find(u8, diag.text(), "outside object") != null);
    }
}

test "伪代码补丁 · ARM64e 保留落点、签名返回和认证回调" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    var req = request(true, "int f(int (*cb)(int),int x){return cb(x)+1;}");
    req.arm64e = true;
    req.original = &.{ 0xd503237f, 0xa9bf7bfd };
    const result = try compile(alloc, req);
    try expect(std.mem.find(u8, result.assembly, "blra") != null);
    try expect(std.mem.findScalar(u32, result.words, 0xd65f0fff) != null);
    const r: regions.Region = .{ .original = req.original, .name = ".comi", .words = result.words, .method = .{ .owner = 0x1000, .code = req.code, .whole = true }, .arm64e = true };
    const p = try r.placed(alloc, 0x1000, 0xc000, 0);
    try equal(0xd503245f, p.site[0]);
    try equal(try regions.branch(0x1004, 0xc000), p.site[1]);
    req.arm64e = false;
    req.ios = false;
    req.original = &.{ 0xd503245f, 0xd503233f };
    const protected = try compile(alloc, req);
    try expect(std.mem.findScalar(u32, protected.words, 0xd503233f) != null);
}

fn exportFile(path: []const u8, ios: bool, code: []const u8, output: []const u8, previous: []const u8) !void {
    const stamp = try kuna.Stamp.read(io, path);
    const src: patch.Source = .{ .path = path, .stamp = stamp, .digest = try kuna.fingerprint(io, path, stamp) };
    const mapping = try scan.mapped(a, io, path, null);
    defer mapping.deinit();
    const text = for (mapping.value) |r| {
        if (r.size >= 8 and std.mem.endsWith(u8, r.name, "text")) break r;
    } else return error.MissingCode;
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var old: [2]u32 = undefined;
    try equal(8, try file.readPositionalAll(io, std.mem.asBytes(&old), text.offset));
    var req = request(ios, code);
    req.address = text.address;
    req.owner = text.address;
    req.original = &old;
    req.previous = previous;
    const job = try patch.Job.compileMethod(a, io, src, req);
    defer job.destroy();
    job.finish() catch |err| {
        std.debug.print("{s} {s}\n", .{ path, job.compiler_error.text() });
        return err;
    };
    const entry = job.draft.?;
    const r = entry.region.?;
    try expect(r.moved() and r.data.len >= 2);
    const copy = try patch.Job.save(a, io, src, &.{entry}, output, null);
    defer copy.destroy();
    try copy.finish();
    const out = try std.Io.Dir.cwd().openFile(io, output, .{});
    defer out.close(io);
    const ranges = try scan.mapped(a, io, output, null);
    defer ranges.deinit();
    try expect(copy.data_address > copy.segment_address);
    if (std.mem.endsWith(u8, path, "c-arm64-apple-stripped")) {
        try expect(copy.text_padding and job.text_padding);
        try equal(stamp.size, try out.length(io));
        const before = try seg.read(a, io, file, 0, stamp.size);
        defer a.free(before);
        const after = try seg.read(a, io, out, 0, stamp.size);
        defer a.free(after);
        for (before, after, 0..) |old_byte, new_byte, off| {
            if (off >= text.offset and off < text.offset + 8) continue;
            if (off >= copy.segment_offset and off < copy.segment_offset + r.end()) continue;
            if (off >= copy.data_offset and off < copy.data_offset + r.dataEnd()) continue;
            try equal(old_byte, new_byte);
        }
    }
    if (!copy.text_padding) try equal(copy.data_offset, try patch.fileOffset(&ranges, copy.data_address, try out.length(io)));
    const bytes = std.mem.sliceAsBytes(r.data[@as(usize, r.imports) * 2 ..]);
    const saved = try seg.read(a, io, out, copy.data_offset + @as(u64, r.imports) * 8, bytes.len);
    defer a.free(saved);
    var cursor: usize = 0;
    for (r.pointers) |p| {
        const end = p.offset - @as(u64, r.imports) * 8;
        try std.testing.expectEqualSlices(u8, bytes[cursor..end], saved[cursor..end]);
        cursor = end + 8;
    }
    try std.testing.expectEqualSlices(u8, bytes[cursor..], saved[cursor..]);
    try expect(std.mem.findScalar(u32, r.data, 7) != null);
    if (r.imports != 0) {
        const file_bytes = try seg.read(a, io, out, 0, try out.length(io));
        defer a.free(file_bytes);
        var strings = std.heap.ArenaAllocator.init(a);
        defer strings.deinit();
        for (try @import("method_tls.zig").bindings(strings.allocator(), code, 0, r.tls)) |binding| try expect(std.mem.find(u8, file_bytes, binding.symbol) != null);
    }
}

test "伪代码补丁 · 双平台新增独立 RW 存储和静态零初始化" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    for ([_]bool{ false, true }) |ios| {
        const path = if (ios) fixtures ++ "macho-lc-main/go-arm64-stripped" else fixtures ++ "android-jni/aarch64-linux-android.so";
        const out = try std.fs.path.join(a, &.{ dir, if (ios) "out.macho" else "out.so" });
        defer a.free(out);
        try exportFile(path, ios, data_code, out, "");
    }
}
const imported =
    \\// @import libscale.so scale_value
    \\// @args x, 3
    \\int scale_value(int);
    \\int total=7;
    \\long f(int x,int y){static int calls; total += scale_value(x+y); return total + ++calls;}
;

test "伪代码补丁 · 更正错误原型、未知指针、可变参数与静态指针" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    for ([_]bool{ false, true }) |ios| {
        var req = request(ios,
            \\// @abi int f(Handle *ctx, int x, ...)
            \\// @args x, ctx, 5
            \\long f(int x, Handle *ctx, int y, ...) {
            \\    va_list ap; va_start(ap, y);
            \\    int v=va_arg(ap,int); va_end(ap);
            \\    return ctx ? v+y : x;
            \\}
        );
        req.previous = "bad guess";
        const va = try compile(alloc, req);
        try expect(va.adapted and va.opaque_types == 1);
        var d: m.Diagnostic = .{};
        try bad(error.MethodCompileFailed, m.compile(alloc, io, request(ios, "int f(Missing *p){return p->field;}"), &d));
        try expect(std.mem.find(u8, d.text(), "incomplete") != null);
        const result = try compile(alloc, request(ios, threaded));
        try expect(result.tls == if (ios) @import("method_tls.zig").Runtime.ios else @import("method_tls.zig").Runtime.android);
        try expect(result.pointers.len >= 3);
        var data = false;
        var pool = false;
        for (result.pointers) |p| {
            if (p.target.location == .data) data = true;
            if (p.target.location == .pool) pool = true;
        }
        try expect(data and pool);
    }
}

const threaded =
    \\// @abi int f(int x, ...)
    \\// @args x, 3
    \\int g=7;
    \\int *ptr=&g;
    \\const char *label="Code";
    \\long f(int x,int y, ...){
    \\    static _Thread_local int n=5;
    \\    va_list ap; va_start(ap,y);
    \\    int v=va_arg(ap,int); double f=va_arg(ap,double); va_end(ap);
    \\    return *ptr + label[x&3] + x + y + ++n + v + (int)f;
    \\}
;

test "伪代码补丁 · ARM64e 调用认证区分密钥和地址混合，拒绝未知认证" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var req = request(true, "int helper(int); int f(int x){return helper(x);}");
    var symbols = [_]m.Symbol{.{ .name = "helper", .kind = .slot, .address = 0x4080 }};
    req.symbols = &symbols;
    req.arm64e = true;
    var d: m.Diagnostic = .{};
    try bad(error.UnknownPointerAuth, m.compile(arena.allocator(), io, req, &d));
    for ([_]u20{ 0, 0x31234, 0x80000 }, [_]u32{ 0xd61f0a1f, 0xd71f0e11, 0xd61f0200 }) |mode, branch| {
        symbols[0].auth = mode;
        const out = try compile(arena.allocator(), req);
        const r: regions.Region = .{ .original = req.original, .words = out.words, .refs = out.refs, .calls = out.calls, .name = req.name, .arm64e = true, .method = .{ .owner = req.owner, .code = req.code, .whole = true } };
        try r.validate(req.address);
        const placed = try r.placed(arena.allocator(), req.address, 0x8000, 0);
        try equal(branch, placed.body[placed.body.len - 1]);
        if (mode == 0x31234) {
            try equal(0x91020231, placed.body[placed.body.len - 4]);
            try equal(0xf2e24691, placed.body[placed.body.len - 2]);
        }
    }
}

test "伪代码补丁 · 真实映像导出线程变量，紧凑 Mach-O 仅改节尾和入口" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    for ([_][]const u8{ "android-jni/aarch64-linux-android.so", "macho-lc-main/go-arm64-stripped", "macho-lc-main/c-arm64-apple-stripped" }, 0..) |name, i| {
        const path = try std.fs.path.join(a, &.{ fixtures, name });
        defer a.free(path);
        const out = try std.fs.path.join(a, &.{ dir, std.fs.path.basename(name) });
        defer a.free(out);
        try exportFile(path, i != 0, if (i == 2) data_code else threaded, out, "");
    }
}

test "伪代码补丁 · ARM64e 静态回调和线程描述符" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var req = request(true, "int g(int); int (*cb)(int)=g; int f(int x){return cb(x);}");
    req.arm64e = true;
    req.symbols = &.{.{ .name = "g", .address = 0x5000 }};
    const cb = try compile(arena.allocator(), req);
    try equal(1, cb.pointers.len);
    try equal(@as(?u19, 0), cb.pointers[0].auth);
    try equal(0x5000, cb.pointers[0].target.value);
    req.code = threaded;
    const out = try compile(arena.allocator(), req);
    try expect(out.tls == .ios and out.pointers.len >= 3);
}

test "伪代码补丁 · 拒绝未对齐的外部函数目标" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var req = request(false, "int helper(int); int f(int x) { return helper(x); }");
    req.symbols = &.{.{ .name = "helper", .address = 0x5001 }};
    var diag: m.Diagnostic = .{};
    try bad(error.InvalidCallTarget, m.compile(arena.allocator(), io, req, &diag));
}

test "伪代码补丁 · 本地函数指针解析到拼接代码节" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    for ([_]bool{ false, true }) |ios| {
        const req = request(ios,
            \\static int helper(int x) { return x + 2; }
            \\int (*cb)(int) = helper;
            \\int f(int x) { return cb(x); }
        );
        const result = try compile(arena.allocator(), req);
        var local = false;
        for (result.pointers) |pointer| {
            if (pointer.target.location == .code) {
                local = true;
                try equal(0, pointer.target.value % 4);
            }
        }
        try expect(local);
        try expect(result.words.len > 4);
    }
}

test "伪代码补丁 · 新增 ELF 依赖和绑定，拒绝重复导入" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const out = try std.fs.path.join(a, &.{ dir, "linked.so" });
    defer a.free(out);
    try exportFile(fixtures ++ "android-jni/aarch64-linux-android.so", false, imported, out, "int f(int x)");
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try bad(error.InvalidBinding, @import("method_source.zig").bindings(arena.allocator(), "// @import other.so scale_value\n" ++ imported, 0));
}
