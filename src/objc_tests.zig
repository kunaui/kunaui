const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const State = @import("app.zig").State;
const a = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const request: kuna.Request = .{ .path = "canvas", .kind = .object };
const header =
    \\{"format":"MachO","arch":"Aarch64","imports":[],"exports":[],"sections":[],"symbols":[],"vtables":[],"vtable_revision":1
;
const inventory = header ++
    \\,"objc":[{"name":"Canvas","address":8192,"methods":[
    \\ {"selector":"paint:","class_method":false,"imp":4096,"selector_va":12288},
    \\ {"selector":"shared","class_method":true,"imp":4128,"selector_va":12304}]},
    \\ {"name":"Canvas(Layout)","address":8224,"methods":[
    \\ {"selector":"resize:","class_method":false,"imp":4096,"selector_va":12320}]},
    \\ {"name":"Empty","address":8256,"methods":[]}]}
;

test "Objective-C · 共享实现、用户别名与旧库恢复" {
    const page = try kuna.Snapshot.restore(a, request, inventory);
    defer page.destroy();
    const json = try page.encode(a);
    defer a.free(json);
    const restored = try kuna.Snapshot.restore(a, request, json);
    defer restored.destroy();
    try equal("resize:", restored.object.?.objc.?[1].methods[0].selector);
    var book = @import("notes.zig").Book{ .objc = &restored.objc_labels };
    defer book.deinit(a);
    const f = kuna.Function{ .name = "sub_1000", .address = 4096 };
    try equal("-[Canvas paint:]", book.name(f));
    try equal("+[Canvas shared]", book.name(.{ .name = "sub_1020", .address = 4128 }));
    book.put(a, .{ .address = 4096, .owner = 4096, .alias = "draw" });
    try equal("draw", book.name(f));
    const old = try kuna.Snapshot.restore(a, request, header ++ "}");
    defer old.destroy();
    const empty = try kuna.Snapshot.restore(a, request, header ++ ",\"objc\":[]}");
    defer empty.destroy();
    try expect(old.object.?.objc == null and empty.object.?.objc.?.len == 0);
}

fn cache(state: *State, kind: kuna.Kind, address: u64, json: []const u8) !void {
    const page = try kuna.Snapshot.restore(a, .{ .path = request.path, .kind = kind, .address = address }, json);
    errdefer page.destroy();
    try state.workspace.pages.put(a, .{ .kind = kind, .address = address }, page);
}

fn show(t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .key = ui.Shortcut.f(9), .shift = true }));
    t.settle(0.25);
    try expect(t.hasText("Objective-C 类与方法"));
}

fn launch(state: *State, t: *ui.Tester, width: u16) !void {
    const w = &state.workspace;
    w.inventory = try kuna.Snapshot.restore(a, .{ .path = request.path, .kind = .functions },
        \\{"functions":[{"name":"sub_1000","address":4096,"size":64}]}
    );
    try cache(state, .object, 0, inventory);
    try cache(state, .references, 4096, "{\"xrefs\":[]}");
    try cache(state, .references, 12304, "{\"xrefs\":[]}");
    try cache(state, .assembly, 4128,
        \\{"instructions":[{"address":4128,"mnemonic":"ret","bytes":"c0035fd6","operands":""}]}
    );
    try cache(state, .pseudocode, 4128,
        \\{"functions":[{"code":"void shared(void) {}"}]}
    );
    w.offline = true;
    w.auto.paused = true;
    w.navigate(.{ .kind = .object, .address = 0 });
    try t.init(a, .init(state, State.view), .{ .width = width, .height = 680, .scale = 1 });
    errdefer t.deinit();
    t.settle(0.2);
    try show(t);
}

test "Objective-C · 方法跳转、返回定位与选择子引用" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try launch(&state, &t, 1200);
    defer t.deinit();
    const w = &state.workspace;
    try expect(t.hasText("paint:") and t.hasText("shared"));
    t.key(.enter);
    t.settle(0.15);
    try expect(t.hasText("离线 · 目标未缓存") and w.loading == null);
    t.key(.down);
    t.key(.enter);
    t.settle(0.2);
    try expect(w.dialog == null and w.current.kind == .assembly and w.current.address == 4128 and w.current.symbol == null);
    try show(&t);
    try expect(w.objc.method == 1);
    try expect(t.shortcut(.{ .key = ui.Shortcut.f(5) }));
    t.settle(0.2);
    try expect(w.dialog == null and w.current.kind == .pseudocode and w.current.address == 4128);
    try show(&t);
    try t.clickText("选择子引用");
    t.settle(0.2);
    try expect(w.current.kind == .references and w.current.address == 12304);
}

test "Objective-C · 分类共享实现、空类与方法引用" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try launch(&state, &t, 1200);
    defer t.deinit();
    const w = &state.workspace;
    t.key(.right);
    t.settle(0.15);
    try expect(t.hasText("resize:"));
    try expect(t.shortcut(.{ .key = 'c', .ctrl = true }));
    try equal("-[Canvas(Layout) resize:]", t.clipboard.items);
    t.key(.right);
    t.settle(0.15);
    try expect(t.hasText("此类没有本地方法"));
    t.key(.left);
    t.settle(0.15);
    try t.clickText("实现引用");
    t.settle(0.2);
    try expect(w.dialog == null and w.current.kind == .references and w.current.address == 4096);
}

test "Objective-C · 窄屏按完整方法名、选择子地址和共享 IMP 筛选" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try launch(&state, &t, 390);
    defer t.deinit();
    const w = &state.workspace;
    try t.clickText("筛选类名、选择子或地址");
    t.typeText("0x1000");
    t.settle(0.15);
    try expect(w.objc.groups.items.len == 2 and w.objc.total == 2 and !t.hasText("shared"));
    t.key(.escape);
    try show(&t);
    try t.clickText("筛选类名、选择子或地址");
    t.typeText("0x3020");
    t.settle(0.15);
    try expect(w.objc.total == 1 and t.hasText("resize:"));
    t.key(.escape);
    try show(&t);
    try t.clickText("筛选类名、选择子或地址");
    t.typeText("+[canvas SHARED]");
    t.settle(0.15);
    try expect(w.objc.total == 1 and t.hasText("shared") and !t.hasText("paint:"));
    t.key(.enter);
    t.settle(0.2);
    try expect(w.dialog == null and w.current.kind == .assembly and w.current.address == 4128);
}
