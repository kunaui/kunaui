const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const kuna = @import("kuna.zig");
const W = @import("workspace.zig").Workspace;
const a = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const selection = @import("listing_selection.zig");

fn page(w: *W, kind: kuna.Kind, data: anytype) !void {
    const payload = try std.json.Stringify.valueAlloc(a, data, .{});
    defer a.free(payload);
    const p = try kuna.Snapshot.restore(a, .{ .path = "sample.so", .kind = kind, .address = 4096 }, payload);
    errdefer p.destroy();
    try w.pages.put(a, .{ .kind = kind, .address = 4096 }, p);
}

fn setup(state: *State, t: *ui.Tester, kind: kuna.Kind) !void {
    try t.init(a, .init(state, State.view), .{ .width = 1240, .height = 710, .scale = 1 });
    errdefer t.deinit();
    const w = &state.workspace;
    w.inventory = try kuna.Snapshot.restore(a, .{ .path = "sample.so", .kind = .functions },
        \\{"functions":[{"name":"scan","address":4096,"size":512}]}
    );
    var instructions: [128]kuna.Instruction = undefined;
    for (&instructions, 0..) |*ins, i| ins.* = .{ .address = 4096 + i * 4, .bytes = "1f2003d5", .mnemonic = "NOP", .operands = "" };
    instructions[1] = .{ .address = 4100, .bytes = "01000090", .mnemonic = "ADRP", .operands = "X1,0x1000" };
    instructions[2] = .{ .address = 4104, .bytes = "214c1791", .mnemonic = "ADD", .operands = "X1,X1,#0x5d3" };
    try page(w, .assembly, .{ .instructions = &instructions });
    const code = "int scan(void)\n{\n    if (ready) {\n        run();\n    }\n    return 1;\n}";
    const mappings = [_]kuna.Mapping{.{ .line_number = 4, .addresses = &.{4100} }};
    try page(w, .pseudocode, .{ .functions = .{.{ .code = code, .line_mappings = &mappings }} });
    w.offline = true;
    // 选区用例按原始指令计行，合并用例再通过快捷键开启。
    w.layouts.adrl = false;
    w.filter();
    w.navigate(.{ .address = 4096, .symbol = 0, .kind = kind });
    t.settle(0.2);
}

fn point(t: *ui.Tester, name: []const u8) !ui.Point {
    const r = t.findText(name) orelse return error.MissingLine;
    return .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 };
}

fn copy(t: *ui.Tester) ![]const u8 {
    try expect(t.shortcut(.{ .key = 'c', .ctrl = true }));
    return t.clipboard.items;
}

test "反汇编字符选区 · 反向截取立即数，右键和快捷键复制一致，点击取消" {
    var s = State.init(a, std.testing.io);
    defer s.deinit();
    var t: ui.Tester = undefined;
    try setup(&s, &t, .assembly);
    defer t.deinit();
    const w = &s.workspace;
    const r = t.findText("X1,X1,#0x5d3") orelse return error.NoOperands;
    const y = r.y + r.h / 2;
    t.drag(r.x + r.w - 1, y, r.x + r.w * 7 / 12, y);
    t.settle(0.1);
    try equal("0x5d3", try copy(&t));
    try expect(t.hasText("已选 5 字符") and w.selected_address == 4104);
    t.rightClick(r.x + r.w - 4, y);
    try t.clickText("复制选中文本");
    try equal("0x5d3", t.clipboard.items);
    t.click(r.x + 3, y);
    try expect(selection.range(w, w.page().?) == null);
    try equal("X1", w.register_name);
}

test "反汇编字符选区 · 跨列复制保留合并指令，窄屏跳过隐藏的机器码" {
    var s = State.init(a, std.testing.io);
    defer s.deinit();
    var t: ui.Tester = undefined;
    try setup(&s, &t, .assembly);
    defer t.deinit();
    try expect(t.shortcut(.{ .key = 'a', .ctrl = true, .alt = true }));
    for ([_]f32{ 1240, 390 }) |width| {
        t.resize(width, 710);
        t.settle(0.18);
        const r = t.findText("00001004") orelse return error.NoAddress;
        const op = t.findText("X1,0x15d3") orelse return error.NoOperands;
        const y = r.y + r.h / 2;
        t.drag(r.x + r.w / 2, y, op.x + op.w - 1, y);
        try equal(if (width > 660) "1004\t01000090214c1791\tADRL X1,0x15d3" else "1004\tADRL X1,0x15d3", try copy(&t));
        t.key(.escape);
        try expect(s.workspace.listing.selection == null);
    }
}

test "反汇编字符选区 · 跨到另一行后切换整行选择，回到原行恢复字符选择" {
    var s = State.init(a, std.testing.io);
    defer s.deinit();
    var t: ui.Tester = undefined;
    try setup(&s, &t, .assembly);
    defer t.deinit();
    const w = &s.workspace;
    const r = t.findText("214c1791") orelse return error.NoBytes;
    const y = r.y + r.h / 2;
    t.down(r.x + 1, y);
    t.move(r.x + r.w / 2, y);
    try expect(selection.partial(w, w.page().?) != null);
    t.move(r.x + r.w / 2, (try point(&t, "0000100c")).y);
    try expect(selection.partial(w, w.page().?) == null and t.hasText("已选 2 行"));
    t.move(r.x + r.w / 2, y);
    t.up();
    try equal("214c", try copy(&t));
}

test "多行选区 · 反向拖动、右键复制、Shift 单击与取消" {
    var s = State.init(a, std.testing.io);
    defer s.deinit();
    var t: ui.Tester = undefined;
    try setup(&s, &t, .assembly);
    defer t.deinit();
    const w = &s.workspace;
    const from = try point(&t, "00001010");
    const to = try point(&t, "00001008");
    t.drag(from.x, from.y, to.x, to.y);
    t.settle(0.1);
    try expect(t.hasText("已选 3 行") and w.selected_address == 0x1008);
    const expected = "0x1008\t214c1791\tADD X1,X1,#0x5d3\n0x100c\t1f2003d5\tNOP\n0x1010\t1f2003d5\tNOP\n";
    try equal(expected, try copy(&t));
    const inside = try point(&t, "0000100c");
    t.rightClick(inside.x, inside.y);
    try t.clickText("复制选中行");
    try equal(expected, t.clipboard.items);
    try expect(w.selected_address == 0x1008);
    t.setMods(.{ .shift = true });
    try t.clickText("0000100c");
    t.setMods(.{});
    try equal("0x100c\t1f2003d5\tNOP\n0x1010\t1f2003d5\tNOP\n", try copy(&t));
    t.key(.escape);
    try expect(w.current.kind == .assembly and w.selected_address == 0x100c and selection.range(w, w.page().?) == null);
    try expect(std.mem.startsWith(u8, try copy(&t), "0x1000\t"));
}

test "多行选区 · ADRL 只占一行且保留两条注释，切换页面清除选区" {
    var s = State.init(a, std.testing.io);
    defer s.deinit();
    var t: ui.Tester = undefined;
    try setup(&s, &t, .assembly);
    defer t.deinit();
    const w = &s.workspace;
    w.book.put(a, .{ .address = 4100, .owner = 4096, .comment = "页" });
    w.book.put(a, .{ .address = 4104, .owner = 4096, .comment = "偏移" });
    try expect(t.shortcut(.{ .key = 'a', .ctrl = true, .alt = true }));
    t.settle(0.2);
    try t.clickText("0000100c");
    try expect(t.shortcut(.{ .key = ui.Shortcut.up, .shift = true }));
    try equal("0x1004\t01000090214c1791\tADRL X1,0x15d3  ; 页  ; +4 · 偏移\n0x100c\t1f2003d5\tNOP\n", try copy(&t));
    try expect(w.selected_address == 4100 and t.hasText("已选 2 行"));
    w.switchTo(.pseudocode);
    t.settle(0.1);
    try expect(w.listing.selection == null);
    try expect(std.mem.startsWith(u8, try copy(&t), "int scan(void)"));
}

test "多行选区 · 折叠伪代码包含隐藏行和注释，Shift 反向缩选并支持全选" {
    var s = State.init(a, std.testing.io);
    defer s.deinit();
    var t: ui.Tester = undefined;
    try setup(&s, &t, .pseudocode);
    defer t.deinit();
    const w = &s.workspace;
    w.book.put(a, .{ .address = 4100, .owner = 4096, .comment = "执行" });
    try t.clickText("    if (ready) {");
    @import("source_folds.zig").toggle(w);
    t.settle(0.2);
    try expect(t.shortcut(.{ .key = ui.Shortcut.down, .shift = true }));
    try expect(t.hasText("已选 2 行") and w.panels.code_line == 5);
    const block = "    if (ready) {\n        run();  // 0x1004  执行\n    }";
    try equal(block ++ "\n    return 1;", try copy(&t));
    try expect(t.shortcut(.{ .key = ui.Shortcut.up, .shift = true }));
    try equal(block, try copy(&t));
    try expect(t.shortcut(.{ .key = 'a', .ctrl = true }));
    try equal("int scan(void)\n{\n" ++ block ++ "\n    return 1;\n}", try copy(&t));
    try t.clickText("    return 1;");
    try expect(w.listing.selection == null);
}

test "多行选区 · 拖出视口滚动，释放后停止，筛选框的全选不影响正文" {
    var s = State.init(a, std.testing.io);
    defer s.deinit();
    var t: ui.Tester = undefined;
    try setup(&s, &t, .assembly);
    defer t.deinit();
    const w = &s.workspace;
    const start = try point(&t, "00001004");
    t.down(start.x, start.y);
    t.move(start.x, t.size.h - 1);
    const first = w.selected_address;
    t.advance(0.55);
    t.up();
    const last = w.selected_address;
    try expect(last > first and !t.hasText("00001000"));
    t.moveTo(1, 1);
    t.advance(0.6);
    try expect(w.selected_address == last and w.listing.drag == null);
    try expect(std.mem.countScalar(u8, try copy(&t), '\n') == (last - 4096) / 4);
    try expect(t.shortcut(.{ .key = 'f', .ctrl = true }));
    t.settle(0.1);
    t.typeText("sca");
    _ = t.shortcut(.{ .key = 'a', .ctrl = true });
    try expect(w.selected_address == last and w.query.last_id == t.ctx.focus);
}
