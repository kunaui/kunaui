const std = @import("std");
const ui = @import("nanoui").ui;

pub fn afterNewline(buffer: *ui.TextBuffer, caret: usize) usize {
    var next_caret = caret;
    const code = buffer.text();
    if (caret == 0 or caret > code.len or code[caret - 1] != '\n') return caret;
    const previous_end = caret - 1;
    const previous_break = std.mem.lastIndexOfScalar(u8, code[0..previous_end], '\n');
    const previous_start = if (previous_break) |at| at + 1 else 0;
    const line = code[previous_start..previous_end];
    var indent_len: usize = 0;
    while (indent_len < line.len and (line[indent_len] == ' ' or line[indent_len] == '\t')) : (indent_len += 1) {}
    const indent = line[0..indent_len];
    const trimmed = std.mem.trim(u8, line, " \t\r");
    const extra = if (std.mem.endsWith(u8, trimmed, "{")) "    " else "";
    if (indent.len == 0 and extra.len == 0) return caret;
    if (extra.len != 0) {
        _ = buffer.insert(caret, extra);
        next_caret += extra.len;
    }
    if (indent.len != 0) {
        _ = buffer.insert(next_caret - extra.len, indent);
        return next_caret + indent.len;
    }
    return next_caret;
}
