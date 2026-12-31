const std = @import("std");
const ui = @import("nanoui").ui;
const App = @import("app.zig").State;
const W = @import("workspace.zig").Workspace;
const kuna = @import("kuna.zig");
const display = @import("enum_display.zig");
const literals = @import("literal_format.zig");
const finish = @import("test_support.zig").finish;
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const original = "return -1 + 0x10u + -1;";
const declarations =
    \\enum Status { Before = -0x2, Failed, Ready, Busy = 15, Finished, };
    \\enum Result { Unavailable = -1, NoResult = -1 };
;

fn library(w: *W, text: []const u8) !void {
    const copy = try a.dupe(u8, text);
    a.free(w.types.text);
    w.types.text = copy;
    w.listing.enums.refresh(w);
}

fn setup(app: *App, t: *ui.Tester, width: u16) !void {
    const w = &app.workspace;
    const path = "/offline/enum-display.so";
    w.inventory = try kuna.Snapshot.restore(a, .{ .kind = .functions, .path = path, .stamp = .{ .size = 64, .mtime = 0 } },
        \\{"functions":[{"name":"get_result","address":4096,"size":32}]}
    );
    const page = try kuna.Snapshot.restore(a, .{ .kind = .pseudocode, .path = path, .address = 4096 },
        \\{"functions":[{"code":"return -1 + 0x10u + -1;\n","tokens":[
        \\{"kind":"text","text":"return "},{"kind":"constant","text":"-1","address":4096},
        \\{"kind":"text","text":" + "},{"kind":"number","text":"0x10u"},
        \\{"kind":"text","text":" + "},{"kind":"integer","text":"-1"},{"kind":"text","text":";"}]}]}
    );
    try w.pages.put(a, .{ .kind = .pseudocode, .address = 4096 }, page);
    w.offline = true;
    w.auto.paused = true;
    w.filter();
    w.navigate(.{ .kind = .pseudocode, .symbol = 0, .address = 4096 });
    try library(w, declarations);
    try t.init(a, .init(app, App.view), .{ .width = width, .height = 720, .scale = 1 });
    t.settle(0.2);
}

fn rightClick(t: *ui.Tester, line: []const u8) !void {
    const rect = t.findText(line) orelse return error.MissingLine;
    t.rightClick(rect.x + 7.5 * rect.w / @as(f32, @floatFromInt(line.len)), rect.y + rect.h / 2);
    t.settle(0.1);
}

test "枚举显示 · 菜单选中同值别名，只改目标常量并在离线数据库中保留选择" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const db = try std.fs.path.join(a, &.{ dir, "enums.kdb" });
    defer a.free(db);
    var app = App.init(a, io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    try setup(&app, &t, 1220);
    defer t.deinit();
    const w = &app.workspace;
    try rightClick(&t, original);
    t.key(.right);
    t.key(.end);
    t.key(.up);
    t.key(.enter);
    t.settle(0.15);
    try expect(w.dialog == .enum_display and t.hasText("Failed") and t.hasText("Unavailable") and t.hasText("NoResult"));
    try expect(!w.book.dirty and t.hasText(original));
    t.key(.down);
    t.key(.enter);
    t.settle(0.2);
    const formatted = "return Unavailable + 0x10u + -1;";
    try expect(w.dialog == null and t.hasText(formatted) and w.book.dirty);
    try equal(original, w.page().?.lines[0]);
    try expect(w.listing.literals.columns(w.page().?, &w.listing.enums) >= formatted.len + 2);
    try rightClick(&t, formatted);
    try expect(t.shortcut(.{ .key = 'c', .ctrl = true }));
    try equal("Unavailable", t.clipboard.items);
    w.save(db);
    try finish(&app, &t);
    w.open(db);
    try finish(&app, &t);
    try expect(w.offline and t.hasText(formatted) and !w.book.dirty);
    const target = literals.Target.at(w.page().?, 0, 1).?;
    display.open(w, target);
    t.settle(0.15);
    t.key(.enter);
    t.settle(0.1);
    try expect(t.hasText(formatted) and !w.book.dirty);
    display.open(w, target);
    t.settle(0.15);
    try t.clickText("NoResult");
    t.settle(0.1);
    const renamed = "return NoResult + 0x10u + -1;";
    try expect(w.book.dirty and t.hasText(renamed));
    try rightClick(&t, renamed);
    t.key(.right);
    t.key(.end);
    t.key(.enter);
    t.settle(0.15);
    try expect(t.hasText(original));
}

test "枚举显示 · 窄屏取消、自动值变化和替换声明时不误选相同数值" {
    var app = App.init(a, io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    try setup(&app, &t, 390);
    defer t.deinit();
    const w = &app.workspace;
    const target = literals.Target.at(w.page().?, 0, 3).?;
    display.open(w, target);
    t.settle(0.2);
    try expect(t.hasText("Finished") and !t.hasText("Failed"));
    t.key(.escape);
    t.settle(0.1);
    try expect(w.dialog == null and !w.book.dirty);
    display.open(w, target);
    t.settle(0.2);
    try t.clickText("Finished");
    t.settle(0.1);
    const formatted = "return -1 + Finished + -1;";
    try expect(t.hasText(formatted));
    try library(w, "enum Status { Busy = 16, Finished };");
    t.settle(0.1);
    try expect(t.hasText(original));
    display.open(w, target);
    t.settle(0.1);
    try expect(t.hasText("Busy"));
    try library(w, "enum Other { Finished = 16 };");
    t.key(.enter);
    t.settle(0.1);
    try expect(w.dialog == null and t.hasText(original));
    try library(w, "enum Status { Finished = 16 }; enum Other { Finished = 17 };");
    display.open(w, target);
    t.settle(0.2);
    try expect(t.hasText("没有匹配的枚举常量"));
    try t.clickText("取消");
    try library(w, "struct Pair { int x; }; enum Status { Finished = 0x10 };");
    t.settle(0.2);
    try expect(t.hasText(formatted));
}

fn number(text: []const u8) literals.Number {
    return literals.Number.parse(.{ .kind = "constant", .text = text }).?;
}

test "枚举显示 · 64 位边界、不可求值的枚举及带符号常量不按位猜测" {
    var app = App.init(a, io);
    defer app.deinit();
    const w = &app.workspace;
    try library(w,
        \\enum Limit { Min = -9223372036854775808, Next, Max = 0x7fffffffffffffff };
        \\enum Implicit { Zero, One, MinusOne = -1 };
        \\enum Overflow { Last = 9223372036854775807, Wrapped };
        \\enum Complex { Known = 1, Shift = 1 << 3 };
    );
    const s = &w.listing.enums;
    try equal("Min", s.name("Limit.Min", number("-0x8000000000000000LL")).?);
    try equal("Next", s.name("Limit.Next", number("-9223372036854775807")).?);
    try equal("Max", s.name("Limit.Max", number("9223372036854775807ULL")).?);
    try equal("Zero", s.name("Implicit.Zero", number("-0")).?);
    try equal("One", s.name("Implicit.One", number("01u")).?);
    try expect(s.name("Complex.Known", number("1")) == null);
    try expect(s.name("Overflow.Last", number("9223372036854775807")) == null);
    try expect(s.name("Limit.Min", number("0x8000000000000000")) == null);
    try expect(s.name("Limit.Max", number("-9223372036854775809")) == null);
    try expect(s.name("Implicit.MinusOne", number("0xffffffffffffffffULL")) == null);
    try expect(s.name("Implicit.MinusOne", number("-1u")) == null);
}

test "枚举显示 · 旧数值记录可恢复，冒充枚举名的文本不能写入伪代码" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const old = try std.json.parseFromSliceLeaky(literals.Saved, arena.allocator(),
        \\{"entries":[{"target":{"pos":{"function":4096,"line":2,"token":7},"address":4100,"fingerprint":12},"format":"binary"}]}
    , .{});
    var state = literals.State{};
    defer state.deinit(a);
    try state.restore(a, old);
    const target = old.entries[0].target;
    try expect(state.get(target) == .binary);
    try std.testing.expectError(error.InvalidDatabase, state.restore(a, .{ .entries = &.{.{ .target = target, .format = .decimal, .enum_key = "Type.Name" }} }));
    for ([_]?[]const u8{ null, "", "NoTag", "Tag.", "Tag.Name+1", "Other.Enum.Name" }) |key| {
        try std.testing.expectError(error.InvalidDatabase, state.restore(a, .{ .entries = &.{.{ .target = target, .format = .enum_display, .enum_key = key }} }));
    }
    try expect(state.get(target) == .binary);
}
