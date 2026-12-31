const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const Workspace = @import("workspace.zig").Workspace;
const kuna = @import("kuna.zig");
const panels = @import("panels.zig");
const pitch: f32 = 26;
const a = std.testing.allocator;
const expect = std.testing.expect;

fn cache(w: *Workspace, kind: kuna.Kind, data: anytype) !void {
    const payload = try std.json.Stringify.valueAlloc(a, data, .{});
    defer a.free(payload);
    const page = try kuna.Snapshot.restore(a, .{ .path = "scroll.bin", .kind = kind, .address = 4096 }, payload);
    errdefer page.destroy();
    try w.pages.put(a, .{ .kind = kind, .address = 4096 }, page);
}

fn open(w: *Workspace, reverse: bool) !void {
    w.inventory = try kuna.Snapshot.restore(a, .{ .path = "scroll.bin", .kind = .functions },
        \\{"functions":[{"name":"linked_scroll","address":4096,"size":400}]}
    );
    var instructions: [200]kuna.Instruction = undefined;
    var code: std.Io.Writer.Allocating = .init(a);
    defer code.deinit();
    for (&instructions, 0..) |*ins, i| {
        ins.* = .{ .address = 4096 + i * 2, .bytes = "6690", .mnemonic = "NOP", .operands = "" };
        try code.writer.print("line_{d}();\n", .{i});
    }
    try cache(w, .assembly, .{ .instructions = &instructions });
    // 指令 32 → 源码 64 → 指令 6，源码 80 → 指令 96 → 源码 10，双向都不能回传。
    const rows = [_]kuna.Mapping{
        .{ .line_number = 1, .addresses = &.{4096} },
        .{ .line_number = 11, .addresses = &.{4288} },
        .{ .line_number = 65, .addresses = &.{ 4108, 4160 } },
        .{ .line_number = 81, .addresses = &.{ 4337, 4288 } },
        .{ .line_number = 121, .addresses = &.{4337} },
        .{ .line_number = 145, .addresses = &.{4348} },
        .{ .line_number = 147, .addresses = &.{4162} },
    };
    try cache(w, .pseudocode, .{ .functions = .{.{ .code = code.written(), .line_mappings = &rows }} });
    const hex: [200][4]u8 = @splat("6690".*);
    try cache(w, .hex, .{ .start = 4096, .hex = @as([]const u8, std.mem.asBytes(&hex)) });
    w.offline = true;
    w.panels.enabled = true;
    if (reverse) {
        const tree = &w.panels.tree;
        try expect(tree.move(1, .{ .group = tree.groupOf(0).?, .zone = .left }));
    }
    w.filter();
    w.select(0);
}

fn scroll(t: *ui.Tester, w: *const Workspace, kind: kuna.Kind, pixels: f32) !void {
    const dock = &w.panels.state;
    const rect = dock.layout.contentOf(&w.panels.tree, panels.id(kind).?) orelse return error.MissingPanel;
    t.scroll(dock.origin.x + rect.x + 40, dock.origin.y + rect.y + 40, -pixels);
}

fn y(t: *ui.Tester, text: []const u8) !f32 {
    const rect = t.findText(text) orelse return error.MissingLine;
    return rect.y;
}

fn at(t: *ui.Tester, text: []const u8, expected: f32) !void {
    try std.testing.expectApproxEqAbs(expected, try y(t, text), 1);
}

test "双向联动使用显式映射，调换两侧顺序后仍保留行内位置和原选择" {
    for ([_]bool{ false, true }) |reverse| {
        var state = State.init(a, std.testing.io);
        defer state.deinit();
        var t: ui.Tester = undefined;
        try t.init(a, .init(&state, State.view), .{ .width = 1280, .height = 880, .scale = 1 });
        defer t.deinit();
        const w = &state.workspace;
        try open(w, reverse);
        t.frame();
        t.settle(0.2);
        const dis = try y(&t, "00001002");
        const src = try y(&t, "line_0();");
        const current = w.current;
        const cursor = w.cursor;
        try scroll(&t, w, .assembly, 32 * pitch + 5);
        try at(&t, "line_64();", src - 5);
        t.settle(0.2);
        try at(&t, "00001042", dis - 5);
        try scroll(&t, w, .pseudocode, 16 * pitch - 5);
        try at(&t, "000010c2", dis);
        t.moveTo(1, 1);
        t.advance(1.5);
        try at(&t, "line_80();", src);
        try at(&t, "000010c2", dis);
        try expect(!t.ctx.animating and t.ctx.frame_in == null);
        try std.testing.expectEqualDeep(current, w.current);
        try expect(cursor == w.cursor and w.selected_address == 4096 and w.selected_line == 0 and w.panels.code_line == 0);

        // 指令内部字节和整个视口无映射时，对侧保持不动。
        try scroll(&t, w, .pseudocode, 40 * pitch);
        try at(&t, "line_120();", src);
        try at(&t, "000010c2", dis);
        try scroll(&t, w, .assembly, 44 * pitch);
        try at(&t, "0000111a", dis);
        try at(&t, "line_120();", src);
    }
}

test "代码字体行高不同时双向滚动仍对齐相应指令" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1280, .height = 880, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    try open(w, false);
    w.fonts.active.assembly.size = 22;
    w.fonts.active.source.size = 12;
    t.frame();
    t.settle(0.2);
    const dis = try y(&t, "00001002");
    const src = try y(&t, "line_0();");
    const asm_pitch = try y(&t, "00001004") - dis;
    const src_pitch = try y(&t, "line_1();") - src;
    try expect(asm_pitch > src_pitch);
    try scroll(&t, w, .assembly, 32.5 * asm_pitch);
    try at(&t, "line_64();", src - src_pitch / 2);
    t.settle(0.1);
    try scroll(&t, w, .pseudocode, 15.5 * src_pitch);
    try at(&t, "000010c2", dis);
}

test "关闭联动后各自滚动，重新启用不跳动，点选定位不会反向拖动原窗格" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1280, .height = 880, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    try open(w, false);
    t.frame();
    t.settle(0.2);
    const dis = try y(&t, "00001002");
    const src = try y(&t, "line_0();");
    w.panels.toggleLink(w);
    try scroll(&t, w, .assembly, 32 * pitch);
    try at(&t, "line_0();", src);
    try scroll(&t, w, .pseudocode, 80 * pitch);
    try at(&t, "00001042", dis);
    w.panels.toggleLink(w);
    t.settle(0.2);
    try at(&t, "line_80();", src);
    try at(&t, "00001042", dis);
    try t.clickText("00001042");
    t.settle(0.2);
    try expect(w.selected_address == 4162 and w.panels.code_line == 146);
    try expect(t.hasText("line_146();"));
    try at(&t, "00001042", dis);
    // 首行无映射时，下一条映射仍应保持与顶边的距离。
    try scroll(&t, w, .assembly, -2 * pitch);
    try at(&t, "line_64();", src + 2 * pitch);
}

test "标签分屏 · 视图栏固定，滚动与点击双向同步，关闭后保持各自地址" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1280, .height = 880, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    try open(w, false);
    w.panels.enabled = false;
    w.tabs.add(w);
    w.switchTo(.pseudocode);
    w.tabs.toggleSplit(w);
    t.frame();
    t.settle(0.2);
    const tab = t.findText("反汇编").?;
    const ruler = w.map.bounds.?;
    const va = t.findText("VA 00001000").?;
    const first = t.findText("00001000").?;
    const code = t.findText("line_0();").?;
    t.scroll(first.x + 4, first.y + 8, -32 * pitch);
    try at(&t, "line_64();", code.y);
    t.scroll(code.x + 4, code.y + 8, -16 * pitch);
    try at(&t, "000010c0", first.y);
    try t.clickText("000010c0");
    t.settle(0.2);
    try expect(w.current.kind == .assembly and w.selected_address == 4288);
    const tab2 = t.findText("反汇编").?;
    try expect(tab.x == tab2.x and tab.y == tab2.y);
    const moved = t.findText("VA 000010c0").?;
    try expect(std.meta.eql(ruler, w.map.bounds.?) and va.x == moved.x and va.y == moved.y);
    const peer = &w.tabs.entries[1];
    try expect(peer.history[peer.cursor].focus == 4288 and t.hasText("line_10();"));
    w.panels.toggleLink(w);
    try t.clickText("000010c2");
    t.settle(0.1);
    try expect(w.selected_address == 4290 and peer.history[peer.cursor].focus == 4288);
}

test "分屏保存并恢复独立滚动设置，旧布局默认联动" {
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const original: panels.Panels = .{ .enabled = true, .linked = false };
    const saved = try original.save(alloc);
    const restored = try saved.restore();
    try expect(restored.enabled and !restored.linked);
    const old = try std.json.Stringify.valueAlloc(alloc, .{ .enabled = saved.enabled, .root = saved.root, .nodes = saved.nodes, .byte = saved.byte }, .{});
    const record = try std.json.parseFromSliceLeaky(panels.Saved, alloc, old, .{});
    try expect((try record.restore()).linked);
}
