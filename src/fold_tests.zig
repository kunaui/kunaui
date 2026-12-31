const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const Workspace = @import("workspace.zig").Workspace;
const Block = @import("kuna.zig").Block;
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const a = std.testing.allocator;

fn click(t: *ui.Tester, label: []const u8) !void {
    try t.clickText(label);
    t.settle(0.12);
}

test "图折叠：快捷键保留指令，步进、真假分支和定位展开目标" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1240, .height = 850, .scale = 1 });
    defer t.deinit();
    w.open(@import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so");
    try finish(&state, &t);
    try expect(w.jump("joined"));
    try finish(&state, &t);
    try click(&t, "0000100a");
    t.typeText(" ");
    try finish(&state, &t);
    try click(&t, "loc_100c");
    try expect(!t.hasText("0000100c") and w.selected_address == 0x100a);
    try expect(t.shortcut(.{ .key = 'b', .ctrl = true, .alt = true }));
    t.settle(0.1);
    try expect(!t.hasText("0000100a") and t.hasText(" +0xa") and w.selected_address == 0x100a);
    t.typeText("f");
    try finish(&state, &t);
    try expect(w.selected_address == 0x100c and t.hasText("0000100c") and w.diagram.graph.nodes[0].folded());
    try click(&t, "全部折叠");
    t.typeText("k");
    try expect(w.selected_address == 0x100a and t.hasText("0000100a"));
    try expect(w.diagram.graph.nodes[1].folded() and w.diagram.graph.nodes[2].folded());
    t.typeText("t");
    try finish(&state, &t);
    try expect(w.selected_address == 0x1011 and t.hasText("00001011"));
    try click(&t, "全部折叠");
    t.typeText("j");
    try expect(w.selected_address == 0x1013 and t.hasText("00001013"));
    try click(&t, "全部折叠");
    try click(&t, "定位");
    try expect(t.hasText("00001013") and w.diagram.graph.nodes[0].folded());
    try click(&t, "全部展开");
    try click(&t, "全图");
    try expect(t.hasText("0000100c") and t.hasText("0000100a") and w.selected_address == 0x1013);
}

const cycle = [_]Block{
    .{
        .start = 0x2000,
        .instructions = &.{
            .{ .address = 0x2000, .mnemonic = "DEC", .bytes = "ffc9", .operands = "ECX" },
            .{ .address = 0x2002, .mnemonic = "JNZ", .bytes = "75fc", .operands = "0x2000" },
        },
        .successors = &.{ .{ .kind = "branch", .target = 0x2000 }, .{ .kind = "fallthrough", .target = 0x2004 } },
    },
    .{
        .start = 0x2004,
        .instructions = &.{.{ .address = 0x2004, .mnemonic = "JMP", .bytes = "ffe0", .operands = "RAX" }},
        .successors = &.{.{ .kind = "indirect" }},
    },
};

const GraphView = struct {
    w: Workspace,
    blocks: []const Block = &cycle,

    fn view(self: *GraphView, c: *ui.Context) void {
        @import("style.zig").apply(c);
        const root = ui.div(c).column().sizeFull();
        defer root.end();
        if (self.w.diagram.view(c, self.blocks, &self.w)) |address| self.w.selected_address = address;
    }
};

test "图折叠：标题与拖动、回边布线、缩放锚点和窄屏控件" {
    var view = GraphView{ .w = Workspace.init(a, std.testing.io) };
    defer view.w.deinit();
    view.w.selected_address = 0x2000;
    var t: ui.Tester = undefined;
    try t.init(a, .init(&view, GraphView.view), .{ .width = 760, .height = 620, .scale = 1 });
    defer t.deinit();
    t.settle(0.2);
    const d = &view.w.diagram;
    const g = &d.graph;
    const loop = g.links[0];
    const initial = g.size;
    const header = t.findText("loc_2000") orelse return error.MissingHeader;
    const offset = d.camera.offset;
    t.drag(header.x + 8, header.y + 5, header.x + 32, header.y + 21);
    try expect(d.camera.offset.x > offset.x and t.hasText("00002002"));
    try click(&t, "loc_2000");
    try expect(!t.hasText("00002002") and g.size.h < initial.h);
    const first = g.nodes[0].rect;
    const back = g.links[0];
    try expect(back.kind == .taken and back.points[0].y == first.y + first.h and back.points[5].y == first.y);
    try expect(back.points[2].x < first.x and back.points[1].y > first.y + first.h and back.points[4].y < first.y);
    try expect(g.links[1].kind == .fallthrough and g.links[1].points[5].y == g.nodes[1].rect.y);
    try click(&t, "loc_2000");
    try std.testing.expectEqualDeep(loop, g.links[0]);
    try click(&t, "00002004");
    try click(&t, "+");
    const anchor = t.findText("loc_2004") orelse return error.MissingHeader;
    const scale = d.camera.scale;
    try click(&t, "全部折叠");
    const after = t.findText("loc_2004") orelse return error.MissingHeader;
    try expect(@abs(anchor.y - after.y) < 1 and scale == d.camera.scale and view.w.selected_address == 0x2004);
    try expect(!g.nodes[2].folded() and t.hasText("间接跳转"));
    try click(&t, "全部展开");
    try std.testing.expectEqualDeep(initial, g.size);
    t.resize(286, 580);
    t.settle(0.3);
    try click(&t, "折叠");
    try expect(g.nodes[0].folded() and g.nodes[1].folded());
    try click(&t, "展开");
    try expect(t.hasText("00002002") and t.hasText("00002004"));
    try click(&t, "折叠");
    view.blocks = cycle[1..];
    t.moveTo(1, 1);
    t.settle(1);
    try expect(t.hasText("00002004") and !g.nodes[0].folded());
    try expect(!t.ctx.animating and t.ctx.frame_in == null);
}
