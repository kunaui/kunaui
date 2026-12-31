const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const W = @import("workspace.zig").Workspace;
const kuna = @import("kuna.zig");
const layout = @import("tab_layout.zig");
const sync = @import("tab_sync.zig");
const finish = @import("test_support.zig").finish;
const bit = layout.bit;
const a = std.testing.allocator;
const expect = std.testing.expect;

fn link(tree: *const layout.Layout, id: usize) u8 {
    return tree.nodes[tree.group(id)].link;
}

test "窗格同步 · 兼容旧布局，整窗移位、重排和换页不串组" {
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const old = try std.json.parseFromSliceLeaky([]layout.Node, arena.allocator(),
        \\[{}, {"mask":1}, {"mask":2,"front":1}]
    , .{});
    try layout.validate(old, 2, 0);
    var tree: layout.Layout = .{};
    tree.restore(old, null, 2, 0);
    try expect(link(&tree, 0) != 0 and link(&tree, 0) == link(&tree, 1));
    old[1].link = 255;
    try std.testing.expectError(error.InvalidDatabase, layout.validate(old, 2, 0));

    tree.merge(5, 0);
    tree.place(1, 0, .right);
    tree.place(2, 0, .bottom);
    tree.place(3, 1, .bottom);
    tree.setLinks(bit(0) | bit(1));
    const left = link(&tree, 0);
    const right = link(&tree, 2);
    try expect(left != 0 and right != 0 and left != right);
    tree.focus(4);
    try expect(tree.fronts(left) == bit(4) | bit(1));
    tree.focus(0);
    tree.place(1, 2, .left);
    try expect(tree.fronts(left) == bit(0) | bit(1));
    tree.reorder(1, 3);
    try expect(tree.fronts(left) == bit(0) | bit(3));
    tree.place(4, 2, .top);
    try expect(tree.fronts(right) == bit(1) | bit(2) | bit(4));
    _ = tree.close(3);
    try expect(link(&tree, 0) == 0);
    tree.setLinks(bit(1) | bit(2));
    try expect(link(&tree, 3) == 0 and link(&tree, 0) == 0);
    try layout.validate(tree.nodes[0..tree.count], 4, 0);
}

test "窗格同步 · 拖出三窗格，取消或应用分组，离线恢复后独立定位" {
    const io = std.testing.io;
    const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "split.so", io, .{});
    const file = try tmp.dir.realPathFileAlloc(io, "split.so", a);
    defer a.free(file);
    const db = try std.mem.concat(a, u8, &.{ file, ".kdb" });
    defer a.free(db);
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    const tabs = &w.tabs;
    const tree = &tabs.tree;
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    w.open(file);
    try finish(&state, &t);
    w.openAt(0x1000, .assembly);
    try finish(&state, &t);
    const source = t.findText("伪代码").?;
    t.drag(source.x + 6, source.y + 5, 1100, 400);
    try finish(&state, &t);
    const hex = t.findText("十六进制").?;
    t.down(hex.x + 6, hex.y + 5);
    t.setMods(.{ .shift = true });
    t.move(990, 706);
    try expect(t.hasText("松开后选择同步窗格"));
    t.up();
    t.setMods(.{});
    try finish(&state, &t);
    try expect(tree.count == 5 and tree.fronts(1) == 7);
    try expect(w.dialog == .pane_links and tabs.links.source == 2 and t.hasText("窗格同步"));
    try t.clickText("独立显示");
    t.key(.escape);
    try expect(w.dialog == null and tree.fronts(1) == 7 and tabs.active == 2);
    try t.clickText("1 同步A");
    try t.clickText("窗格 3");
    try t.clickText("应用分组");
    try finish(&state, &t);
    try expect(tabs.active == 0 and link(tree, 2) == 0 and t.hasText("3 独立"));
    w.openAt(0x102c, .assembly);
    try finish(&state, &t);
    try expect(tabs.location(w, 1).address == 0x102c and tabs.location(w, 2).address == 0x1000);
    w.save(db);
    try finish(&state, &t);
    try tmp.dir.deleteFile(io, "split.so");
    w.open(db);
    try finish(&state, &t);
    try expect(w.offline and link(tree, 2) == 0 and link(tree, 0) == link(tree, 1));
    tabs.activate(w, 2);
    t.settle(0.2);
    try expect(w.current.address == 0x1000 and tabs.location(w, 1).address == 0x102c);
    try t.clickText("3 独立");
    try t.clickText("全部同步");
    try t.clickText("应用分组");
    t.settle(0.2);
    try expect(tabs.location(w, 0).address == 0x1000 and tabs.location(w, 1).address == 0x1000);
    try expect(w.loading == null and w.error_message.text().len == 0);
}

fn cache(w: *W, start: u64, comptime count: usize) !void {
    var instructions: [count]kuna.Instruction = undefined;
    for (&instructions, 0..) |*ins, i| {
        ins.* = .{ .address = start + i, .bytes = "90", .mnemonic = "NOP", .operands = "" };
    }
    const payload = try std.json.Stringify.valueAlloc(a, .{ .instructions = &instructions }, .{});
    defer a.free(payload);
    const page = try kuna.Snapshot.restore(a, .{ .path = "links.bin", .kind = .assembly, .address = start }, payload);
    errdefer page.destroy();
    try w.pages.put(a, .{ .kind = .assembly, .address = start }, page);
}

test "窗格同步 · 两对窗格按各自函数滚动，不给别组加载页面" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    const tabs = &w.tabs;
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1400, .height = 880, .scale = 1 });
    defer t.deinit();
    w.inventory = try kuna.Snapshot.restore(a, .{ .path = "links.bin", .kind = .functions },
        \\{"functions":[{"name":"first","address":4096,"size":200},{"name":"second","address":8192,"size":48}]}
    );
    try cache(w, 4096, 200);
    try cache(w, 8192, 48);
    w.offline = true;
    w.filter();
    w.openAt(4096, .assembly);
    for (0..3) |_| tabs.add(w);
    tabs.tree.place(2, 0, .right);
    tabs.tree.place(1, 0, .bottom);
    tabs.tree.place(3, 2, .bottom);
    tabs.tree.setLinks(bit(2) | bit(3));
    t.frame();
    t.settle(0.2);
    const src = tabs.previews[0].viewport.?;
    const box = t.ctx.rects.get(src.id).?;
    t.scroll(box.x + 40, box.y + 40, -src.pitch * 8);
    t.settle(0.2);
    try expect(tabs.previews[1].viewport.?.top == src.pitch * 8);
    try expect(tabs.previews[2].viewport.?.top == 0 and tabs.previews[3].viewport.?.top == 0);
    w.openAt(8192, .assembly);
    t.settle(0.2);
    try expect(tabs.location(w, 2).address == 8192 and tabs.location(w, 1).address == 4096);
    t.scroll(box.x + 40, box.y + 40, -src.pitch * 80);
    t.settle(0.2);
    try expect(tabs.previews[1].viewport.?.top == src.pitch * 88);
    try expect(w.selected_address == 8192 and tabs.previews[2].viewport.?.top == 0);
    w.panels.toggleLink(w);
    t.settle(0.2);
    w.openAt(8193, .assembly);
    t.settle(0.2);
    try expect(tabs.location(w, 2).focus == 8192);
    w.panels.toggleLink(w);
    t.settle(0.2);
    try expect(tabs.location(w, 2).focus == 8193 and tabs.location(w, 0).address == 4096);

    // 只检查调度，不启动后台分析。
    tabs.entries[0].history[tabs.entries[0].cursor].kind = .hex;
    tabs.entries[2].history[tabs.entries[2].cursor].kind = .pseudocode;
    try expect(sync.missing(w) == null);
    w.offline = false;
    try expect(sync.missing(w) == .pseudocode);
    w.panels.failed.set(.pseudocode, true);
    try expect(sync.missing(w) == null and !sync.waiting(w, 0));
}
