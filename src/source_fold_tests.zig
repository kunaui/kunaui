const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const Workspace = @import("workspace.zig").Workspace;
const kuna = @import("kuna.zig");
const folds = @import("source_folds.zig");
const pseudo = @import("pseudocode.zig");
const pitch: f32 = 26;
const a = std.testing.allocator;
const expect = std.testing.expect;

fn cache(w: *Workspace, kind: kuna.Kind, address: u64, data: anytype) !void {
    const payload = try std.json.Stringify.valueAlloc(a, data, .{});
    defer a.free(payload);
    const page = try kuna.Snapshot.restore(a, .{ .path = "fold.bin", .kind = kind, .address = address }, payload);
    errdefer page.destroy();
    try w.pages.put(a, .{ .kind = kind, .address = address }, page);
}

test "字符串、字符和注释中的花括号不参与折叠，分支和不同函数独立" {
    const code =
        \\int sample(int x) {
        \\  if (x) {
        \\    puts("a\"}b"); /* }
        \\    { */ char c = '}';
        \\    while (x) {
        \\      --x; // } {
        \\    }
        \\  } else {
        \\    if (x) { x++; }
        \\    return 2;
        \\  }
        \\}
    ;
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    w.current.kind = .pseudocode;
    for ([_]u64{ 4096, 8192 }) |addr| try cache(w, .pseudocode, addr, .{ .functions = .{.{ .code = code }} });
    w.current.address = 4096;
    const page = w.page().?;
    const s = &page.folds;
    w.panels.code_line = 5;
    folds.toggle(w);
    try expect(s.hidden(4) == 2 and s.original(5) == 7);
    w.panels.code_line = 1;
    folds.toggle(w);
    try expect(s.hidden(1) == 5 and s.original(2) == 7);
    w.panels.code_line = 9;
    folds.toggle(w);
    try expect(s.hidden(7) == 3 and s.count == 4 and s.original(3) == 11);
    w.current.address = 8192;
    w.panels.code_line = 0;
    folds.toggle(w);
    try expect(w.page().?.folds.count == 1 and s.count == 4);
    w.current.address = 4096;
    w.panels.code_line = 1;
    folds.toggle(w);
    try expect(s.hidden(4) == 2 and s.hidden(7) == 3);
    folds.toggle(w);
    try expect(s.reveal(5) == 5 and s.hidden(7) == 3 and s.count == 9);
    folds.expandAll(w);
    try expect(s.count == 12 and s.original(10) == 10);
    w.current.address = 8192;
    const payload = try w.page().?.encode(a);
    defer a.free(payload);
    const restored = try kuna.Snapshot.restore(a, w.page().?.request, payload);
    defer restored.destroy();
    try expect(restored.folds.count == 12);
    try std.testing.expectEqualStrings(code, restored.code);
}

fn arrow(t: *ui.Tester, text: []const u8) !void {
    const r = t.findText(text) orelse return error.MissingHeader;
    t.click(r.x - 10, r.y + r.h / 2);
    t.settle(0.1);
}

test "点击行号旁的箭头保留词元、地址和正文横坐标，跳转自动展开" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    const finish = @import("test_support.zig").finish;
    w.open(@import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so");
    try finish(&state, &t);
    try expect(w.jump("joined"));
    t.key(.f5);
    try finish(&state, &t);
    const page = w.page().?;
    const header = for (page.lines) |line| {
        if (std.mem.endsWith(u8, line, "{")) break line;
    } else return error.MissingHeader;
    const text = "  status = (a0) ? 1 : 0;";
    const r = t.findText(text) orelse return error.MissingExpression;
    const advance = r.w / @as(f32, @floatFromInt(text.len));
    t.click(r.x + 5 * advance, r.y + r.h / 2);
    t.settle(0.1);
    const token = w.source.token orelse return error.MissingToken;
    const line = w.panels.code_line.?;
    const cursor = w.cursor;
    for (0..2) |_| {
        try arrow(&t, header);
        try expect(!t.hasText(text) and t.containsText("已折叠"));
        try expect(w.source.token == token and w.panels.code_line == line and w.selected_address == 0x100c);
        try arrow(&t, header);
        const restored = t.findText(text) orelse return error.MissingExpression;
        try std.testing.expectApproxEqAbs(r.x, restored.x, 0.1);
    }
    try arrow(&t, header);
    pseudo.jumpToken(w, page, line, token);
    t.frame();
    t.settle(0.1);
    try expect(t.hasText(text) and !t.containsText("已折叠") and w.cursor == cursor);
    t.click(r.x + 13 * advance, r.y + r.h / 2);
    try expect(w.selected_address == 0x1008 and w.panels.code_line == line);
}

fn openLinked(w: *Workspace) !void {
    w.inventory = try kuna.Snapshot.restore(a, .{ .path = "fold.bin", .kind = .functions },
        \\{"functions":[{"name":"linked_fold","address":4096,"size":240}]}
    );
    var instructions: [120]kuna.Instruction = undefined;
    var code: std.Io.Writer.Allocating = .init(a);
    defer code.deinit();
    for (&instructions, 0..) |*ins, i| {
        ins.* = .{ .address = 4096 + i * 2, .bytes = "6690", .mnemonic = "NOP", .operands = "" };
        switch (i) {
            2, 30 => try code.writer.print("if (cond_{d}) {{\n", .{i}),
            7, 35 => try code.writer.writeAll("}\n"),
            else => try code.writer.print("line_{d}();\n", .{i}),
        }
    }
    const mappings = [_]kuna.Mapping{
        .{ .line_number = 1, .addresses = &.{4096} },
        .{ .line_number = 33, .addresses = &.{4160} },
        .{ .line_number = 81, .addresses = &.{4256} },
    };
    try cache(w, .assembly, 4096, .{ .instructions = &instructions });
    try cache(w, .pseudocode, 4096, .{ .functions = .{.{ .code = code.written(), .line_mappings = &mappings }} });
    const hex: [240][2]u8 = @splat("90".*);
    try cache(w, .hex, 4096, .{ .start = 4096, .hex = @as([]const u8, std.mem.asBytes(&hex)) });
    w.offline = true;
    w.panels.enabled = true;
    w.filter();
    w.select(0);
    w.panels.code_line = 30;
    folds.toggle(w);
    w.panels.code_line = 2;
    folds.toggle(w);
    w.panels.pick(w, .assembly, 4096);
}

test "双向滚动对齐折叠后的可见行，点击汇编只展开目标块" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1280, .height = 880, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    try openLinked(w);
    t.frame();
    t.settle(0.2);
    const dis = t.findText("00001002") orelse return error.MissingAddress;
    const src = t.findText("line_0();") orelse return error.MissingSource;
    t.scroll(src.x + 10, src.y + 40, -25 * pitch);
    try std.testing.expectApproxEqAbs(dis.y, (t.findText("00001042") orelse return error.MissingAddress).y, 1);
    t.scroll(dis.x + 10, dis.y + 40, -48 * pitch);
    try std.testing.expectApproxEqAbs(src.y, (t.findText("line_80();") orelse return error.MissingSource).y, 1);
    t.scroll(dis.x + 10, dis.y + 40, 48 * pitch);
    try std.testing.expectApproxEqAbs(src.y, (t.findText("if (cond_30) {") orelse return error.MissingHeader).y, 1);
    try expect(!t.hasText("line_32();") and w.selected_address == 4096);
    try expect(w.cached(.pseudocode).?.sourceRelated(30, 4160));
    try t.clickText("00001040");
    t.settle(0.2);
    try expect(t.hasText("line_32();") and w.panels.code_line == 32 and w.selected_address == 4160);
    try expect(w.cached(.pseudocode).?.folds.hidden(2) == 5);
}
