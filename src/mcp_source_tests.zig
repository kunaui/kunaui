const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const support = @import("test_support.zig");
const Session = @import("mcp_rpc.zig").Session;
const Value = std.json.Value;
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const root = @import("config").root ++ "/tests/fixtures/";
const sample = root ++ "got-slot-noreturn/status_x86_64.so";
const rename = .{ .address = "0x1000", .variable = "status", .name = "result" };
const lookup = .{ .address = "0x1000" };

pub const Client = struct {
    state: *State,
    alloc: std.mem.Allocator,
    session: Session = .{ .phase = .ready, .headless = true, .allow_edits = true, .allow_source = true },

    pub fn send(c: *Client, name: []const u8, args: anytype) !?[]const u8 {
        const req = try std.json.Stringify.valueAlloc(c.alloc, .{ .jsonrpc = "2.0", .id = "source-test", .method = "tools/call", .params = .{ .name = name, .arguments = args } }, .{});
        return c.session.request(c.alloc, &c.state.workspace, req);
    }

    pub fn read(c: *Client, raw: ?[]const u8, failed: bool) ![]const u8 {
        const resp = try std.json.parseFromSliceLeaky(Value, c.alloc, raw orelse return error.NoReply, .{});
        try equal("source-test", resp.object.get("id").?.string);
        const result = resp.object.get("result") orelse return error.ProtocolError;
        const text = result.object.get("content").?.array.items[0].object.get("text").?.string;
        if (failed != result.object.get("isError").?.bool) {
            std.debug.print("MCP: {s}\n", .{text});
            return error.UnexpectedResult;
        }
        return text;
    }

    pub fn call(c: *Client, name: []const u8, args: anytype) !Value {
        return std.json.parseFromSliceLeaky(Value, c.alloc, try c.read(try c.send(name, args), false), .{});
    }

    pub fn reject(c: *Client, name: []const u8, args: anytype, msg: []const u8) !void {
        const text = try c.read(try c.send(name, args), true);
        try expect(text.len != 0 and std.mem.find(u8, text, msg) != null);
    }
};

test "MCP 源码权限独立、非当前函数编辑、返回原请求 ID 和取消回滚" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(sample);
    try support.finish(&state, &t);
    w.openAt(0x1000, .pseudocode);
    try support.finish(&state, &t);
    w.openAt(0x102c, .pseudocode);
    try support.finish(&state, &t);
    var c: Client = .{ .state = &state, .alloc = arena.allocator(), .session = .{ .phase = .ready } };
    const vars = try c.call("list_variables", .{ .address = "0x100c", .limit = 1 });
    try equal("0x1000", vars.object.get("address").?.string);
    try expect(vars.object.get("next_offset").?.integer == 1);
    try equal("a0", vars.object.get("items").?.array.items[0].object.get("name").?.string);
    try c.reject("rename_variable", rename, "ReadOnly");
    c.session.allow_edits = true;
    try c.reject("rename_variable", rename, "ReadOnly");
    w.openDialog(.mcp);
    t.settle(0.2);
    try t.clickText("源码编辑");
    try expect(w.mcp.allow_source and w.mcp.allow_edits);
    try t.clickText("允许标注");
    try expect(!w.mcp.allow_source and w.mcp.allow_edits);
    t.key(.escape);
    t.settle(0.15);
    c.session.allow_source = true;
    try c.reject("rename_variable", .{ .address = "0x1000", .variable = "status", .name = "a0" }, "NameInUse");
    try c.reject("set_prototype", .{ .address = "0x1000", .prototype = "int other(int x)" }, "PrototypeNameMismatch");
    try expect(try c.send("rename_variable", rename) == null);
    try expect(try c.session.finishEdit(c.alloc, w) == null);
    w.cancel();
    try equal("EditCancelled", try c.read(try c.session.finishEdit(c.alloc, w), true));
    w.panels.code_line = 1;
    try expect(try c.send("rename_variable", rename) == null);
    try support.finish(&state, &t);
    _ = try c.read(try c.session.finishEdit(c.alloc, w), false);
    try expect(w.current.kind == .pseudocode and w.current.address == 0x102c and w.panels.code_line == 1);
    const code = (try c.call("list_variables", .{ .address = "0x1000", .offset = 1 })).object;
    try equal("result", code.get("items").?.array.items[0].object.get("name").?.string);
    try expect(code.get("edit_count").?.integer == 1 and w.book.dirty);
}

test "MCP 参数与原型可撤销，错误类型不污染缓存，数据库离线可读" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "copy.so", io, .{});
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const file = try tmp.dir.realPathFileAlloc(io, "copy.so", alloc);
    const db = try std.mem.concat(alloc, u8, &.{ file, ".kdb" });
    var state = State.init(a, io);
    defer state.deinit();
    var c: Client = .{ .state = &state, .alloc = alloc };
    c.session.destination = db;
    const w = &state.workspace;
    w.openConfirmed(file);
    _ = try c.call("navigate", .{ .address = "0x1000", .view = "pseudocode" });
    _ = try c.call("rename_variable", .{ .address = "0x1000", .variable = "a0", .name = "enabled" });
    _ = try c.call("set_variable_type", .{ .address = "0x1000", .variable = "enabled", .type = "unsigned int" });
    const previous = w.page().?;
    try c.reject("set_variable_type", .{ .address = "0x1000", .variable = "enabled", .type = "UnknownType" }, "");
    try expect(w.page() == previous);
    _ = try c.call("set_prototype", .{ .address = "0x1000", .prototype = "unsigned int joined(int flag);" });
    try equal("unsigned int joined(int flag)", (try c.call("list_variables", lookup)).object.get("prototype").?.string);
    _ = try c.call("undo_source_edit", lookup);
    try expect((try c.call("save_database", struct {}{})).object.get("saved").?.bool);
    try tmp.dir.deleteFile(io, "copy.so");
    w.openConfirmed(db);
    const vars = try c.call("list_variables", lookup);
    try expect(w.offline and vars.object.get("edit_count").?.integer == 2);
    try expect(std.mem.find(u8, vars.object.get("prototype").?.string, "unsigned int enabled") != null);
    try c.reject("undo_source_edit", lookup, "SourceUnavailable");
}

test "MCP 结构体查询、类型别名、数组和多函数字段改名" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var state = State.init(a, io);
    defer state.deinit();
    var c: Client = .{ .state = &state, .alloc = arena.allocator() };
    const w = &state.workspace;
    w.openConfirmed(root ++ "field-offset-pointers/fields_x86_64.so");
    _ = try c.call("navigate", .{ .address = "0x1000", .view = "pseudocode" });
    const types = "struct Cell { int y; }; struct Pair { int x; int y; }; typedef struct Pair Point; struct Array { char data[8]; };";
    w.types.applyDeclarations(w, try a.dupe(u8, types));
    const decls = try c.call("list_local_types", .{ .query = "point" });
    try equal("typedef struct Pair Point;", decls.object.get("items").?.array.items[0].object.get("declaration").?.string);
    const fields = try c.call("list_fields", .{ .owner = "Point", .offset = 1 });
    const field = fields.object.get("items").?.array.items[0].object;
    try equal("y", field.get("name").?.string);
    try expect(field.get("offset").?.integer == 4);
    for ([_][]const u8{ "0x1000", "0x1020" }) |addr| {
        _ = try c.call("navigate", .{ .address = addr, .view = "pseudocode" });
        _ = try c.call("set_variable_type", .{ .address = addr, .variable = "a0", .type = "Pair *" });
    }
    try c.reject("rename_field", .{ .owner = "Point", .field = "y", .name = "x" }, "同名");
    try equal(types, w.types.text);
    _ = try c.call("rename_field", .{ .owner = "Point", .field = "y", .name = "height" });
    _ = try c.call("rename_field", .{ .owner = "Array", .field = "data", .name = "bytes" });
    try expect(std.mem.find(u8, w.types.text, "char bytes[8]") != null);
    try expect(std.mem.find(u8, w.types.text, "struct Cell { int y; }") != null);
    for ([_]u64{ 0x1000, 0x1020 }) |addr| {
        const page = w.pages.get(.{ .address = addr, .kind = .pseudocode }).?;
        try expect(std.mem.find(u8, page.code, ".height") != null);
    }
}
