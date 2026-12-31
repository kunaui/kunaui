const std = @import("std");
const tools = @import("mcp_tools.zig");
const Workspace = @import("workspace.zig").Workspace;
const State = @import("app.zig").State;
const ui = @import("nanoui").ui;
const finish = @import("test_support.zig").finish;
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const Value = std.json.Value;
const sample = @import("config").root ++ "/tests/fixtures/android-jni/x86_64-linux-gnu.so";

const Client = struct {
    arena: std.mem.Allocator,
    w: *Workspace,
    allow_edits: bool = false,

    fn request(c: Client, name: []const u8, arguments: []const u8) !Value {
        const args = try std.json.parseFromSliceLeaky(Value, c.arena, arguments, .{});
        const response = try tools.call(c.arena, c.w, name, args, .{ .allow_edits = c.allow_edits });
        try expect(response.len <= 64 * 1024);
        return std.json.parseFromSliceLeaky(Value, c.arena, response, .{});
    }
};

fn items(value: Value) []const Value {
    return value.object.get("items").?.array.items;
}

fn address(value: Value) []const u8 {
    return value.object.get("address").?.string;
}

test "MCP 拒绝错误参数、未知工具和未加载项目的导航" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var w = Workspace.init(a, io);
    defer w.deinit();
    const c: Client = .{ .arena = arena.allocator(), .w = &w };
    const status = try c.request("kunaui_status", "{}");
    try expect(!status.object.get("loaded").?.bool and status.object.get("address").? == .null);
    try std.testing.expectError(error.UnknownTool, c.request("open", "{}"));
    try std.testing.expectError(error.NoProject, c.request("navigate", "{\"address\":\"0x1000\"}"));
    try std.testing.expectError(error.InvalidArguments, c.request("kunaui_status", "{\"path\":\"file\"}"));
    try std.testing.expectError(error.InvalidArguments, c.request("get_xrefs", "{\"query\":\"name\"}"));
    for ([_][]const u8{
        "{}",
        "{\"address\":4096}",
        "{\"address\":\"0x1_000\"}",
        "{\"address\":\"0x10000000000000000\"}",
        "{\"address\":\"0x1000\",\"path\":\"file\"}",
        "{\"address\":\"0x1000\",\"view\":\"functions\"}",
    }) |args| try std.testing.expectError(error.InvalidArguments, c.request("navigate", args));
    for ([_][]const u8{
        "{\"limit\":0}", "{\"limit\":101}", "{\"offset\":-1}", "{\"offset\":1.5}", "{\"query\":null}",
    }) |args| try std.testing.expectError(error.InvalidArguments, c.request("list_functions", args));
    try expect(w.length == 0 and w.loading == null);
}

test "MCP 从真实项目分页读取函数和字符串引用，导航后再读取代码" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    const c: Client = .{ .arena = arena.allocator(), .w = w };
    w.openConfirmed(sample);
    try finish(&state, &t);
    const current = w.current;
    const count = w.pages.count();
    const status = try c.request("kunaui_status", "{}");
    try expect(status.object.get("loaded").?.bool);
    const first = try c.request("list_functions", "{\"query\":\"org_example_bridge_\",\"limit\":1}");
    try expect(items(first).len == 1 and first.object.get("next_offset").?.integer == 1);
    const second = try c.request("list_functions", "{\"query\":\"org_example_bridge_\",\"offset\":1,\"limit\":1}");
    const one = address(items(first)[0]);
    const two = address(items(second)[0]);
    try expect(!std.mem.eql(u8, one, two));
    const string_page = try c.request("list_strings", "{\"query\":\"EXAMPLE/BRIDGE\"}");
    try equal("0x2000", address(items(string_page)[0]));
    const refs = try c.request("get_xrefs", "{\"address\":\"0x2000\"}");
    try equal("0x113d", address(items(refs)[0]));
    try expect(w.cached(.strings).?.string_views[0] == null);
    try std.testing.expectError(error.UnknownAddress, c.request("navigate", "{\"address\":\"0xffffffffffffffff\"}"));
    const target = if (std.mem.eql(u8, address(status), one)) two else one;
    const args = try std.json.Stringify.valueAlloc(c.arena, .{ .address = target }, .{});
    try std.testing.expectError(error.NotCached, c.request("get_disassembly", args));
    w.openDialog(.mcp);
    try std.testing.expectError(error.Busy, c.request("navigate", args));
    t.key(.escape);
    t.settle(0.1);
    w.offline = true;
    try std.testing.expectError(error.NotCached, c.request("navigate", args));
    w.offline = false;
    try expect(w.pages.count() == count and w.loading == null and std.meta.eql(current, w.current));

    _ = try c.request("navigate", args);
    try finish(&state, &t);
    const assembly = try c.request("get_disassembly", "{\"limit\":1}");
    try equal(target, address(items(assembly)[0]));
    const jump = try std.json.Stringify.valueAlloc(c.arena, .{ .address = target, .view = "pseudocode" }, .{});
    _ = try c.request("navigate", jump);
    try finish(&state, &t);
    const source = try c.request("get_pseudocode", args);
    try equal(target, address(source));
    try expect(items(source)[0].object.get("line").?.integer == 1);
    try equal(w.page().?.lines[0], items(source)[0].object.get("text").?.string);

    const chars: [400][3]u8 = @splat("指".*);
    const comment = std.mem.asBytes(&chars);
    w.book.put(a, .{ .address = w.current.address, .owner = w.current.address, .alias = "MyBridge", .comment = comment, .marked = true });
    const notes = try c.request("list_annotations", "{\"query\":\"bridge\"}");
    try equal(target, address(items(notes)[0]));
    try expect(!notes.object.get("truncated").?.bool);
    try equal(comment, items(notes)[0].object.get("comment").?.string);
    const alias = try c.request("list_functions", "{\"query\":\"mybridge\"}");
    try equal(target, address(items(alias)[0]));
    try equal("MyBridge", items(alias)[0].object.get("name").?.string);
}

test "MCP 原地改名与注释保留书签、刷新界面并离线重开" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(@import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so", tmp.dir, "input.so", io, .{});
    const path = try tmp.dir.realPathFileAlloc(io, "input.so", alloc);
    const db = try std.mem.concat(alloc, u8, &.{ path, ".kdb" });
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    var c: Client = .{ .arena = alloc, .w = w };
    w.openConfirmed(path);
    try finish(&state, &t);
    w.openAt(0x100c, .assembly);
    try finish(&state, &t);
    const here = w.current;
    const rename =
        \\{"address":"0x1000","name":"read_status"}
    ;
    const comment =
        \\{"address":"0x100c","comment":"保存状态码"}
    ;
    try std.testing.expectError(error.ReadOnly, c.request("rename", rename));
    try std.testing.expectError(error.ReadOnly, c.request("set_comment", comment));
    c.allow_edits = true;
    w.openDialog(.comment);
    try std.testing.expectError(error.Busy, c.request("set_comment", comment));
    t.key(.escape);
    t.settle(0.1);
    try std.testing.expectError(error.FunctionConflict, c.request("rename", "{\"address\":\"0x1000\",\"name\":\"wide_zero\"}"));
    try std.testing.expectError(error.GlobalConflict, c.request("rename", "{\"address\":\"0x1000\",\"name\":\"count\"}"));
    try std.testing.expectError(error.NotSymbolStart, c.request("rename", "{\"address\":\"0x100c\",\"name\":\"inside\"}"));
    try std.testing.expectError(error.InvalidName, c.request("rename", "{\"address\":\"0x1000\",\"name\":\"bad name\"}"));
    try std.testing.expectError(error.UnknownAddress, c.request("set_comment", "{\"address\":\"0x100d\",\"comment\":\"middle\"}"));
    try std.testing.expectError(error.UnknownAddress, c.request("set_comment", "{\"address\":\"0xfffffff\",\"comment\":\"no\"}"));
    for ([_][]const u8{ "{}", "{\"comment\":\"oops\"}", "{\"address\":\"0x100c\"}", "{\"address\":\"0x100c\",\"comment\":\"\",\"append\":true}" }) |args| try std.testing.expectError(error.InvalidArguments, c.request("set_comment", args));
    try expect(w.book.rows.items.len == 0 and !w.book.dirty);
    const changed = try c.request("rename", rename);
    try equal("read_status", changed.object.get("name").?.string);
    try expect(w.recovery.pending and w.book.dirty and !w.saved);
    w.book.put(a, .{ .address = 0x100c, .owner = 0x1000, .marked = true, .label = "关注" });
    _ = try c.request("set_comment", comment);
    _ = try c.request("rename", "{\"address\":\"0x2000\",\"name\":\"status_text\"}");
    _ = try c.request("set_comment", "{\"address\":\"0x2000\",\"comment\":\"消息\"}");
    t.settle(0.2);
    try expect(t.hasText("read_status") and t.containsText("保存状态码") and t.hasText("status_text"));
    try expect(std.meta.eql(here, w.current) and w.selected_address == 0x100c);
    const added = try c.request("set_comment", "{\"address\":\"0x100c\",\"comment\":\"返回值\",\"append\":true}");
    try equal("保存状态码\n返回值", added.object.get("comment").?.string);
    const long: [4096]u8 = @splat('x');
    const too_long = try std.json.Stringify.valueAlloc(alloc, .{ .address = "0x100c", .comment = &long, .append = true }, .{});
    try std.testing.expectError(error.InvalidComment, c.request("set_comment", too_long));
    w.save(db);
    try finish(&state, &t);
    try tmp.dir.deleteFile(io, "input.so");
    w.open(db);
    try finish(&state, &t);
    try expect(w.offline and !w.book.dirty);
    const same = try c.request("rename", rename);
    try expect(!same.object.get("changed").?.bool and !w.book.dirty);
    try equal("read_status", w.book.at(0x1000).alias);
    try equal("保存状态码\n返回值", w.book.at(0x100c).comment);
    try expect(w.book.at(0x100c).owner == 0x1000 and w.book.at(0x2000).data);
    _ = try c.request("set_comment", "{\"address\":\"0x100c\",\"comment\":\"\"}");
    _ = try c.request("rename", "{\"address\":\"0x2000\",\"name\":\"\"}");
    try equal("关注", w.book.at(0x100c).label);
    try expect(w.book.at(0x100c).comment.len == 0 and w.book.at(0x2000).alias.len == 0);
    try equal("消息", w.book.at(0x2000).comment);
}
