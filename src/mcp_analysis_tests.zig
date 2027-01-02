const std = @import("std");
const State = @import("app.zig").State;
const Client = @import("mcp_source_tests.zig").Client;
const kuna = @import("kuna.zig");
const Value = std.json.Value;
const t = std.testing;
const a = t.allocator;
const equal = t.expectEqualStrings;
const expect = t.expect;

test "MCP 和 Agent 跨库对比 · 切换、只读隔离、参照窗口关闭和返回原库" {
    if (!@import("mcp.zig").supported) return error.SkipZigTest;
    var group = @import("windows.zig").Group{ .gpa = a, .io = t.io, .file = null };
    defer group.deinit();
    const home = try group.open(null);
    const peer = try group.open(null);
    try page(home, .functions, 0,
        \\{"functions":[{"name":"entry","address":4096,"size":16},{"name":"old","address":8192,"size":4}]}
    );
    try page(peer, .functions, 0,
        \\{"functions":[{"name":"entry","address":8192,"size":32},{"name":"new","address":12288,"size":4}]}
    );
    home.workspace.database_path.set("private/old.kdb");
    peer.workspace.database_path.set("private/new.kdb");
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var c: Client = .{ .state = home, .alloc = arena.allocator(), .session = .{ .phase = .ready, .allow_edits = true, .allow_source = true } };
    try t.expectEqual(1, (try c.call("list_databases", struct {}{})).array.items.len);
    var buf: [40]u8 = undefined;
    try peer.workspace.mcp.start(try std.fmt.bufPrint(&buf, "version-{d}", .{std.Thread.getCurrentId()}));
    const list = try c.call("list_databases", struct {}{});
    const id = list.array.items[1].object.get("id").?.integer;
    try equal("new.kdb", list.array.items[1].object.get("name").?.string);
    const diff = try c.call("compare_databases", .{ .id = id, .limit = 1 });
    try expect(diff.object.get("matched").?.integer == 1 and diff.object.get("moved").?.integer == 1);
    try expect(diff.object.get("only_before").?.integer == 1 and diff.object.get("only_after").?.integer == 1);
    try equal("different", first(diff.object.get("items").?).object.get("code").?.string);
    const remaining = try c.call("compare_databases", .{ .id = id, .offset = diff.object.get("next_offset").?.integer });
    try expect(remaining.object.get("items").?.array.items.len == 2 and remaining.object.get("next_offset").? == .null);
    _ = try c.call("select_database", .{ .id = id });
    try equal("0x2000", first(try c.call("lookup_funcs", .{ .queries = "entry" })).object.get("fn").?.object.get("addr").?.string);
    try c.reject("rename", .{ .address = "0x1000", .name = "blocked" }, "ComparisonReadOnly");
    try c.reject("undo_edit", struct {}{}, "ComparisonReadOnly");
    try c.reject("navigate", .{ .address = "0x2000" }, "ComparisonReadOnly");
    try c.reject("get_shared_selection", struct {}{}, "ComparisonReadOnly");
    const run = try @import("chat_agent.zig").Run.create(&home.workspace, 4096);
    defer run.destroy();
    defer run.trace.deinit(a);
    const args = try std.json.Stringify.valueAlloc(c.alloc, .{ .id = id }, .{});
    try run.begin(&.{
        .{ .id = "v", .name = "list_databases", .arguments = "{}" },
        .{ .id = "d", .name = "compare_databases", .arguments = args },
        .{ .id = "s", .name = "select_database", .arguments = args },
        .{ .id = "r", .name = "list_functions", .arguments = "{\"query\":\"new\"}" },
    }, "");
    for (0..3) |_| try expect(!try run.advance());
    try expect(try run.advance());
    try expect(run.trace.steps[1].count.? == 3 and run.trace.steps[3].count.? == 1 and !run.trace.reviewed);
    try expect(!home.workspace.book.dirty and !peer.workspace.book.dirty);
    group.remove(peer);
    try c.reject("list_functions", struct {}{}, "DatabaseUnavailable");
    _ = try c.call("select_database", .{ .id = 0 });
    try equal("0x1000", first(try c.call("lookup_funcs", .{ .queries = "entry" })).object.get("fn").?.object.get("addr").?.string);
}

fn rpc(c: *Client, method: []const u8, params: anytype) !Value {
    const req = try std.json.Stringify.valueAlloc(c.alloc, .{ .jsonrpc = "2.0", .id = 1, .method = method, .params = params }, .{});
    const raw = try c.session.request(c.alloc, &c.state.workspace, req) orelse return error.MissingReply;
    return std.json.parseFromSliceLeaky(Value, c.alloc, raw, .{});
}

fn page(state: *State, kind: kuna.Kind, address: u64, bytes: []const u8) !void {
    const w = &state.workspace;
    const snap = try kuna.Snapshot.restore(a, .{ .kind = kind, .address = address, .path = "private.so" }, bytes);
    if (kind == .functions) {
        w.inventory = snap;
        w.offline = true;
    } else {
        try w.pages.putNoClobber(a, .{ .kind = kind, .address = address }, snap);
        if (kind == .object) @import("globals.zig").index(w, snap.object.?);
    }
}

fn first(value: Value) Value {
    return value.array.items[0];
}

test "MCP 分析 · 批量筛选、精确查找、符号分页和全局变量两种参数" {
    var state = State.init(a, t.io);
    defer state.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var c: Client = .{ .state = &state, .alloc = arena.allocator(), .session = .{ .phase = .ready } };
    try page(&state, .functions, 0,
        \\{"functions":[{"name":"alpha","address":4096,"size":8},{"name":"apple","address":8192,"size":4}]}
    );
    try page(&state, .object, 0,
        \\{"format":"Elf","arch":"X86_64","imports":[{"name":"puts","address":null,"size":0,"code":true,"detail":"libc"}],"exports":[],"sections":[{"name":".data","address":12288,"size":8,"code":false,"detail":"rw · Data"}],"symbols":[{"name":"counter","address":12288,"size":4,"code":false,"detail":"Data · .data"}]}
    );
    const catalog = (try rpc(&c, "tools/list", struct {}{})).object.get("result").?.object.get("tools").?.array.items;
    for ([_][]const u8{ "list_funcs", "lookup_funcs", "list_globals", "get_string", "imports", "disasm", "decompile", "callees", "xrefs_to" }) |name| {
        var found: usize = 0;
        for (catalog) |tool| {
            if (std.mem.eql(u8, name, tool.object.get("name").?.string)) found += 1;
        }
        try t.expectEqual(1, found);
    }
    const results = try c.call("list_funcs", .{ .queries = .{ .{ .filter = "A*", .count = 1 }, .{ .filter = "a??le" } } });
    try t.expectEqual(1, first(results).object.get("next_offset").?.integer);
    try equal("apple", first(results.array.items[1].object.get("data").?).object.get("name").?.string);
    const lookup = try c.call("lookup_funcs", .{ .queries = "0x1003, absent, apple" });
    try equal("0x1000", first(lookup).object.get("fn").?.object.get("addr").?.string);
    try expect(lookup.array.items[1].object.get("fn").? == .null);
    try equal("0x2000", lookup.array.items[2].object.get("fn").?.object.get("addr").?.string);
    const imports = try c.call("imports", .{ .count = 0, .offset = 0 });
    try equal("puts", first(imports.object.get("data").?).object.get("imported_name").?.string);
    const globals = try c.call("list_globals", .{ .queries = .{ .filter = "count" } });
    try equal("0x3000", first(first(globals).object.get("data").?).object.get("addr").?.string);
    const old = try c.call("list_globals", .{ .query = "count" });
    try equal("0x3000", first(old.object.get("items").?).object.get("address").?.string);
    for ([_][]const u8{
        try c.send("list_globals", .{ .query = "", .queries = .{} }) orelse unreachable,
        try c.send("get_string", .{ .addrs = .{ "a", "a", "a", "a", "a", "a", "a", "a", "a" } }) orelse unreachable,
        try c.send("decompile", .{ .addr = "alpha", .offset = -1 }) orelse unreachable,
        try c.send("disasm", .{ .addr = "alpha", .path = "other" }) orelse unreachable,
    }) |raw| {
        const err = (try std.json.parseFromSliceLeaky(Value, c.alloc, raw, .{})).object.get("error").?;
        try t.expectEqual(-32602, err.object.get("code").?.integer);
    }
    try expect(!state.workspace.book.dirty and state.workspace.length == 0);
}

test "MCP 分析 · 代码分页、去重直接调用、字符串与精确引用" {
    var state = State.init(a, t.io);
    defer state.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var c: Client = .{ .state = &state, .alloc = arena.allocator(), .session = .{ .phase = .ready } };
    try page(&state, .functions, 0,
        \\{"functions":[{"name":"entry","address":4096,"size":16},{"name":"send","address":8192,"size":4}]}
    );
    try c.reject("decompile", .{ .addr = "entry" }, "NotCached");
    try page(&state, .pseudocode, 4096,
        \\{"functions":[{"code":"send();\nreturn 0;","line_mappings":[{"line_number":1,"addresses":[4096]}]}]}
    );
    try page(&state, .assembly, 4096,
        \\{"instructions":[{"address":4096,"bytes":"00","mnemonic":"call","operands":"send"},{"address":4100,"bytes":"01","mnemonic":"ret","operands":""}]}
    );
    try page(&state, .calls, 0,
        \\{"calls":[{"from":4096,"to":8192,"site":4096},{"from":4096,"to":8192,"site":4100}],"switches":[]}
    );
    try page(&state, .strings, 0,
        \\{"strings":[{"address":12288,"encoding":"ascii","text":"hello","xrefs":[{"address":4096,"kind":"data","instruction":"lea"}]}]}
    );
    const code = try c.call("decompile", .{ .addr = "entry", .max_lines = 1 });
    try equal("send(); /*0x1000*/", code.object.get("code").?.string);
    const more = try c.call("decompile", .{ .addr = "0x1001", .offset = code.object.get("cursor").?.object.get("next").?.integer, .include_addresses = false });
    try equal("return 0;", more.object.get("code").?.string);
    const dis = try c.call("disasm", .{ .addr = "entry", .include_total = true, .offset = 1 });
    try equal("ret", first(dis.object.get("asm").?.object.get("lines").?).object.get("instruction").?.string);
    try expect(dis.object.get("total_instructions").?.integer == 2 and dis.object.get("cursor").?.object.get("done").?.bool);
    const edges = first(try c.call("callees", .{ .addrs = "entry" })).object.get("callees").?;
    try t.expectEqual(1, edges.array.items.len);
    try equal("send", first(edges).object.get("name").?.string);
    const strings = try c.call("get_string", .{ .addrs = .{ "0x3000", "0x3001" } });
    try equal("hello", first(strings).object.get("value").?.string);
    try expect(strings.array.items[1].object.get("value").? == .null);
    const refs = try c.call("xrefs_to", .{ .addrs = .{ "0x3000", "entry" } });
    try equal("0x1000", first(first(refs).object.get("xrefs").?).object.get("addr").?.string);
    try equal("NotCached", refs.array.items[1].object.get("error").?.string);
    try expect(state.workspace.length == 0 and !state.workspace.book.dirty);
}

test "MCP 资源 · 仅窗口可读取主动分享的快照，元数据不泄露路径" {
    var state = State.init(a, t.io);
    defer state.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var c: Client = .{ .state = &state, .alloc = arena.allocator(), .session = .{ .phase = .ready } };
    try page(&state, .functions, 0,
        \\{"functions":[{"name":"entry","address":4096,"size":16}]}
    );
    const sel = .{ .uri = "kunaui://selection" };
    const result = (try rpc(&c, "resources/read", sel)).object.get("result").?;
    try equal("{\"available\":false}", first(result.object.get("contents").?).object.get("text").?.string);
    const live = (try rpc(&c, "resources/list", struct {}{})).object.get("result").?.object.get("resources").?;
    c.session.headless = true;
    const headless = (try rpc(&c, "resources/list", struct {}{})).object.get("result").?.object.get("resources").?;
    try expect(live.array.items.len == headless.array.items.len + 1);
    const denied = try rpc(&c, "resources/read", sel);
    try expect(denied.object.get("error").?.object.get("code").?.integer == -32002);
    const info = (try rpc(&c, "resources/read", .{ .uri = "kunaui://project/metadata" })).object.get("result").?;
    const metadata = first(info.object.get("contents").?).object.get("text").?.string;
    try expect(std.mem.find(u8, metadata, "private.so") == null);
    try expect((try std.json.parseFromSliceLeaky(Value, c.alloc, metadata, .{})).object.get("functions").?.integer == 1);
    const templates = (try rpc(&c, "resources/templates/list", struct {}{})).object.get("result").?.object.get("resourceTemplates").?;
    try equal("kunaui://struct/{name}", first(templates).object.get("uriTemplate").?.string);
}
