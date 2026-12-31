const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const support = @import("test_support.zig");
const finish = support.finish;
const globals = @import("globals.zig");
const pseudo = @import("pseudocode.zig");
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const a = std.testing.allocator;
const io = std.testing.io;
const fixture = @import("config").root ++ "/decompiler/crates/kuna-analysis/tests/fixtures/dwarf_globals_x86_64";

test {
    _ = @import("source_comment_tests.zig");
    _ = @import("data_lines_tests.zig");
}

fn point(t: *ui.Tester, line: []const u8, word: []const u8) !ui.Point {
    const r = t.findText(line) orelse return error.MissingLine;
    const at = std.mem.find(u8, line, word) orelse return error.MissingWord;
    const style: ui.TextStyle = .{ .size = 14, .mono = true };
    return .{ .x = r.x + ui.measureText(&t.ctx, line[0 .. at + word.len / 2], style, null).w, .y = r.y + r.h / 2 };
}

fn show(t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .ctrl = true, .shift = true, .key = 'u' }));
    t.settle(0.15);
    try expect(t.hasText("变量使用位置"));
}

test "全局使用 · 数据地址与指令独立，跨函数跳转、改名、离线恢复" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(fixture, tmp.dir, "sample", io, .{});
    const file = try tmp.dir.realPathFileAlloc(io, "sample", a);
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
    for ([_]u64{ 0x1040, 0x1160 }) |addr| {
        w.openAt(addr, .pseudocode);
        try finish(&state, &t);
    }
    const total = try point(&t, "  g_total += n;", "g_total");
    t.moveTo(total.x, total.y);
    t.advance(0.55);
    try expect(t.hasText("全局变量") and t.hasText("0x4020") and t.hasText("映射 0x116b"));
    t.click(total.x, total.y);
    t.settle(0.1);
    try expect(globals.addressOf(w) == 0x4020 and w.selected_address == 0x116b);
    try show(&t);
    try expect(w.usages.functions == 2 and w.usages.hits.items.len == 2 and w.usages.cursor == 1);
    try expect(w.usages.hits.items[0].mode == .read and w.usages.hits.items[1].mode == .read_write);
    try support.clickTop(&t, "写 0");
    try expect(w.usages.hits.items.len == 0 and t.containsText("没有此类访问"));
    try support.clickTop(&t, "全部 2");
    t.key(.up);
    t.key(.enter);
    t.settle(0.2);
    try expect(w.dialog == null and w.current.address == 0x1040 and w.selected_address == 0x1054 and globals.addressOf(w) == 0x4020);
    t.typeText("n");
    t.settle(0.1);
    try expect(w.rename_target == 0x4020 and t.hasText("重命名全局变量"));
    t.typeText("running_total");
    t.key(.enter);
    t.settle(0.15);
    try equal("running_total", w.book.at(0x4020).alias);
    try expect(w.book.at(0x1040).alias.len == 0 and t.containsText("(int)running_total"));
    t.key(.enter);
    t.settle(0.2);
    try expect(w.global().?.address == 0x4020);
    try show(&t);
    try expect(t.hasText("  running_total += n;"));
    t.key(.down);
    t.key(.enter);
    t.settle(0.2);
    try expect(w.current.address == 0x1160 and w.selected_address == 0x116b);
    t.typeText("y");
    t.settle(0.12);
    try expect(w.dialog == .global_type);
    t.typeText("unsigned long");
    t.key(.enter);
    try finish(&state, &t);
    try equal("unsigned long", @import("global_types.zig").get(w, 0x4020));
    try expect(w.dialog == null and w.current.kind == .pseudocode and w.current.address == 0x1160);
    try expect(t.shortcut(.{ .ctrl = true, .alt = true, .key = '3' }));
    try expect(!w.listing.data_lines);
    w.save(db);
    try finish(&state, &t);
    try tmp.dir.deleteFile(io, "sample");
    w.open(db);
    try finish(&state, &t);
    t.resize(390, 680);
    t.settle(0.2);
    try expect(w.offline);
    const after = try point(&t, "  running_total += n;", "running_total");
    t.click(after.x, after.y);
    try show(&t);
    try expect(w.usages.functions == 2 and t.hasText("0x1054") and t.hasText("0x116b"));
    try expect(!w.listing.data_lines);
    try support.clickTop(&t, "读 1");
    try expect(w.usages.functions == 1 and w.usages.hits.items.len == 1 and w.usages.hits.items[0].address == 0x1054);
    t.key(.enter);
    t.settle(0.2);
    try expect(w.loading == null and w.current.address == 0x1040 and globals.addressOf(w) == 0x4020);
    t.typeText("y");
    t.settle(0.15);
    try expect(t.hasText("unsigned long g_total;") and !t.hasText("应用类型"));
}

test "全局使用 · 右键、引用面板、X 和汇编操作数指向同一数据符号" {
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(fixture);
    try finish(&state, &t);
    w.openAt(0x1160, .pseudocode);
    try finish(&state, &t);
    const p = try point(&t, "  v1 = g_counter + n;", "g_counter");
    t.rightClick(p.x, p.y);
    t.settle(0.15);
    try expect(t.hasText("定位全局变量") and t.hasText("全局变量类型"));
    try support.clickTop(&t, "伪代码使用位置");
    try expect(w.usages.hits.items.len == 2 and w.usages.cursor == 0);
    try support.clickTop(&t, "写 1");
    try expect(w.usages.hits.items.len == 1 and w.usages.hits.items[0].address == 0x1172);
    t.key(.enter);
    t.settle(0.15);
    try expect(w.panels.code_line == 6 and w.selected_address == 0x1172 and globals.addressOf(w) == 0x4028);
    try expect(t.shortcut(.{ .ctrl = true, .alt = true, .key = 'x' }));
    t.settle(0.1);
    try expect(w.xrefs.target == 0x4028);
    t.typeText("x");
    try finish(&state, &t);
    try expect(w.current.kind == .references and w.current.address == 0x4028);
    w.openAt(0x1160, .assembly);
    try finish(&state, &t);
    const ins = w.page().?.instructions[0];
    const r = t.findText(ins.operands) orelse return error.MissingOperand;
    t.click(r.x + r.w * 0.84, r.y + r.h / 2);
    t.settle(0.1);
    try expect(globals.addressOf(w) == 0x4028 and w.selected_address == 0x1160);
    t.typeText("y");
    t.settle(0.12);
    try expect(w.dialog == .global_type and t.hasText("g_counter"));
    t.key(.escape);
    t.settle(0.1);
    try show(&t);
    try expect(w.usages.hits.items.len == 2);
    t.key(.escape);
    t.typeText("x");
    try finish(&state, &t);
    try expect(w.current.address == 0x4028 and w.current.kind == .references);
}

test "MCP 全局使用 · 只读分页、地址必填、查询不切换函数" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var state = State.init(a, io);
    defer state.deinit();
    var client = @import("mcp_source_tests.zig").Client{ .state = &state, .alloc = arena.allocator() };
    client.session.allow_source = false;
    client.session.allow_edits = false;
    const w = &state.workspace;
    w.openConfirmed(fixture);
    for ([_][]const u8{ "0x1160", "0x1040" }) |addr| _ = try client.call("navigate", .{ .address = addr, .view = "pseudocode" });
    const invalid = (try client.send("list_global_usages", struct {}{})).?;
    const rpc = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), invalid, .{});
    try expect(rpc.object.get("error").?.object.get("code").?.integer == -32602);
    const first = try client.call("list_global_usages", .{ .address = "0x4020", .limit = 1 });
    const one = first.object.get("items").?.array.items[0].object;
    try equal("0x1040", one.get("function").?.string);
    try equal("0x1054", one.get("instruction").?.string);
    const next = first.object.get("next_offset").?.integer;
    const rest = try client.call("list_global_usages", .{ .address = "0x4020", .offset = next });
    const two = rest.object.get("items").?.array.items[0].object;
    try equal("0x1160", two.get("function").?.string);
    try expect(two.get("line").?.integer == 6 and rest.object.get("next_offset").? == .null);
    try equal("0x116b", two.get("instruction").?.string);
    try equal("read", one.get("access").?.string);
    try equal("read_write", two.get("access").?.string);
    const filtered = try client.call("list_global_usages", .{ .address = "0x4020", .access = "read_write", .limit = 1 });
    try expect(filtered.object.get("next_offset").? == .null);
    try equal("0x116b", filtered.object.get("items").?.array.items[0].object.get("instruction").?.string);
    const bad = (try client.send("list_global_usages", .{ .address = "0x4020", .access = "execute" })).?;
    const failure = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), bad, .{});
    try expect(failure.object.get("error").?.object.get("code").?.integer == -32602);
    try expect(w.current.address == 0x1040 and w.current.kind == .pseudocode);
}

test "全局使用 · 旧标记、同名局部变量和不同地址不共享别名" {
    const Token = @import("source.zig").Token;
    const token = Token{ .kind = "global", .text = "data", .global = 0x4020 };
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    w.book.put(a, .{ .address = 0x4020, .owner = 0x4020, .alias = "amount", .data = true });
    try equal("amount", pseudo.display(w, token));
    for ([_]Token{ .{ .kind = "global", .text = "data", .address = 0x4020 }, .{ .kind = "variable", .text = "data", .variable = 1 }, .{ .kind = "global", .text = "data", .global = 0x4028 } }) |other| {
        try expect(!token.same(other));
        try equal("data", pseudo.display(w, other));
    }
}
