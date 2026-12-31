const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const kuna = @import("kuna.zig");
const Client = @import("mcp_source_tests.zig").Client;
const a = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const windows = @import("builtin").os.tag == .windows;

fn setup(state: *State, t: *ui.Tester, kind: kuna.Kind, data: anytype) !void {
    try t.init(a, .init(state, State.view), .{ .width = 1240, .height = 710, .scale = 1 });
    errdefer t.deinit();
    const w = &state.workspace;
    w.inventory = try kuna.Snapshot.restore(a, .{ .path = "sample.so", .kind = .functions },
        \\{"functions":[{"name":"scan","address":4096,"size":4096}]}
    );
    const payload = try std.json.Stringify.valueAlloc(a, data, .{});
    defer a.free(payload);
    const page = try kuna.Snapshot.restore(a, .{ .path = "sample.so", .kind = kind, .address = 4096 }, payload);
    errdefer page.destroy();
    try w.pages.put(a, .{ .kind = kind, .address = 4096 }, page);
    w.offline = true;
    w.layouts.adrl = false;
    w.filter();
    w.navigate(.{ .address = 4096, .symbol = 0, .kind = kind });
    if (windows) {
        var buf: [40]u8 = undefined;
        try w.mcp.start(try std.fmt.bufPrint(&buf, "selection-{d}", .{std.Thread.getCurrentId()}));
    } else w.mcp.listener = std.math.maxInt(c_int);
    t.settle(0.2);
}

fn reset(state: *State) void {
    if (windows) return;
    state.workspace.mcp.client = -1;
    state.workspace.mcp.listener = -1;
}

fn connect(state: *State, t: *ui.Tester) !?std.os.windows.HANDLE {
    const server = &state.workspace.mcp;
    if (!windows) {
        server.client = std.math.maxInt(c_int) - 1;
        return null;
    }
    const client = try @import("mcp_windows.zig").connect(server.name(), false);
    errdefer std.os.windows.CloseHandle(client);
    t.frame();
    try expect(server.client >= 0);
    return client;
}

fn read(state: *State, alloc: std.mem.Allocator) !std.json.Value {
    var client: Client = .{ .state = state, .alloc = alloc, .session = .{ .phase = .ready } };
    return client.call("get_shared_selection", struct {}{});
}

test "MCP 选区 · 需要客户端，右键只分享选中的字符，移动光标不改变快照" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    const instructions = [_]kuna.Instruction{
        .{ .address = 4096, .bytes = "1f2003d5", .mnemonic = "NOP", .operands = "" },
        .{ .address = 4100, .bytes = "214c1791", .mnemonic = "ADD", .operands = "X1,X1,#0x5d3" },
    };
    try setup(&state, &t, .assembly, .{ .instructions = &instructions });
    defer t.deinit();
    defer reset(&state);
    const r = t.findText("X1,X1,#0x5d3") orelse return error.NoOperands;
    const y = r.y + r.h / 2;
    t.drag(r.x + r.w - 1, y, r.x + r.w * 7 / 12, y);
    t.settle(0.1);
    t.rightClick(r.x + r.w - 4, y);
    try expect(t.hasText("复制选中文本") and !t.hasText("向 AI 分享选区") and !t.hasText("分享选区"));
    const client = try connect(&state, &t);
    defer if (windows) std.os.windows.CloseHandle(client.?);
    t.settle(0.1);
    try expect(!(try read(&state, arena.allocator())).object.get("available").?.bool);
    try t.clickText("向 AI 分享选区");
    t.settle(0.1);
    try t.clickText("00001000");
    const result = (try read(&state, arena.allocator())).object;
    try expect(result.get("available").?.bool and result.get("partial").?.bool);
    try equal("assembly", result.get("view").?.string);
    try equal("0x1000", result.get("address").?.string);
    try equal("0x5d3", result.get("text").?.string);
    try expect(result.get("first_line").?.integer == 2 and result.get("last_line").?.integer == 2);
    try equal("0x1004", result.get("mappings").?.array.items[0].object.get("addresses").?.array.items[0].string);
    const columns = result.get("columns").?.object;
    try equal("operands", columns.get("first").?.object.get("field").?.string);
    try expect(columns.get("first").?.object.get("offset").?.integer == 7 and columns.get("last").?.object.get("offset").?.integer == 12);
    try t.clickText("清除分享");
    const cleared = (try read(&state, arena.allocator())).object;
    try expect(!cleared.get("available").?.bool and cleared.get("text") == null);
}

test "MCP 选区 · 窄屏分享跳过折叠正文、内部映射和折叠表达式" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    const code = "int scan(void)\n{\n    if (ready) {\n        hidden();\n    }\n    return f(secret_arg);\n}";
    const mappings = [_]kuna.Mapping{
        .{ .line_number = 4, .addresses = &.{4100} },
        .{ .line_number = 6, .addresses = &.{ 4104, 4108 } },
    };
    try setup(&state, &t, .pseudocode, .{ .functions = .{.{ .code = code, .line_mappings = &mappings }} });
    defer t.deinit();
    defer reset(&state);
    const w = &state.workspace;
    const client = try connect(&state, &t);
    defer if (windows) std.os.windows.CloseHandle(client.?);
    try t.clickText("    if (ready) {");
    @import("source_folds.zig").toggle(w);
    const expressions = @import("expr_folds.zig");
    expressions.toggle(w, expressions.Target.at(a, w.page().?, 5, 14).?);
    t.resize(390, 710);
    t.settle(0.2);
    try expect(!t.hasText("分享选区"));
    try expect(t.shortcut(.{ .key = 'a', .ctrl = true }));
    t.settle(0.1);
    try t.clickText("分享选区");
    const result = (try read(&state, arena.allocator())).object;
    try equal("pseudocode", result.get("view").?.string);
    try equal("int scan(void)\n{\n    if (ready) { …\n    return f(…);\n}", result.get("text").?.string);
    const rows = result.get("mappings").?.array.items;
    try expect(rows.len == 5 and rows[2].object.get("line").?.integer == 3 and rows[3].object.get("line").?.integer == 6);
    const addresses = rows[3].object.get("addresses").?.array.items;
    try expect(addresses.len == 2);
    try equal("0x1008", addresses[0].string);
    try equal("0x100c", addresses[1].string);
    t.settle(0.1);
    try t.clickText("清除分享");
    try expect(!w.mcp.shared.available());
}

test "MCP 选区 · 超限时提示并保留上次明确分享的内容" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    var instructions: [513]kuna.Instruction = undefined;
    for (&instructions, 0..) |*item, i| item.* = .{ .address = 4096 + i * 4, .bytes = "1f2003d5", .mnemonic = "NOP", .operands = "" };
    try setup(&state, &t, .assembly, .{ .instructions = &instructions });
    defer t.deinit();
    defer reset(&state);
    const w = &state.workspace;
    const client = try connect(&state, &t);
    defer if (windows) std.os.windows.CloseHandle(client.?);
    try t.clickText("00001004");
    try expect(t.shortcut(.{ .key = ui.Shortcut.up, .shift = true }));
    t.settle(0.1);
    try t.clickText("分享选区");
    try expect(t.shortcut(.{ .key = 'a', .ctrl = true }));
    t.settle(0.1);
    try t.clickText("更新分享");
    try expect(std.mem.startsWith(u8, w.error_message.text(), "选区过大"));
    const result = (try read(&state, arena.allocator())).object;
    try equal("0x1000\tNOP\n0x1004\tNOP", result.get("text").?.string);
}
