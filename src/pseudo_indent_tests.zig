const std = @import("std");
const ui = @import("nanoui").ui;
const indent = @import("pseudo_indent.zig");

test "伪代码编辑器 · 回车继承缩进并展开花括号" {
    var buffer: ui.TextBuffer = .{};
    defer buffer.deinit();
    buffer.set("    if (x) {\n");
    const next = indent.afterNewline(&buffer, buffer.text().len);
    try std.testing.expectEqualStrings("    if (x) {\n        ", buffer.text());
    try std.testing.expectEqual(buffer.text().len, next);
    buffer.set("    return x;\n");
    const same = indent.afterNewline(&buffer, buffer.text().len);
    try std.testing.expectEqualStrings("    return x;\n    ", buffer.text());
    try std.testing.expectEqual(buffer.text().len, same);
}
