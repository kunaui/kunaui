const std = @import("std");
const source = @import("source.zig");
const Snapshot = @import("kuna.zig").Snapshot;
const infer = @import("structure_inference.zig").infer;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const A = std.mem.Allocator;

// 小样本使用与反编译页相同的变量编号、声明索引和原文位置。
pub fn parse(a: A, code: []const u8) !*Snapshot {
    const page = try a.create(Snapshot);
    page.* = .{ .arena = .init(a), .request = .{ .path = "", .kind = .pseudocode }, .code = code };
    var tokens: std.ArrayList(source.Token) = .empty;
    var lines: std.ArrayList([]const u8) = .empty;
    var ids: std.StringHashMapUnmanaged(usize) = .empty;
    var split = std.mem.splitScalar(u8, code, '\n');
    while (split.next()) |line| {
        try lines.append(a, line);
        var declaration = false;
        var i: usize = 0;
        while (i < line.len) {
            const begin = i;
            i += 1;
            const ch = line[begin];
            if (std.ascii.isAlphanumeric(ch)) {
                while (i < line.len and std.ascii.isAlphanumeric(line[i])) i += 1;
            }
            const word = line[begin..i];
            var token: source.Token = .{ .text = word, .kind = if (ch == ' ') "whitespace" else "operator" };
            if (std.mem.eql(u8, word, "long") or std.mem.eql(u8, word, "void") or std.mem.eql(u8, word, "int")) {
                token.kind = "type";
                declaration = lines.items.len == 1 or std.mem.startsWith(u8, line, "long long ") or std.mem.startsWith(u8, line, "int ");
            } else if (std.ascii.isAlphabetic(ch)) {
                if (i < line.len and line[i] == '(') declaration = false;
                if (declaration) {
                    try ids.put(a, word, ids.count());
                    token.decl = if (lines.items.len == 1) "param" else "local";
                    declaration = false;
                }
                if (ids.get(word)) |id| {
                    token.variable = id;
                    token.kind = if (std.mem.eql(u8, word, "obj")) "parameter" else "variable";
                }
            }
            try tokens.append(a, token);
        }
        try tokens.append(a, .{ .text = "\n", .kind = "newline" });
    }
    page.lines = lines.items;
    page.index = try source.Index.build(a, page, tokens.items);
    return page;
}

test "通用结构体推断 · 普通结构体、局部变量、同形歧义和用户编辑" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const code =
        \\void run(void *obj) {
        \\long long cursor;
        \\*(int *)(obj + 8) = 1;
        \\*(short *)(obj + 12) = 2;
        \\*(short *)(cursor + 2) = 1;
        \\*(int *)(cursor + 4) = 2;
        \\}
    ;
    const page = try parse(a, code);
    const shapes = "struct Record { void *ptr; int count; short id; }; struct Pair { short a; short b; int c; };";
    const lib: source.Declarations = .{ .abi = .lp64, .text = shapes };
    const plan = try infer(a, page, lib);
    try expect(plan.edits.items.len == 2);
    try equal("Record *", plan.edits.items[0].value);
    try equal("Pair *", plan.edits.items[1].value);
    try expect(plan.edits.items[0].parameter and !plan.edits.items[1].parameter);
    const ambiguous = try infer(a, page, .{ .abi = .lp64, .text = shapes ++ " struct Other { void *ptr; int x; short y; };" });
    try expect(ambiguous.edits.items.len == 1);
    try equal("cursor", ambiguous.edits.items[0].target);
    page.request.edits = &.{.{ .kind = .type, .target = "obj", .value = "char *", .parameter = true }};
    try expect((try infer(a, page, lib)).edits.items.len == 0);
}

test "通用结构体推断 · 跨指针布局消歧、位宽、矛盾和单偏移" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const code =
        \\void run(void *obj) {
        \\long long next;
        \\next = *(long long *)(obj + 16);
        \\*(short *)(next + 4) = 2;
        \\*(int *)(next + 8) = 42;
        \\}
    ;
    const text =
        \\struct Leaf { int id; short flag; int score; };
        \\struct Other { int id; int flag; int score; };
        \\struct Container { char head[16]; struct Leaf *child; };
        \\struct Decoy { char head[16]; struct Other *child; };
    ;
    const lib: source.Declarations = .{ .abi = .llp64, .text = text };
    const page = try parse(a, code);
    const plan = try infer(a, page, lib);
    try expect(plan.edits.items.len == 1);
    try equal("Container *", plan.edits.items[0].value);
    try equal("Leaf", plan.edits.items[0].related[0]);
    try expect((try infer(a, page, .{ .abi = .ilp32, .text = text })).edits.items.len == 0);
    const conflict = try parse(a, code ++ "\n*(int *)(next + 4) = 5;");
    try expect((try infer(a, conflict, lib)).edits.items.len == 0);
    const repeated = try parse(a, "void run(void *obj) {\n*(short *)(obj + 4) = 2;\n*(short *)(obj + 4) = 3;\n}");
    try expect((try infer(a, repeated, lib)).edits.items.len == 0);
}

test "通用结构体推断 · 32 位数组步长和非委托元素类型，持久化后相同" {
    const catalog = @import("il2cpp_structs.zig").Catalog;
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\struct Track { int id; int length; short rating; };
        \\struct Playlist { int count; struct Track *songs[128]; };
        \\struct EmptySubclass { int count; struct Track *songs[128]; };
    ;
    const payload = try std.json.Stringify.valueAlloc(a, .{ .text = text, .abi = "ilp32", .data = @import("il2cpp_bindings.zig").Data{}, .inherited = [_][]const u8{"EmptySubclass"} }, .{});
    var original = try catalog.restore(gpa, payload);
    defer original.deinit(gpa);
    var restored = try catalog.restore(gpa, try original.encode(a));
    defer restored.deinit(gpa);
    const code =
        \\void run(void *obj) {
        \\int item;
        \\int i;
        \\item = *(int *)(obj + 4 + i * 4);
        \\*(short *)(item + 8) = 1;
        \\}
    ;
    const page = try parse(a, code);
    for ([_]*const catalog{ &original, &restored }) |lib| {
        const result = try infer(a, page, .{ .managed = lib });
        try expect(result.edits.items.len == 1);
        try equal("Playlist *", result.edits.items[0].value);
        try equal("Track", result.edits.items[0].related[0]);
    }
}
