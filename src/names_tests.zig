const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const kuna = @import("kuna.zig");
const support = @import("test_support.zig");
const click = support.clickTop;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const a = std.testing.allocator;
const io = std.testing.io;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";

fn show(state: *State, t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .key = ui.Shortcut.f(5), .shift = true }));
    try support.finish(state, t);
    try expect(state.workspace.dialog == .names);
}

fn query(t: *ui.Tester, text: []const u8) !void {
    try expect(t.shortcut(.{ .ctrl = true, .key = 'f' }));
    t.settle(0.1);
    t.typeText(text);
    t.settle(0.12);
}

fn copy(t: *ui.Tester, name: []const u8) !void {
    try expect(t.shortcut(.{ .ctrl = true, .key = 'c' }));
    try equal(name, t.clipboard.items);
}

fn submit(t: *ui.Tester, name: []const u8) void {
    t.typeText(name);
    t.key(.enter);
    t.settle(0.15);
}

test "名称窗口 · ELF 去重、按原名定位、全局改名不污染当前函数" {
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(sample);
    try support.finish(&state, &t);
    try expect(w.jump("joined"));
    try support.finish(&state, &t);
    try show(&state, &t);
    try expect(t.hasText("当前"));
    try copy(&t, "joined");
    try query(&t, "0X00002000");
    try expect(w.names.hits.items.len == 1 and t.hasText("message"));
    t.key(.down);
    t.typeText("n");
    t.settle(0.12);
    try expect(t.hasText("重命名全局变量"));
    try equal("message", w.names.name.text());
    submit(&t, "joined");
    try expect(w.dialog_error != null and w.book.at(0x2000).alias.len == 0);
    t.key(.escape);
    t.settle(0.1);
    try expect(w.dialog == .names and !w.names.editing);
    try click(&t, "重命名");
    submit(&t, "status_text");
    try expect(w.current.address == 0x1000 and w.book.at(0x1000).alias.len == 0);
    try expect(w.book.at(0x2000).data and w.book.dirty);
    try equal("status_text", w.book.at(0x2000).alias);
    try query(&t, "MeSSage");
    try expect(w.names.hits.items.len == 1 and t.hasText("status_text") and t.hasText("message"));
    try click(&t, "已改名");
    try copy(&t, "status_text");
    t.key(.enter);
    try support.finish(&state, &t);
    try expect(w.dialog == null and w.global().?.address == 0x2000);
    try show(&state, &t);
    try copy(&t, "status_text");
    try query(&t, "joined");
    try expect(w.names.hits.items.len == 1);
    try click(&t, "函数");
    t.typeText("n");
    t.settle(0.12);
    try expect(t.hasText("重命名函数"));
    submit(&t, "join_paths");
    try equal("join_paths", w.book.at(0x1000).alias);
    try equal("status_text", w.book.at(0x2000).alias);
    try expect(w.global().?.address == 0x2000);
    try query(&t, "join_paths");
    t.key(.enter);
    try support.finish(&state, &t);
    try expect(w.dialog == null and w.current.kind == .assembly and w.symbol().?.address == 0x1000);
}

test "名称窗口 · 窄屏筛选不吞 X H N、引用和字节使用选中地址" {
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(sample);
    try support.finish(&state, &t);
    try show(&state, &t);
    try query(&t, "xhn");
    try equal("xhn", w.input.text());
    t.key(.enter);
    try expect(w.dialog == .names and t.hasText("没有匹配的名称"));
    try query(&t, "0x2000");
    try click(&t, "全局");
    const jump = t.findText("跳转") orelse return error.MissingJump;
    try expect(jump.x >= 0 and jump.x + jump.w <= 390);
    t.typeText("x");
    try support.finish(&state, &t);
    try expect(w.dialog == null and w.current.kind == .references and w.current.address == 0x2000);
    try show(&state, &t);
    try copy(&t, "message");
    t.typeText("h");
    try support.finish(&state, &t);
    try expect(w.dialog == null and w.current.kind == .hex and w.current.data_only and w.selected_address == 0x2000);
}

fn cache(state: *State, kind: kuna.Kind, addr: u64, payload: []const u8) !void {
    const page = try kuna.Snapshot.restore(a, .{ .path = "old.so", .kind = kind, .address = addr }, payload);
    errdefer page.destroy();
    try state.workspace.pages.putNoClobber(a, .{ .kind = kind, .address = addr }, page);
}

test "名称窗口 · 旧库缺符号表、离线范围命中、别名外部修改和新增函数" {
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    w.inventory = try kuna.Snapshot.restore(a, .{ .path = "old.so", .kind = .functions },
        \\{"functions":[{"address":4096,"name":"entry","size":4},{"address":8192,"name":"target","size":8}]}
    );
    try cache(&state, .assembly, 4096,
        \\{"instructions":[{"address":4096,"mnemonic":"ret","bytes":"c3","operands":""}]}
    );
    try cache(&state, .hex, 12288,
        \\{"start":12288,"hex":"0011223344556677"}
    );
    try cache(&state, .strings, 0,
        \\{"strings":[{"address":12293,"encoding":"ascii","text":"hello","xrefs":[{"address":4096,"kind":"data","instruction":"adr x0,0x3005"}]}]}
    );
    w.offline = true;
    w.auto.paused = true;
    w.book.put(a, .{ .address = 0x3005, .owner = 0x3005, .alias = "old_label", .data = true, .comment = "keep" });
    w.filter();
    w.navigate(.{ .address = 0x1000, .symbol = 0 });
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 900, .height = 680, .scale = 1 });
    defer t.deinit();
    try show(&state, &t);
    try expect(t.hasText("符号表不可用") and t.hasText("old_label"));
    t.key(.down);
    t.key(.enter);
    t.settle(0.1);
    try expect(w.dialog == .names and w.current.address == 0x1000 and t.hasText("离线 · 目标未缓存"));
    try query(&t, "OLD_LABEL");
    w.book.put(a, .{ .address = 0x3005, .owner = 0x3005, .alias = "new_label", .data = true, .comment = "keep" });
    t.frame();
    try expect(w.names.hits.items.len == 0);
    try query(&t, "new_label");
    t.key(.up);
    try copy(&t, "new_label");
    t.typeText("n");
    t.settle(0.15);
    try expect(w.names.editing);
    _ = @import("function_append.zig").append(w, .{ .address = 0x1800, .name = "middle", .size = 4 });
    t.frame();
    try expect(!w.names.editing and w.dialog == .names);
    try query(&t, "middle");
    try expect(w.names.hits.items.len == 1 and t.hasText("middle"));
    try click(&t, "middle");
    t.key(.end);
    try copy(&t, "middle");
    try query(&t, "new_label");
    t.key(.down);
    t.typeText("h");
    t.settle(0.12);
    try expect(w.dialog == null and w.current.kind == .hex and w.current.address == 0x3000 and w.panels.byte == 0x3005);
    try show(&state, &t);
    try copy(&t, "new_label");
    t.typeText("x");
    t.settle(0.12);
    try expect(w.dialog == null and w.current.kind == .references and w.current.address == 0x3005 and w.page().?.references[0].address == 0x1000);
    try show(&state, &t);
    try click(&t, "已改名");
    try click(&t, "重命名");
    try click(&t, "移除别名");
    try expect(w.book.at(0x3005).alias.len == 0 and !t.hasText("new_label"));
    try equal("keep", w.book.at(0x3005).comment);
}

test "名称窗口 · 同址保留其他拼写、异址同名不合并、无地址导入不跳转" {
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    w.inventory = try kuna.Snapshot.restore(a, .{ .path = "old.so", .kind = .functions },
        \\{"functions":[{"address":4096,"name":"entry","size":8}]}
    );
    try cache(&state, .assembly, 4096,
        \\{"instructions":[{"address":4096,"mnemonic":"nop","bytes":"90","operands":""},{"address":4097,"mnemonic":"ret","bytes":"c3","operands":""}]}
    );
    try cache(&state, .object, 0,
        \\{"format":"Elf","arch":"X86_64","sections":[],"imports":[
        \\ {"name":"unbound","address":null,"size":0,"detail":"","code":false},
        \\ {"name":"external","address":8192,"size":8,"detail":"","code":false}],"exports":[
        \\ {"name":"_start","address":4096,"size":8,"detail":"","code":true}],"symbols":[
        \\ {"name":"entry","address":4096,"size":8,"detail":"","code":true},
        \\ {"name":"external","address":8192,"size":8,"detail":"","code":false},
        \\ {"name":"external","address":8200,"size":8,"detail":"","code":false}]}
    );
    w.offline = true;
    w.auto.paused = true;
    w.book.put(a, .{ .address = 0x1000, .owner = 0x1000, .alias = "start_here" });
    w.filter();
    w.navigate(.{ .address = 0x1000, .focus = 0x1001, .symbol = 0 });
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 800, .height = 640, .scale = 1 });
    defer t.deinit();
    try show(&state, &t);
    try expect(w.names.hits.items.len == 3 and t.hasText("当前"));
    try copy(&t, "start_here");
    try query(&t, "_START");
    try expect(w.names.hits.items.len == 1 and t.hasText("_start"));
    try query(&t, "external");
    try click(&t, "符号");
    try expect(w.names.hits.items.len == 2 and t.hasText("0x2000") and t.hasText("0x2008"));
    t.typeText("n");
    t.settle(0.1);
    try expect(!w.names.editing and t.hasText("此符号只读"));
    try equal("start_here", w.book.at(0x1000).alias);
    try query(&t, "unbound");
    try expect(w.names.hits.items.len == 0);
    t.key(.enter);
    try expect(w.dialog == .names and w.current.address == 0x1000);
}
