const std = @import("std");
const kuna = @import("kuna.zig");
const source = @import("source.zig");
const propagation = @import("type_propagation.zig");

fn page() kuna.Snapshot {
    return .{ .arena = undefined, .request = .{ .path = "", .kind = .pseudocode } };
}

fn token(text: []const u8, kind: []const u8, variable: ?usize, decl: ?[]const u8) source.Token {
    return .{ .text = text, .kind = kind, .variable = variable, .decl = decl };
}

test "类型传播保留声明类型" {
    const tokens = [_]source.Token{token("count", "variable", 1, "int")};
    const locals = [_]source.Local{.{ .token = 0, .type_name = "int", .line = 0 }};
    const index: source.Index = .{ .tokens = &tokens, .locals = &locals };
    var snap = page();
    const result = try propagation.infer(std.testing.allocator, &snap, &index, 0);
    try std.testing.expectEqual(@as(usize, 0), result.token);
    try std.testing.expectEqualStrings("int", result.type_name);
    try std.testing.expect(result.confidence == .declared);
}

test "类型传播从整数字面量推断" {
    const tokens = [_]source.Token{
        token("value", "variable", 2, null),
        token("=", "operator", null, null),
        token("42", "constant", null, null),
    };
    const locals = [_]source.Local{.{ .token = 0, .type_name = "", .line = 0 }};
    const index: source.Index = .{ .tokens = &tokens, .locals = &locals };
    var snap = page();
    const result = try propagation.infer(std.testing.allocator, &snap, &index, 0);
    try std.testing.expectEqualStrings("int", result.type_name);
    try std.testing.expect(result.confidence == .inferred);
}

test "类型传播报告矛盾证据" {
    const tokens = [_]source.Token{
        token("value", "variable", 3, null), token("=", "operator", null, null), token("1", "integer", null, null),
        token("value", "variable", 3, null), token("=", "operator", null, null), token("true", "boolean", null, null),
    };
    const locals = [_]source.Local{.{ .token = 0, .type_name = "", .line = 0 }};
    const index: source.Index = .{ .tokens = &tokens, .locals = &locals };
    var snap = page();
    const result = try propagation.infer(std.testing.allocator, &snap, &index, 0);
    try std.testing.expectEqualStrings("", result.type_name);
    try std.testing.expect(result.confidence == .conflict);
}

test "类型传播对未知模式保持空类型" {
    const tokens = [_]source.Token{
        token("value", "variable", 4, null),
        token("=", "operator", null, null),
        token("make_value", "function", null, null),
    };
    const locals = [_]source.Local{.{ .token = 0, .type_name = "", .line = 0 }};
    const index: source.Index = .{ .tokens = &tokens, .locals = &locals };
    var snap = page();
    const result = try propagation.infer(std.testing.allocator, &snap, &index, 0);
    try std.testing.expectEqualStrings("", result.type_name);
    try std.testing.expect(result.confidence == .inferred);
}
