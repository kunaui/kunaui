const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const Workspace = @import("workspace.zig").Workspace;
const kuna = @import("kuna.zig");
const a = std.testing.allocator;
const expect = std.testing.expect;

fn cache(w: *Workspace, kind: kuna.Kind, data: anytype) !void {
    const payload = try std.json.Stringify.valueAlloc(a, data, .{});
    defer a.free(payload);
    const snap = try kuna.Snapshot.restore(a, .{ .path = "offline.bin", .kind = kind, .address = 4096 }, payload);
    errdefer snap.destroy();
    try w.pages.put(a, .{ .kind = kind, .address = 4096 }, snap);
}

fn openOffline(w: *Workspace) !void {
    w.inventory = try kuna.Snapshot.restore(a, .{ .path = "offline.bin", .kind = .functions },
        \\{"functions":[{"name":"linked","address":4096,"size":64}]}
    );
    var instructions: [64]kuna.Instruction = undefined;
    for (&instructions, 4096..) |*ins, addr| {
        ins.* = .{ .address = addr, .bytes = "99", .mnemonic = "CDQ", .operands = "" };
    }
    try cache(w, .assembly, .{ .instructions = &instructions });
    const hex: [128]u8 = @splat('9');
    try cache(w, .hex, .{ .start = 4096, .hex = @as([]const u8, &hex) });
    const padding: [58]u8 = @splat('\n');
    const code = "joined();\nsecond();\norphan();\nfourth();\nfarAddress();\n" ++ &padding ++ "lastRow();";
    // 标记自身带有指令地址，不能补出行映射。
    var tokens: [69]@import("source.zig").Token = undefined;
    var lines = std.mem.splitScalar(u8, code, '\n');
    var n: usize = 0;
    while (lines.next()) |text| {
        if (n != 0) {
            tokens[n] = .{ .text = "\n", .kind = "newline" };
            n += 1;
        }
        if (text.len == 0) continue;
        tokens[n] = .{ .text = text, .kind = "statement", .address = 4099 };
        n += 1;
    }
    const rows = [_]kuna.Mapping{
        .{ .line_number = 4, .addresses = &.{4096} },
        .{ .line_number = 2, .addresses = &.{4097} },
        .{ .line_number = 0, .addresses = &.{4099} },
        .{ .line_number = 1, .addresses = &.{ 4097, 4096, 4097 } },
        .{ .line_number = 65, .addresses = &.{4099} },
        .{ .line_number = 1, .addresses = &.{ 4097, 4098 } },
        .{ .line_number = 5, .addresses = &.{4159} },
        .{ .line_number = 64, .addresses = &.{4100} },
    };
    try cache(w, .pseudocode, .{ .functions = .{.{ .code = code, .line_mappings = &rows, .tokens = tokens[0..n] }} });
    w.offline = true;
    w.panels.enabled = true;
    w.filter();
    w.select(0);
}

const Mark = enum { current, related, clear };

// 对比行首标记与旁边的背景，区分整行和半行标记。
fn gutter(t: *ui.Tester, w: *const Workspace, assembly: []const Mark, code: []const Mark) !void {
    t.settle(0.2);
    const pixels = try t.render(a);
    defer pixels.deinit(a);
    const dock = &w.panels.state;
    for ([_][]const Mark{ assembly, code }, 0..) |marks, id| {
        const pane = dock.layout.contentOf(&w.panels.tree, @intCast(id)) orelse return error.MissingPanel;
        const x: usize = @intFromFloat(dock.origin.x + pane.x + 1.5);
        const top: usize = @intFromFloat(dock.origin.y + pane.y + 13);
        for (marks, 0..) |mark, i| {
            const pos = ((top + i * 26) * pixels.width + x) * 4;
            const edge = pos - 10 * pixels.width * 4;
            const middle_marked = !std.mem.eql(u8, pixels.bytes[pos..][0..3], pixels.bytes[pos + 16 ..][0..3]);
            const edge_marked = !std.mem.eql(u8, pixels.bytes[edge..][0..3], pixels.bytes[edge + 16 ..][0..3]);
            try expect(middle_marked == (mark != .clear));
            try expect(edge_marked == (mark == .current));
        }
    }
}

test "离线分屏双向标出所有对应行，切换主地址和无映射行清除旧标记" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1280, .height = 880, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    try openOffline(w);
    t.frame();
    t.settle(0.2);
    try t.clickText("joined();");
    try gutter(&t, w, &.{ .related, .current, .related, .clear }, &.{ .current, .related, .clear, .clear });
    t.typeText("]");
    try gutter(&t, w, &.{ .current, .related, .related }, &.{ .current, .clear, .clear, .related });
    t.typeText("]");
    try expect(w.selected_address == 4098);
    t.typeText("[");
    try expect(w.selected_address == 4096);
    try t.clickText("second();");
    try gutter(&t, w, &.{ .clear, .current, .clear }, &.{ .related, .current });
    try t.clickText("orphan();");
    try gutter(&t, w, &.{ .clear, .clear, .clear }, &.{ .clear, .clear, .current, .clear });
    try expect(w.selected_address == 4097);
    try t.clickText("00001001");
    try gutter(&t, w, &.{ .related, .current, .related }, &.{ .current, .related, .clear });
    t.typeText("j");
    try gutter(&t, w, &.{ .related, .related, .current }, &.{ .current, .clear, .clear });
    t.typeText("j");
    try gutter(&t, w, &.{ .clear, .clear, .clear, .current }, &.{ .clear, .clear, .clear, .clear });
    try expect(w.panels.code_line == null);
    t.typeText("k");
    t.settle(0.2);
    try expect(w.panels.code_line == 0 and w.selected_address == 4098);
}

test "分屏只滚动到明确关联的主行，包括两个窗格末尾" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    try openOffline(w);
    t.frame();
    t.settle(0.2);
    try t.clickText("farAddress();");
    t.settle(0.2);
    try expect(w.selected_address == 4159 and w.selected_line == 63);
    try t.clickText("0000103f");
    t.settle(0.2);
    try expect(w.current.kind == .assembly and w.panels.code_line == 4);
    try t.clickText("joined();");
    t.settle(0.2);
    try expect(w.selected_address == 4097 and w.selected_line == 1);
    try t.clickText("00001004");
    t.settle(0.2);
    try expect(w.panels.code_line == 63);
    try t.clickText("lastRow();");
    t.settle(0.2);
    try expect(w.current.kind == .pseudocode and w.selected_address == 4100);
    t.moveTo(1, 1);
    t.advance(1.5);
    try expect(!t.ctx.animating and t.ctx.frame_in == null);
}
