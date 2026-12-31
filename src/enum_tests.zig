const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const a = std.testing.allocator;
const io = std.testing.io;
const fixture = @import("config").root ++ "/tests/fixtures/field-offset-pointers/fields_x86_64.so";

fn click(t: *ui.Tester, text: []const u8) !void {
    try t.clickText(text);
    t.settle(0.1);
}

fn openTypes(t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .key = ui.Shortcut.f(1), .shift = true }));
    t.settle(0.1);
}

test "枚举表格自动递增、原生验证、离线恢复和删除" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(fixture, tmp.dir, "fields.so", io, .{});
    const file = try tmp.dir.realPathFileAlloc(io, "fields.so", a);
    defer a.free(file);
    const db = try std.mem.concat(a, u8, &.{ file, ".kdb" });
    defer a.free(db);
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    w.open(file);
    try finish(&state, &t);
    try openTypes(&t);
    const prefix = "struct Pair { int x; int y; };\ntypedef unsigned int Count;";
    w.input.set(prefix);
    try click(&t, "枚举");
    try click(&t, "新建枚举");
    t.typeText("Status");
    const e = &w.types.enums;
    e.rows.items[0].name.set("Failed");
    e.rows.items[0].value.set("-1");
    try click(&t, "枚举项");
    t.typeText("Ready");
    try click(&t, "枚举项");
    t.typeText("Busy");
    e.rows.items[2].value.set("0x10");
    try click(&t, "枚举项");
    t.typeText("Done");
    t.settle(0.1);
    try expect(t.hasText("0") and t.hasText("16") and t.hasText("17"));
    try expect(t.shortcut(.{ .key = ui.Shortcut.enter, .ctrl = true }));
    try finish(&state, &t);
    const expected = prefix ++ "\nenum Status {\n    Failed = -1,\n    Ready,\n    Busy = 0x10,\n    Done\n};";
    try expect(w.types.success and w.book.dirty and t.hasText("4 个枚举项"));
    try equal(expected, w.types.text);
    try click(&t, "Status");
    e.rows.items[1].name.set("Failed");
    try click(&t, "应用类型");
    try expect(t.containsText("枚举项名称重复") and !w.types.success and w.types.batch == null);
    try equal(expected, w.types.text);
    try equal(expected, w.input.text());
    try click(&t, "取消编辑");
    t.key(.escape);
    w.save(db);
    try finish(&state, &t);
    try tmp.dir.deleteFile(io, "fields.so");
    w.open(db);
    try finish(&state, &t);
    try equal(expected, w.types.text);
    t.resize(390, 680);
    t.settle(0.2);
    try openTypes(&t);
    try click(&t, "枚举");
    try click(&t, "Status");
    try equal("0x10", e.rows.items[2].value.text());
    try equal("", e.rows.items[3].value.text());
    const rect = t.ctx.rects.get(e.rows.items[2].value.last_id) orelse return error.NoEnumValue;
    t.click(rect.x + rect.w + 21, rect.y + rect.h / 2);
    t.settle(0.1);
    try click(&t, "写入草稿");
    try expect(t.hasText("3 个枚举项"));
    try equal(prefix ++ "\nenum Status {\n    Failed = -1,\n    Ready,\n    Done\n};", w.input.text());
    try click(&t, "Status");
    try click(&t, "删除枚举");
    try click(&t, "C 声明");
    try equal(prefix ++ "\n", w.input.text());
    try click(&t, "还原");
    try equal(expected, w.input.text());
}

test "枚举表格拒绝错误值、重名和溢出，改名不覆盖复杂声明" {
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    w.open(fixture);
    try finish(&state, &t);
    try openTypes(&t);
    const before = "typedef enum Flags { First = 1 << 2 } Flags;\r\n\tenum Octal { Mode = 010 };\n  ";
    const after = "\n\nstruct Pair { int x; int y; };\nenum Other { Used = 8 };\nenum Wide : unsigned char { High = 255 };";
    const original = before ++ "enum Old { One = 4, Two, };" ++ after;
    w.input.set(original);
    try click(&t, "枚举");
    try expect(t.containsText("复杂枚举已保留") and !t.hasText("Octal") and !t.hasText("Wide"));
    try click(&t, "Old");
    try click(&t, "结构体");
    try equal(original, w.input.text());
    try click(&t, "枚举");
    try click(&t, "Old");
    const e = &w.types.enums;
    for ([_][]const u8{ "Other", "Flags", "Wide" }) |duplicate| {
        e.name.set(duplicate);
        try click(&t, "写入草稿");
        try expect(t.containsText("枚举名称重复"));
    }
    e.name.set("Status");
    e.rows.items[0].name.set("Used");
    try click(&t, "C 声明");
    try expect(t.containsText("枚举项名称重复"));
    e.rows.items[0].name.set("Pending");
    for ([_][]const u8{ "0x", "08", "42u", "1 << 2", "0x8000000000000000", "9223372036854775807" }) |bad| {
        e.rows.items[0].value.set(bad);
        try click(&t, "应用类型");
        try expect(t.containsText("64 位有符号整数") and w.types.batch == null and w.types.text.len == 0);
        try equal(original, w.input.text());
    }
    e.rows.items[0].value.set("-0x10");
    try click(&t, "C 声明");
    try equal(before ++ "enum Status {\n    Pending = -0x10,\n    Two\n};" ++ after, w.input.text());
}
