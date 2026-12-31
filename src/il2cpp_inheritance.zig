const meta = @import("il2cpp_metadata.zig");

pub const max_depth = 64;

// 父类表来自元数据，遇到循环或坏索引立即停止。
pub fn chain(classes: []const meta.Class, start: usize, out: *[max_depth]usize) usize {
    if (start >= classes.len) return 0;
    var count: usize = 0;
    var current = start;
    while (count < max_depth) {
        out[count] = current;
        count += 1;
        const parent = classes[current].parent orelse break;
        if (parent >= classes.len) break;
        var seen = false;
        for (out[0..count]) |item| if (item == parent) {
            seen = true;
            break;
        };
        if (seen) break;
        current = parent;
    }
    return count;
}

pub fn fullName(c: meta.Class, buffer: []u8) []const u8 {
    var n: usize = 0;
    if (c.namespace.len > 0) {
        if (c.namespace.len + 1 > buffer.len) return "";
        @memcpy(buffer[0..c.namespace.len], c.namespace);
        n = c.namespace.len;
        buffer[n] = '.';
        n += 1;
    }
    if (n + c.name.len > buffer.len) return "";
    @memcpy(buffer[n..][0..c.name.len], c.name);
    return buffer[0 .. n + c.name.len];
}

pub fn relation(classes: []const meta.Class, start: usize, buffer: []u8) []const u8 {
    var indices: [max_depth]usize = undefined;
    const count = chain(classes, start, &indices);
    var n: usize = 0;
    var name: [512]u8 = undefined;
    var i = count;
    while (i > 0) {
        i -= 1;
        const text = fullName(classes[indices[i]], &name);
        if (text.len == 0 or n + text.len + @intFromBool(n != 0) > buffer.len) return "";
        if (n != 0) {
            buffer[n] = ' ';
            n += 1;
        }
        @memcpy(buffer[n..][0..text.len], text);
        n += text.len;
    }
    return buffer[0..n];
}
