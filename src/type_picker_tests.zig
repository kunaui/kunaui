const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const support = @import("test_support.zig");
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const a = std.testing.allocator;
const fixtures = @import("config").root ++ "/tests/fixtures/";

fn open(state: *State, t: *ui.Tester, sample: []const u8) !void {
    try t.init(a, state.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    errdefer t.deinit();
    const w = &state.workspace;
    w.open(sample);
    try support.finish(state, t);
    w.openAt(0x1000, .pseudocode);
    try support.finish(state, t);
}

fn token(t: *ui.Tester, line: []const u8, name: []const u8, right: bool) !void {
    const r = t.findText(line) orelse return error.MissingLine;
    const offset = std.mem.find(u8, line, name) orelse return error.MissingVariable;
    const x = r.x + r.w * @as(f32, @floatFromInt(offset + name.len / 2)) / @as(f32, @floatFromInt(line.len));
    if (right) t.rightClick(x, r.y + r.h / 2) else t.click(x, r.y + r.h / 2);
    t.settle(0.1);
}

test "右键参数选择本地结构体指针，确认后重编译并可撤销" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&state, &t, fixtures ++ "field-offset-pointers/fields_x86_64.so");
    defer t.deinit();
    const w = &state.workspace;
    w.openDialog(.types);
    t.settle(0.1);
    w.input.set("struct Pair { int x; int y; };\ntypedef unsigned int Count;\nenum Status { Failed, Ready };");
    t.settle(0.1);
    try t.clickText("应用类型");
    try support.finish(&state, &t);
    try expect(w.types.success);
    t.key(.escape);
    t.settle(0.1);
    const original = try a.dupe(u8, w.page().?.code);
    defer a.free(original);
    try token(&t, w.page().?.lines[0], "a0", true);
    try t.runScript("click:修改变量类型;click:筛选类型;type:COUNT");
    try expect(t.hasText("Count") and t.hasText("Count *") and !t.hasText("Pair *"));
    try t.runScript("chord:ctrl+f;type:Status;key:down;key:enter");
    try equal("Status *", w.input.text());
    try t.runScript("chord:ctrl+f;type:pAiR*;click:Pair *");
    try equal("Pair *", w.input.text());
    try expect(w.dialog == .retype and w.page().?.request.edits.len == 0);
    t.key(.enter);
    try support.finish(&state, &t);
    try expect(t.containsText("Pair *a0") and t.containsText("].y"));
    const edits = w.page().?.request.edits;
    try expect(edits.len == 1 and edits[0].kind == .type and edits[0].parameter);
    try expect(t.shortcut(.{ .key = 'z', .ctrl = true }));
    try support.finish(&state, &t);
    try equal(original, w.page().?.code);
    try expect(w.types.text.len != 0);
}

test "窄屏 Y 修改局部变量，筛选保留手写草稿，键盘填入后才提交" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&state, &t, fixtures ++ "got-slot-noreturn/status_x86_64.so");
    defer t.deinit();
    const w = &state.workspace;
    t.resize(390, 680);
    t.settle(0.2);
    const expr = "  status = (a0) ? 1 : 0;";
    try token(&t, expr, "status", false);
    try t.runScript("type:y;type:unsigned long;chord:ctrl+f;type:NoSuchType;key:enter");
    try expect(w.dialog == .retype and t.hasText("没有匹配的类型"));
    try equal("unsigned long", w.input.text());
    try t.runScript("chord:ctrl+f;type:UNSIGNED INT;key:down;key:up;key:enter");
    try equal("unsigned int", w.input.text());
    try expect(w.dialog == .retype and w.page().?.request.edits.len == 0);
    t.key(.enter);
    try support.finish(&state, &t);
    try expect(t.containsText("unsigned int status;"));
    const edits = w.page().?.request.edits;
    try expect(edits.len == 1 and edits[0].kind == .type and !edits[0].parameter);
    try equal("status", edits[0].target);
    try token(&t, expr, "status", false);
    try t.runScript("type:y;key:down;key:down;key:down;key:enter");
    try equal("char *", w.input.text());
    t.key(.escape);
    try expect(w.dialog == null and w.page().?.request.edits.len == 1);
    try token(&t, expr, "status", false);
    try t.runScript("type:y;type:UnknownType;key:enter");
    try support.waitForJobs(&state, &t);
    try expect(w.error_message.text().len > 0 and t.containsText("unsigned int status;"));
    t.key(.escape);
    try expect(t.shortcut(.{ .key = 'z', .ctrl = true }));
    try support.finish(&state, &t);
    try expect(w.page().?.request.edits.len == 0 and t.containsText("int status;"));
}
