const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const analysis = @import("abi_evidence.zig");
const cc = @import("convention.zig");
const kuna = @import("kuna.zig");
const source = @import("source.zig");
const support = @import("test_support.zig");
const a = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const shortcut: ui.Shortcut = .{ .key = 'a', .ctrl = true, .alt = true, .shift = true };
const sample = @import("config").root ++ "/decompiler/crates/kuna-analysis/tests/fixtures/passthrough_callfwd_x86_64";

fn analyze(target: cc.Target, decl: []const u8, edits: []const source.Edit) !analysis.State {
    var page: kuna.Snapshot = .{ .arena = .init(a), .request = .{ .kind = .pseudocode, .path = "abi", .edits = edits }, .lines = &.{decl} };
    defer page.arena.deinit();
    var result: analysis.State = .{};
    errdefer result.deinit(a);
    try result.collect(a, target, false, &page, null);
    return result;
}

test "调用约定 · SysV 分组传参，显式 MSABI 按位置分配并预留影子空间" {
    const decl = "double f(int a, float b, char *p, double c, long d, int e, int g, int h, int i)";
    var sysv = try analyze(.sysv64, decl, &.{});
    defer sysv.deinit(a);
    const rows = sysv.rows.items;
    try expect(sysv.model == .automatic and sysv.abi == .sysv);
    try expect(rows[0].location.reg == .XMM0 and rows[1].location.reg == .RDI);
    try expect(rows[2].location.reg == .XMM0 and rows[3].location.reg == .RSI);
    try expect(rows[4].location.reg == .XMM1 and rows[8].location.reg == .R9);
    try expect(rows[9].location.stack == 8);

    const ms = "double MSABI f(int a, float b, char *p, double c, long d, int e, int g, int h, int i)";
    var explicit = try analyze(.sysv64, decl, &.{.{ .kind = .prototype, .value = ms }});
    defer explicit.deinit(a);
    try expect(explicit.target == .sysv and explicit.model == .MSABI and explicit.abi == .win64);
    try equal(ms, explicit.signature);
    const win = explicit.rows.items;
    try expect(win[1].location.reg == .RCX and win[2].location.reg == .XMM1);
    try expect(win[3].location.reg == .R8 and win[4].location.reg == .XMM3);
    try expect(win[5].location.stack == 40 and win[6].location.stack == 48);
    var native = try analyze(.win64, "int __fastcall f(int a, int b)", &.{});
    defer native.deinit(a);
    try expect(native.rows.items[0].location.reg == .RAX and native.rows.items[2].location.reg == .RDX);
}

test "调用约定 · ARM64 标量、浮点别名和栈帧线索按指令去重，跳过注释" {
    const decl = "struct Buf *f(int a, double d, int b, int c, int e, int g, int h, int i, int j, int k)";
    var code: kuna.Snapshot = .{ .arena = .init(a), .request = .{ .kind = .pseudocode, .path = "arm" }, .lines = &.{decl} };
    defer code.arena.deinit();
    var assembly: kuna.Snapshot = .{
        .arena = .init(a),
        .request = .{ .kind = .assembly, .path = "arm" },
        .instructions = &.{
            .{ .address = 0x2000, .bytes = "", .mnemonic = "add", .operands = "W0, w0, w1" },
            .{ .address = 0x2004, .bytes = "", .mnemonic = "ldr", .operands = "d0, [sp, #0x20]" },
            .{ .address = 0x2008, .bytes = "", .mnemonic = "mov", .operands = "x10, x11 // x1" },
            .{ .address = 0x200c, .bytes = "", .mnemonic = "ret", .operands = "" },
        },
    };
    defer assembly.arena.deinit();
    var report: analysis.State = .{};
    defer report.deinit(a);
    try report.collect(a, .arm64, false, &code, &assembly);
    const rows = report.rows.items;
    try expect(rows[0].location.reg == .X0 and rows[1].location.reg == .X0);
    try expect(rows[2].location.reg == .V0 and rows[9].location.reg == .X7);
    try expect(rows[10].location.stack == 0);
    try expect(report.counts.get(.X0) == 1 and report.counts.get(.X1) == 1);
    try expect(report.counts.get(.V0) == 1 and report.counts.get(.stack) == 1);
    try expect(report.hits.items.len == 3 and report.hits.items[2].returns and report.hits.items[2].address == 0x200c);
    var darwin: analysis.State = .{};
    defer darwin.deinit(a);
    try darwin.collect(a, .arm64, true, &code, null);
    try expect(darwin.rows.items[10].location.stack == null);
}

test "调用约定 · 不猜测聚合返回、后续参数、特殊入口或未知目标" {
    var aggregate = try analyze(.sysv64, "int f(int a, struct Pair p, int b)", &.{});
    defer aggregate.deinit(a);
    try expect(aggregate.rows.items[1].location.reg == .RDI);
    try expect(aggregate.rows.items[2].location == .unknown and aggregate.rows.items[3].location == .unknown);
    var result = try analyze(.win64, "struct Pair f(int a)", &.{});
    defer result.deinit(a);
    try expect(result.rows.items[0].location == .unknown and result.rows.items[1].location == .unknown);
    var entrance = try analyze(.sysv64, "long syscall f(int x)", &.{});
    defer entrance.deinit(a);
    try expect(entrance.model == .syscall and entrance.abi == .unknown and entrance.rows.items[1].location == .unknown);
    var other = try analyze(.unknown, "int f(int x)", &.{});
    defer other.deinit(a);
    try expect(other.rows.items[0].location == .unknown and other.rows.items[1].location == .unknown);
    var complex = try analyze(.arm64, "void f(void (*cb)(int, int), ...)", &.{});
    defer complex.deinit(a);
    try expect(complex.rows.items.len == 1 and complex.rows.items[0].location == .none and complex.note != null);
}

test "调用约定 · 实际函数从参数进入伪代码，从返回指令跳转到汇编后编辑签名" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(sample);
    try support.finish(&state, &t);
    w.navigate(.{ .kind = .assembly, .address = 0x401020 });
    try support.finish(&state, &t);
    try expect(t.shortcut(shortcut));
    try support.finish(&state, &t);
    try expect(w.dialog == .abi_evidence and t.containsText("System V AMD64") and t.hasText("RDI"));
    t.key(.down);
    t.key(.enter);
    t.settle(0.1);
    try expect(t.containsText("参数 1 · RDI") and t.hasText("0x401024"));
    t.key(.enter);
    try support.finish(&state, &t);
    try expect(w.dialog == null and w.current.kind == .pseudocode and w.selected_address == 0x401024);
    try equal("a0", w.source.selected(w.page().?).?.text);
    try expect(t.shortcut(shortcut));
    t.settle(0.1);
    try support.clickTop(&t, "返回");
    try support.clickTop(&t, "返回指令");
    try support.finish(&state, &t);
    try expect(w.dialog == null and w.current.kind == .assembly and w.selected_address == 0x40102d);
    try expect(t.shortcut(shortcut));
    t.settle(0.1);
    try support.clickTop(&t, "编辑签名");
    try expect(w.dialog == .signature and std.mem.find(u8, w.input.text(), "fwd_call(") != null);
    try expect(w.page().?.request.edits.len == 0);
}

test "调用约定 · 窄屏离线从实际缓存的栈帧指令跳转，无编辑入口" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(sample);
    try support.finish(&state, &t);
    w.navigate(.{ .kind = .pseudocode, .address = 0x401020 });
    try support.finish(&state, &t);
    try expect(t.shortcut(shortcut));
    try support.finish(&state, &t);
    w.dismiss(&t.ctx);
    w.offline = true;
    t.settle(0.1);
    try expect(t.shortcut(shortcut));
    t.settle(0.1);
    try expect(w.loading == null and t.containsText("离线缓存") and !t.hasText("编辑签名"));
    try support.clickTop(&t, "栈帧");
    try expect(t.hasText("栈帧线索"));
    // 跳到第二条栈指令，排除只切换视图、仍停在入口的情况。
    t.key(.down);
    t.settle(0.1);
    try support.clickTop(&t, "跳转");
    try expect(w.dialog == null and w.current.kind == .assembly and w.loading == null);
    try expect(w.selected_address == 0x401029);
    const i = w.page().?.instructionAt(w.selected_address).?;
    const ins = w.page().?.instructions[i];
    try expect(std.ascii.eqlIgnoreCase(ins.mnemonic, "add") and std.ascii.eqlIgnoreCase(ins.operands, "rsp,0x8"));
}
