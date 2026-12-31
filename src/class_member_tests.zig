const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const State = @import("app.zig").State;
const W = @import("workspace.zig").Workspace;
const expect = std.testing.expect;
const a = std.testing.allocator;
const path = "meter.so";

const obj =
    \\{"format":"Elf","arch":"X86_64","imports":[{"address":4160,"name":"external","size":8,"detail":"function","code":true}],"exports":[],"sections":[],"symbols":[],"vtable_revision":2,"vtables":[
    \\ {"name":"Meter","address":8192,"abi":"Itanium","offset":0,"type_id":12288,"rtti":12288,
    \\  "bases":[{"name":"Counter","rtti":12200,"offset":0,"virtual":false},{"name":"Shared","rtti":12300,"offset":32,"virtual":true}],
    \\  "slots":[{"address":8192,"target":4096,"name":"get()"},{"address":8200,"target":4096,"name":"alias()"},{"address":8208,"target":4160,"name":"external"}]},
    \\ {"name":"Meter","address":8240,"abi":"Itanium","offset":-16,"type_id":12288,"rtti":12288,"slots":[{"address":8240,"target":4128,"name":"set(int)"}]},
    \\ {"name":"Meter","address":8264,"abi":"Itanium","offset":0,"type_id":12320,"rtti":12320,"slots":[{"address":8264,"target":4200,"name":"other()"}]}]}
;
const getter =
    \\{"instructions":[{"address":4096,"mnemonic":"ENDBR64","operands":"","bytes":"f30f1efa"},
    \\ {"address":4100,"mnemonic":"MOV","operands":"EAX,dword ptr [RDI + 0x8]","bytes":"8b4708"},
    \\ {"address":4103,"mnemonic":"MOVZX","operands":"ECX,byte ptr [RDI + 0xa]","bytes":"0fb64f0a"},
    \\ {"address":4107,"mnemonic":"CALL","operands":"0x1020","bytes":"e810000000"},
    \\ {"address":4112,"mnemonic":"MOV","operands":"EAX,dword ptr [RDI + 0x30]","bytes":"8b4730"}]}
;
const setter =
    \\{"instructions":[{"address":4128,"mnemonic":"MOV","operands":"dword ptr [RDI + 0x8],0x1","bytes":"c7470801000000"},
    \\ {"address":4135,"mnemonic":"MOV","operands":"RDI,qword ptr [RDI + 0x10]","bytes":"488b7f10"},
    \\ {"address":4139,"mnemonic":"MOV","operands":"ECX,dword ptr [RDI + 0x30]","bytes":"8b4f30"}]}
;
const code =
    \\{"functions":[{"code":"int get(Meter *a0, Meter *a1) {\nreturn a0->value + a1->other + a0[1]->other;\n}","line_mappings":[{"line_number":2,"addresses":[4100]}],"tokens":[
    \\ {"text":"int get(","kind":"text"},{"text":"Meter *","kind":"type"},{"text":"a0","kind":"parameter","decl":"parameter"},
    \\ {"text":", ","kind":"text"},{"text":"Meter *","kind":"type"},{"text":"a1","kind":"parameter","decl":"parameter"},
    \\ {"text":") {","kind":"text"},{"text":"\n","kind":"newline"},{"text":"return ","kind":"text"},
    \\ {"text":"a0","kind":"parameter"},{"text":"->","kind":"operator"},{"text":"value","kind":"field","address":4100},
    \\ {"text":" + ","kind":"text"},{"text":"a1","kind":"parameter"},{"text":"->","kind":"operator"},{"text":"other","kind":"field","address":4100},
    \\ {"text":" + ","kind":"text"},{"text":"a0","kind":"parameter"},{"text":"[","kind":"operator"},{"text":"1","kind":"constant"},
    \\ {"text":"]","kind":"operator"},{"text":"->","kind":"operator"},{"text":"other","kind":"field","address":4100},
    \\ {"text":";","kind":"text"},{"text":"\n","kind":"newline"},{"text":"}","kind":"text"}]}]}
;

fn cache(w: *W, kind: kuna.Kind, addr: u64, data: []const u8) !void {
    const p = try kuna.Snapshot.restore(a, .{ .path = path, .kind = kind, .address = addr }, data);
    errdefer p.destroy();
    if (try w.pages.fetchPut(a, .{ .kind = kind, .address = addr }, p)) |old| old.value.destroy();
}

fn init(w: *W, object: []const u8) !void {
    w.inventory = try kuna.Snapshot.restore(a, .{ .path = path, .kind = .functions },
        \\{"functions":[{"address":4096,"name":"get","size":24},{"address":4128,"name":"set","size":16},{"address":4160,"name":"external","size":8}]}
    );
    try cache(w, .object, 0, object);
    w.offline = true;
    w.auto.paused = true;
    w.navigate(.{ .kind = .object, .address = 0 });
}

fn show(state: *State, t: *ui.Tester, width: u16) !void {
    try t.init(a, .init(state, State.view), .{ .width = width, .height = 680, .scale = 1 });
    errdefer t.deinit();
    t.settle(0.15);
    try expect(t.shortcut(.{ .key = ui.Shortcut.f(8), .shift = true }));
    t.settle(0.15);
    try t.clickText("成员");
    t.settle(0.15);
}

test "C++ 成员 · 主次表统一偏移，保留重叠读写，排除同名类、导入和失效的 this" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    try init(w, obj);
    try cache(w, .assembly, 4096, getter);
    try cache(w, .assembly, 4128, setter);
    try cache(w, .assembly, 4160,
        \\{"instructions":[{"address":4160,"mnemonic":"MOV","operands":"EAX,[RDI + 0x40]","bytes":"8b4740"}]}
    );
    const s = &w.vtables.members;
    const tables = w.cached(.object).?.object.?.vtables.?;
    try s.select(w, tables, 1);
    const rows = s.rows.items;
    try expect(rows.len == 8 and s.accesses == 4 and s.cached == 2);
    try expect(rows[0].kind == .base and rows[0].offset == 0 and rows[0].width == null);
    try expect(rows[1].kind == .vptr and rows[1].offset == 0 and rows[1].width == 8);
    try expect(rows[2].kind == .read and rows[2].offset == 8 and rows[2].width == 4 and rows[2].overlap and rows[2].shared);
    try expect(rows[3].offset == 10 and rows[3].width == 1 and rows[3].overlap);
    try expect(rows[4].kind == .vptr and rows[4].offset == 16);
    try expect(rows[5].kind == .write and rows[5].offset == 24 and rows[5].width == 4);
    try expect(rows[6].kind == .read and rows[6].offset == 32 and rows[6].width == 8);
    try expect(rows[7].kind == .base and rows[7].offset == null);
    try s.select(w, tables, 2);
    try expect(s.rows.items.len == 1 and s.accesses == 0);
}

test "C++ 成员 · 窄屏离线缺页提示，缓存更新后键盘返回准确指令" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    try init(w, obj);
    var t: ui.Tester = undefined;
    try show(&state, &t, 390);
    defer t.deinit();
    try expect(t.hasText("暂无方法缓存") and t.hasText("虚基类") and t.hasText("偏移未知"));
    t.key(.enter);
    t.settle(0.15);
    try expect(t.hasText("离线 · 目标未缓存") and w.loading == null);
    try cache(w, .assembly, 4096, getter);
    t.key(.down);
    t.key(.down);
    t.settle(0.15);
    try expect(t.hasText("2 处访问") and t.hasText("共享") and t.hasText("重叠"));
    t.key(.enter);
    t.settle(0.15);
    try expect(w.dialog == null and w.current.kind == .assembly and w.current.address == 4096);
    try expect(w.selected_address == 4100 and w.current.symbol == 0 and w.loading == null);
}

test "C++ 成员 · 类型推算只采纳首参数的直接字段，点击恢复标记" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    try init(w, obj);
    w.types.text = try a.dupe(u8, "struct Meter { void *vptr; int value; int other; };");
    try cache(w, .pseudocode, 4096, code);
    var t: ui.Tester = undefined;
    try show(&state, &t, 1200);
    defer t.deinit();
    try expect(t.hasText("1 处访问") and t.containsText("Meter.value") and !t.containsText("Meter.other"));
    try expect(t.hasText("+0x8") and t.hasText("4 B"));
    try t.clickText("伪代码 · 类型推算");
    t.settle(0.2);
    try expect(w.dialog == null and w.current.kind == .pseudocode and w.selected_address == 4100);
    try expect(w.panels.code_line == 1 and w.source.token == w.page().?.index.members[0].token);
}

test "C++ 成员 · ARM64 宽度与寄存器覆盖，更新同地址快照后清除旧证据" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    try init(w,
        \\{"format":"MachO","arch":"Aarch64","imports":[],"exports":[],"sections":[],"symbols":[],"vtable_revision":2,"vtables":[
        \\ {"name":"Meter","address":8192,"abi":"Itanium","offset":0,"rtti":null,"slots":[{"address":8192,"target":4096,"name":"get"}]}]}
    );
    try cache(w, .assembly, 4096,
        \\{"instructions":[{"address":4096,"mnemonic":"STRB","operands":"W1,[X0,#0xc]","bytes":"01300039"},
        \\ {"address":4100,"mnemonic":"LDR","operands":"W0,[X0,#8]","bytes":"000840b9"},
        \\ {"address":4104,"mnemonic":"LDR","operands":"X0,[X0,#0x20]","bytes":"001040f9"}]}
    );
    const tables = w.cached(.object).?.object.?.vtables.?;
    const s = &w.vtables.members;
    try s.select(w, tables, 0);
    try expect(s.accesses == 2 and s.rows.items[1].kind == .read and s.rows.items[1].offset == 8 and s.rows.items[1].width == 4);
    try expect(s.rows.items[2].kind == .write and s.rows.items[2].offset == 12 and s.rows.items[2].width == 1);
    try cache(w, .assembly, 4096,
        \\{"instructions":[{"address":4096,"mnemonic":"LDR","operands":"W0,[X1,#8]","bytes":"200840b9"}]}
    );
    try s.select(w, tables, 0);
    try expect(s.accesses == 0 and s.rows.items.len == 1);
}

test "C++ 成员 · 优化后的成对加载与算术内存操作数标明两个偏移" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    try init(w, obj);
    const object = &w.cached(.object).?.object.?;
    const tables = object.vtables.?;
    const s = &w.vtables.members;
    try cache(w, .assembly, 4096,
        \\{"instructions":[{"address":4096,"mnemonic":"MOV","operands":"EAX,[RDI+12]","bytes":"8b470c"},
        \\ {"address":4099,"mnemonic":"ADD","operands":"EAX,[RDI+8]","bytes":"034708"}]}
    );
    try s.select(w, tables, 0);
    try expect(s.accesses == 2 and s.rows.items[2].offset == 8 and s.rows.items[2].index == 1 and s.rows.items[3].offset == 12);
    object.arch = "Aarch64";
    try cache(w, .assembly, 4096,
        \\{"instructions":[{"address":4096,"mnemonic":"LDP","operands":"W8,W9,[X0,#8]","bytes":"08244129"},
        \\ {"address":4100,"mnemonic":"LDP","operands":"W8,W9,[X0,#-8]","bytes":"08247f29"}]}
    );
    try s.select(w, tables, 0);
    try expect(s.accesses == 2 and s.rows.items[2].offset == 8 and s.rows.items[3].offset == 12);
    try expect(s.rows.items[2].width == 4 and s.rows.items[3].index == 0 and !s.rows.items[3].overlap);
}
