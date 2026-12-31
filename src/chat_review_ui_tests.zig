const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const Review = @import("chat_review.zig").Review;
const a = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;

const rename =
    \\```kunaui
    \\[{"name":"rename","arguments":{"address":"0x1000","name":"check_state"}}]
    \\```
;

const Pane = struct {
    w: W,
    batch: Review = .{},

    fn view(p: *Pane, c: *ui.Context) void {
        @import("style.zig").apply(c);
        p.batch.sync(&p.w);
        const history = ui.div(c).column().sizeFull().scrollY().px(14).py(16).gap(10);
        defer history.end();
        @import("chat_review_ui.zig").view(&p.w, c, &p.batch);
    }

    fn mount(p: *Pane, t: *ui.Tester, reply: []const u8) !void {
        p.* = .{ .w = W.init(a, std.testing.io) };
        errdefer p.deinit();
        p.w.inventory = try @import("kuna.zig").Snapshot.restore(a, .{ .path = "private.so", .kind = .functions },
            \\{"functions":[{"name":"decode","address":4096,"size":8}]}
        );
        p.w.offline = true;
        p.w.filter();
        p.batch.parse(&p.w, 0x1000, reply);
        try t.init(a, .init(p, view), .{ .width = 280, .height = 640, .scale = 1 });
        t.settle(0.2);
    }

    fn deinit(p: *Pane) void {
        p.batch.deinit(a);
        p.w.deinit();
    }
};

fn click(t: *ui.Tester, label: []const u8) !void {
    try t.clickText(label);
    t.settle(0.15);
}

test "AI 建议 · 逐项查看、应用、跳过和撤销，不改动另一项" {
    var p: Pane = undefined;
    var t: ui.Tester = undefined;
    try p.mount(&t,
        \\```kunaui
        \\[{"name":"rename","arguments":{"address":"0x1000","name":"check_state"}},
        \\ {"name":"set_comment","arguments":{"address":"0x1000","comment":"确认返回值"}}]
        \\```
    );
    defer p.deinit();
    defer t.deinit();
    try expect(t.hasText("待确认") and t.hasText("decode") and t.hasText("check_state") and t.hasText("确认返回值"));
    try expect(!p.w.book.dirty and !t.hasText("撤销"));
    try click(&t, "应用");
    try equal("check_state", p.w.book.at(0x1000).alias);
    try equal("", p.w.book.at(0x1000).comment);
    try expect(t.hasText("已应用") and t.hasText("待确认"));
    try click(&t, "跳过");
    try expect(t.hasText("已跳过") and !t.hasText("应用"));
    try click(&t, "撤销");
    try expect(t.hasText("已撤销") and t.hasText("已跳过"));
    try equal("", p.w.book.at(0x1000).alias);
    try click(&t, "应用");
    try equal("check_state", p.w.book.at(0x1000).alias);
    try equal("", p.w.book.at(0x1000).comment);
}

test "AI 建议 · 窄栏长注释完整换行，调整宽度后应用全部内容" {
    const name: [150]u8 = @splat('W');
    const text = "先检查 " ++ &name ++ " 的返回值";
    const reply = "```kunaui\n[{\"name\":\"set_comment\",\"arguments\":{\"address\":\"0x1000\",\"comment\":\"" ++ text ++ "\"}}]\n```";
    var p: Pane = undefined;
    var t: ui.Tester = undefined;
    try p.mount(&t, reply);
    defer p.deinit();
    defer t.deinit();
    const narrow = t.findText(text) orelse return error.MissingComment;
    const skip = t.findText("跳过") orelse return error.MissingSkip;
    const apply = t.findText("应用") orelse return error.MissingApply;
    try expect(narrow.h > 40 and narrow.x + narrow.w <= t.size.w - 14);
    try expect(narrow.y + narrow.h <= skip.y and skip.x + skip.w < apply.x);
    try expect(apply.x + apply.w <= t.size.w - 14 and apply.y + apply.h <= t.size.h);
    t.resize(480, 640);
    t.settle(0.2);
    const wide = t.findText(text) orelse return error.MissingComment;
    try expect(wide.h < narrow.h and wide.x + wide.w <= t.size.w - 14);
    try click(&t, "应用");
    try equal(text, p.w.book.at(0x1000).comment);
    try click(&t, "撤销");
    try equal("", p.w.book.at(0x1000).comment);
    t.moveTo(1, 1);
    t.advance(1.5);
    try expect(!t.ctx.animating and t.ctx.frame_in == null);
}

test "AI 建议 · 按下后替换同一条建议或发生冲突，松开不会覆盖本地修改" {
    var p: Pane = undefined;
    var t: ui.Tester = undefined;
    try p.mount(&t, rename);
    defer p.deinit();
    defer t.deinit();
    const button = t.findText("应用") orelse return error.MissingApply;
    const x = button.x + button.w / 2;
    const y = button.y + button.h / 2;
    t.down(x, y);
    p.batch.deinit(a);
    p.batch = .{};
    p.batch.parse(&p.w, 0x1000, rename);
    t.frame();
    t.up();
    t.settle(0.15);
    try expect(!p.w.book.dirty and t.hasText("应用"));
    p.w.dialog = .help;
    t.frame();
    t.click(x, y);
    try expect(!p.w.book.dirty and !t.hasText("应用"));
    p.w.dialog = null;
    t.settle(0.15);
    t.down(x, y);
    _ = try @import("alias.zig").set(&p.w, 0x1000, "decode", false, "manual_name");
    t.frame();
    t.up();
    t.settle(0.15);
    try equal("manual_name", p.w.book.at(0x1000).alias);
    try expect(t.hasText("存在冲突") and !t.hasText("应用") and !t.hasText("撤销"));
    try click(&t, "跳过");
    try expect(t.hasText("已跳过"));
}

test "AI 建议 · 无效目标有原因且不可应用" {
    var p: Pane = undefined;
    var t: ui.Tester = undefined;
    try p.mount(&t,
        \\```kunaui
        \\[{"name":"rename","arguments":{"address":"0x2000","name":"unrelated"}}]
        \\```
    );
    defer p.deinit();
    defer t.deinit();
    try expect(t.hasText("无效建议") and !t.hasText("应用"));
    const reason = p.batch.items[0].message;
    try expect(reason.len != 0 and t.hasText(reason));
    try click(&t, "跳过");
    try expect(t.hasText("已跳过") and !p.w.book.dirty);
}

test "AI 建议 · 格式错误显示原因，不提供任何编辑操作" {
    var p: Pane = undefined;
    var t: ui.Tester = undefined;
    try p.mount(&t, "```kunaui\n[{]\n```");
    defer p.deinit();
    defer t.deinit();
    try expect(p.batch.message.len != 0 and t.hasText(p.batch.message));
    try expect(!t.hasText("应用") and !t.hasText("撤销") and !t.hasText("跳过"));
}
