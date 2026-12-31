const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const State = @import("app.zig").State;
const W = @import("workspace.zig").Workspace;
const history = @import("block_history.zig");
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const a = std.testing.allocator;

fn click(t: *ui.Tester, text: []const u8) !void {
    try t.clickText(text);
    t.settle(0.12);
}

test "块历史：点选和分支保留块内落点，快捷键和列表不改变 Esc 返回栈" {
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
    t.typeText(" ");
    try finish(&state, &t);
    try click(&t, "0000100a");
    try expect(!history.available(w, false));
    t.typeText("f");
    try finish(&state, &t);
    try expect(w.selected_address == 0x100c and history.available(w, false));
    try click(&t, "00001011");
    try click(&t, "00001013");
    const cursor = w.cursor;
    const len = w.length;
    try click(&t, "全部折叠");
    try expect(t.shortcut(.{ .key = '[', .alt = true }));
    t.settle(0.12);
    try expect(w.selected_address == 0x100c and t.hasText("0000100c"));
    try expect(t.shortcut(.{ .key = ']', .alt = true }));
    t.settle(0.12);
    try expect(w.selected_address == 0x1013 and t.hasText("00001013"));
    try click(&t, "块历史");
    try click(&t, "1 · loc_1000");
    try expect(w.selected_address == 0x100a and t.hasText("0000100a"));
    try expect(!history.available(w, false) and history.available(w, true));
    try expect(w.cursor == cursor and w.length == len);
    t.key(.escape);
    t.settle(0.12);
    try expect(w.current.kind == .graph and w.selected_address == 0x100a and w.cursor + 1 == cursor);
}

fn cache(w: *W, base: u64) !void {
    const page = try a.create(kuna.Snapshot);
    page.* = .{ .arena = .init(a), .request = .{ .path = "blocks.bin", .kind = .graph, .address = base } };
    errdefer page.destroy();
    const arena = page.arena.allocator();
    const blocks = try arena.alloc(kuna.Block, 3);
    for (blocks, 0..) |*block, i| {
        const start = base + 2 * i;
        block.* = .{ .start = start, .instructions = try arena.dupe(kuna.Instruction, &.{
            .{ .address = start, .bytes = "90", .mnemonic = "NOP", .operands = "" },
            .{ .address = start + 1, .bytes = "c3", .mnemonic = "RET", .operands = "" },
        }), .successors = &.{} };
    }
    page.blocks = blocks;
    try w.pages.put(a, .{ .kind = .graph, .address = base }, page);
}

fn exact(w: *W, base: u64, address: u64) void {
    w.navigate(.{ .kind = .graph, .address = base, .focus = address });
}

test "块历史：精确跳转、回环、分叉和跨函数返回" {
    var w = W.init(a, std.testing.io);
    defer w.deinit();
    try cache(&w, 0x1000);
    try cache(&w, 0x2000);
    exact(&w, 0x1000, 0x1000);
    exact(&w, 0x1000, 0x1003);
    exact(&w, 0x1000, 0x1001);
    exact(&w, 0x2000, 0x2000);
    try expect(!history.available(&w, false));
    w.travel(false);
    history.travel(&w, false);
    try expect(w.selected_address == 0x1003);
    exact(&w, 0x1000, 0x1002);
    try expect(history.available(&w, true));
    history.travel(&w, true);
    try expect(w.selected_address == 0x1001);
    history.travel(&w, false);
    try expect(w.selected_address == 0x1002);
    exact(&w, 0x1000, 0x1005);
    try expect(!history.available(&w, true));
    history.travel(&w, false);
    history.travel(&w, false);
    try expect(w.selected_address == 0x1000 and !history.available(&w, false));
    w.navigate(.{ .address = 0x1000 });
    try expect(!history.available(&w, true));
}

const Graph = struct {
    w: W,
    peer: ?u64 = null,

    fn view(self: *Graph, c: *ui.Context) void {
        @import("style.zig").apply(c);
        const root = ui.div(c).column().sizeFull();
        defer root.end();
        const diagram = if (self.peer == null) &self.w.diagram else &self.w.tabs.previews[0].diagram;
        if (diagram.render(c, self.w.page().?.blocks, &self.w, self.peer)) |address| {
            if (self.peer != null) self.peer = address else self.w.selected_address = address;
        }
    }
};

test "块历史：窄屏列表和预览隔离，重排或关闭后跟随原标签" {
    var graph = Graph{ .w = W.init(a, std.testing.io) };
    const w = &graph.w;
    defer w.deinit();
    try cache(w, 0x1000);
    exact(w, 0x1000, 0x1000);
    exact(w, 0x1000, 0x1003);
    w.tabs.add(w);
    try expect(!history.available(w, false));
    exact(w, 0x1000, 0x1005);
    var t: ui.Tester = undefined;
    try t.init(a, .init(&graph, Graph.view), .{ .width = 286, .height = 580, .scale = 1 });
    defer t.deinit();
    t.settle(0.3);
    try click(&t, "块历史");
    try click(&t, "1 · loc_1002");
    try expect(w.selected_address == 0x1003 and history.available(w, true));
    graph.peer = 0x1000;
    t.moveTo(1, 1);
    t.settle(0.3);
    try expect(!t.hasText("块历史") and history.available(w, true));
    graph.peer = null;
    w.tabs.drag = .{ .tab = 1, .origin = .{}, .moved = true };
    w.tabs.apply(w, &t.ctx, .{ .drop = .{ .target = 0, .zone = .center, .reorder = true } });
    try expect(w.tabs.active == 0);
    history.travel(w, true);
    try expect(w.selected_address == 0x1005);
    w.tabs.close(w, 0);
    history.travel(w, false);
    try expect(w.selected_address == 0x1000);
    w.tabs.add(w);
    try expect(!history.available(w, false) and !history.available(w, true));
}
