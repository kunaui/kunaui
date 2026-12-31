const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";
const a = std.testing.allocator;

fn start(state: *State, t: *ui.Tester) !void {
    try t.init(a, .init(state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    errdefer t.deinit();
    const w = &state.workspace;
    w.open(sample);
    try finish(state, t);
    try expect(w.jump("joined"));
    try finish(state, t);
}

fn search(t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .key = 't', .alt = true }));
    t.settle(0.1);
}

fn again(t: *ui.Tester, forward: bool) !void {
    try expect(t.shortcut(.{ .key = ui.Shortcut.f(3), .shift = !forward }));
    t.settle(0.1);
}

test "反汇编查找高亮全部命中，方向键定位，正反向重复可回绕" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try start(&state, &t);
    defer t.deinit();
    const w = &state.workspace;
    try again(&t, true);
    try expect(w.dialog == .listing_search);
    t.typeText("ecx");
    t.settle(0.1);
    try expect(t.hasText("1/2"));
    for (t.ctx.nodes.items) |node| {
        if (node.content != .text) continue;
        const tx = node.content.text;
        if (!std.mem.endsWith(u8, tx.str, " ECX,ECX")) continue;
        try expect(tx.spans.len == 2);
        for (tx.spans) |span| {
            try expect(span.background != null);
            try std.testing.expectEqualStrings("ECX", tx.str[span.start..span.end]);
        }
        break;
    } else return error.MissingHighlightedInstruction;
    try expect(t.shortcut(.{ .key = ui.Shortcut.down }));
    try expect(t.hasText("2/2"));
    t.key(.up);
    try expect(t.hasText("1/2"));
    t.key(.down);
    t.key(.enter);
    t.settle(0.1);
    try expect(w.dialog == null and w.current.kind == .assembly and w.selected_address == 0x1008);
    try expect(w.page().?.instructions[w.selected_line].address == 0x1008);
    // 其他对话框复用输入框，重复查找仍要保留原查询。
    w.openDialog(.jump);
    t.settle(0.1);
    t.typeText("100a");
    t.key(.escape);
    try again(&t, true);
    try expect(w.selected_address == 0x1004);
    try again(&t, false);
    try expect(w.selected_address == 0x1008);
    try again(&t, false);
    try expect(w.selected_address == 0x1004);
}

test "反汇编查找组合指令、大小写、地址、注释和鼠标跳转" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try start(&state, &t);
    defer t.deinit();
    const w = &state.workspace;
    w.book.put(a, .{ .owner = 0x1000, .address = 0x1013, .comment = "分支后的注释 SearchNeedle" });
    t.resize(390, 680);
    try search(&t);
    t.typeText("mov ecx,edi");
    t.settle(0.1);
    try expect(t.hasText("0x00001004") and t.hasText("1/1"));
    try t.clickText("区分大小写");
    t.settle(0.1);
    try expect(t.hasText("没有匹配的指令"));
    w.input.set("0x100a");
    t.settle(0.1);
    try expect(t.hasText("1/1"));
    w.input.set("SearchNeedle");
    t.settle(0.1);
    const addr = t.findText("0x00001013") orelse return error.MissingCommentHit;
    try expect(addr.x >= 0 and addr.x + addr.w <= 390);
    try t.clickText("0x00001013");
    t.settle(0.1);
    try expect(w.dialog == null and w.selected_address == 0x1013);
    w.book.put(a, .{ .owner = 0x1000, .address = 0x1013, .comment = "已修改" });
    try again(&t, true);
    try expect(w.dialog == .listing_search and t.hasText("没有匹配的指令"));
}

test "未载入反汇编的图形视图可在查找框中载入并跨缓存函数定位" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try start(&state, &t);
    defer t.deinit();
    const w = &state.workspace;
    const joined = w.current.address;
    const other = if (std.mem.eql(u8, w.functions()[w.auto.entry].name, "wide_zero")) "definite" else "wide_zero";
    w.switchTo(.graph);
    try finish(&state, &t);
    try expect(w.jump(other));
    try finish(&state, &t);
    const other_addr = w.current.address;
    try expect(w.current.kind == .graph and w.cached(.assembly) == null);
    try search(&t);
    t.typeText("RDX,[0x2000]");
    t.settle(0.1);
    try t.clickText("载入当前反汇编");
    try finish(&state, &t);
    try expect(w.dialog == .listing_search and t.hasText("1/1"));
    const p = w.cached(.assembly).?;
    const second = for (p.instructions) |ins| {
        if (std.mem.eql(u8, ins.operands, "RDX,[0x2000]")) break ins.address;
    } else return error.MissingFixtureInstruction;
    t.key(.escape);
    w.book.put(a, .{ .owner = joined, .address = 0x1013, .comment = "跨函数定位" });
    w.book.put(a, .{ .owner = other_addr, .address = second, .comment = "跨函数定位" });
    try search(&t);
    w.input.set("跨函数定位");
    t.settle(0.1);
    try expect(t.hasText("1/1"));
    try t.clickText("已缓存函数");
    t.settle(0.1);
    try expect(t.hasText("1/2"));
    t.key(.enter);
    t.settle(0.1);
    try expect(w.current.address == joined and w.selected_address == 0x1013);
    try again(&t, true);
    try expect(w.current.kind == .assembly and w.current.address == other_addr and w.selected_address == second);
    try std.testing.expectEqualStrings(other, w.symbol().?.name);
    try again(&t, false);
    try expect(w.current.address == joined and w.selected_address == 0x1013);
}
