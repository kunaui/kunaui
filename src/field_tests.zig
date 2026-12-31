const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const fields = @import("fields.zig");
const Snapshot = @import("kuna.zig").Snapshot;
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const a = std.testing.allocator;
const file = @import("config").root ++ "/tests/fixtures/field-offset-pointers/fields_x86_64.so";

fn applyTypes(state: *State, t: *ui.Tester) !void {
    const w = &state.workspace;
    w.openDialog(.types);
    t.settle(0.1);
    w.input.set(
        \\struct Pair { int x; int y; };
        \\struct Cell { int x; int y; };
        \\struct Group { Pair nested; };
        \\struct Packet { char tag; int value; char flags[3]; };
    );
    t.settle(0.1);
    try t.clickText("应用类型");
    try finish(state, t);
    try expect(w.types.success);
    t.key(.escape);
}

fn typed(state: *State, t: *ui.Tester, addr: u64, kind: []const u8) !*const Snapshot {
    const w = &state.workspace;
    w.openAt(addr, .pseudocode);
    try finish(state, t);
    w.recompile(&.{
        .{ .kind = .type, .target = "a0", .value = kind, .parameter = true },
        .{ .kind = .name, .target = "a1", .value = "y", .parameter = true },
    });
    try finish(state, t);
    return w.page().?;
}

fn show(t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .key = 'r', .ctrl = true, .shift = true }));
    t.settle(0.1);
    try expect(t.hasText("字段引用"));
}

test "字段引用区分同名参数与不同结构，点击和键盘跳回准确标记" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(file);
    try finish(&state, &t);
    try applyTypes(&state, &t);
    const cell = try typed(&state, &t, 0x1020, "Cell *");
    const pair = try typed(&state, &t, 0x1000, "Pair *");
    try expect(pair.index.members.len == 3 and cell.index.members.len == 3);
    const text = "  a0[0x1ff].y = a0[0x1ff].y + y;";
    const rect = t.findText(text) orelse return error.MissingFieldAccess;
    const x = rect.x + rect.w * 12.5 / @as(f32, @floatFromInt(text.len));
    t.click(x, rect.y + rect.h / 2);
    t.settle(0.1);
    try expect(w.source.token == pair.index.members[0].token and !t.hasText("改名"));
    try t.clickText("字段引用");
    t.settle(0.1);
    try expect(w.dialog == .fields and w.fields.hits.items.len == 2);
    try expect(t.hasText("Pair.y") and !t.hasText("Cell.y"));
    const clickTop = @import("test_support.zig").clickTop;
    try clickTop(&t, "写 1");
    try expect(w.fields.hits.items.len == 1 and w.fields.all.items[w.fields.hits.items[0]].member.token == pair.index.members[0].token);
    try clickTop(&t, "读 1");
    try expect(w.fields.hits.items.len == 1 and w.fields.all.items[w.fields.hits.items[0]].member.token == pair.index.members[1].token);
    t.key(.enter);
    t.settle(0.1);
    try expect(w.dialog == null and w.selected_address == 0x1004 and w.panels.code_line == 2);
    try expect(w.source.token == pair.index.members[1].token);
    try show(&t);
    try t.clickText("全部字段");
    t.settle(0.1);
    t.typeText("cell.x");
    t.settle(0.1);
    try expect(w.fields.hits.items.len == 1 and t.hasText("Cell.x") and t.hasText("0x102c  L4"));
    try t.clickText("Cell.x");
    try finish(&state, &t);
    try expect(w.dialog == null and w.page() == cell and w.panels.code_line == 3);
    try expect(w.selected_address == 0x102c and w.source.token == cell.index.members[2].token);
    try std.testing.expectEqualStrings("page_leaf", w.symbol().?.name);
}

test "字段引用解析指针和嵌套成员，缺少内层声明时保持未知" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(file);
    try finish(&state, &t);
    w.openAt(0x1040, .pseudocode);
    try finish(&state, &t);
    try show(&t);
    t.typeText("field_0x48a8");
    t.settle(0.1);
    try expect(w.fields.hits.items.len == 2 and t.hasText("struct_0.field_0x48a8"));
    t.key(.down);
    t.key(.enter);
    t.settle(0.1);
    try expect(w.selected_address == 0x1053 and w.panels.code_line == 4);
    try query(&t, "+0x48a8");
    try expect(w.fields.hits.items.len == 0);
    t.key(.escape);
    try applyTypes(&state, &t);
    const group = try typed(&state, &t, 0x1000, "Group *");
    const bytes = try group.encode(a);
    defer a.free(bytes);
    const restored = try Snapshot.restore(a, group.request, bytes);
    defer restored.destroy();
    const index = restored.index;
    try expect(index.members.len == 4);
    const outer = index.members[0].token;
    const inner = index.members[1].token;
    try std.testing.expectEqualStrings("nested", index.tokens[outer].text);
    try std.testing.expectEqualStrings("y", index.tokens[inner].text);
    try std.testing.expectEqualStrings("Group", fields.memberType(index, outer, w.types.text).?);
    try std.testing.expectEqualStrings("Pair", fields.memberType(index, inner, w.types.text).?);
    try expect(fields.memberType(index, inner, "") == null);
    try show(&t);
    t.typeText("near_leaf");
    t.settle(0.1);
    try expect(w.fields.hits.items.len == 4);
    t.key(.down);
    t.key(.enter);
    t.settle(0.1);
    try expect(w.selected_address == 0x1004 and w.panels.code_line == 4 and w.source.token == inner);
    try query(&t, "Pair+4");
    try expect(w.fields.hits.items.len == 1 and t.hasText("Pair.y"));
    t.key(.enter);
    t.settle(0.1);
    try expect(w.source.token == inner and w.panels.code_line == 4);
}

fn query(t: *ui.Tester, text: []const u8) !void {
    try show(t);
    t.typeText(text);
    t.settle(0.1);
}

test "字段偏移按类型和起点跳转，区分同指令标记、填充和内部字节" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(file);
    try finish(&state, &t);
    try applyTypes(&state, &t);
    const cell = try typed(&state, &t, 0x1020, "Cell *");
    const pair = try typed(&state, &t, 0x1000, "Pair *");
    try query(&t, "Pair+0x4");
    try expect(w.fields.hits.items.len == 2 and t.hasText("Pair.y") and t.hasText("+0x4") and !t.hasText("Cell.y"));
    t.key(.down);
    t.key(.enter);
    t.settle(0.1);
    try expect(w.dialog == null and w.selected_address == 0x1004 and w.source.token == pair.index.members[1].token);
    // 从已选的 Pair.y 也能直接按类型定位另一函数。
    try query(&t, "cell + 0");
    try expect(w.fields.hits.items.len == 1 and t.hasText("Cell.x") and t.hasText("+0x0"));
    t.key(.enter);
    try finish(&state, &t);
    try expect(w.page() == cell and w.selected_address == 0x102c and w.source.token == cell.index.members[2].token);
    for ([_][]const u8{ "+4", "+0x4", "0x4" }) |text| {
        try query(&t, text);
        try expect(w.fields.hits.items.len == 4 and t.hasText("Pair.y") and t.hasText("Cell.y"));
        t.key(.escape);
    }
    try query(&t, "0x102c");
    try expect(w.fields.hits.items.len == 1 and t.hasText("Cell.x"));
    t.key(.escape);
    t.resize(390, 680);
    for ([_][]const u8{ "Packet+2", "Packet+4", "Packet+0x6", "Packet+11", "Packet+12", "Pair+0x40000000000000000", "Mystery+0" }, [_][]const u8{ "字段间填充", "没有引用", "内部 +0x2", "尾部填充", "超出结构体范围", "请输入偏移", "无法确定唯一" }) |text, message| {
        try query(&t, text);
        t.key(.enter);
        t.settle(0.1);
        try expect(w.dialog == .fields and w.fields.hits.items.len == 0 and t.containsText(message));
        try expect(w.selected_address == 0x102c and w.source.token == cell.index.members[2].token);
        t.key(.escape);
    }
}

test "字段偏移预览定位长表的内部字节，点击色条返回首行" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(file);
    try finish(&state, &t);
    w.openDialog(.types);
    t.settle(0.1);
    w.input.set(
        \\struct LongForm {
        \\ int a; int b; int c; int d; int e; int f;
        \\ int g; int h; int i; int j; int k; int l;
        \\ char tag; int value; char last;
        \\};
    );
    t.settle(0.1);
    try t.clickText("结构体");
    t.settle(0.1);
    try t.clickText("LongForm");
    t.settle(0.1);
    const editor = &w.types.editor;
    const rect = t.ctx.rects.get(editor.offset.last_id) orelse return error.MissingOffsetInput;
    t.click(rect.x + 10, rect.y + rect.h / 2);
    t.typeText("0x36");
    t.key(.enter);
    t.settle(0.1);
    try expect(t.containsText("内部 +0x2") and t.hasText("0x34"));
    try expect(t.ctx.focus == editor.fields.items[13].name.last_id);
    // 色条位于输入框上方，首字节对应第一行。
    t.click(rect.x + 2, rect.y - 12);
    t.settle(0.1);
    try std.testing.expectEqualStrings("0x0", editor.offset.text());
    try expect(t.ctx.focus == editor.fields.items[0].name.last_id and t.hasText("0x00"));
    for ([_][]const u8{ "49", "+0x39", "60" }, [_][]const u8{ "字段间填充", "尾部填充", "超出结构体范围" }) |text, message| {
        editor.offset.set(text);
        editor.offset.focus();
        t.settle(0.1);
        t.key(.enter);
        t.settle(0.1);
        try expect(t.hasText(message) and t.ctx.focus != editor.fields.items[13].name.last_id);
    }
}
