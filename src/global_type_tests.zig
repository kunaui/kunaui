const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const Client = @import("mcp_source_tests.zig").Client;
const globals = @import("global_types.zig");
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const a = std.testing.allocator;
const io = std.testing.io;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";

test "全局类型 · Y 编辑、保存、重开撤销重做与离线过滤" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "app.so", io, .{});
    const file = try tmp.dir.realPathFileAlloc(io, "app.so", a);
    defer a.free(file);
    const db = try std.mem.concat(a, u8, &.{ file, ".kdb" });
    defer a.free(db);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(file);
    try finish(&state, &t);
    try expect(t.shortcut(.{ .key = 'g', .ctrl = true, .alt = true }));
    t.settle(0.2);
    try t.clickText("count");
    t.typeText("y");
    t.settle(0.2);
    try expect(w.dialog == .global_type);
    t.typeText("unsigned int");
    t.settle(0.1);
    try expect(t.hasText("unsigned int count;"));
    t.key(.enter);
    try finish(&state, &t);
    try equal("unsigned int", globals.get(w, 0x4000));
    try expect(w.dialog == null and w.book.dirty);
    w.save(db);
    try finish(&state, &t);
    w.open(db);
    try finish(&state, &t);
    try equal("unsigned int", globals.get(w, 0x4000));
    try expect(t.shortcut(.{ .key = 'z', .ctrl = true }));
    try finish(&state, &t);
    try equal("", globals.get(w, 0x4000));
    try expect(t.shortcut(.{ .key = 'z', .ctrl = true, .shift = true }));
    try finish(&state, &t);
    try equal("unsigned int", globals.get(w, 0x4000));
    w.save(db);
    try finish(&state, &t);
    try tmp.dir.deleteFile(io, "app.so");
    w.open(db);
    try finish(&state, &t);
    t.resize(390, 680);
    w.explorer.query.set("unsigned");
    w.explorer.filter(w);
    t.settle(0.2);
    try expect(w.offline and w.explorer.matches.items.len == 1 and w.global().?.address == 0x4000 and t.hasText("unsigned int"));
    w.openDialog(.global_type);
    t.settle(0.2);
    try expect(t.hasText("unsigned int count;") and !t.hasText("应用类型"));
}

test "MCP 全局类型 · 权限、按地址操作、混合批次回滚与冲突" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    w.openConfirmed(sample);
    var client = Client{ .state = &state, .alloc = arena.allocator() };
    const one = .{ .address = "0x4000", .type = "unsigned int" };
    const list = try client.call("list_globals", .{ .query = "count", .limit = 1 });
    const symbol = list.object.get("items").?.array.items[0].object;
    try equal("0x4000", symbol.get("address").?.string);
    try expect(symbol.get("type").? == .null);
    client.session.allow_source = false;
    try client.reject("set_global_type", one, "ReadOnly");
    client.session.allow_source = true;
    try client.reject("set_global_type", .{ .address = "0x1000", .type = "int" }, "UnknownGlobal");
    try client.reject("set_global_type", .{ .address = "0x4000", .type = "int; return" }, "InvalidGlobalType");
    const note = .{ .name = "set_comment", .arguments = .{ .address = "0x4000", .comment = "counter" } };
    const original = w.pages.get(.{ .kind = .pseudocode, .address = w.functions()[w.auto.entry].address }).?;
    try client.reject("batch_edit", .{ .edits = .{ note, .{ .name = "set_global_type", .arguments = .{ .address = "0x4000", .type = "UnknownType" } } } }, "");
    try expect(w.book.at(0x4000).comment.len == 0 and w.mcp.history.len == 0 and globals.get(w, 0x4000).len == 0);
    try expect(w.pages.get(.{ .kind = .pseudocode, .address = w.functions()[w.auto.entry].address }).? == original);
    _ = try client.call("batch_edit", .{ .edits = .{ note, .{ .name = "set_global_type", .arguments = one } } });
    try equal("counter", w.book.at(0x4000).comment);
    try equal("unsigned int", globals.get(w, 0x4000));
    const typed = try client.call("list_globals", .{ .query = "unsigned" });
    try equal("unsigned int", typed.object.get("items").?.array.items[0].object.get("type").?.string);
    _ = try client.call("undo_edit", struct {}{});
    try expect(w.book.at(0x4000).comment.len == 0 and globals.get(w, 0x4000).len == 0);
    _ = try client.call("set_global_type", one);
    _ = try client.call("set_global_type", .{ .address = "0x4000", .type = "" });
    try equal("", globals.get(w, 0x4000));
    _ = try client.call("undo_edit", struct {}{});
    try equal("unsigned int", globals.get(w, 0x4000));
    const tx = try w.mcp.history.undo(true);
    const before = w.types.globals;
    w.types.globals = &.{};
    defer w.types.globals = before;
    try std.testing.expectError(error.EditConflict, tx.check(w));
}

test "MCP 恢复原型 · 只读调用返回十六进制调用点且不修改被调函数" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    w.openConfirmed(@import("config").root ++ "/decompiler/crates/kuna-analysis/tests/fixtures/passthrough_callfwd_x86_64");
    var client = Client{ .state = &state, .alloc = arena.allocator() };
    _ = try client.call("navigate", .{ .address = "0x401020", .view = "pseudocode" });
    _ = try client.call("navigate", .{ .address = "0x401000", .view = "pseudocode" });
    client.session.allow_edits = false;
    client.session.allow_source = false;
    const suggestion = try client.call("suggest_prototype", .{ .address = "0x401000" });
    const rows = suggestion.object.get("rows").?.array.items;
    var found = false;
    for (rows) |row| for (row.object.get("evidence").?.array.items) |entry| {
        if (std.mem.eql(u8, entry.object.get("site").?.string, "0x401024")) {
            try equal("0x401020", entry.object.get("caller").?.string);
            found = true;
        }
    };
    try expect(found and w.page().?.request.edits.len == 0 and w.mcp.history.len == 0);
}

test "全局类型 · 拒绝损坏的声明和重复地址" {
    const row = @import("source.zig").Global{ .name = "count", .address = 0x4000, .kind = "int" };
    try std.testing.expectError(error.InvalidDatabase, globals.validate(&.{ row, row }));
    try std.testing.expectError(error.InvalidDatabase, globals.validate(&.{.{ .address = 0x4000, .name = "x", .kind = "int\nbytes 0x1234 01" }}));
}
