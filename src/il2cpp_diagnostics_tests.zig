const std = @import("std");
const meta = @import("il2cpp_metadata.zig");
const diagnostics = @import("il2cpp_diagnostics.zig");
const kuna = @import("kuna.zig");
const rid1 = (6 << 24) | 1;
const obj: kuna.Object = .{ .format = "Pe", .arch = "X86_64", .symbols = &.{}, .exports = &.{}, .imports = &.{}, .sections = &.{.{ .name = ".text", .address = 0x1000, .size = 16, .detail = "r-x", .code = false }}, .il2cpp = &.{.{ .name = "Game.dll", .methods = &.{0x1000} }} };

fn sampleMetadata(methods: []const meta.Method, classes: []const meta.Class, images: []const meta.Image) meta.Metadata {
    return .{
        .version = 39,
        .classes = classes,
        .fields = &.{},
        .methods = methods,
        .images = images,
        .literals = &.{},
    };
}

fn classWithMethods(methods: []const meta.Method) meta.Class {
    return .{ .name = "Player", .namespace = "Game", .fields = &.{}, .methods = @constCast(methods) };
}

test "诊断健康元数据没有发现问题" {
    const methods = [_]meta.Method{.{
        .name = "Start",
        .owner = 0,
        .parameters = 0,
        .token = rid1,
        .address = 0x1000,
    }};
    const classes = [_]meta.Class{classWithMethods(&methods)};
    const images = [_]meta.Image{.{ .name = "Game.dll", .type_start = 0, .type_count = 1 }};
    var report = try diagnostics.analyze(std.testing.allocator, sampleMetadata(&methods, &classes, &images), .{ .object = &obj, .linked = 1 });
    defer report.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), report.errors + report.warnings);
    try std.testing.expectEqualStrings("已核对模块", report.summaryText());
}

test "诊断重复方法令牌保留精确证据" {
    const methods = [_]meta.Method{
        .{ .name = "Start", .owner = 0, .parameters = 0, .token = rid1 },
        .{ .name = "Update", .owner = 0, .parameters = 0, .token = rid1 },
    };
    const classes = [_]meta.Class{classWithMethods(&methods)};
    const images = [_]meta.Image{.{ .name = "Game.dll", .type_start = 0, .type_count = 1 }};
    var report = try diagnostics.analyze(std.testing.allocator, sampleMetadata(&methods, &classes, &images), null);
    defer report.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), report.errors + report.warnings);
    try std.testing.expectEqual(diagnostics.Severity.@"error", report.findings[0].severity);
    try std.testing.expect(std.mem.indexOf(u8, report.findings[0].details, "0x6000001") != null);
    try std.testing.expect(std.mem.indexOf(u8, report.findings[0].details, "methods[0]") != null);
    try std.testing.expect(std.mem.indexOf(u8, report.findings[0].details, "methods[1]") != null);
}

test "诊断没有映像时给出警告" {
    const methods = [_]meta.Method{.{ .name = "Start", .owner = 0, .parameters = 0, .token = rid1 }};
    const classes = [_]meta.Class{classWithMethods(&methods)};
    var report = try diagnostics.analyze(std.testing.allocator, sampleMetadata(&methods, &classes, &.{}), null);
    defer report.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), report.errors + report.warnings);
    try std.testing.expectEqual(diagnostics.Severity.warning, report.findings[0].severity);
    try std.testing.expect(std.mem.indexOf(u8, report.findings[0].details, "无法核对所属映像") != null);
}

test "诊断关联数量不一致时给出证据" {
    const methods = [_]meta.Method{.{ .name = "Start", .owner = 0, .parameters = 0, .token = rid1 }};
    const classes = [_]meta.Class{classWithMethods(&methods)};
    const images = [_]meta.Image{.{ .name = "Game.dll", .type_start = 0, .type_count = 1 }};
    var report = try diagnostics.analyze(std.testing.allocator, sampleMetadata(&methods, &classes, &images), .{ .object = &obj, .linked = 1 });
    defer report.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), report.errors + report.warnings);
    try std.testing.expectEqual(diagnostics.Severity.warning, report.findings[0].severity);
    try std.testing.expectEqualStrings("索引 1，已分配地址 0。", report.findings[0].details);
}

test "诊断零表输入安全返回有限报告" {
    const data = meta.Metadata{
        .version = 0,
        .classes = &.{},
        .fields = &.{},
        .methods = &.{},
        .images = &.{},
        .literals = &.{},
    };
    var report = try diagnostics.analyze(std.testing.allocator, data, null);
    defer report.deinit(std.testing.allocator);
    try std.testing.expect(report.findings.len > 0);
    try std.testing.expect(report.findings.len <= diagnostics.MaxFindings);
    try std.testing.expect(report.errors > 0);
}

test "IL2CPP 两个映像可使用相同令牌和共享地址，空槽独立计数" {
    var methods = [_]meta.Method{
        .{ .name = "Run", .owner = 0, .parameters = 0, .token = rid1, .address = 0x1000 },
        .{ .name = "Run", .owner = 1, .parameters = 0, .token = rid1, .address = 0x1000 },
        .{ .name = "Empty", .owner = 1, .parameters = 0, .token = rid1 + 1 },
    };
    const classes = [_]meta.Class{ classWithMethods(methods[0..1]), classWithMethods(methods[1..]) };
    const images = [_]meta.Image{ .{ .name = "Game.dll", .type_start = 0, .type_count = 1 }, .{ .name = "Other.dll", .type_start = 1, .type_count = 1 } };
    var native = obj;
    native.il2cpp = &.{ obj.il2cpp.?[0], .{ .name = "Other.dll", .methods = &.{ 0x1000, 0 } } };
    const data = sampleMetadata(&methods, &classes, &images);
    const a = std.testing.allocator;
    var good = try diagnostics.analyze(a, data, .{ .object = &native, .linked = 2 });
    defer good.deinit(a);
    try std.testing.expect(good.errors + good.warnings == 0 and good.holes == 1 and good.matched == 2);
    methods[1].address = 0x1010;
    native.il2cpp = &.{.{ .name = "Other.dll", .methods = &.{0x1010} }};
    var bad = try diagnostics.analyze(a, data, .{ .object = &native, .linked = 2 });
    defer bad.deinit(a);
    const text = try bad.text(a, data);
    defer a.free(text);
    for ([_][]const u8{ "未找到原生模块", "方法槽数不一致", "地址在可执行区段外", "0x1010" }) |part| try std.testing.expect(std.mem.indexOf(u8, text, part) != null);
}
