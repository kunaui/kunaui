const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const a = std.testing.allocator;
const io = std.testing.io;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";

fn launch(state: *State, t: *ui.Tester, width: u16, height: u16) !void {
    try t.init(a, .init(state, State.view), .{ .width = width, .height = height, .scale = 1 });
    errdefer t.deinit();
    state.workspace.open(sample);
    try finish(state, t);
    try expect(t.shortcut(.{ .ctrl = true, .alt = true, .key = 'h' }));
    t.settle(0.4);
}

// 只点击对话框中的控件，避开下层同名标签。
fn click(t: *ui.Tester, text: []const u8) !void {
    var nodes = std.mem.reverseIterator(t.ctx.nodes.items);
    while (nodes.next()) |node| {
        if (node.content != .text or !std.mem.eql(u8, node.content.text.str, text)) continue;
        const r = node.rect;
        t.click(r.x + r.w / 2, r.y + r.h / 2);
        t.settle(0.2);
        return;
    }
    return error.TextNotFound;
}

test "内存布局 · 真实 ELF 节区、空隙和比例尺" {
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try launch(&state, &t, 1200, 780);
    defer t.deinit();
    const w = &state.workspace;
    try expect(w.dialog == .memory and t.hasText("内存布局"));
    try expect(t.hasText(".text") and t.hasText(".rodata") and t.hasText(".dynamic"));
    try expect(t.hasText("0x1000") and t.hasText("0x2000") and t.hasText("虚拟地址 · 等比例"));
    try expect(w.memory.count >= 8 and w.memory.gaps >= 2 and w.memory.valid > 0);

    try expect(t.hasText("10 个映射节区  ·  5 处空隙"));
    try click(&t, ".rodata");
    try std.testing.expectEqual(@as(u64, 0x2000), w.memory.address);
    try expect(t.hasText("7 B") and t.hasText("0x2000 – 0x2006"));
    t.typeText("z");
    t.settle(0.12);
    try expect(w.memory.zoom and t.hasText("选区比例尺"));
    t.key(.end);
    try expect(w.memory.address == 0x2006);
    t.key(.down);
    t.settle(0.12);
    try expect(t.hasText("节区之间的空隙，不能跳转"));
    t.key(.enter);
    try expect(w.dialog == .memory);
    t.key(.page_down);
    t.settle(0.3);
    try click(&t, ".eh_frame");
    try expect(t.hasText("空节区"));
}

test "内存布局 · 窄屏选择节区并跳转代码和数据" {
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try launch(&state, &t, 390, 680);
    defer t.deinit();
    const w = &state.workspace;
    try expect(t.hasText("内存布局") and t.hasText(".text") and t.hasText(".rodata"));
    const title = t.findText("内存布局") orelse return error.MissingTitle;
    try expect(title.x >= 0 and title.x + title.w <= 390);

    try click(&t, ".text");
    try click(&t, "反汇编");
    try expect(w.dialog == null and w.current.kind == .assembly);

    w.openDialog(.memory);
    t.settle(0.12);
    try click(&t, ".rodata");
    try click(&t, "查看字节");
    try expect(w.dialog == null and w.current.kind == .hex and w.selected_address == 0x2000);
}

test "内存布局 · 离线跳转缓存内偏移，拒绝越界和未缓存目标" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "mapped.so", io, .{});
    const input = try tmp.dir.realPathFileAlloc(io, "mapped.so", a);
    defer a.free(input);
    const db = try std.mem.concat(a, u8, &.{ input, ".kdb" });
    defer a.free(db);
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    w.open(input);
    try finish(&state, &t);
    w.openAt(0x1000, .assembly);
    try finish(&state, &t);
    w.save(db);
    try finish(&state, &t);
    try tmp.dir.deleteFile(io, "mapped.so");
    w.open(db);
    try finish(&state, &t);
    try expect(w.offline);
    try expect(t.shortcut(.{ .ctrl = true, .alt = true, .key = 'h' }));
    t.settle(0.4);
    try expect(w.memory.address == 0x1000 and t.hasText("离线缓存"));
    t.key(.down);
    t.key(.down);
    t.settle(0.2);
    try expect(w.memory.address == 0x2000);
    t.typeText("g");
    t.settle(0.2);
    t.typeText("7");
    t.key(.enter);
    t.settle(0.2);
    try expect(w.dialog == .memory and t.hasText("偏移无效或越界"));
    t.key(.up);
    t.key(.down);
    t.key(.enter);
    t.settle(0.1);
    try expect(t.hasText("离线 · 此地址的目标视图未缓存") and w.loading == null);
    t.key(.up);
    t.key(.up);
    t.settle(0.2);
    try expect(w.memory.address == 0x1000);
    t.typeText("g");
    t.settle(0.2);
    t.typeText("c");
    t.key(.enter);
    t.settle(0.1);
    try expect(w.memory.address == 0x100c);
    t.key(.enter);
    try finish(&state, &t);
    try expect(w.dialog == null and w.current.kind == .assembly and w.selected_address == 0x100c and w.current.address == 0x1000);
}
