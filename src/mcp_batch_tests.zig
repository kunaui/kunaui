const std = @import("std");
const State = @import("app.zig").State;
const Client = @import("mcp_source_tests.zig").Client;
const root = @import("config").root ++ "/tests/fixtures/";
const sample = root ++ "got-slot-noreturn/status_x86_64.so";
const a = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const none = struct {}{};
const addr = "0x1000";
const nav = .{ .address = addr, .view = "pseudocode" };
const alias = .{ .name = "rename", .arguments = .{ .address = addr, .name = "reviewed" } };
const comment = .{ .name = "set_comment", .arguments = .{ .address = addr, .comment = "first" } };
const rename = .{ .name = "rename_variable", .arguments = .{ .address = addr, .variable = "status", .name = "result" } };
const pair = .{ .name = "create_struct", .arguments = .{ .name = "Pair", .fields = .{ .{ .name = "x", .type = "int" }, .{ .name = "y", .type = "int" } } } };
const fields = .{ .owner = "Pair" };

test "MCP 批次按顺序合并注释、变量和结构体，撤销保留书签" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var c = Client{ .state = &state, .alloc = arena.allocator() };
    const w = &state.workspace;
    w.openConfirmed(sample);
    _ = try c.call("navigate", nav);
    _ = try c.call("set_comment", .{ .address = addr, .comment = "original" });
    const result = try c.call("batch_edit", .{ .edits = .{
        alias, comment, .{ .name = "set_comment", .arguments = .{ .address = addr, .comment = "second", .append = true } },
        pair,  rename,  .{ .name = "set_variable_type", .arguments = .{ .address = addr, .variable = "result", .type = "unsigned int" } },
    } });
    try expect(result.object.get("undo_depth").?.integer == 2);
    try equal("reviewed", w.book.at(0x1000).alias);
    try equal("first\nsecond", w.book.at(0x1000).comment);
    try expect(std.mem.find(u8, w.page().?.code, "unsigned int result") != null);
    try expect((try c.call("list_fields", fields)).object.get("items").?.array.items.len == 2);
    try expect(!@import("edit_history.zig").available(w, false));
    var note = w.book.at(0x1000);
    note.marked = true;
    note.label = "keep";
    w.book.put(a, note);
    _ = try c.call("undo_edit", none);
    try expect(w.types.text.len == 0 and w.page().?.request.edits.len == 0);
    try equal("original", w.book.at(0x1000).comment);
    try equal("", w.book.at(0x1000).alias);
    try equal("keep", w.book.at(0x1000).label);
    _ = try c.call("undo_edit", none);
    try equal("", w.book.at(0x1000).comment);
    try c.reject("undo_edit", none, "NothingToUndo");
}

test "MCP 批次第二个函数验证失败、交互取消和只读权限都不提交" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var c = Client{ .state = &state, .alloc = arena.allocator() };
    const w = &state.workspace;
    w.openConfirmed(sample);
    _ = try c.call("navigate", nav);
    _ = try c.call("navigate", .{ .address = "0x102c", .view = "pseudocode" });
    const other = w.page().?;
    const before = w.pages.get(.{ .kind = .pseudocode, .address = 0x1000 }).?;
    const original = try arena.allocator().dupe(u8, other.code);
    try c.reject("batch_edit", .{ .edits = .{
        alias,                                                                                                        .{ .name = "set_prototype", .arguments = .{ .address = "0x102c", .prototype = "unsigned int wide_zero(void)" } },
        .{ .name = "set_variable_type", .arguments = .{ .address = addr, .variable = "a0", .type = "UnknownType" } },
    } }, "0x1000");
    try expect(w.page() == other and w.pages.get(.{ .kind = .pseudocode, .address = 0x1000 }).? == before);
    try equal(original, other.code);
    const batch = .{ .edits = .{ alias, comment, pair, rename } };
    c.session.headless = false;
    c.session.allow_edits = false;
    try c.reject("batch_edit", batch, "ReadOnly");
    c.session.allow_edits = true;
    c.session.allow_source = false;
    try c.reject("batch_edit", batch, "ReadOnly");
    c.session.allow_source = true;
    try expect(try c.send("batch_edit", batch) == null);
    w.cancel();
    try equal("EditCancelled", try c.read(try c.session.finishEdit(c.alloc, w), true));
    try expect(w.book.rows.items.len == 0 and w.mcp.history.len == 0 and w.types.text.len == 0);
    const log = &w.mcp.activity;
    try expect(log.len == 3 and log.at(0).failed);
    try equal("batch_edit", log.at(0).name());
    _ = try c.call("set_comment", comment.arguments);
    try expect(!log.at(0).failed and log.at(0).address == 0x1000);
    try equal("set_comment", log.at(0).name());
}

test "MCP 结构体整表更新、跨函数重算和逐批回退" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var c = Client{ .state = &state, .alloc = arena.allocator() };
    const w = &state.workspace;
    w.openConfirmed(root ++ "field-offset-pointers/fields_x86_64.so");
    _ = try c.call("navigate", nav);
    _ = try c.call("navigate", .{ .address = "0x1020", .view = "pseudocode" });
    _ = try c.call("batch_edit", .{ .edits = .{
        pair,                                                                                                        .{ .name = "set_variable_type", .arguments = .{ .address = addr, .variable = "a0", .type = "Pair *" } },
        .{ .name = "set_variable_type", .arguments = .{ .address = "0x1020", .variable = "a0", .type = "Pair *" } },
    } });
    try c.reject("create_struct", pair.arguments, "StructAlreadyExists");
    _ = try c.call("update_struct", .{ .name = "Pair", .fields = .{ .{ .name = "x", .type = "int" }, .{ .name = "height", .type = "int" } } });
    for ([_]u64{ 0x1000, 0x1020 }) |entry| try expect(std.mem.find(u8, w.pages.get(.{ .kind = .pseudocode, .address = entry }).?.code, ".height") != null);
    _ = try c.call("undo_edit", none);
    try expect(std.mem.find(u8, w.page().?.code, ".y") != null);
    _ = try c.call("undo_edit", none);
    try expect(w.types.text.len == 0 and w.page().?.request.edits.len == 0);
}

test "MCP 离线标注批次上限、无变化、冲突保护和有限撤销" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var c = Client{ .state = &state, .alloc = arena.allocator() };
    const w = &state.workspace;
    w.openConfirmed(sample);
    _ = try c.call("navigate", nav);
    w.offline = true;
    c.session.allow_source = false;
    const batch: [33]@TypeOf(comment) = @splat(comment);
    const bad = try c.send("batch_edit", .{ .edits = batch });
    try expect(std.mem.find(u8, bad.?, "-32602") != null and w.mcp.history.len == 0);
    _ = try c.call("batch_edit", .{ .edits = batch[0..32] });
    const unchanged = try c.call("batch_edit", .{ .edits = .{comment} });
    try expect(!unchanged.object.get("changed").?.bool and w.mcp.history.len == 1);
    _ = try @import("notes.zig").setComment(w, w.book.at(0x1000), "user");
    try c.reject("undo_edit", none, "EditConflict");
    try equal("user", w.book.at(0x1000).comment);
    for (0..18) |i| _ = try c.call("set_comment", .{ .address = addr, .comment = try std.fmt.allocPrint(c.alloc, "c{d}", .{i}) });
    try expect(w.mcp.history.len == 16);
    for (0..16) |_| _ = try c.call("undo_edit", none);
    try equal("c1", w.book.at(0x1000).comment);
    try c.reject("undo_edit", none, "NothingToUndo");
}
