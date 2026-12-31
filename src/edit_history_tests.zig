const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const history = @import("edit_history.zig");
const notes = @import("notes.zig");
const finish = @import("test_support.zig").finish;
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";

test {
    _ = @import("source_diff_tests.zig");
    _ = @import("struct_map_tests.zig");
    _ = @import("submenu_tests.zig");
    _ = @import("argument_tests.zig");
    _ = @import("structures_tests.zig");
    _ = @import("highlight_tests.zig");
    _ = @import("linear_tests.zig");
    _ = @import("definitions_tests.zig");
    _ = @import("function_append_tests.zig");
    _ = @import("gap_tests.zig");
    _ = @import("offset_tests.zig");
    _ = @import("function_remove_tests.zig");
    _ = @import("names_tests.zig");
    _ = @import("pointer_guess_tests.zig");
    _ = @import("stack_edit_tests.zig");
    _ = @import("union_choice_tests.zig");
    _ = @import("expr_cast_tests.zig");
    _ = @import("arm_inline_tests.zig");
    _ = @import("recover_proto_tests.zig");
    _ = @import("global_type_tests.zig");
    _ = @import("global_usage_tests.zig");
    _ = @import("switch_tests.zig");
    _ = @import("abi_evidence_tests.zig");
    _ = @import("liveness_tests.zig");
    _ = @import("indirect_tests.zig");
    _ = @import("pcode_tests.zig");
    _ = @import("class_layout_tests.zig");
    _ = @import("virtual_note_tests.zig");
    _ = @import("inferred_type_tests.zig");
    _ = @import("simplify_tests.zig");
    _ = @import("xref_graph_tests.zig");
    _ = @import("lifetime_tests.zig");
    _ = @import("data_flow_tests.zig");
    _ = @import("pseudo_search_tests.zig");
    _ = @import("segment_tests.zig");
    _ = @import("segment_elf_tests.zig");
    _ = @import("segment_macho_tests.zig");
    _ = @import("type_flow_tests.zig");
    _ = @import("local_label_tests.zig");
    _ = @import("dock_edges_tests.zig");
    _ = @import("data_listing_tests.zig");
    _ = @import("local_edit_tests.zig");
    _ = @import("field_link_tests.zig");
    _ = @import("data_defs_tests.zig");
}

fn setup(state: *State, t: *ui.Tester) !void {
    try t.init(a, state.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    errdefer t.deinit();
    const w = &state.workspace;
    w.open(sample);
    try finish(state, t);
    w.openAt(0x1000, .pseudocode);
    try finish(state, t);
}

fn replay(state: *State, t: *ui.Tester, redo: bool) !void {
    try expect(t.shortcut(.{ .key = 'z', .ctrl = true, .shift = redo }));
    try finish(state, t);
}

test "编辑历史跨视图撤销和重做，失败与取消保留原步骤，成功后可查看差异" {
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t);
    defer t.deinit();
    const w = &state.workspace;
    const original = try a.dupe(u8, w.page().?.code);
    defer a.free(original);
    try expect(!history.available(w, false) and !w.source_diff.available(0x1000));
    w.recompile(&.{.{ .kind = .name, .target = "status", .value = "exit_status" }});
    try finish(&state, &t);
    try expect(t.containsText("int exit_status;") and w.source_diff.available(0x1000));
    try expect(t.shortcut(.{ .key = 'd', .ctrl = true, .alt = true, .shift = true }));
    t.settle(0.2);
    try expect(w.dialog == .source_diff and t.hasText("伪代码差异"));
    t.key(.escape);
    w.openAt(0x102c, .assembly);
    try finish(&state, &t);
    const here = w.current;
    history.run(w, false);
    w.cancel();
    try expect(history.available(w, false) and !history.available(w, true));
    try replay(&state, &t, false);
    const key = @import("project.zig").Key{ .address = 0x1000, .kind = .pseudocode };
    try equal(original, w.pages.get(key).?.code);
    try expect(std.meta.eql(here, w.current));
    try replay(&state, &t, true);
    try expect(std.mem.find(u8, w.pages.get(key).?.code, "exit_status") != null and std.meta.eql(here, w.current));
    try replay(&state, &t, false);
    w.openAt(0x1000, .pseudocode);
    try finish(&state, &t);
    w.recompile(&.{.{ .kind = .type, .target = "status", .value = "UnknownType" }});
    try @import("test_support.zig").waitForJobs(&state, &t);
    try expect(w.error_message.text().len > 0 and history.available(w, true));
    try replay(&state, &t, true);
    try expect(t.containsText("int exit_status;"));
}

test "编辑历史独立恢复名称、注释和书签，输入框保留快捷键，新编辑清除重做" {
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t);
    defer t.deinit();
    const w = &state.workspace;
    _ = try @import("alias.zig").set(w, 0x1000, "joined", false, "reviewed");
    _ = try notes.setComment(w, w.note(), "状态码");
    @import("bookmarks.zig").set(w, w.note(), "检查点");
    try expect(w.mcp.history.len == 0);
    try replay(&state, &t, false);
    try expect(!w.note().marked);
    try equal("状态码", w.note().comment);
    try replay(&state, &t, false);
    try equal("reviewed", w.note().alias);
    try equal("", w.note().comment);
    try replay(&state, &t, false);
    try equal("joined", w.book.name(w.symbol().?));
    for (0..3) |_| try replay(&state, &t, true);
    try equal("检查点", w.note().label);
    try equal("状态码", w.note().comment);
    try equal("reviewed", w.note().alias);
    try replay(&state, &t, false);
    try expect(t.shortcut(.{ .key = 'f', .ctrl = true }));
    t.settle(0.2);
    t.typeText("rev");
    _ = t.shortcut(.{ .key = 'z', .ctrl = true, .shift = true });
    try expect(!w.note().marked and history.available(w, true));
    t.key(.escape);
    _ = try notes.setComment(w, w.note(), "确认");
    try expect(!history.available(w, true));
    var remote = w.note();
    remote.comment = "外部修改";
    w.book.put(a, remote);
    history.run(w, false);
    try equal("外部修改", w.note().comment);
    try expect(w.error_message.text().len > 0);
}

test "编辑历史撤销指令书签时保留其他客户端新增的注释与函数归属" {
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t);
    defer t.deinit();
    const w = &state.workspace;
    const addr = 0x100c;
    @import("bookmarks.zig").set(w, .{ .address = addr, .owner = 0x1000 }, "检查分支");
    var remote = w.book.at(addr);
    remote.comment = "外部备注";
    const tx = (try @import("mcp_history.zig").Transaction.create(w, &.{remote}, &.{}, w.types.text)).?;
    tx.commit(w);
    try replay(&state, &t, false);
    try expect(!w.book.at(addr).marked and w.book.at(addr).owner == 0x1000);
    try equal("外部备注", w.book.at(addr).comment);
    try replay(&state, &t, true);
    const undo = try w.mcp.history.undo(false);
    try undo.check(w);
    undo.commit(w);
    try equal("检查分支", w.book.at(addr).label);
    try equal("", w.book.at(addr).comment);
}

test "编辑历史将多函数签名和本地类型各记为一步，重开数据库后函数修改仍可重做" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const db = try std.fs.path.join(a, &.{ dir, "history.kdb" });
    defer a.free(db);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t);
    defer t.deinit();
    const w = &state.workspace;
    const types = "struct Pair { int x; int y; };";
    w.types.applyDeclarations(w, try a.dupe(u8, types));
    try finish(&state, &t);
    try equal(types, w.types.text);
    w.types.applySignatures(w, &.{
        .{ .address = 0x1000, .value = "unsigned int joined(int enabled)" },
        .{ .address = 0x102c, .value = "unsigned int wide_zero(void)" },
    });
    try finish(&state, &t);
    const second = @import("project.zig").Key{ .address = 0x102c, .kind = .pseudocode };
    try expect(w.types.success and w.pages.get(second).?.request.edits.len == 1);
    try replay(&state, &t, false);
    try expect(w.page().?.request.edits.len == 0 and w.pages.get(second).?.request.edits.len == 0);
    try equal(types, w.types.text);
    try replay(&state, &t, false);
    try equal("", w.types.text);
    try replay(&state, &t, true);
    try replay(&state, &t, true);
    try equal(types, w.types.text);
    try expect(t.containsText("unsigned int joined(int enabled)") and w.pages.get(second).?.request.edits.len == 1);
    w.save(db);
    try finish(&state, &t);
    w.open(db);
    try finish(&state, &t);
    try expect(!w.source_diff.available(0x1000));
    try replay(&state, &t, false);
    try expect(w.page().?.request.edits.len == 0 and w.pages.get(second).?.request.edits.len == 0);
    try replay(&state, &t, false);
    try equal("", w.types.text);
    w.save(db);
    try finish(&state, &t);
    w.open(db);
    try finish(&state, &t);
    try replay(&state, &t, true);
    try equal(types, w.types.text);
    try replay(&state, &t, true);
    try expect(t.containsText("unsigned int joined(int enabled)") and w.pages.get(second).?.request.edits.len == 1);
}

test "编辑历史离线重开保留时间顺序，新分支截断重做且不继承远程操作" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "test.so", io, .{});
    const input = try tmp.dir.realPathFileAlloc(io, "test.so", a);
    defer a.free(input);
    const path = try std.mem.concat(a, u8, &.{ input, ".kdb" });
    defer a.free(path);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1100, .height = 720, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(input);
    try finish(&state, &t);
    w.openAt(0x1000, .pseudocode);
    try finish(&state, &t);
    w.recompile(&.{.{ .kind = .name, .target = "status", .value = "exit_status" }});
    try finish(&state, &t);
    _ = try notes.setComment(w, w.note(), "检查返回值");
    @import("bookmarks.zig").set(w, w.note(), "待复核");
    var remote = w.book.at(0x102c);
    remote.comment = "远程备注";
    const tx = (try @import("mcp_history.zig").Transaction.create(w, &.{remote}, &.{}, w.types.text)).?;
    tx.commit(w);
    try replay(&state, &t, false);
    w.save(path);
    try finish(&state, &t);
    try tmp.dir.deleteFile(io, "test.so");
    w.open(path);
    try finish(&state, &t);
    t.resize(390, 680);
    try expect(w.offline and w.mcp.history.len == 0 and !w.note().marked);
    try equal("远程备注", w.book.at(0x102c).comment);
    try t.runScript("chord:ctrl+alt+z;wait:0.1;key:down;wait:0.1");
    try expect(w.dialog == .edit_history and t.containsText("仅预览") and t.containsText("exit_status"));
    t.key(.enter);
    try equal("检查返回值", w.note().comment);
    try t.runScript("key:up;wait:0.1;click:撤销此步;wait:0.1");
    try expect(w.dialog == null and w.note().comment.len == 0);
    try t.runScript("chord:ctrl+alt+z;wait:0.1");
    try expect(t.containsText("请先关联原文件"));
    try t.runScript("click:已撤销  2;wait:0.1;key:enter;wait:0.1");
    try equal("检查返回值", w.note().comment);
    try replay(&state, &t, true);
    try equal("待复核", w.note().label);
    try replay(&state, &t, false);
    _ = try notes.setComment(w, w.note(), "新的备注");
    w.save(path);
    try finish(&state, &t);
    w.open(path);
    try finish(&state, &t);
    try expect(!history.available(w, true));
    try replay(&state, &t, false);
    try equal("检查返回值", w.note().comment);
}

test "编辑历史拒绝无效事务及缺失页面，旧数据库仍按单函数逐项撤销" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const path = try std.fs.path.join(scratch, &.{ try tmp.dir.realPathFileAlloc(io, ".", scratch), "old.kdb" });
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try setup(&state, &t);
    defer t.deinit();
    const w = &state.workspace;
    w.recompile(&.{.{ .kind = .name, .target = "status", .value = "exit_status" }});
    try finish(&state, &t);
    w.save(path);
    try finish(&state, &t);
    const storage = @import("database.zig");
    var data = try storage.load(scratch, path);
    var legacy: std.ArrayList(storage.Entry) = .empty;
    var history_data: ?[]const u8 = null;
    for (data.entries) |e| {
        if (std.mem.eql(u8, e.kind, "edit_history")) {
            history_data = e.payload;
            continue;
        }
        var entry = e;
        if (std.mem.eql(u8, e.kind, "pseudocode")) {
            var doc = try std.json.parseFromSliceLeaky(std.json.Value, scratch, e.payload, .{});
            _ = doc.object.orderedRemove("legacy_edits");
            entry.payload = try std.json.Stringify.valueAlloc(scratch, doc, .{});
        }
        try legacy.append(scratch, entry);
    }
    var decoded: history.State = .{};
    defer decoded.deinit();
    try std.testing.expectError(error.InvalidDatabase, decoded.restore(a, scratch, &.empty, history_data.?));
    try std.testing.expectError(error.InvalidDatabase, decoded.restore(a, scratch, &w.pages,
        \\{"past":[{"annotations":[],"functions":[]}],"future":[]}
    ));
    data.entries = legacy.items;
    try storage.save(scratch, path, data);
    w.open(path);
    try finish(&state, &t);
    try expect(w.edits.past.len == 0 and t.containsText("int exit_status;"));
    try replay(&state, &t, false);
    try expect(t.containsText("int status;"));
    try replay(&state, &t, true);
    try expect(t.containsText("int exit_status;"));
}
