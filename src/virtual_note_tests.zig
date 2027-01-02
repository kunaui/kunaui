const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const State = @import("app.zig").State;
const W = @import("workspace.zig").Workspace;
const support = @import("test_support.zig");
const a = std.testing.allocator;
const expect = std.testing.expect;
const path = "panel.so";
const tables =
    \\{"format":"Elf","arch":"X86_64","imports":[{"address":8248,"name":"conflict","detail":"libA","size":8,"code":false}],
    \\ "exports":[],"sections":[],"symbols":[],"vtables":[
    \\ {"name":"Base","address":8192,"offset":0,"abi":"Itanium","rtti":12288,"slots":[
    \\  {"address":8192,"target":4224,"name":"Base::size()"}]},
    \\ {"name":"Panel","address":8232,"offset":0,"abi":"Itanium","rtti":12304,"slots":[
    \\  {"address":8232,"target":4096,"name":"Panel::paint()"},
    \\  {"address":8240,"target":4224,"name":"Base::size()"},
    \\  {"address":8248,"target":4256,"name":"Panel::draw()"}]}]}
;
const listing =
    \\{"instructions":[
    \\ {"address":4096,"bytes":"488b0529100000","mnemonic":"MOV","operands":"RAX,[0x2030]"},
    \\ {"address":4103,"bytes":"ffd0","mnemonic":"CALL","operands":"RAX"},
    \\ {"address":4105,"bytes":"ff15f10f0000","mnemonic":"CALL","operands":"[0x2000]"}]}
;
const mapped =
    \\{"functions":[{"code":"void paint()\n{\n  load();\n  first();\n  both();\n  inside();\n}","line_mappings":[
    \\ {"line_number":3,"addresses":[4096]},
    \\ {"line_number":4,"addresses":[4096,4103]},
    \\ {"line_number":4,"addresses":[4103]},
    \\ {"line_number":5,"addresses":[4105,4103]},
    \\ {"line_number":6,"addresses":[4104]}]}]}
;

fn put(w: *W, kind: kuna.Kind, body: []const u8) !void {
    const addr: u64 = if (kind == .object) 0 else 4096;
    const page = try kuna.Snapshot.restore(a, .{ .path = path, .kind = kind, .address = addr }, body);
    errdefer page.destroy();
    const entry = try w.pages.getOrPut(a, .{ .kind = kind, .address = addr });
    if (entry.found_existing) entry.value_ptr.*.destroy();
    entry.value_ptr.* = page;
}

fn offline(w: *W, asm_text: []const u8, code: []const u8) !void {
    w.inventory = try kuna.Snapshot.restore(a, .{ .path = path, .kind = .functions },
        \\{"functions":[{"address":4096,"name":"paint","size":64},{"address":4224,"name":"size","size":8}]}
    );
    try put(w, .object, tables);
    try put(w, .assembly, asm_text);
    try put(w, .pseudocode, code);
    w.auto.paused = true;
    w.offline = true;
    w.openAt(4096, .pseudocode);
}

test "虚调用注释 · 精确映射寄存器调用，保留手写注释并定位共享实现所在的槽" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    try offline(w, listing, mapped);
    w.book.put(a, .{ .address = 4103, .owner = 4096, .comment = "检查大小" });
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1520, .height = 760, .scale = 1 });
    defer t.deinit();
    t.settle(0.25);
    const notes = w.indirect.annotations(w, w.page().?).?;
    try expect(notes.at(w, 2) == null and notes.at(w, 4) == null and notes.at(w, 5) == null);
    try expect(notes.at(w, 3).?.site == 4103);
    try expect(t.containsText("检查大小") and t.hasText("Base::size()") and !t.hasText("虚调用候选 #0"));
    w.book.put(a, .{ .address = 4224, .owner = 4224, .alias = "measure" });
    t.frame();
    t.settle(0.15);
    try expect(t.hasText("measure"));
    try t.clickText("虚调用候选 #1");
    t.settle(0.2);
    try expect(w.dialog == .vtables and w.vtables.hits.items[w.vtables.cursor].table == 1 and w.vtables.slot == 1);
    t.key(.escape);
    w.switchTo(.assembly);
    t.settle(0.2);
    try expect(t.hasText("虚调用候选 #1") and t.hasText("虚调用候选 #0"));
    try t.clickText("虚调用候选 #0");
    t.settle(0.2);
    try expect(w.dialog == .vtables and w.vtables.hits.items[w.vtables.cursor].table == 0 and w.vtables.slot == 0);
    try expect(w.loading == null and w.current.address == 4096);
}

test "虚调用注释 · 取址与调用共用地址时只标注真正调用的行" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    try offline(w, listing,
        \\{"functions":[{"code":"p = *v;\n(*p)();","line_mappings":[{"line_number":1,"addresses":[4103]},{"line_number":2,"addresses":[4103]}],
        \\ "tokens":[{"kind":"variable","text":"p","address":4103},{"kind":"operator","text":" = *"},{"kind":"variable","text":"v"},{"kind":"punctuation","text":";"},
        \\ {"kind":"newline","text":"\n"},{"kind":"punctuation","text":"("},{"kind":"operator","text":"*","address":4103},{"kind":"variable","text":"p","address":4103},
        \\ {"kind":"punctuation","text":")"},{"kind":"punctuation","text":"("},{"kind":"punctuation","text":");"}]}]}
    );
    const notes = w.indirect.annotations(w, w.page().?).?;
    try expect(notes.at(w, 0) == null and notes.at(w, 1).?.site == 4103);
}

test "虚调用注释 · 伪代码替换、数据重定义与汇编替换后不显示旧结果" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    try offline(w, listing, mapped);
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1260, .height = 740, .scale = 1 });
    defer t.deinit();
    t.settle(0.2);
    try expect(t.hasText("虚调用候选 #1"));
    try put(w, .pseudocode,
        \\{"functions":[{"code":"void paint()\n{\n  second();\n}","line_mappings":[{"line_number":3,"addresses":[4105]}]}]}
    );
    t.frame();
    t.settle(0.1);
    try expect(t.hasText("虚调用候选 #0") and !t.hasText("虚调用候选 #1"));
    try put(w, .hex,
        \\{"start":4105,"hex":"ff15f10f0000"}
    );
    try w.data_defs.restore(a, &.{.{ .page = 4096, .address = 4106, .kind = .u8, .count = 1, .endian = .little }}, &w.pages);
    t.frame();
    try expect(!t.containsText("虚调用候选"));
    w.data_defs.remove(4106);
    t.frame();
    try expect(t.hasText("虚调用候选 #0"));
    try put(w, .assembly,
        \\{"instructions":[{"address":4105,"bytes":"ffd0","mnemonic":"CALL","operands":"RAX"}]}
    );
    t.frame();
    try expect(!t.containsText("虚调用候选") and w.loading == null);
}

test "虚调用注释 · 直接槽被覆盖或同时存在导入绑定时两种视图均隐藏" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    try offline(w,
        \\{"instructions":[
        \\ {"address":4096,"bytes":"48890529100000","mnemonic":"MOV","operands":"[0x2030],RAX"},
        \\ {"address":4103,"bytes":"ff1523100000","mnemonic":"CALL","operands":"[0x2030]"},
        \\ {"address":4109,"bytes":"ff1525100000","mnemonic":"CALL","operands":"[0x2038]"}]}
    ,
        \\{"functions":[{"code":"changed();\nconflict();","line_mappings":[{"line_number":1,"addresses":[4103]},{"line_number":2,"addresses":[4109]}]}]}
    );
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 740, .scale = 1 });
    defer t.deinit();
    t.settle(0.2);
    try expect(!t.containsText("虚调用候选"));
    w.switchTo(.assembly);
    t.settle(0.15);
    try expect(!t.containsText("虚调用候选"));
    w.openDialog(.indirect);
    t.settle(0.2);
    try expect(t.hasText("未知 · 槽已写入") and t.hasText("未知 · 冲突") and !t.hasText("跳转目标"));
}

test "虚调用注释 · AArch64 保留 this 链尾调，补丁覆盖追踪起点后停止标注" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    try offline(w,
        \\{"instructions":[
        \\ {"address":4096,"bytes":"080040f9","mnemonic":"ldr","operands":"x8,[x0]"},
        \\ {"address":4100,"bytes":"090540f9","mnemonic":"ldr","operands":"x9,[x8,#8]"},
        \\ {"address":4104,"bytes":"20011fd6","mnemonic":"br","operands":"x9"}]}
    ,
        \\{"functions":[{"code":"return next();","line_mappings":[{"line_number":1,"addresses":[4104]}]}]}
    );
    w.cached(.object).?.object.?.arch = "Aarch64";
    const note = w.indirect.annotations(w, w.page().?).?.at(w, 0).?;
    try expect(note.site == 4104 and note.pos.table == 1 and note.pos.slot == 1);
    try w.arm_edit.patches.restore(a, &.{.{ .address = 4096, .offset = 0, .before = .{ 8, 0, 64, 249 }, .after = .{ 31, 32, 3, 213 }, .text = "nop" }}, 4);
    const patched = w.cached(.assembly).?;
    try expect(std.mem.eql(u8, patched.instructions[0].mnemonic, "nop"));
    // The patched listing no longer has a receiver load, so no method is inferred.
    try expect(w.indirect.annotations(w, w.page().?) == null);
    try expect(w.indirect.annotations(w, patched) == null);
}

test "虚调用注释 · ELF 单独打开伪代码自动取得汇编，未知接收者不凭偏移猜表" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1240, .height = 760, .scale = 1 });
    defer t.deinit();
    w.open(@import("config").root ++ "/decompiler/crates/kuna-analysis/tests/fixtures/itaniumrtti_x86_64.so");
    try support.finish(&state, &t);
    w.auto.paused = true;
    w.openAt(0x11ea, .pseudocode);
    try support.finish(&state, &t);
    const code = w.page().?;
    const page = w.cached(.assembly) orelse return error.MissingAssembly;
    try expect(code.sourceLine(0x1241) != null and page.instructionAt(0x1241) != null);
    try expect(w.current.kind == .pseudocode and !t.containsText("虚调用候选"));
}
