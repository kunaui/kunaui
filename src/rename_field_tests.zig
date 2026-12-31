const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const Record = @import("struct_editor.zig").Record;
const pseudo = @import("pseudocode.zig");
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const a = std.testing.allocator;
const io = std.testing.io;
const file = @import("config").root ++ "/tests/fixtures/field-offset-pointers/fields_x86_64.so";
const prefix = "struct Cell { int x; int y; };\nstruct Pair {\n    int x;\n\tint  ";
const suffix = ";\n};\ntypedef unsigned int Count;";
const other = @import("project.zig").Key{ .kind = .pseudocode, .address = 0x1020 };

fn prepare(state: *State, t: *ui.Tester, path: []const u8) !void {
    const w = &state.workspace;
    w.open(path);
    try finish(state, t);
    w.openDialog(.types);
    t.settle(0.1);
    w.input.set(prefix ++ "y" ++ suffix);
    t.settle(0.1);
    try t.clickText("应用类型");
    try finish(state, t);
    try expect(w.types.success);
    t.key(.escape);
    for ([_]u64{ other.address, 0x1000 }) |address| {
        w.openAt(address, .pseudocode);
        try finish(state, t);
        w.recompile(&.{
            .{ .kind = .type, .target = "a0", .value = "Pair *", .parameter = true },
            .{ .kind = .name, .target = "a1", .value = "y", .parameter = true },
        });
        try finish(state, t);
    }
    try equal("near_leaf", w.symbol().?.name);
}

fn select(state: *State, t: *ui.Tester) void {
    const w = &state.workspace;
    const page = w.page().?;
    const member = page.index.members[0];
    pseudo.jumpToken(w, page, member.line, member.token);
    t.settle(0.1);
    t.typeText("n");
    t.settle(0.1);
}

fn checkRename(state: *State) !void {
    const w = &state.workspace;
    try equal(prefix ++ "height" ++ suffix, w.types.text);
    for ([_]*const @import("kuna.zig").Snapshot{ w.page().?, w.pages.get(other).? }) |page| {
        try expect(page.request.edits.len == 2);
        try equal("Pair *", page.request.edits[0].value);
        try equal("y", page.request.edits[1].value);
        try expect(page.index.members.len == 3);
        for (page.index.members, 0..) |m, i| try equal(if (i == 2) "x" else "height", page.index.tokens[m.token].text);
        var parameters: usize = 0;
        for (page.index.tokens) |token| {
            if (token.is("parameter") and std.mem.eql(u8, token.text, "y")) parameters += 1;
        }
        try expect(parameters >= 2);
    }
}

test "N 改名仅更新所选字段，保留同名参数和相邻声明，缓存与数据库离线一致" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(file, tmp.dir, "sample.so", io, .{});
    const sample = try tmp.dir.realPathFileAlloc(io, "sample.so", a);
    defer a.free(sample);
    const db = try std.mem.concat(a, u8, &.{ sample, ".kdb" });
    defer a.free(db);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    try prepare(&state, &t, sample);
    const w = &state.workspace;
    const original = w.page().?;
    const text = "  a0[0x1ff].y = a0[0x1ff].y + y;";
    const rect = t.findText(text) orelse return error.MissingField;
    t.click(rect.x + rect.w * 12.5 / @as(f32, @floatFromInt(text.len)), rect.y + rect.h / 2);
    t.settle(0.1);
    t.typeText("n");
    t.settle(0.1);
    try expect(w.dialog == .rename_field and t.hasText("Pair.y"));
    try equal("y", w.input.text());
    t.typeText("x");
    try equal("x", w.input.text());
    for ([_][]const u8{ "x", "0bad", "struct", "y", "a[2]" }) |invalid| {
        w.input.set(invalid);
        t.settle(0.1);
        t.key(.enter);
        try expect(w.dialog_error != null and w.types.batch == null and w.page().? == original);
        try equal(prefix ++ "y" ++ suffix, w.types.text);
    }
    w.input.set("height");
    t.settle(0.1);
    t.key(.enter);
    try finish(&state, &t);
    try expect(w.dialog == null and w.types.success and w.book.dirty and !w.saved);
    try checkRename(&state);
    try equal("height", w.source.selected(w.page().?).?.text);
    w.openDialog(.fields);
    t.settle(0.1);
    try expect(w.fields.hits.items.len == 4 and t.hasText("Pair.height"));
    t.key(.escape);
    w.save(db);
    try finish(&state, &t);
    try tmp.dir.deleteFile(io, "sample.so");
    w.open(db);
    try finish(&state, &t);
    try checkRename(&state);
    select(&state, &t);
    try expect(w.offline and w.dialog == .rename_field and t.containsText("原文件不可用"));
    t.key(.enter);
    try expect(w.types.batch == null and !w.book.dirty);
}

test "字段验证时原文件丢失，整批保留上次保存的声明和缓存" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(file, tmp.dir, "sample.so", io, .{});
    const sample = try tmp.dir.realPathFileAlloc(io, "sample.so", a);
    defer a.free(sample);
    const db = try std.mem.concat(a, u8, &.{ sample, ".kdb" });
    defer a.free(db);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    try prepare(&state, &t, sample);
    const w = &state.workspace;
    w.save(db);
    try finish(&state, &t);
    const first = w.page().?;
    const second = w.pages.get(other).?;
    select(&state, &t);
    t.typeText("height");
    try tmp.dir.deleteFile(io, "sample.so");
    try t.clickText("应用改名");
    try finish(&state, &t);
    try expect(w.dialog == .rename_field and !w.types.success and w.offline);
    try expect(w.types.batch == null and w.saved and !w.book.dirty);
    try expect(first == w.page().? and second == w.pages.get(other).?);
    try equal(prefix ++ "y" ++ suffix, w.types.text);
}

test "自动推断的字段没有本地声明时禁止改名" {
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(file);
    try finish(&state, &t);
    w.openAt(0x1040, .pseudocode);
    try finish(&state, &t);
    select(&state, &t);
    try expect(w.dialog == .rename_field and t.containsText("无法在本地类型中确认"));
    try expect(!t.hasText("应用改名") and w.types.text.len == 0 and !w.book.dirty);
}

test "结构体标记与 typedef 定位同一字段，拒绝重复声明、循环别名与不明确成员" {
    const text = "typedef struct Item { int code; char *label[3]; } Entry;\ntypedef struct Item Alias;\ntypedef Alias Row;";
    const original = Record.find(text, "Item").?.member("label").?;
    for ([_][]const u8{ "Entry", "Alias", "Row" }) |name| {
        const field = Record.find(text, name).?.member("label").?;
        try equal("label[3]", field.name);
        try expect(field.name.ptr == original.name.ptr);
    }
    try equal("code", Record.find("typedef struct { int code; } Entry;", "Entry").?.member("code").?.name);
    try expect(Record.find(text ++ "struct Item { int code; };", "Item") == null);
    try expect(Record.find("typedef A B; typedef B A;", "A") == null);
    try expect(Record.find("struct A { int x; int x; };", "A").?.member("x") == null);
    try expect(Record.find("struct A { int x, y; };", "A").?.member("y") == null);
}
