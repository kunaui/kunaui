const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const candidate = @import("virtual_call.zig").candidate;
const State = @import("app.zig").State;
const a = std.testing.allocator;
const expect = std.testing.expect;
const req: kuna.Request = .{ .path = "panel.so", .kind = .assembly, .address = 0x1000 };
const obj_req: kuna.Request = .{ .path = req.path, .kind = .object };
const tables =
    \\{"format":"Elf","arch":"X86_64","imports":[],"exports":[],"sections":[],"symbols":[],"vtables":[
    \\ {"name":"Widget","address":8192,"offset":0,"abi":"Itanium","rtti":12288,"slots":[
    \\  {"address":8192,"target":4224,"name":"Widget::size()"}]},
    \\ {"name":"Panel","address":8232,"offset":0,"abi":"Itanium","rtti":12304,"slots":[
    \\  {"address":8232,"target":4096,"name":"Panel::paint()"},
    \\  {"address":8240,"target":4224,"name":"Widget::size()"},
    \\  {"address":8248,"target":null,"name":"__cxa_pure_virtual"}]}]}
;
const code =
    \\{"instructions":[
    \\ {"address":4096,"bytes":"50","mnemonic":"PUSH","operands":"RAX"},
    \\ {"address":4097,"bytes":"488b07","mnemonic":"MOV","operands":"RAX,qword ptr [RDI]"},
    \\ {"address":4100,"bytes":"ff5008","mnemonic":"CALL","operands":"qword ptr [RAX + 0x8]"}]}
;

test "虚调用 · 离线点击共享实现时选中调用对应的表和槽" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    w.inventory = try kuna.Snapshot.restore(a, .{ .path = req.path, .kind = .functions },
        \\{"functions":[{"address":4096,"name":"Panel::paint()","size":7},{"address":4224,"name":"Widget::size()","size":8}]}
    );
    try w.pages.put(a, .{ .kind = .object, .address = 0 }, try kuna.Snapshot.restore(a, obj_req, tables));
    try w.pages.put(a, .{ .kind = .assembly, .address = req.address }, try kuna.Snapshot.restore(a, req, code));
    w.offline = true;
    w.auto.paused = true;
    w.navigate(.{ .kind = .assembly, .address = req.address });
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1520, .height = 740, .scale = 1 });
    defer t.deinit();
    t.settle(0.25);
    try expect(t.hasText("Widget::size()"));
    try t.clickText("虚调用候选 #1");
    t.settle(0.25);
    try expect(w.dialog == .vtables and t.hasText("C++ 虚函数表"));
    try expect(w.vtables.hits.items[w.vtables.cursor].table == 1 and w.vtables.slot == 1);
    try expect(w.current.address == req.address and w.loading == null);
}

fn ins(address: u64, mnemonic: []const u8, bytes: []const u8, operands: []const u8) kuna.Instruction {
    return .{ .address = address, .mnemonic = mnemonic, .bytes = bytes, .operands = operands };
}

fn lookup(obj: *const kuna.Snapshot, instructions: []const kuna.Instruction) ?kuna.VPosition {
    var page = kuna.Snapshot{ .arena = .init(a), .request = req, .instructions = instructions };
    defer page.arena.deinit();
    page.request.address = instructions[0].address;
    return candidate(obj, &page, instructions.len - 1);
}

test "虚调用 · x64 仅接受唯一入口及完整 this 链，排除位移碰巧相同的回调" {
    const obj = try kuna.Snapshot.restore(a, obj_req, tables);
    defer obj.destroy();
    const load = ins(0x1000, "MOV", "488b07", "RAX,[RDI]");
    const call = ins(0x1003, "CALL", "ff5008", "[RAX+0x8]");
    const pos = lookup(obj, &.{ load, call }).?;
    try expect(pos.table == 1 and pos.slot == 1);
    try expect(lookup(obj, &.{ins(0x1000, "CALL", "ff5008", "[RAX+0x8]")}) == null);
    try expect(lookup(obj, &.{ ins(0x1000, "MOV", "488b01", "RAX,[RCX]"), call }) == null);
    try expect(lookup(obj, &.{ ins(0x1080, "MOV", "488b07", "RAX,[RDI]"), ins(0x1083, "CALL", "ff5008", "[RAX+8]") }) == null);
    try expect(lookup(obj, &.{ ins(0x1040, "MOV", "488b07", "RAX,[RDI]"), ins(0x1043, "CALL", "ff5008", "[RAX+8]") }) == null);
    try expect(lookup(obj, &.{ load, ins(0x1004, "CALL", "ff5008", "[RAX+8]") }) == null);
    try expect(lookup(obj, &.{ load, ins(0x1003, "CALL", "ff5108", "[RCX+8]") }) == null);
    try expect(lookup(obj, &.{ load, ins(0x1003, "CALL", "ff5004", "[RAX+4]") }) == null);
    try expect(lookup(obj, &.{ load, ins(0x1003, "CALL", "ff5010", "[RAX+16]") }) == null);
    try expect(lookup(obj, &.{ load, ins(0x1003, "CALL", "ff5018", "[RAX+24]") }) == null);
    try expect(lookup(obj, &.{ load, ins(0x1003, "MOV", "488b4008", "RAX,[RAX+8]"), ins(0x1007, "CALL", "ffd0", "RAX") }).?.slot == 1);
    try expect(lookup(obj, &.{ load, ins(0x1003, "XOR", "31ff", "EDI,EDI"), ins(0x1005, "CALL", "ff5008", "[RAX+8]") }) == null);
    const page = try kuna.Snapshot.restore(a, req,
        \\{"instructions":[{"address":4096,"bytes":"488b07","mnemonic":"MOV","operands":"RAX,[RDI]"},
        \\ {"address":4099,"bytes":"ff5008","mnemonic":"CALL","operands":"[RAX+8]"},
        \\ {"address":4102,"bytes":"ebfb","mnemonic":"JMP","operands":"0x1003"}]}
    );
    defer page.destroy();
    try expect(candidate(obj, page, 1) == null);
}

test "虚调用 · x64 RIP 相对地址只命中实际槽，排除 RTTI、函数地址和错位" {
    const obj = try kuna.Snapshot.restore(a, obj_req, tables);
    defer obj.destroy();
    const pos = lookup(obj, &.{ins(0x3000, "CALL", "ff152af0ffff", "[0x2030]")}).?;
    try expect(pos.table == 1 and pos.slot == 1);
    try expect(lookup(obj, &.{ins(0x3000, "CALL", "ff152bf0ffff", "[0x2031]")}) == null);
    try expect(lookup(obj, &.{ins(0x3000, "CALL", "ff15faffffff", "[0x3000]")}) == null);
    try expect(lookup(obj, &.{ins(0x3000, "CALL", "ff157ae0ffff", "[0x1080]")}) == null);
    try expect(lookup(obj, &.{ins(0x3000, "CALL", "e82bf0ffff", "0x2030")}) == null);
}

test "虚调用 · AArch64 验证 X0、加载宽度、槽寄存器与尾调" {
    const obj = try kuna.Snapshot.restore(a, obj_req, tables);
    defer obj.destroy();
    obj.object.?.arch = "Aarch64";
    const save = ins(0x1000, "STP", "fd7bbfa9", "X29,X30,[SP,#-16]!");
    const load = ins(0x1004, "LDR", "080040f9", "X8,[X0]");
    const method = ins(0x1008, "LDR", "090540f9", "X9,[X8,#8]");
    const call = ins(0x100c, "BLR", "20013fd6", "X9");
    try expect(lookup(obj, &.{ save, load, method, call }).?.slot == 1);
    try expect(lookup(obj, &.{ save, load, method, ins(0x100c, "BR", "20011fd6", "X9") }).?.table == 1);
    try expect(lookup(obj, &.{ save, load, method, ins(0x100c, "BLR", "00013fd6", "X8") }) == null);
    try expect(lookup(obj, &.{ save, ins(0x1004, "LDR", "280040f9", "X8,[X1]"), method, call }) == null);
    try expect(lookup(obj, &.{ save, load, ins(0x1008, "LDR", "090940b9", "W9,[X8,#8]"), call }) == null);
    try expect(lookup(obj, &.{ save, load, ins(0x1008, "LDR", "000540f9", "X0,[X8,#8]"), ins(0x100c, "BLR", "00003fd6", "X0") }) == null);
}

test "虚调用 · MSVC x86 按四字节槽和 ECX 识别，x64 使用 RCX" {
    const obj = try kuna.Snapshot.restore(a, obj_req,
        \\{"format":"Pe","arch":"I386","imports":[],"exports":[],"sections":[],"symbols":[],"vtables":[
        \\ {"name":"Panel","address":8192,"offset":0,"abi":"MSVC","rtti":12288,"slots":[
        \\  {"address":8192,"target":4096,"name":"paint()"},{"address":8196,"target":4224,"name":"size()"}]}]}
    );
    defer obj.destroy();
    try expect(lookup(obj, &.{ ins(0x1000, "MOV", "8b01", "EAX,[ECX]"), ins(0x1002, "JMP", "ff6004", "[EAX+4]") }).?.slot == 1);
    try expect(lookup(obj, &.{ins(0x1800, "CALL", "ff1504200000", "[0x2004]")}).?.slot == 1);
    obj.object.?.arch = "X86_64";
    try expect(lookup(obj, &.{ ins(0x1000, "MOV", "488b01", "RAX,[RCX]"), ins(0x1003, "CALL", "ff10", "[RAX]") }).?.slot == 0);
    try expect(lookup(obj, &.{ ins(0x1000, "MOV", "488b07", "RAX,[RDI]"), ins(0x1003, "CALL", "ff10", "[RAX]") }) == null);
    try expect(lookup(obj, &.{ ins(0x1000, "MOV", "488b01", "RAX,[RCX]"), ins(0x1003, "CALL", "ff5008", "[RAX+8]") }) == null);
}
