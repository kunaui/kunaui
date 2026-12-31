const std = @import("std");
const workflow = @import("debug_workflow.zig");
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;
const a = std.testing.allocator;

test "内存观察 · 只允许整数地址与寄存器偏移" {
    for ([_][]const u8{
        "",                     " ",                      "0x",          "0b101",  "0x_1",  "1_000",  "+1",     "-1",          "1+2",    "0x10-1",
        "18446744073709551616", "x0+0x10000000000000000", "x0+",         "$x0+-1", "sp++1", "sp+4-2", "$r16",   "$x31",        "$x01",   "$sp",
        "sp",                   "foo",                    "frame.x0",    "*(sp)",  "sp[2]", "foo()",  "$sp+pc", "$pc\nresume", "0x42\n", "sp\x00",
        "$$sp",                 "x0 / 4",                 "x0;continue",
    }) |text| try expectError(error.InvalidWatchExpression, workflow.validate(&.{text}));
    var too_long: [workflow.max_watch_expression + 1]u8 = undefined;
    @memset(&too_long, '1');
    try expectError(error.WatchExpressionTooLong, workflow.validate(&.{&too_long}));
    try expectError(error.DuplicateWatch, workflow.validate(&.{ "0x10", "16" }));
    try expectError(error.DuplicateWatch, workflow.validate(&.{ "$SP + 0x10", "sp+16" }));
    try workflow.validate(&.{ "0", "0Xff", "fp+0", "LR - 8", "r15+1", "x30+0", "w0+2", "rip+8", "esp+4" });
}

test "内存观察 · 发送结构化地址和有符号偏移" {
    var watches: workflow.Watches = .{};
    try watches.restore(&.{ "0xffffffffffffffff", "$sp - 0x10", "x2 + 64" });
    const payload = try watches.request(a);
    defer a.free(payload);
    const Address = struct { reg: []const u8, offset: i128 };
    const parsed = try std.json.parseFromSlice([]const Address, a, payload, .{});
    defer parsed.deinit();
    const list = parsed.value;
    try expect(list.len == 3 and list[0].reg.len == 0 and list[0].offset == std.math.maxInt(u64));
    try equal("sp", list[1].reg);
    try expect(list[1].offset == -16);
    try equal("x2", list[2].reg);
    try expect(list[2].offset == 64);
}

test "内存观察 · 快照独立、恢复失败保留原列表" {
    var watches: workflow.Watches = .{};
    try watches.add("  $sp + 0x10  ");
    try watches.add("4096");
    const saved = try watches.snapshot(a);
    defer {
        for (saved) |item| a.free(item);
        a.free(saved);
    }
    watches.remove(0);
    try equal("4096", watches.expression(0));
    const revision = watches.revision;
    try expectError(error.InvalidWatchExpression, watches.restore(&.{ "8", "$(call)" }));
    try expect(watches.len == 1 and watches.revision == revision);
    try equal("4096", watches.expression(0));
    try watches.restore(saved);
    try expect(watches.len == 2 and watches.revision != revision);
    try equal("$sp + 0x10", watches.expression(0));
    try equal("4096", watches.expression(1));
    try watches.restore(&.{});
    try expect(watches.len == 0);
}

test "内存观察 · 上限和移除后复用" {
    var watches: workflow.Watches = .{};
    for (0..workflow.max_watch_rows) |i| {
        var buf: [16]u8 = undefined;
        try watches.add(try std.fmt.bufPrint(&buf, "x0+{d}", .{i}));
    }
    try expectError(error.TooManyWatches, watches.add("$pc+0"));
    watches.remove(2);
    try equal("x0+3", watches.expression(2));
    try watches.add("$pc+0");
    try equal("$pc+0", watches.expression(watches.len - 1));
}
