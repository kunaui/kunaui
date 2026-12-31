const std = @import("std");
const ui = @import("nanoui").ui;
const Allocator = std.mem.Allocator;

pub fn enabled(family: ?[]const u8) bool {
    // 系统等宽字体可能通过别名选中 Nerd Font。
    const list = family orelse return true;
    if (list.len == 0) return true;
    var names = std.mem.tokenizeScalar(u8, list, ',');
    while (names.next()) |name| {
        if (std.ascii.findIgnoreCase(name, "nerd") != null) return true;
        var words = std.mem.tokenizeAny(u8, name, " \t-");
        while (words.next()) |word| {
            for ([_][]const u8{ "NF", "NFM", "NFP", "monospace" }) |tag| {
                if (std.ascii.eqlIgnoreCase(word, tag)) return true;
            }
        }
    }
    return false;
}

pub fn text(a: Allocator, raw: []const u8) []const u8 {
    if (std.mem.find(u8, raw, "->") == null) return raw;
    return std.mem.replaceOwned(u8, a, raw, "->", "→") catch @panic("OOM");
}

pub const Row = struct {
    str: []const u8,
    spans: []const ui.Span,
    arrows: []const usize = &.{},
};

// 只改变绘制文本。每个合字多占一个 UTF-8 字节，记录显示位置供点击反查。
pub fn shape(a: Allocator, raw: []const u8, spans: []const ui.Span, family: ?[]const u8) Row {
    const plain = Row{ .str = raw, .spans = spans };
    if (!enabled(family)) return plain;
    const joined = text(a, raw);
    if (joined.len == raw.len) return plain;
    const arrows = a.alloc(usize, joined.len - raw.len) catch @panic("OOM");
    var from: usize = 0;
    for (arrows, 0..) |*pos, i| {
        const at = from + std.mem.find(u8, raw[from..], "->").?;
        pos.* = at + i;
        from = at + 2;
    }
    const out = a.dupe(ui.Span, spans) catch @panic("OOM");
    var n: usize = 0;
    for (out) |*span| {
        inline for (.{ "start", "end" }) |key| {
            const at = &@field(span, key);
            // 词元边界恰在两个字符之间时，将整个箭头归入左侧。
            while (n < arrows.len and arrows[n] < at.* + n) n += 1;
            at.* = @intCast(@max(at.* + n, if (n == 0) 0 else arrows[n - 1] + "→".len));
        }
    }
    return .{ .str = joined, .spans = out, .arrows = arrows };
}

pub fn original(arrows: []const usize, offset: usize) usize {
    var n: usize = 0;
    while (n < arrows.len and arrows[n] < offset) n += 1;
    return offset - n;
}
