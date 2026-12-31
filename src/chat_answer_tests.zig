const std = @import("std");
const ui = @import("nanoui").ui;
const answer = @import("chat_answer.zig");
const expect = std.testing.expect;
const expectText = std.testing.expectEqualStrings;

const Message = struct {
    text: []const u8,

    fn view(self: *Message, c: *ui.Context) void {
        @import("style.zig").apply(c);
        const root = ui.div(c).column().wFull();
        defer root.end();
        answer.view(c, self.text);
    }

    fn mount(self: *Message, t: *ui.Tester) !void {
        try t.init(std.testing.allocator, ui.View.init(self, view), .{ .width = 280, .height = 640, .scale = 1 });
        t.settle(0.2);
    }
};

test "AI 回复 · 标题、列表和行内代码保留中文与未闭合标记" {
    var message: Message = .{ .text = "## 分析结果\n- **入口**为 `main`\n- 下一步\n\n等待 `结尾" };
    var t: ui.Tester = undefined;
    try message.mount(&t);
    defer t.deinit();
    const title = t.findText("分析结果") orelse return error.MissingTitle;
    const list = t.findText("• 入口为 main\n• 下一步") orelse return error.MissingList;
    const last = t.findText("等待 `结尾") orelse return error.MissingParagraph;
    try expect(title.y + title.h <= list.y and list.y + list.h <= last.y);
    try expect(!t.hasText("复制代码"));
    try expect(!t.ctx.animating and t.ctx.frame_in == null);
}

test "AI 回复 · 窄栏长标识符和代码完整换行，语言过长仍能复制" {
    const name: [160]u8 = @splat('W');
    const code = "  " ++ &name ++ "();";
    var message: Message = .{ .text = &name ++ "\n```" ++ &name ++ "\n" ++ code ++ "\n```\n结束" };
    var t: ui.Tester = undefined;
    try message.mount(&t);
    defer t.deinit();
    const prose = t.findText(&name) orelse return error.MissingParagraph;
    const source = t.findText(code) orelse return error.MissingCode;
    const copy = t.findText("复制代码") orelse return error.MissingCopy;
    const last = t.findText("结束") orelse return error.MissingEnd;
    try expect(prose.h > 44 and prose.x + prose.w <= t.size.w);
    try expect(source.h > 40 and source.x + source.w <= t.size.w);
    try expect(prose.y + prose.h <= copy.y and copy.y + copy.h <= source.y);
    try expect(copy.x >= 0 and copy.x + copy.w <= t.size.w);
    try expect(source.y + source.h <= last.y);
    try t.clickText("复制代码");
    try expectText(code, t.clipboard.items);
}

test "AI 回复 · 流式代码可复制，内容改变时旧按压不复制新代码" {
    var message: Message = .{ .text = "```zig\n" };
    var t: ui.Tester = undefined;
    try message.mount(&t);
    defer t.deinit();
    try expect(t.hasText("zig") and !t.hasText("复制代码"));
    message.text = "```zig\nconst x =";
    t.frame();
    try expect(t.hasText("const x ="));
    try t.clickText("复制代码");
    try expectText("const x =", t.clipboard.items);
    t.frame();
    try expect(t.hasText("已复制"));
    const button = t.findText("复制代码") orelse return error.MissingCopy;
    t.down(button.x + button.w / 2, button.y + button.h / 2);
    message.text = "```zig\nconst x = 2;\n```\n说明";
    t.frame();
    t.up();
    t.settle(0.2);
    try expect(t.hasText("说明") and !t.hasText("已复制"));
    try expectText("const x =", t.clipboard.items);
    try t.clickText("复制代码");
    try expectText("const x = 2;", t.clipboard.items);
}

test "AI 回复 · 较短围栏和行内标记在代码中原样保留" {
    const code = "  **原样**\r\n```\r\n````more\r\n\t`值`  ";
    var message: Message = .{ .text = "  ````cpp title\r\n" ++ code ++ "\r\n`````  \r\n~~~\n下一段\n~~~" };
    var t: ui.Tester = undefined;
    try message.mount(&t);
    defer t.deinit();
    try expect(t.hasText("cpp") and t.hasText(code) and t.hasText("下一段"));
    try t.clickText("复制代码");
    try expectText(code, t.clipboard.items);
}

test "AI 回复 · 不可信链接只作文本，隐藏控制符和损坏字节不能进入复制内容" {
    const link = "[查看](file:///tmp/example) <script>x</script>";
    const visible = "a�b�c�d�e";
    var message: Message = .{ .text = link ++ "\n```\na\x00b\u{202e}c\x1bd\xffe\n```" };
    var t: ui.Tester = undefined;
    try message.mount(&t);
    defer t.deinit();
    try expect(t.hasText(link) and t.hasText(visible));
    try t.clickText(link);
    try expectText("", t.clipboard.items);
    try t.clickText("复制代码");
    try expectText(visible, t.clipboard.items);
}
