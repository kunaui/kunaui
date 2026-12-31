const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const kuna = @import("kuna.zig");
const support = @import("test_support.zig");
const scan = @import("indirect_scan.zig");
const Target = @import("convention.zig").Target;
const a = std.testing.allocator;
const expect = std.testing.expect;
const fixtures = @import("config").root ++ "/tests/fixtures/";

fn show(state: *State, t: *ui.Tester) !void {
    const w = &state.workspace;
    try support.finish(state, t);
    w.openDialog(.indirect);
    try support.finish(state, t);
    try expect(w.dialog == .indirect);
}

test "间接调用 · ELF 导入槽指向数据，写入过的槽不沿用初始绑定" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 760, .scale = 1 });
    defer t.deinit();
    w.open(fixtures ++ "got-slot-binding/binding_x86_64.so");
    try support.finish(&state, &t);
    w.openAt(0x401020, .assembly);
    try support.finish(&state, &t);
    try expect(t.shortcut(.{ .key = 'i', .ctrl = true, .shift = true }));
    try support.finish(&state, &t);
    try expect(w.dialog == .indirect);
    try expect(t.hasText("exit") and t.containsText("导入槽 0x402fe0") and !t.hasText("跳转目标"));
    try support.clickTop(&t, "查看槽位");
    try support.finish(&state, &t);
    try expect(w.current.kind == .hex and w.current.data_only and w.current.address == 0x402fe0);
    w.openAt(0x40104e, .assembly);
    try show(&state, &t);
    try expect(t.hasText("未知 · 槽已写入") and w.indirect.known == 0);
    try support.clickTop(&t, "跳转调用点");
    try support.finish(&state, &t);
    try expect(w.dialog == null and w.selected_address == 0x401060);
}

test "间接调用 · 窄屏 JNI 回调不能仅用 X8 或槽位偏移推定目标" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    w.open(fixtures ++ "android-jni/aarch64-linux-android.so");
    try support.finish(&state, &t);
    w.openAt(0x47f0, .assembly);
    try show(&state, &t);
    try expect(t.hasText("未知 3") and !t.hasText("跳转目标") and !t.hasText("查看槽位"));
    t.key(.down);
    t.key(.enter);
    try support.finish(&state, &t);
    try expect(w.current.address == 0x47f0 and w.selected_address == 0x483c and w.dialog == null);
}

const req: kuna.Request = .{ .path = "offline.so", .address = 0x1000, .kind = .assembly };
const obj =
    \\{"format":"Elf","arch":"X86_64","imports":[
    \\ {"address":8256,"name":"run","detail":"libA","size":8,"code":false},
    \\ {"address":8256,"name":"stop","detail":"libB","size":8,"code":false}],
    \\ "exports":[],"sections":[],"symbols":[],"vtables":[
    \\ {"name":"Widget","address":8240,"offset":0,"abi":"Itanium","rtti":12288,"slots":[
    \\ {"address":8240,"target":4224,"name":"Widget::size()"}]}]}
;
const code =
    \\{"instructions":[
    \\ {"address":4096,"bytes":"488d0579000000","mnemonic":"LEA","operands":"RAX,[0x1080]"},
    \\ {"address":4103,"bytes":"ffd0","mnemonic":"CALL","operands":"RAX"},
    \\ {"address":4105,"bytes":"ff1521100000","mnemonic":"CALL","operands":"qword ptr [0x2030]"},
    \\ {"address":4111,"bytes":"ff152b100000","mnemonic":"CALL","operands":"qword ptr [0x2040]"},
    \\ {"address":4117,"bytes":"e866000000","mnemonic":"CALL","operands":"0x1080"},
    \\ {"address":4122,"bytes":"ffe0","mnemonic":"JMP","operands":"RAX"}]}
;

fn offline(state: *State, body: []const u8) !void {
    const w = &state.workspace;
    w.inventory = try kuna.Snapshot.restore(a, .{ .path = req.path, .kind = .functions },
        \\{"functions":[{"address":4096,"name":"caller","size":64},{"address":4224,"name":"callback","size":1}]}
    );
    try w.pages.put(a, .{ .kind = .object, .address = 0 }, try kuna.Snapshot.restore(a, .{ .path = req.path, .kind = .object }, obj));
    try w.pages.put(a, .{ .kind = .assembly, .address = 4096 }, try kuna.Snapshot.restore(a, req, body));
    w.auto.paused = true;
    w.offline = true;
    w.openAt(req.address, .assembly);
}

test "间接调用 · 虚表槽和寄存器入口可区分，同址多重导入不能任选其一" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    try offline(&state, code);
    try w.pages.put(a, .{ .kind = .assembly, .address = 4224 }, try kuna.Snapshot.restore(a, .{ .path = req.path, .address = 4224, .kind = .assembly },
        \\{"instructions":[{"address":4224,"bytes":"c3","mnemonic":"RET","operands":""}]}
    ));
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1100, .height = 720, .scale = 1 });
    defer t.deinit();
    try show(&state, &t);
    try expect(t.hasText("全部 3") and t.hasText("有候选 2") and t.containsText("寄存器值 0x1080"));
    try support.clickTop(&t, "未知 1");
    try expect(t.hasText("未知 · 冲突") and !t.hasText("跳转目标"));
    try support.clickTop(&t, "查看槽位");
    try expect(w.dialog == .indirect and t.containsText("离线数据库未缓存"));
    try support.clickTop(&t, "有候选 2");
    try expect(t.hasText("函数入口") and t.hasText("虚表槽"));
    t.key(.down);
    t.settle(0.1);
    try expect(t.containsText("#0 · 0x2030 → 0x1080"));
    try support.clickTop(&t, "跳转目标");
    try support.finish(&state, &t);
    try expect(w.dialog == null and w.current.kind == .assembly and w.current.address == 4224);
}

test "间接调用 · ARM 页地址加偏移加载虚表槽，离线缺少目标仍可返回调用点" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    try offline(&state,
        \\{"instructions":[
        \\ {"address":4096,"bytes":"080000b0","mnemonic":"adrp","operands":"x8, 0x2000"},
        \\ {"address":4100,"bytes":"091940f9","mnemonic":"ldr","operands":"x9, [x8, #0x30]"},
        \\ {"address":4104,"bytes":"20013fd6","mnemonic":"blr","operands":"x9"}]}
    );
    w.cached(.object).?.object.?.arch = "Aarch64";
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    try show(&state, &t);
    try expect(t.hasText("虚表槽") and t.hasText("Widget::size()"));
    try support.clickTop(&t, "跳转目标");
    try expect(w.dialog == .indirect and w.current.address == 4096);
    try support.clickTop(&t, "跳转调用点");
    try support.finish(&state, &t);
    try expect(w.selected_address == 4104 and w.dialog == null);
}

fn ins(address: u64, mnemonic: []const u8, bytes: []const u8) kuna.Instruction {
    return .{ .address = address, .bytes = bytes, .mnemonic = mnemonic, .operands = "" };
}

fn trace(target: Target, instructions: []const kuna.Instruction) ?scan.Call {
    const page = kuna.Snapshot{ .arena = .init(a), .request = req, .instructions = instructions };
    return scan.trace(&page, target, instructions.len - 1, 0);
}

test "间接调用 · 寄存器复制、负位移、写覆盖、指令间断和分支合流" {
    const load = ins(0x3000, "MOV", "488b0529f0ffff");
    const move = ins(0x3007, "MOV", "4989c2");
    const call = ins(0x300a, "CALL", "41ffd2");
    const value = trace(.sysv64, &.{ load, move, call }).?.value.?;
    try expect(value.loaded and value.address == 0x2030);
    try expect(trace(.sysv64, &.{ load, ins(0x3007, "XOR", "4531d2"), call }).?.value == null);
    try expect(trace(.sysv64, &.{ load, ins(0x3008, "CALL", "ffd0") }).?.value == null);
    try expect(trace(.sysv64, &.{ load, ins(0x3007, "CALL", "ff10") }).?.value == null);
    try expect(trace(.sysv64, &.{ins(0x3000, "CALL", "64ff152af0ffff")}).?.value == null);
    try expect(trace(.sysv64, &.{ins(0x3000, "CALL", "e82bf0ffff")}) == null);
    const page = try kuna.Snapshot.restore(a, req,
        \\{"instructions":[{"address":4096,"bytes":"7407","mnemonic":"JZ","operands":"0x1009"},
        \\ {"address":4098,"bytes":"488d0577000000","mnemonic":"LEA","operands":"RAX,[0x1080]"},
        \\ {"address":4105,"bytes":"ffd0","mnemonic":"CALL","operands":"RAX"}]}
    );
    defer page.destroy();
    try expect(scan.trace(page, .sysv64, 2, 0).?.value == null);
}

test "间接调用 · ADRP 加 ADD 得到函数地址，错误寄存器或窄加载不沿用旧值" {
    const base = ins(4096, "adrp", "08000090");
    const add = ins(4100, "add", "09010291");
    const call = ins(4104, "blr", "20013fd6");
    const v = trace(.arm64, &.{ base, add, call }).?.value.?;
    try expect(v.address == 0x1080 and !v.loaded);
    try expect(trace(.arm64, &.{ base, ins(4100, "ldr", "091940b9"), call }).?.value == null);
    try expect(trace(.arm64, &.{ base, add, ins(4104, "blr", "40013fd6") }).?.value == null);
    try expect(trace(.arm64, &.{ base, add, ins(4104, "bl", "00000094") }) == null);
}
