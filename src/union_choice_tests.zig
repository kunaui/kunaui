const std = @import("std");
const ui = @import("nanoui").ui;
const App = @import("app.zig").State;
const W = @import("workspace.zig").Workspace;
const Snapshot = @import("kuna.zig").Snapshot;
const choice = @import("union_choice.zig");
const pseudo = @import("pseudocode.zig");
const finish = @import("test_support.zig").finish;
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;

const library =
    \\union Value { int bits; unsigned long payload; char bytes[8]; };
    \\typedef union Value Word;
    \\struct Box { Word value; int bits; };
;
const original = "p->bits = p->bits + box->value.bits + box->bits;";
const updated = "p->bits = p->payload + box->value.bits + box->bits;";
const original_display = "p→bits = p→bits + box→value.bits + box→bits;";
const updated_display = "p→bits = p→payload + box→value.bits + box→bits;";
const path = "/offline/word.so";
const code =
    \\{"functions":[{"code":"void add(Word *p, Box *box)\np->bits = p->bits + box->value.bits + box->bits;\nunknown()->bits;\n","tokens":[
    \\ {"kind":"type","text":"void "},{"kind":"function","text":"add"},{"kind":"operator","text":"("},
    \\ {"kind":"type","text":"Word *"},{"kind":"parameter","decl":"parameter","text":"p"},{"kind":"text","text":", "},
    \\ {"kind":"type","text":"Box *"},{"kind":"parameter","decl":"parameter","text":"box"},{"kind":"operator","text":")"},{"kind":"newline","text":"\n"},
    \\ {"kind":"parameter","text":"p"},{"kind":"operator","text":"->"},{"kind":"field","text":"bits","address":4100},{"kind":"text","text":" = "},
    \\ {"kind":"parameter","text":"p"},{"kind":"operator","text":"->"},{"kind":"field","text":"bits","address":4100},{"kind":"text","text":" + "},
    \\ {"kind":"parameter","text":"box"},{"kind":"operator","text":"->"},{"kind":"field","text":"value"},{"kind":"operator","text":"."},
    \\ {"kind":"field","text":"bits","address":4100},{"kind":"text","text":" + "},{"kind":"parameter","text":"box"},
    \\ {"kind":"operator","text":"->"},{"kind":"field","text":"bits","address":4100},{"kind":"operator","text":";"},{"kind":"newline","text":"\n"},
    \\ {"kind":"function","text":"unknown"},{"kind":"operator","text":"("},{"kind":"operator","text":")"},{"kind":"operator","text":"->"},
    \\ {"kind":"field","text":"bits","address":4104},{"kind":"operator","text":";"},{"kind":"newline","text":"\n"}],
    \\ "line_mappings":[{"line_number":2,"addresses":[4100]},{"line_number":3,"addresses":[4104]}]}]}
;

fn declarations(w: *W, text: []const u8) !void {
    const copy = try a.dupe(u8, text);
    a.free(w.types.text);
    w.types.text = copy;
}

fn setup(app: *App, t: *ui.Tester, width: u16) !void {
    const w = &app.workspace;
    w.inventory = try Snapshot.restore(a, .{ .kind = .functions, .path = path, .stamp = .{ .size = 64, .mtime = 0 } },
        \\{"functions":[{"name":"add","address":4096,"size":16}]}
    );
    const page = try Snapshot.restore(a, .{ .kind = .pseudocode, .path = path, .address = 4096 }, code);
    try w.pages.put(a, .{ .kind = .pseudocode, .address = 4096 }, page);
    w.offline = true;
    w.auto.paused = true;
    w.layouts.hidden = true;
    w.filter();
    w.navigate(.{ .kind = .pseudocode, .address = 4096, .symbol = 0 });
    try declarations(w, library);
    try t.init(a, app.content(), .{ .width = width, .height = 760, .scale = 1 });
    t.settle(0.2);
}

fn select(w: *W, i: usize) void {
    const p = w.page().?;
    const m = p.index.members[i];
    pseudo.jumpToken(w, p, m.line, m.token);
}

test "Alt+Y 在同址读写中只替换一次访问，复制和离线恢复使用相同成员" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const db = try std.fs.path.join(a, &.{ dir, "union.kdb" });
    defer a.free(db);
    var app = App.init(a, io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    try setup(&app, &t, 1220);
    defer t.deinit();
    const w = &app.workspace;
    const page = w.page().?;
    const m = page.index.members[1];
    const rect = t.findText(original_display) orelse return error.MissingMappedLine;
    const x = rect.x + rect.w * (@as(f32, @floatFromInt(m.column)) + 2) / @as(f32, @floatFromInt(original.len));
    t.click(x, rect.y + rect.h / 2);
    t.settle(0.1);
    try expect(w.source.token == m.token and choice.available(w));
    try expect(t.shortcut(.{ .key = 'y', .alt = true }));
    t.settle(0.15);
    try expect(w.dialog == .union_choice and t.hasText("unsigned long") and t.hasText("bytes[8]"));
    t.key(.down);
    t.key(.enter);
    t.settle(0.12);
    try expect(w.dialog == null and t.hasText(updated_display) and w.book.dirty);
    try expect(page == w.page().? and page.request.edits.len == 0 and w.loading == null);
    try equal(library, w.types.text);
    try equal(original, page.lines[1]);
    try expect(pseudo.columns(w, page) >= updated.len + 2);
    const spans = try a.alloc(ui.Span, page.index.row(1).len);
    defer a.free(spans);
    try equal(updated, pseudo.lineText(w, &t.ctx, page, 1, spans));
    for (spans, page.index.starts[1]..) |span, token| {
        try expect((span.background != null) == (token == m.token));
        if (token == m.token) try equal("payload", updated[span.start..span.end]);
    }
    pseudo.copy(w, &t.ctx, page);
    try equal("void add(Word *p, Box *box)\n" ++ updated ++ "\nunknown()->bits;\n", t.clipboard.items);
    const changed = t.findText(updated_display) orelse return error.MissingUpdatedLine;
    t.rightClick(changed.x + changed.w * (@as(f32, @floatFromInt(m.column)) + 5) / @as(f32, @floatFromInt(updated.len)), changed.y + changed.h / 2);
    t.settle(0.1);
    try expect(t.shortcut(.{ .key = 'c', .ctrl = true }));
    try equal("payload", t.clipboard.items);
    w.save(db);
    try finish(&app, &t);
    w.open(db);
    try finish(&app, &t);
    try expect(w.offline and !w.book.dirty and t.hasText(updated_display));
    select(w, 1);
    choice.open(w);
    t.settle(0.1);
    t.key(.enter);
    t.settle(0.1);
    try expect(!w.book.dirty and t.hasText(updated_display));
    choice.open(w);
    t.settle(0.1);
    try t.clickText("恢复原始");
    t.settle(0.1);
    try expect(w.book.dirty and t.hasText(original_display) and !w.union_choice.has(4096));
}

test "联合体选择拒绝未知类型、歧义别名、过期声明和移动后的标记" {
    var app = App.init(a, io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    try setup(&app, &t, 390);
    defer t.deinit();
    const w = &app.workspace;
    for ([_]usize{ 2, 4, 5 }) |i| {
        select(w, i);
        try expect(!choice.available(w));
    }
    select(w, 3);
    try expect(choice.available(w));
    choice.open(w);
    t.settle(0.1);
    t.key(.escape);
    t.settle(0.1);
    try expect(!w.book.dirty and w.dialog == null);
    choice.open(w);
    t.settle(0.1);
    try declarations(w, "union Word { long bits; float whole; };");
    t.key(.enter);
    t.settle(0.1);
    try expect(!w.book.dirty and w.dialog == null);
    select(w, 0);
    for ([_][]const u8{
        "union Word { int bits; long bits; };",
        "union Word { int bits; }; union Word { int bits; float whole; };",
        "union Value { int bits; float whole; }; typedef struct Value Word;",
        "union Value { int bits; }; typedef union Value Word; typedef Unknown Word;",
        "struct Word { int bits; float whole; };",
    }) |bad| {
        try declarations(w, bad);
        try expect(!choice.available(w));
    }
    try declarations(w, library);
    select(w, 3);
    choice.open(w);
    t.settle(0.12);
    try t.clickText("bytes[8]");
    t.settle(0.1);
    const page = w.page().?;
    try equal("p->bits = p->bits + box->value.bytes + box->bits;", pseudo.lineText(w, &t.ctx, page, 1, null));
    const other = try Snapshot.restore(a, .{ .kind = .pseudocode, .path = path, .address = 8192 }, code);
    defer other.destroy();
    try equal(original, pseudo.lineText(w, &t.ctx, other, 1, null));
    try declarations(w, "union Value { int bits; unsigned long payload; int bytes[8]; }; typedef union Value Word; struct Box { Word value; int bits; };");
    try equal(original, pseudo.lineText(w, &t.ctx, page, 1, null));
    try declarations(w, library);
    const shifted = try std.mem.replaceOwned(u8, a, code, " + ", " - ");
    defer a.free(shifted);
    const recompiled = try Snapshot.restore(a, .{ .kind = .pseudocode, .path = path, .address = 4096 }, shifted);
    defer recompiled.destroy();
    try equal("p->bits = p->bits - box->value.bits - box->bits;", pseudo.lineText(w, &t.ctx, recompiled, 1, null));
}
