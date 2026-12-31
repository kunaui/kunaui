const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const expectText = std.testing.expectEqualStrings;
const a = std.testing.allocator;
const file = @import("config").root ++ "/tests/fixtures/field-offset-pointers/fields_x86_64.so";

fn click(t: *ui.Tester, label: []const u8) !void {
    try t.clickText(label);
    t.settle(0.1);
}

test "结构体字节图与表格双向定位，区分两类填充和未知后缀" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(file);
    try finish(&state, &t);
    w.openDialog(.types);
    t.settle(0.1);
    const text = "struct Packet { char tag; int value; char flags[3]; };";
    w.input.set(text);
    t.settle(0.1);
    try click(&t, "结构体");
    try click(&t, "Packet");
    const editor = &w.types.editor;
    const fields = editor.fields.items;
    try click(&t, "+6");
    try expectText("0x6", editor.offset.text());
    try expect(t.ctx.focus == fields[1].name.last_id and t.containsText("内部 +0x2"));
    try click(&t, "+2");
    try expectText("0x2", editor.offset.text());
    try expect(t.hasText("字段间填充"));
    try click(&t, "+B");
    try expectText("0xb", editor.offset.text());
    try expect(t.hasText("尾部填充"));
    // 图上用不带数组长度的字段名，点击回到字段起点。
    try click(&t, "flags");
    try expectText("0x8", editor.offset.text());
    try expect(t.ctx.focus == fields[2].name.last_id);
    t.resize(390, 680);
    t.settle(0.1);
    try expect(t.hasText("+0x08"));
    try click(&t, "+1");
    try expectText("0x9", editor.offset.text());
    try expect(t.containsText("内部 +0x1"));
    try click(&t, "0x04");
    try expectText("0x4", editor.offset.text());
    try expect(t.ctx.focus == fields[1].name.last_id and t.hasText("+0x00"));
    fields[1].kind.set("Missing");
    t.settle(0.1);
    try expect(t.hasText("第 2 行起偏移未知") and t.hasText("该位置的字段布局未知"));
    try expect(t.hasText("+0") and !t.hasText("+1"));
    try click(&t, "+0");
    try expect(t.ctx.focus == fields[0].name.last_id);
    try click(&t, "取消编辑");
    try expectText(text, w.input.text());
}

test "结构体字节图最后一页不越过 64 位偏移上界" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(file);
    try finish(&state, &t);
    w.openDialog(.types);
    t.settle(0.1);
    w.input.set("struct Huge { char bytes[18446744073709551615]; };");
    t.settle(0.1);
    try click(&t, "结构体");
    try click(&t, "Huge");
    const editor = &w.types.editor;
    editor.offset.set("0xfffffffffffffffd");
    t.settle(0.1);
    try expect(t.hasText("+E") and !t.hasText("+F"));
    try click(&t, "+E");
    try expectText("0xfffffffffffffffe", editor.offset.text());
    try expect(t.ctx.focus == editor.fields.items[0].name.last_id);
    try click(&t, "bytes");
    try expectText("0x0", editor.offset.text());
    try expect(t.hasText("+F"));
}
