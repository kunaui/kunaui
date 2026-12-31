const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const support = @import("test_support.zig");
const kuna = @import("kuna.zig");
const live = @import("liveness.zig");
const expect = std.testing.expect;
const a = std.testing.allocator;
const io = std.testing.io;
const fixtures = @import("config").root ++ "/tests/fixtures/";

fn open(state: *State, t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .key = 'v', .ctrl = true, .alt = true, .shift = true }));
    try support.finish(state, t);
    try support.clickTop(t, "控制流");
}

test "变量生命周期 · 直接分支绕过定义，按块跳转，离线窄屏切换变量" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(fixtures ++ "got-slot-noreturn/status_x86_64.so", tmp.dir, "status.so", io, .{});
    const input = try tmp.dir.realPathFileAlloc(io, "status.so", a);
    defer a.free(input);
    const db = try std.mem.concat(a, u8, &.{ input, ".kdb" });
    defer a.free(db);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1100, .height = 760, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(input);
    try support.finish(&state, &t);
    w.openAt(0x1000, .pseudocode);
    try support.finish(&state, &t);
    try open(&state, &t);
    try support.clickTop(&t, "status");
    try expect(t.hasText("DEF L5") and t.hasText("USE L6") and t.hasText("分支 2"));
    const rows = w.lifetime.flow.rows.items;
    try expect(rows.len == 3 and !w.lifetime.flow.partial());
    try expect(rows[0].live_in and rows[0].live_out);
    try expect(!rows[1].live_in and rows[1].live_out and rows[1].write != null);
    try expect(rows[2].live_in and !rows[2].live_out and rows[2].use());
    try support.clickTop(&t, "0x100c");
    try expect(w.dialog == null and w.current.kind == .graph and w.current.address == 0x1000 and w.selected_address == 0x100c);
    w.save(db);
    try support.finish(&state, &t);
    try tmp.dir.deleteFile(io, "status.so");
    w.open(db);
    try support.finish(&state, &t);
    try expect(w.offline);
    t.resize(390, 680);
    try open(&state, &t);
    try support.clickTop(&t, "a0");
    try expect(t.hasText("USE L5") and !t.hasText("DEF L5"));
    try expect(w.lifetime.flow.rows.items[0].live_in and !w.lifetime.flow.rows.items[0].live_out);
    t.key(.right);
    t.settle(0.12);
    try expect(t.hasText("DEF L5"));
    try support.clickTop(&t, "出现顺序");
    try support.clickTop(&t, "L5");
    try support.clickTop(&t, "控制流");
    try expect(w.lifetime.block == 1);
    t.key(.down);
    t.key(.enter);
    t.settle(0.15);
    try expect(w.current.kind == .graph and w.dialog == null and w.selected_address == 0x1011);
}

test "变量生命周期 · 循环体读取让回边活出，退出块不活跃" {
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(fixtures ++ "import-result/boundaries.so");
    try support.finish(&state, &t);
    w.openAt(0x10e0, .pseudocode);
    try support.finish(&state, &t);
    try open(&state, &t);
    try expect(t.hasText("分支 · 自环") and t.hasText("USE L3"));
    const rows = w.lifetime.flow.rows.items;
    try expect(rows.len == 3 and rows[0].live_out);
    try expect(rows[1].live_in and rows[1].live_out);
    try expect(!rows[2].live_in and !rows[2].live_out);
    t.moveTo(1, 1);
    t.advance(1.5);
    try expect(!t.ctx.animating and t.ctx.frame_in == null);
    try support.clickTop(&t, "0x10f0");
    try expect(w.current.kind == .graph and w.selected_address == 0x10f0);
}

fn instruction(address: u64) kuna.Instruction {
    return .{ .address = address, .mnemonic = "mov", .operands = "", .bytes = "" };
}

test "变量活跃性 · 依指令顺序区分写后读与同指令读写，跨多块循环传播" {
    const p = try kuna.Snapshot.restore(a, .{ .kind = .pseudocode, .path = "" },
        \\{"functions":[{"code":"x;x=x;","line_mappings":[{"line_number":1,"addresses":[12,14]}],"tokens":[
        \\{"text":"x","kind":"variable","variable":1,"decl":"local"},{"text":";","kind":"punctuation"},
        \\{"text":"x","kind":"variable","variable":1,"address":14},{"text":"=","kind":"operator"},
        \\{"text":"x","kind":"variable","variable":1,"address":12},{"text":";","kind":"punctuation"}]}]}
    );
    defer p.destroy();
    var graph: kuna.Snapshot = .{ .arena = .init(a), .request = .{ .path = "", .kind = .graph }, .blocks = &.{
        .{ .start = 10, .instructions = &.{ instruction(10), instruction(12), instruction(14) }, .successors = &.{.{ .kind = "branch", .target = 20 }} },
        .{ .start = 20, .instructions = &.{instruction(20)}, .successors = &.{.{ .kind = "branch", .target = 30 }} },
        .{ .start = 30, .instructions = &.{instruction(30)}, .successors = &.{.{ .kind = "branch", .target = 10 }} },
    } };
    defer graph.arena.deinit();
    var flow: live.Flow = .{};
    defer flow.deinit(a);
    try flow.analyze(a, &graph, p, 0, &.{
        .{ .line = 0, .token = 2, .kind = .write },
        .{ .line = 0, .token = 4, .kind = .read },
    });
    for (flow.rows.items) |row| try expect(row.live_in and row.live_out);
    try expect(flow.rows.items[0].use() and flow.rows.items[0].write != null);
    flow.variable = null;
    try flow.analyze(a, &graph, p, 0, &.{
        .{ .line = 0, .token = 2, .kind = .read },
        .{ .line = 0, .token = 4, .kind = .write },
    });
    for (flow.rows.items) |row| try expect(!row.live_in and !row.live_out);
    try expect(!flow.rows.items[0].use());
    flow.variable = null;
    try flow.analyze(a, &graph, p, 0, &.{.{ .line = 0, .token = 4, .kind = .read_write }});
    try expect(flow.rows.items[0].use() and flow.rows.items[0].live_out and flow.rows.items[0].write != null);
}

test "变量活跃性 · 无地址、行映射不符、图外目标均不能推断为有效读写" {
    const p = try kuna.Snapshot.restore(a, .{ .kind = .pseudocode, .path = "" },
        \\{"functions":[{"code":"x;x=x;","line_mappings":[{"line_number":1,"addresses":[10]}],"tokens":[
        \\{"text":"x","kind":"variable","variable":1,"decl":"local"},{"text":";","kind":"punctuation"},
        \\{"text":"x","kind":"variable","variable":1},{"text":"=","kind":"operator"},
        \\{"text":"x","kind":"variable","variable":1,"address":12},{"text":";","kind":"punctuation"}]}]}
    );
    defer p.destroy();
    var graph: kuna.Snapshot = .{ .arena = .init(a), .request = .{ .path = "", .kind = .graph }, .blocks = &.{
        .{ .start = 10, .instructions = &.{ instruction(10), instruction(12) }, .successors = &.{.{ .kind = "branch", .target = 30 }} },
    } };
    defer graph.arena.deinit();
    var flow: live.Flow = .{};
    defer flow.deinit(a);
    try flow.analyze(a, &graph, p, 0, &.{
        .{ .line = 0, .token = 0, .kind = null },
        .{ .line = 0, .token = 2, .kind = .write },
        .{ .line = 0, .token = 4, .kind = .read },
    });
    try expect(flow.partial() and flow.incomplete and flow.unmapped == 2);
    try expect(flow.rows.items[0].read == null and flow.rows.items[0].write == null);
}
