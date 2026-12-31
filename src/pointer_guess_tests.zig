const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const support = @import("test_support.zig");
const a = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const fixtures = @import("config").root ++ "/tests/fixtures/";
const file = fixtures ++ "field-offset-pointers/fields_x86_64.so";

fn start(state: *State, t: *ui.Tester, sample: []const u8, address: u64, declarations: []const u8) !void {
    try t.init(a, state.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    errdefer t.deinit();
    const w = &state.workspace;
    w.open(sample);
    try support.finish(state, t);
    w.openDialog(.types);
    t.settle(0.1);
    w.input.set(declarations);
    t.settle(0.1);
    try support.clickTop(t, "应用类型");
    try support.finish(state, t);
    try expect(w.types.success);
    t.key(.escape);
    w.openAt(address, .pseudocode);
    try support.finish(state, t);
}

fn select(t: *ui.Tester, line: []const u8, name: []const u8) !void {
    const r = t.findText(line) orelse return error.MissingLine;
    const offset = std.mem.find(u8, line, name) orelse return error.MissingVariable;
    const x = @as(f32, @floatFromInt(offset + name.len / 2)) / @as(f32, @floatFromInt(line.len));
    t.click(r.x + r.w * x, r.y + r.h / 2);
    t.settle(0.1);
}

fn show(state: *State, t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .key = 'y', .ctrl = true, .alt = true, .shift = true }));
    try support.finish(state, t);
    try expect(state.workspace.dialog == .pointer_guess);
}

test "结构体指针 · 下标按强转步长换算，排除宽度和填充不符的字段，应用和撤销各一步" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try start(&state, &t, file, 0x1000,
        \\struct Near { char pad[4088]; int id; int window; };
        \\struct Narrow { char pad[4088]; short id; int window; };
        \\struct Blob { char bytes[4096]; };
    );
    defer t.deinit();
    const w = &state.workspace;
    w.recompile(&.{.{ .kind = .name, .target = "a1", .parameter = true, .value = "delta" }});
    try support.finish(&state, &t);
    const original = try a.dupe(u8, w.page().?.code);
    defer a.free(original);
    try select(&t, w.page().?.lines[0], "a0");
    try show(&state, &t);
    try expect(t.hasText("Near *") and t.hasText("Near.id") and t.hasText("Near.window"));
    try expect(t.hasText("+0xff8") and t.hasText("+0xffc") and t.hasText("4 B"));
    t.key(.enter);
    t.settle(0.1);
    try expect(w.dialog == .pointer_guess and w.page().?.request.edits.len == 1);
    try equal(original, w.page().?.code);
    try support.clickTop(&t, "应用指针类型");
    try support.finish(&state, &t);
    const edits = w.page().?.request.edits;
    try expect(w.dialog == null and edits.len == 2 and edits[1].kind == .type and edits[1].parameter);
    try equal("a0", edits[1].target);
    try equal("Near *", edits[1].value);
    try expect(t.containsText("Near *a0") and t.containsText("delta"));
    try expect(t.shortcut(.{ .key = 'z', .ctrl = true }));
    try support.finish(&state, &t);
    try equal(original, w.page().?.code);
    try expect(w.page().?.request.edits.len == 1);
}

test "结构体指针 · 相同布局只接受精确匹配原始操作数的字段标注，离线禁止提交" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try start(&state, &t, file, 0x1020,
        \\struct Cell { char pad[4096]; int flag; int count; };
        \\struct Page { char pad[4096]; int value; int window; };
    );
    defer t.deinit();
    const w = &state.workspace;
    try select(&t, w.page().?.lines[0], "a0");
    const stale = "dword ptr [RDX + 0x1000],ESI";
    try w.offset_view.restore(a, &.{.{ .address = 0x102c, .start = std.mem.find(u8, stale, "0x1000").?, .operands = stale, .label = "Cell.flag" }});
    try show(&state, &t);
    try expect(t.hasText("Cell、Page") and !t.hasText("应用指针类型"));
    _ = t.shortcut(.{ .key = ui.Shortcut.enter, .ctrl = true });
    t.settle(0.1);
    try expect(w.dialog == .pointer_guess and w.page().?.request.edits.len == 0);
    t.key(.escape);
    t.settle(0.1);
    const text = "dword ptr [RDI + 0x1000],ESI";
    try w.offset_view.restore(a, &.{.{ .address = 0x102c, .start = std.mem.find(u8, text, "0x1000").?, .operands = text, .label = "Page.value" }});
    w.offline = true;
    try show(&state, &t);
    try expect(t.hasText("Page *") and t.hasText("操作数 0x102c") and t.containsText("离线只读") and !t.hasText("应用指针类型"));
    t.key(.escape);
    t.settle(0.1);
    w.offline = false;
    t.resize(390, 680);
    t.settle(0.1);
    try show(&state, &t);
    try expect(t.hasText("Page.value") and t.hasText("Page.window"));
    try expect(t.shortcut(.{ .key = ui.Shortcut.enter, .ctrl = true }));
    try support.finish(&state, &t);
    try expect(w.dialog == null and w.page().?.request.edits.len == 1);
    try equal("Page *", w.page().?.request.edits[0].value);
}

test "结构体指针 · 标量局部变量缺少内存访问时不生成断言" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try start(&state, &t, fixtures ++ "got-slot-noreturn/status_x86_64.so", 0x1000, "struct Result { int status; };");
    defer t.deinit();
    try select(&t, "  status = (a0) ? 1 : 0;", "status");
    try show(&state, &t);
    try expect(t.containsText("没有可核对的直接内存访问") and !t.hasText("应用指针类型"));
    t.key(.escape);
    t.settle(0.1);
    try expect(state.workspace.page().?.request.edits.len == 0);
}
