const std = @import("std");
const types = @import("il2cpp_types.zig");
const Writer = std.Io.Writer;

pub const Status = enum { resolved, unresolved, conflict };
pub const max_depth = 8;
const primitive = [_][]const u8{ "", "void", "bool", "char", "sbyte", "byte", "short", "ushort", "int", "uint", "long", "ulong", "float", "double", "string" };

/// 查询和显示共用同一条解析路径。冲突优先于缺失。
pub fn resolve(ctx: types.Context, index: u32) Status {
    var walk: Walk = .{ .ctx = ctx };
    walk.visit(index, 0) catch unreachable;
    return walk.status;
}

/// 缺失的节点保留原始索引，其他实参仍可显示。
pub fn write(ctx: types.Context, out: *Writer, index: u32) Writer.Error!void {
    var walk: Walk = .{ .ctx = ctx, .out = out };
    try walk.visit(index, 0);
}

/// 返回借用缓冲区的完整类型名。
pub fn typeName(ctx: types.Context, index: u32, buffer: []u8) []const u8 {
    var out = Writer.fixed(buffer);
    write(ctx, &out, index) catch return "";
    return out.buffered();
}

const Walk = struct {
    ctx: types.Context,
    out: ?*Writer = null,
    status: Status = .resolved,
    path: [max_depth]u32 = undefined,
    // 深度之外再限制展开量，防止重复引用同一子树导致指数增长。
    remaining: usize = 4096,

    fn fallback(w: *Walk, index: u32, status: Status) Writer.Error!void {
        if (w.status != .conflict) w.status = status;
        if (w.out) |out| try out.print("type#{d}", .{index});
    }

    fn text(w: *Walk, s: []const u8) Writer.Error!void {
        if (w.out) |out| try out.writeAll(s);
    }

    fn visit(w: *Walk, index: u32, depth: usize) Writer.Error!void {
        if (depth == max_depth or w.remaining == 0 or index >= w.ctx.runtime.types.len) return w.fallback(index, .unresolved);
        for (w.path[0..depth]) |ancestor| if (ancestor == index) return w.fallback(index, .unresolved);
        w.path[depth] = index;
        w.remaining -= 1;
        const item = w.ctx.runtime.types[index];
        const kind: u8 = @truncate(item.bits >> 16);
        const version = w.ctx.data.version;
        const byref: u32 = if (version >= 28) 1 << 29 else if (version < 27) 1 << 30 else (1 << 29) | (1 << 30);
        if (item.bits & byref != 0) try w.text(if (item.bits & 2 != 0) "out " else "ref ");
        switch (kind) {
            1...0x0e => try w.text(primitive[kind]),
            0x16 => try w.text("TypedReference"),
            0x18 => try w.text("IntPtr"),
            0x19 => try w.text("UIntPtr"),
            0x1c => try w.text("object"),
            0x11, 0x12, 0x15 => {
                const generic = kind == 0x15;
                const class_index = (if (generic) item.definition else item.class_index) orelse return w.fallback(index, .unresolved);
                if (class_index >= w.ctx.data.classes.len) return w.fallback(index, .unresolved);
                const class = w.ctx.data.classes[class_index];
                if (!validName(class.name) or (class.namespace.len != 0 and !validName(class.namespace))) return w.fallback(index, .unresolved);
                var name = class.name;
                if (generic) {
                    if (item.class_index != null and item.class_index != class_index) return w.fallback(index, .conflict);
                    const count = item.generic_args.len;
                    if (count == 0 or count > w.remaining) return w.fallback(index, .unresolved);
                    // 编译器的 `N 后缀只能核对元数，不能用来推算实参。
                    if (std.mem.findScalarLast(u8, name, '`')) |tick| {
                        const suffix = name[tick + 1 ..];
                        if (tick == 0 or suffix.len == 0) return w.fallback(index, .unresolved);
                        for (suffix) |ch| if (!std.ascii.isDigit(ch)) return w.fallback(index, .unresolved);
                        const arity = std.fmt.parseInt(usize, suffix, 10) catch return w.fallback(index, .unresolved);
                        if (arity != count) return w.fallback(index, .conflict);
                        name = name[0..tick];
                    }
                }
                if (class.namespace.len > 0) {
                    try w.text(class.namespace);
                    try w.text(".");
                }
                try w.text(name);
                if (generic) {
                    try w.text("<");
                    for (item.generic_args, 0..) |arg, i| {
                        if (i > 0) try w.text(", ");
                        try w.visit(arg, depth + 1);
                    }
                    try w.text(">");
                }
            },
            0x13, 0x1e => {
                const i = item.parameter orelse return w.fallback(index, .unresolved);
                if (i >= w.ctx.data.generic_parameters.len) return w.fallback(index, .unresolved);
                const name = w.ctx.data.generic_parameters[i];
                if (!validName(name)) return w.fallback(index, .unresolved);
                try w.text(name);
            },
            0x0f, 0x1d => {
                const element = item.element orelse return w.fallback(index, .unresolved);
                try w.visit(element, depth + 1);
                try w.text(if (kind == 0x0f) "*" else "[]");
            },
            else => try w.fallback(index, .unresolved),
        }
    }
};

fn validName(name: []const u8) bool {
    for (name) |ch| if (ch < 32 or ch == 127) return false;
    return name.len != 0;
}
