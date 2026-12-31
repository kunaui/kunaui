const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const a = std.testing.allocator;
const io = std.testing.io;
const file = @import("config").root ++ "/tests/fixtures/field-offset-pointers/fields_x86_64.so";

fn start(state: *State, t: *ui.Tester, path: []const u8, types: []const u8) !void {
    try t.init(a, state.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    errdefer t.deinit();
    const w = &state.workspace;
    w.open(path);
    try finish(state, t);
    w.openDialog(.types);
    t.settle(0.1);
    w.input.set(types);
    t.settle(0.1);
    try t.clickText("应用类型");
    try finish(state, t);
    try expect(w.types.success);
    t.key(.escape);
    t.settle(0.1);
}

fn show(state: *State, t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .key = ui.Shortcut.f(6), .shift = true }));
    try finish(state, t);
    try expect(state.workspace.dialog == .structures);
}

test "结构体浏览器按字段筛选，编辑只写草稿，应用保留前后声明" {
    const first = "struct Pair { int x; int y; };\n\t";
    const last = "\nstruct Cell { int x; int y; };";
    const original = first ++ "struct Packet { char tag; int value; char flags[3]; };" ++ last;
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try start(&state, &t, file, original);
    defer t.deinit();
    const w = &state.workspace;
    try show(&state, &t);
    t.key(.down);
    t.settle(0.1);
    try expect(t.hasText("LP64 估算 · 12 B") and t.hasText("+0x4") and t.hasText("+0x8") and t.hasText("flags[3]"));
    try t.runScript("type:Missing;key:down;key:enter");
    try expect(w.dialog == .structures and t.hasText("没有匹配的结构体"));
    try t.runScript("chord:ctrl+f;type:paCKEt.VAL;key:enter");
    try expect(w.dialog == .types and w.types.editor.mode == .form);
    try equal("Packet", w.types.editor.name.text());
    try equal(original, w.input.text());
    const value = &w.types.editor.fields.items[1].name;
    value.focus();
    value.want_selection = .{ 0, value.text().len };
    t.settle(0.1);
    t.typeText("count");
    try t.clickText("写入草稿");
    t.settle(0.1);
    const changed = first ++ "struct Packet {\n    char tag;\n    int count;\n    char flags[3];\n};" ++ last;
    try equal(changed, w.input.text());
    try equal(original, w.types.text);
    try t.clickText("应用类型");
    try finish(&state, &t);
    try equal(changed, w.types.text);
    t.key(.escape);
    try show(&state, &t);
    try t.runScript("type:count;click:新建;type:Draft");
    try expect(w.types.editor.mode == .form and w.types.editor.fields.items.len == 1);
    try equal("Draft", w.types.editor.name.text());
    t.key(.escape);
    try show(&state, &t);
    try equal(changed, w.types.text);
    try expect(!t.hasText("Draft") and t.hasText("Packet"));
}

test "结构体浏览器在离线窄屏按完整字段名跳转，不混入同名前缀或其他类型" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(file, tmp.dir, "sample.so", io, .{});
    const path = try tmp.dir.realPathFileAlloc(io, "sample.so", a);
    defer a.free(path);
    const db = try std.mem.concat(a, u8, &.{ path, ".kdb" });
    defer a.free(db);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try start(&state, &t, path, "struct Pair { int x; int x2; };\nstruct Cell { int x; int y; };");
    defer t.deinit();
    const w = &state.workspace;
    w.recovery.init(w, std.fs.path.dirname(path).?);
    try show(&state, &t);
    try expect(t.hasText("LP64 估算 · 8 B"));
    t.key(.escape);
    for ([_]u64{ 0x1000, 0x1020 }, [_][]const u8{ "Pair *", "Cell *" }) |address, kind| {
        w.openAt(address, .pseudocode);
        try finish(&state, &t);
        w.recompile(&.{.{ .kind = .type, .target = "a0", .value = kind, .parameter = true }});
        try finish(&state, &t);
        try expect(w.page().?.index.members.len == 3);
    }
    w.save(db);
    try finish(&state, &t);
    try tmp.dir.deleteFile(io, "sample.so");
    w.open(db);
    try finish(&state, &t);
    t.resize(390, 680);
    try show(&state, &t);
    try expect(w.offline and t.hasText("离线只读") and t.hasText("LP64 估算 · 8 B"));
    try expect(t.shortcut(.{ .key = ui.Shortcut.down, .alt = true }));
    try expect(t.shortcut(.{ .key = ui.Shortcut.enter, .ctrl = true }));
    t.settle(0.1);
    try equal("Pair.x2", w.input.text());
    try expect(w.dialog == .fields and w.fields.hits.items.len == 2);
    t.key(.down);
    t.key(.enter);
    try finish(&state, &t);
    try expect(w.offline and w.current.address == 0x1000 and w.selected_address == 0x1004);
    try show(&state, &t);
    try t.clickText("x");
    t.settle(0.1);
    try equal("Pair.x", w.input.text());
    try expect(w.dialog == .fields and w.fields.hits.items.len == 1 and t.hasText("Pair.x"));
    t.key(.enter);
    try finish(&state, &t);
    try expect(w.dialog == null and w.offline and w.source.token == w.page().?.index.members[2].token);
    try show(&state, &t);
    try expect(w.structures.field == 0);
    t.key(.escape);
    w.source.token = w.page().?.index.members[0].token;
    try show(&state, &t);
    try expect(w.structures.field == 1 and t.hasText("x2"));
}
