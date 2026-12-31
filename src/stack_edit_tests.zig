const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const W = @import("workspace.zig").Workspace;
const kuna = @import("kuna.zig");
const frame = @import("frame.zig");
const support = @import("test_support.zig");
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const a = std.testing.allocator;
const io = std.testing.io;
const sample = @import("config").root ++ "/tests/fixtures/eh-frame-stack/ehstack32";

fn show(state: *State, t: *ui.Tester, query: []const u8) !void {
    try expect(t.shortcut(.{ .key = 'f', .ctrl = true, .alt = true }));
    try support.finish(state, t);
    const w = &state.workspace;
    try expect(w.dialog == .frame);
    w.frame.query.set(query);
    w.frame.filter(w, w.cached(.pseudocode).?);
    t.settle(0.12);
    try expect(w.frame.hits.items.len == 1);
}

test "栈帧按声明改名和修改参数类型，错误保留结果，撤销、恢复与离线只读" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "frame.elf", io, .{});
    const file = try tmp.dir.realPathFileAlloc(io, "frame.elf", a);
    defer a.free(file);
    const db = try std.mem.concat(a, u8, &.{ file, ".kdb" });
    defer a.free(db);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(file);
    try support.finish(&state, &t);
    try expect(w.jump("h"));
    try support.finish(&state, &t);
    try show(&state, &t, "-0x1c");
    const original = try a.dupe(u8, w.cached(.pseudocode).?.code);
    defer a.free(original);
    try expect(t.hasText("重命名") and t.hasText("修改类型"));
    t.typeText("n");
    t.settle(0.12);
    try expect(w.dialog == .variable and w.panels.code_line == 2);
    try equal("v1", w.input.text());
    t.typeText("7bad");
    t.key(.enter);
    t.settle(0.12);
    try expect(w.dialog == .variable and t.containsText("合法的 C 标识符"));
    try equal(original, w.page().?.code);
    w.input.set("frame_buffer");
    try support.clickTop(&t, "重新反编译");
    try support.finish(&state, &t);
    try expect(t.containsText("frame_buffer") and w.book.dirty);
    try show(&state, &t, "-0x1c");
    try support.clickTop(&t, "重命名");
    try equal("frame_buffer", w.input.text());
    t.key(.escape);
    t.settle(0.12);
    try expect(t.shortcut(.{ .key = 'z', .ctrl = true }));
    try support.finish(&state, &t);
    try equal(original, w.page().?.code);

    try show(&state, &t, "+0x4");
    try support.clickTop(&t, "修改类型");
    try expect(w.dialog == .retype and w.source.selected(w.page().?).?.is("parameter"));
    try equal("a0", w.source.selected(w.page().?).?.text);
    const replacement: []const u8 = if (std.mem.eql(u8, w.input.text(), "unsigned int")) "int" else "unsigned int";
    t.typeText("UnknownFrameType");
    t.key(.enter);
    try support.waitForJobs(&state, &t);
    try expect(w.error_message.text().len != 0);
    try equal(original, w.page().?.code);
    t.key(.escape);
    t.settle(0.12);
    try show(&state, &t, "+0x4");
    try expect(t.shortcut(.{ .key = 'y' }));
    t.settle(0.12);
    try expect(w.dialog == .retype);
    t.typeText(replacement);
    t.key(.enter);
    try support.finish(&state, &t);
    const changed = w.page().?;
    try expect(changed.request.edits.len == 1 and changed.request.edits[0].parameter);
    try equal(replacement, changed.index.locals[0].type_name);
    try show(&state, &t, "+0x4");
    try support.clickTop(&t, "修改类型");
    try equal(replacement, w.input.text());
    try support.clickTop(&t, "恢复整个函数");
    try support.finish(&state, &t);
    try equal(original, w.page().?.code);
    w.save(db);
    try support.finish(&state, &t);
    try tmp.dir.deleteFile(io, "frame.elf");
    w.open(db);
    try support.finish(&state, &t);
    t.resize(390, 680);
    t.settle(0.12);
    try show(&state, &t, "+0x4");
    try expect(w.offline and t.containsText("离线只读"));
    t.typeText("n");
    t.typeText("y");
    try expect(w.dialog == .frame and !w.busy());
    try equal(original, w.cached(.pseudocode).?.code);
}

fn frameView(w: *W, c: *ui.Context) void {
    const root = ui.div(c).column().sizeFull().p(12).gap(10);
    defer root.end();
    if (w.dialog == .frame) frame.view(w, c);
}

test "栈帧筛选框接受 N 和 Y，同偏移只编辑所选编号，筛选不消除映射歧义" {
    const req: kuna.Request = .{ .path = "frame.bin", .kind = .pseudocode, .address = 4096 };
    const snap = try kuna.Snapshot.restore(a, req,
        \\{"functions":[{"code":"p first tiny dup dup x z","variables":[
        \\ {"kind":"register"},
        \\ {"kind":"stack","name":"first","stack_offset":-8},
        \\ {"kind":"stack","name":"tiny","stack_offset":-8},
        \\ {"kind":"stack","name":"dup","stack_offset":-16},
        \\ {"kind":"stack","name":"dup","stack_offset":-20},
        \\ {"kind":"stack","name":"shared","stack_offset":-24},
        \\ {"kind":"arg","name":"arg1","stack_offset":4,"arg_index":0},
        \\ {"kind":"arg","name":"arg2","stack_offset":8,"arg_index":0}],
        \\ "stack_objects":[{"name":"orphan","stack_offset":-8}],"tokens":[
        \\ {"kind":"parameter","text":"p","decl":"parameter"},{"kind":"whitespace","text":" "},
        \\ {"kind":"variable","text":"first","decl":"local","variable":1},{"kind":"whitespace","text":" "},
        \\ {"kind":"variable","text":"tiny","decl":"local","variable":2},{"kind":"whitespace","text":" "},
        \\ {"kind":"variable","text":"dup","decl":"local","variable":3},{"kind":"whitespace","text":" "},
        \\ {"kind":"variable","text":"dup","decl":"local","variable":4},{"kind":"whitespace","text":" "},
        \\ {"kind":"variable","text":"x","decl":"local","variable":5},{"kind":"whitespace","text":" "},
        \\ {"kind":"variable","text":"z","decl":"local","variable":5}]}]}
    );
    var w = W.init(a, io);
    defer w.deinit();
    w.current = .{ .address = req.address, .kind = .pseudocode };
    try w.pages.put(a, .{ .address = req.address, .kind = req.kind }, snap);
    w.dialog = .frame;
    var t: ui.Tester = undefined;
    try t.init(a, .init(&w, frameView), .{ .width = 730, .height = 510, .scale = 1 });
    defer t.deinit();
    t.settle(0.12);
    for ([_][]const u8{ "-16", "shared", "arg1", "orphan" }, [_][]const u8{ "同名声明", "无唯一声明", "多个栈槽", "只读 · 栈对象" }) |query, reason| {
        w.frame.query.set(query);
        w.frame.filter(&w, snap);
        t.settle(0.12);
        try expect(w.frame.hits.items.len == 1 and t.containsText(reason));
        try expect(!t.hasText("重命名") and !t.hasText("修改类型"));
        t.typeText("n");
        t.typeText("y");
        try expect(w.dialog == .frame and w.source.token == null);
    }
    try support.clickTop(&t, "清除");
    t.typeText("n");
    t.typeText("y");
    t.settle(0.12);
    try equal("ny", w.frame.query.text());
    try expect(w.dialog == .frame and w.frame.hits.items.len == 1);
    t.key(.down);
    t.settle(0.12);
    try expect(t.shortcut(.{ .key = 'n' }));
    try expect(w.dialog == .variable and w.source.selected(snap).?.variable == 2);
    try equal("tiny", w.input.text());
}
