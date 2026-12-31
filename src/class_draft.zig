const std = @import("std");
const layout = @import("type_layout.zig");
const source = @import("source.zig");
const keyword = @import("rename_field.zig").keyword;
const Table = @import("kuna.zig").VTable;
const Row = @import("class_members.zig").Row;
const Allocator = std.mem.Allocator;

const max_span = 1024 * 1024;
const max_members = 128;

pub const Draft = struct {
    append: []const u8,
    name: []const u8,
    gaps: usize,
    inherited: bool,
    skipped: bool,
};

// 同时避开标签、别名、前置声明和未解析的类型引用。
fn uniqueName(arena: Allocator, library: []const u8, table: Table) ![]const u8 {
    const base = if (source.identifier(table.name) and !keyword(table.name) and table.name[0] != '_')
        table.name
    else
        try std.fmt.allocPrint(arena, "Class_{x}", .{table.address});
    const stem = base[0..@min(120, base.len)];
    var names: std.StringHashMapUnmanaged(void) = .empty;
    var words = std.mem.tokenizeAny(u8, library, " \t\r\n;{}()[],*=:+-<>|&!%^~?.");
    while (words.next()) |word| {
        if (std.mem.startsWith(u8, word, stem)) try names.put(arena, word, {});
    }
    if (!names.contains(base)) return base;
    var buf: [128]u8 = undefined;
    var n: usize = 2;
    while (true) : (n += 1) {
        const candidate = std.fmt.bufPrint(&buf, "{s}_{d}", .{ stem, n }) catch unreachable;
        if (!names.contains(candidate)) return try arena.dupe(u8, candidate);
    }
}

const Builder = struct {
    out: *std.Io.Writer,
    end: u64 = 0,
    fields: usize = 0,
    gaps: usize = 0,

    fn reserve(b: *const Builder) !void {
        if (b.fields + b.gaps == max_members) return error.TooManyMembers;
    }

    fn gap(b: *Builder, until: u64) !void {
        if (until <= b.end) return;
        try b.reserve();
        try b.out.print("    unsigned char gap_{x}[{d}];\n", .{ b.end, until - b.end });
        b.gaps += 1;
        b.end = until;
    }

    fn field(b: *Builder, offset: u64, width: u64, kind: []const u8, ptr: bool) !void {
        try b.gap(offset);
        try b.reserve();
        try b.out.print("    {s}{s}_{x};\n", .{ kind, if (ptr) "vptr" else " field", offset });
        b.fields += 1;
        b.end = offset + width;
    }
};

// 成员视图已按偏移排序并标记整段重叠。基类没有可靠的长度，不能充当字段。
pub fn build(arena: Allocator, library: []const u8, table: Table, abi: layout.Abi, rows: []const Row) !Draft {
    if ((try source.declarations(arena, library)).len == 128) return error.TooManyDeclarations;
    const name = try uniqueName(arena, library, table);
    var out: std.Io.Writer.Allocating = .init(arena);
    if (library.len != 0 and library[library.len - 1] != '\n') try out.writer.writeByte('\n');
    try out.writer.print("struct {s} {{\n", .{name});
    var b = Builder{ .out = &out.writer };
    const types = layout.Types{ .abi = abi };
    var inherited = false;
    var skipped = false;
    var extent: u64 = 0;
    for (rows) |row| {
        if (row.kind == .base) {
            inherited = true;
            continue;
        }
        const off = row.offset orelse {
            skipped = true;
            continue;
        };
        const width = row.width orelse {
            skipped = true;
            continue;
        };
        if (width == 0) {
            skipped = true;
            continue;
        }
        if (off >= max_span or width > max_span - off) return error.SpanTooLarge;
        extent = @max(extent, off + width);
        if (row.overlap) {
            skipped = true;
            continue;
        }
        // 同一范围的多次读写只生成一次，虚表指针优先。
        if (off < b.end) continue;
        const ptr = row.kind == .vptr;
        const kind: []const u8 = if (ptr) "void *" else switch (width) {
            1 => "unsigned char",
            2 => "unsigned short",
            4 => "unsigned int",
            8 => "unsigned long long",
            else => {
                skipped = true;
                continue;
            },
        };
        // 只使用 C 内建类型，避免用户 typedef 改变宽度或对齐。
        const size = types.resolve(kind, "").?;
        if (width != size.bytes or off % size.alignment != 0) {
            skipped = true;
            continue;
        }
        try b.field(off, width, kind, ptr);
    }
    if (b.fields == 0) return error.NoEvidence;
    try b.gap(extent);
    try out.writer.writeAll("};");
    const text = out.written();
    if (library.len + text.len > 32768) return error.LibraryTooLarge;
    return .{ .append = text, .name = name, .gaps = b.gaps, .inherited = inherited, .skipped = skipped };
}
