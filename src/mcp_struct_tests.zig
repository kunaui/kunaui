const std = @import("std");
const tools = @import("mcp_struct.zig");
const A = std.mem.Allocator;
const expectError = std.testing.expectError;
const equal = std.testing.expectEqualStrings;

fn apply(a: A, text: []const u8, create: bool, raw: []const u8) ![]const u8 {
    return tools.apply(a, text, create, try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{}));
}

const args =
    \\{"name":"Node","fields":[{"name":"value","type":"unsigned long long","count":1},{"name":"next","type":"const struct Link *"}]}
;
const body = "\n    unsigned long long value[1];\n    const struct Link * next;\n";

test "MCP struct appends once and replaces only the aliased body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = "typedef unsigned int Word;\n";
    const after = "\r\nstruct Other { int old; };";
    const created = try apply(a, before, true, args);
    try equal(before ++ "struct Node {" ++ body ++ "};", created);
    try expectError(error.StructAlreadyExists, apply(a, created, true, args));
    inline for (.{
        .{ "typedef struct Link {", "} Node;" },
        .{ "typedef struct {", "} Node;" },
        .{ "struct Link{", "};\ntypedef struct Link Alias; typedef Alias Node;" },
    }) |wrapper| {
        const text = before ++ wrapper[0] ++ " int old; " ++ wrapper[1] ++ after;
        try equal(before ++ wrapper[0] ++ body ++ wrapper[1] ++ after, try apply(a, text, false, args));
        try expectError(error.StructAlreadyExists, apply(a, text, true, args));
    }
    try expectError(error.StructAlreadyExists, apply(a, "typedef int Node;", true, args));
    try expectError(error.NotStruct, apply(a, "union Node { int old; };", false, args));
    try expectError(error.StructNotFound, apply(a, before, false, args));
}

test "MCP struct rejects invalid arguments and embedded declarators" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "null",
        "{}",
        \\{"name":"while","fields":[{"name":"x","type":"int"}]}
        ,
        \\{"name":"X","fields":[],"extra":1}
        ,
        \\{"name":"X","fields":[{"name":"x","type":"int"}],"extra":1}
        ,
    }) |raw| try expectError(error.InvalidArguments, apply(a, "", true, raw));
    for ([_][]const u8{
        "", "null", "{}",
        \\{"name":"x","type":"int"},{"name":"x","type":"char","count":2}
        ,
        \\{"name":"for","type":"int"}
        ,
        \\{"name":"x[5]","type":"int"}
        ,
        \\{"name":"x","type":"int","size":4}
        ,
        \\{"name":"x","type":"int","count":0}
        ,
        \\{"name":"x","type":"int","count":1.5}
        ,
        \\{"name":"x","type":"int","count":null}
        ,
    }) |fields| {
        const raw = try std.mem.concat(a, u8, &.{ "{\"name\":\"X\",\"fields\":[", fields, "]}" });
        try expectError(error.InvalidArguments, apply(a, "", true, raw));
    }
    for ([_][]const u8{ "int x; }; struct Bad { int", "int * other", "static int", "void", "unsigned float", "struct return", "int[2]", "int\n", "int /*" }) |kind| {
        const raw = try std.json.Stringify.valueAlloc(a, .{ .name = "X", .fields = .{.{ .name = "x", .type = kind }} }, .{});
        try expectError(error.InvalidArguments, apply(a, "", true, raw));
    }
}

test "MCP struct admits exactly 128 fields and rejects overflow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fields: [129]struct { name: []const u8, type: []const u8 = "Word" } = undefined;
    for (&fields, 0..) |*field, i| field.* = .{ .name = try std.fmt.allocPrint(a, "v{d}", .{i}) };
    const prefix = "typedef int Word;";
    const raw = try std.json.Stringify.valueAlloc(a, .{ .name = "X", .fields = fields[0..128] }, .{});
    const text = try apply(a, prefix, true, raw);
    try std.testing.expect(std.mem.endsWith(u8, text, "    Word v127;\n};"));
    const extra = try std.json.Stringify.valueAlloc(a, .{ .name = "X", .fields = &fields }, .{});
    try expectError(error.InvalidArguments, apply(a, prefix, true, extra));
}
