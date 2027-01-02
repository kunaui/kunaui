const std = @import("std");
const reads = @import("chat_reads.zig");
const kuna = @import("kuna.zig");
const W = @import("workspace.zig").Workspace;
const A = std.mem.Allocator;
const Value = std.json.Value;
const gpa = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectError = std.testing.expectError;
const equal = std.testing.expectEqualStrings;
const sample = @import("config").root ++ "/tests/fixtures/android-jni/x86_64-linux-gnu.so";

// 只取函数清单，不启动界面自动分析或最近文件记录。
fn inventory(w: *W) !void {
    try w.engine.start(.{ .kind = .functions, .path = sample }, .{});
    for (0..500) |_| {
        if (w.engine.take()) |snap| {
            w.inventory = snap;
            if (snap.problem != null) return error.AnalysisFailed;
            return;
        }
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    return error.Timeout;
}

fn query(w: *W, a: A, name: []const u8, args: []const u8) !Value {
    var reader: reads.Reader = .{};
    defer reader.deinit(w);
    for (0..500) |_| {
        var frame = std.heap.ArenaAllocator.init(gpa);
        defer frame.deinit();
        const tmp = frame.allocator();
        if (try reader.read(w, tmp, name, try tmp.dupe(u8, args))) |json| {
            try expect(json.len <= 12 * 1024);
            return std.json.parseFromSliceLeaky(Value, a, json, .{ .allocate = .alloc_always });
        }
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    return error.Timeout;
}

fn first(result: Value) !Value {
    const rows = result.object.get("items").?.array.items;
    try expect(rows.len != 0);
    return rows[0];
}

fn address(item: Value) []const u8 {
    return item.object.get("address").?.string;
}

test "Agent 仅接受只读工具和显式地址，拒绝路径、导航和写入" {
    var w = W.init(gpa, io);
    defer w.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try expectError(error.NoProject, query(&w, a, "list_functions", "{}"));
    w.inventory = try kuna.Snapshot.restore(gpa, .{ .path = sample, .kind = .functions },
        \\{"functions":[{"name":"entry","address":4096,"size":8}]}
    );
    w.offline = true;
    for ([_][]const u8{ "navigate", "rename", "set_comment", "save_database", "batch_edit", "shell", "kunaui_status", "LIST_FUNCTIONS" }) |name| {
        try expectError(error.UnknownTool, query(&w, a, name, "{\"address\":\"0x1000\"}"));
    }
    for ([_][]const u8{ "get_disassembly", "get_pseudocode", "get_xrefs", "list_variables" }) |name| {
        for ([_][]const u8{
            "{}", "null", "[{}]", "{", "{\"address\":4096}", "{\"address\":\"1000\"}", "{\"address\":\"0x1000\",\"path\":\"other\"}",
        }) |args| try expectError(error.InvalidArguments, query(&w, a, name, args));
        try expectError(error.Offline, query(&w, a, name, "{\"address\":\"0x1000\"}"));
    }
    for ([_][]const u8{ "{\"limit\":101}", "{\"offset\":-1}", "{\"query\":false}", "{\"command\":\"save\"}" }) |args| {
        try expectError(error.InvalidArguments, query(&w, a, "list_functions", args));
    }
    try expectError(error.UnknownAddress, query(&w, a, "get_disassembly", "{\"address\":\"0x1008\"}"));
    try expectError(error.Offline, query(&w, a, "list_strings", "{}"));
    try expect(w.pages.count() == 0 and w.length == 0 and !w.book.dirty and w.engine.task == null);
}

test "Agent 在真实项目后台读取函数、伪代码、变量和精确引用，离线复用且不导航" {
    var w = W.init(gpa, io);
    defer w.deinit();
    try inventory(&w);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    w.selected_address = w.functions()[0].address;
    w.current = .{ .kind = .assembly, .address = w.selected_address, .symbol = 0 };
    const current = w.current;
    const functions = try query(&w, a, "list_functions", "{\"query\":\"ORG_EXAMPLE_BRIDGE_\",\"limit\":1}");
    try expect(functions.object.get("next_offset").?.integer == 1);
    const entry = address(try first(functions));
    const args = try std.json.Stringify.valueAlloc(a, .{ .address = entry }, .{});
    const combined = try query(&w, a, "analyze_code", try std.json.Stringify.valueAlloc(a, .{ .address = entry, .limit = 2 }, .{}));
    try expect(combined.object.get("missing").?.array.items.len == 0);
    try expect(combined.object.get("pseudocode").?.object.get("items").?.array.items.len > 0);
    const imports = try query(&w, a, "imports", "{\"offset\":0,\"count\":1}");
    try expect(imports.object.get("data").? == .array and w.cached(.object) != null);
    const asm_page = try query(&w, a, "get_disassembly", args);
    try equal(entry, address(try first(asm_page)));
    const code = try query(&w, a, "get_pseudocode", args);
    try equal(entry, address(code));
    try expect((try first(code)).object.get("line").?.integer == 1);
    const vars = try query(&w, a, "list_variables", args);
    try equal(entry, address(vars));
    try expect(vars.object.get("prototype").? == .string);

    const site = "{\"address\":\"0x113d\"}";
    const refs = try query(&w, a, "get_xrefs", site);
    try equal("0x113d", address(refs));
    try expect(w.pages.contains(.{ .kind = .references, .address = 0x113d }));
    const strings = try query(&w, a, "list_strings", "{\"query\":\"EXAMPLE/BRIDGE\"}");
    try equal("0x2000", address(try first(strings)));
    const count = w.pages.count();
    w.offline = true;
    const from_string = try query(&w, a, "get_xrefs", "{\"address\":\"0x2000\"}");
    try equal("0x113d", address(try first(from_string)));
    try expect(w.cached(.strings).?.string_views[0] == null);
    try equal(entry, address(try query(&w, a, "get_pseudocode", args)));
    try expect(w.pages.count() == count and w.loading == null and w.engine.task == null);
    try expect(std.meta.eql(w.current, current) and w.selected_address == current.address and w.length == 0);
    try expect(!w.book.dirty and !w.recovery.pending);
}

test "Agent 停止时回收独立任务，并保留前台抢先返回的引用页" {
    var w = W.init(gpa, io);
    defer w.deinit();
    try inventory(&w);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var reader: reads.Reader = .{};
    defer reader.deinit(&w);
    const args = "{\"address\":\"0x2000\"}";
    try expect(try reader.read(&w, a, "get_xrefs", args) == null);
    reader.deinit(&w);
    try expect(w.pages.count() == 0 and w.engine.task == null);
    try expect(try reader.read(&w, a, "get_xrefs", args) == null);
    const key = @import("project.zig").Key{ .kind = .references, .address = 0x2000 };
    const page = try kuna.Snapshot.restore(gpa, .{ .path = sample, .kind = key.kind, .address = key.address },
        \\{"xrefs":[{"address":4413,"kind":"data","instruction":"lea"}]}
    );
    try w.pages.putNoClobber(gpa, key, page);
    const json = (try reader.read(&w, a, "get_xrefs", args)).?;
    const item = try first(try std.json.parseFromSliceLeaky(Value, a, json, .{}));
    try equal("lea", item.object.get("instruction").?.string);
    try expect(w.pages.get(key).? == page);
}

test "Agent 结果按转义后字节数分页，不跳过超出预算的记录" {
    var w = W.init(gpa, io);
    defer w.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const long: [510]u8 = @splat(1);
    var functions: [8]kuna.Function = undefined;
    for (&functions, 0..) |*f, i| f.* = .{ .name = &long, .address = 0x1000 + i };
    const payload = try std.json.Stringify.valueAlloc(a, .{ .functions = &functions }, .{});
    w.inventory = try kuna.Snapshot.restore(gpa, .{ .kind = .functions, .path = sample }, payload);
    var offset: usize = 0;
    while (offset < functions.len) {
        const args = try std.json.Stringify.valueAlloc(a, .{ .offset = offset }, .{});
        const page = try query(&w, a, "list_functions", args);
        const rows = page.object.get("items").?.array.items;
        try expect(rows.len > 0 and rows.len < functions.len and page.object.get("truncated").?.bool);
        for (rows) |row| {
            try expect(try std.fmt.parseInt(u64, address(row), 0) == functions[offset].address);
            offset += 1;
        }
        const next = page.object.get("next_offset").?;
        if (offset < functions.len) try expect(next.integer == offset) else try expect(next == .null);
    }
}
