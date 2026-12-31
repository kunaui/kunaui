const std = @import("std");
const C = @import("nanoui").ui.Context;

pub fn quote(c: *C, text: []const u8) []const u8 {
    return std.json.Stringify.valueAlloc(c.alloc(), text, .{}) catch "内存不足";
}

pub fn preview(c: *C, text: []const u8) []const u8 {
    if (text.len <= 128) return quote(c, text);
    var n: usize = 128;
    while (text[n] & 0xc0 == 0x80) n -= 1;
    return c.print("{s}…", .{quote(c, text[0..n])});
}
