const std = @import("std");
const ui = @import("nanoui").ui;
const v = @import("style.zig");

const Lines = std.mem.SplitIterator(u8, .scalar);

// 仅在需要替换时分配。显示和复制使用同一份文本，避免隐藏控制符进入剪贴板。
pub fn safeText(c: *ui.Context, text: []const u8) ![]const u8 {
    return clean(c.alloc(), text);
}

pub fn clean(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    var sanitized: std.ArrayList(u8) = .empty;
    var start: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const rest = text[i..];
        const len = std.unicode.utf8ByteSequenceLength(rest[0]) catch 0;
        const valid = len != 0 and len <= rest.len and (len == 1 or std.unicode.utf8ValidateSlice(rest[0..len]));
        const n = if (valid) len else 1;
        const unsafe = switch (rest[0]) {
            '\n', '\t' => false,
            '\r' => rest.len == 1 or rest[1] != '\n',
            0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f, 0x7f => true,
            0xc2 => valid and rest[1] < 0xa0,
            0xe2 => valid and ((rest[1] == 0x80 and rest[2] >= 0xaa and rest[2] <= 0xae) or
                (rest[1] == 0x81 and rest[2] >= 0xa6 and rest[2] <= 0xa9)),
            else => false,
        };
        if (!valid or unsafe) {
            try sanitized.appendSlice(a, text[start..i]);
            try sanitized.appendSlice(a, &std.unicode.replacement_character_utf8);
            start = i + n;
        }
        i += n;
    }
    if (start == 0) return text;
    try sanitized.appendSlice(a, text[start..]);
    return sanitized.items;
}

pub const Fence = struct {
    marker: []const u8,
    language: []const u8,

    pub fn open(line: []const u8) ?Fence {
        if (line.len < 3 or (line[0] != '`' and line[0] != '~')) return null;
        var n: usize = 1;
        while (n < line.len and line[n] == line[0]) n += 1;
        if (n < 3) return null;
        var words = std.mem.tokenizeAny(u8, line[n..], " \t");
        return .{ .marker = line[0..n], .language = words.next() orelse "代码" };
    }

    // 只认独占一行、长度足够的结束标记。尚在接收时直接显示剩余内容。
    fn body(f: Fence, lines: *Lines) []const u8 {
        const start = lines.index orelse return "";
        while (lines.index) |offset| {
            const line = std.mem.trim(u8, lines.next().?, " \t\r");
            if (!std.mem.startsWith(u8, line, f.marker)) continue;
            if (std.mem.trimStart(u8, line[f.marker.len..], f.marker[0..1]).len != 0) continue;
            const code = lines.buffer[start..offset];
            if (code.len == 0) return "";
            return code[0 .. code.len - @as(usize, if (std.mem.endsWith(u8, code, "\r\n")) 2 else 1)];
        }
        return lines.buffer[start..];
    }
};

fn codeBlock(c: *ui.Context, language: []const u8, code: []const u8) void {
    const block = ui.div(c).column().wFull().rounded(7).bg(v.panel).px(10).py(6).gap(5);
    defer block.end();
    // 流式更新后不沿用旧内容的按压状态和复制提示。
    ui.key(c, code);
    const bar = ui.div(c).row().wFull().itemsCenter().gap(6);
    const name = ui.div(c).column().w(0).grow().clip();
    v.text(c, language, 12, v.muted);
    name.end();
    if (code.len != 0) {
        const copied = c.state(struct { until: f64 = 0 }, "copy");
        if (copied.until > c.time) {
            v.text(c, "已复制", 12, v.mint);
            c.frameIn(@floatCast(copied.until - c.time));
        }
        if (v.action(c, "", "复制代码", "", false, true)) {
            c.clipboard.write(c.clipboard.ctx, code);
            copied.until = c.time + 1.5;
            c.changed = true;
        }
    }
    bar.end();
    if (code.len != 0) {
        v.rule(c);
        ui.text(c, code, .{ .size = 13, .line_height = 20, .mono = true, .color = v.ink, .wrap = true });
    }
}

fn paragraph(c: *ui.Context, source: []const u8, heading: bool) void {
    const text = std.mem.trimEnd(u8, source, "\r\n");
    if (text.len == 0) return;
    const style: ui.TextStyle = .{
        .size = if (heading) 16 else 14,
        .line_height = if (heading) 24 else 22,
        .color = v.ink,
        .wrap = true,
    };
    // 原生富文本只生成字形和样式，链接、图片和 HTML 不触发操作。
    if (!heading and std.mem.findAny(u8, text, "`*_\\-+") == null) return ui.text(c, text, style);
    ui.markdown.view(c, text, style, .{ .code_color = v.blue, .code_background = v.selected });
}

/// 父级管理消息标识和滚动，这里只绘制回复正文。
pub fn view(c: *ui.Context, text: []const u8) void {
    const source = safeText(c, text) catch return v.text(c, "无法显示回复", 13, v.red);
    const content = ui.div(c).column().wFull().gap(8);
    defer content.end();
    var lines = std.mem.splitScalar(u8, source, '\n');
    var start: usize = 0;
    while (lines.index) |offset| {
        const line = std.mem.trim(u8, lines.next().?, " \t\r");
        const fence = Fence.open(line);
        const title = std.mem.trimStart(u8, line, "#");
        const level = line.len - title.len;
        const heading = level > 0 and level <= 6 and std.mem.startsWith(u8, title, " ");
        if (line.len != 0 and fence == null and !heading) continue;
        paragraph(c, source[start..offset], false);
        if (fence) |f| {
            ui.keyInt(c, offset);
            codeBlock(c, f.language, f.body(&lines));
        } else if (heading) paragraph(c, line, true);
        start = lines.index orelse source.len;
    }
    paragraph(c, source[start..], false);
}
