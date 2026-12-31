const std = @import("std");
const source = @import("source.zig");
const layout = @import("type_layout.zig");
const Record = @import("struct_editor.zig").Record;
const keyword = @import("rename_field.zig").keyword;
const identifier = @import("mcp_source.zig").identifier;
const Value = std.json.Value;
const eql = std.mem.eql;

const input = .{
    .type = "object",
    .additionalProperties = false,
    .required = &[_][]const u8{ "name", "fields" },
    .properties = .{
        .name = identifier,
        .fields = .{
            .type = "array",
            .minItems = 1,
            .maxItems = 128,
            .items = .{
                .type = "object",
                .additionalProperties = false,
                .required = &[_][]const u8{ "name", "type" },
                .properties = .{
                    .name = identifier,
                    .type = .{ .type = "string", .minLength = 1, .maxLength = 1024 },
                    .count = .{ .type = "integer", .minimum = 1, .maximum = std.math.maxInt(i64) },
                },
            },
        },
    },
};

pub const schemas = .{
    .{ .name = "create_struct", .description = "Append a named C struct to the local type library. Use count for array fields.", .inputSchema = input },
    .{ .name = "update_struct", .description = "Replace all fields of a local struct by tag or typedef name, preserving its wrapper. Use count for arrays.", .inputSchema = input },
};

fn nameOf(obj: Value) ![]const u8 {
    if (obj != .object) return error.InvalidArguments;
    const name = obj.object.get("name") orelse return error.InvalidArguments;
    if (name != .string or !source.identifier(name.string) or keyword(name.string)) return error.InvalidArguments;
    return name.string;
}

fn qualifier(word: []const u8) bool {
    return eql(u8, word, "const") or eql(u8, word, "volatile") or eql(u8, word, "_Atomic");
}

// 只接受类型说明符和指针，声明符由字段名和数组长度生成。
fn validType(kind: []const u8) bool {
    if (!layout.validType(kind)) return false;
    var parts = std.mem.splitScalar(u8, kind, '*');
    const base = parts.next().?;
    while (parts.next()) |part| {
        var suffix = std.mem.tokenizeScalar(u8, part, ' ');
        while (suffix.next()) |word| if (!qualifier(word) and !eql(u8, word, "restrict")) return false;
    }
    var words = std.mem.tokenizeScalar(u8, base, ' ');
    var spec: [4][]const u8 = undefined;
    var n: usize = 0;
    while (words.next()) |word| {
        if (qualifier(word)) continue;
        if (n == spec.len or !source.identifier(word) or eql(u8, word, "restrict")) return false;
        spec[n] = word;
        n += 1;
    }
    if (n == 0) return false;
    const first = spec[0];
    if (n == 1 and !keyword(first)) return true;
    if (eql(u8, first, "void")) return n == 1 and base.len < kind.len;
    if (eql(u8, first, "struct") or eql(u8, first, "union") or eql(u8, first, "enum")) return n == 2 and !keyword(spec[1]);
    if (n == 2 and ((eql(u8, first, "long") and eql(u8, spec[1], "double")) or (eql(u8, first, "double") and eql(u8, spec[1], "long")))) return true;
    // 仅检查内置类型的组合，不推断目标平台的字段偏移。
    const scalars = layout.Types{ .abi = .lp64 };
    return scalars.resolve(base, "") != null;
}

fn declared(decl: []const u8, name: []const u8) bool {
    const open = std.mem.findScalar(u8, decl, '{');
    var words = std.mem.tokenizeAny(u8, decl[0 .. open orelse decl.len], " ;*");
    const first = words.next() orelse return false;
    const typedef = eql(u8, first, "typedef");
    const kind = if (typedef) words.next() orelse return false else first;
    if (eql(u8, kind, "struct") or eql(u8, kind, "union") or eql(u8, kind, "enum")) {
        if (words.next()) |tag| if (eql(u8, tag, name)) return true;
    }
    if (!typedef) return false;
    const tail = if (std.mem.findScalarLast(u8, decl, '}')) |end| decl[end + 1 ..] else decl;
    var aliases = std.mem.tokenizeScalar(u8, tail, ',');
    while (aliases.next()) |alias| {
        var ids = std.mem.tokenizeAny(u8, alias[0 .. std.mem.findScalar(u8, alias, '[') orelse alias.len], " *;");
        var last: []const u8 = "";
        while (ids.next()) |id| last = id;
        if (eql(u8, last, name)) return true;
    }
    return false;
}

pub fn apply(a: std.mem.Allocator, text: []const u8, create: bool, args: Value) ![]const u8 {
    const name = try nameOf(args);
    const fields = args.object.get("fields") orelse return error.InvalidArguments;
    if (args.object.count() != 2 or fields != .array or fields.array.items.len == 0 or fields.array.items.len > 128) return error.InvalidArguments;

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (fields.array.items) |field| {
        const id = try nameOf(field);
        const raw = field.object.get("type") orelse return error.InvalidArguments;
        const count = field.object.get("count");
        if (field.object.count() != 2 + @as(usize, @intFromBool(count != null))) return error.InvalidArguments;
        if (raw != .string or raw.string.len > 1024 or !validType(std.mem.trim(u8, raw.string, " "))) return error.InvalidArguments;
        if (count) |len| if (len != .integer or len.integer <= 0) return error.InvalidArguments;
        if ((try seen.getOrPut(a, id)).found_existing) return error.InvalidArguments;
    }

    var out: std.Io.Writer.Allocating = .init(a);
    var suffix: []const u8 = "};";
    if (create) {
        const decls = try source.declarations(a, text);
        for (decls) |decl| if (declared(decl, name)) return error.StructAlreadyExists;
        if (decls.len == 128) return error.TooManyDeclarations;
        try out.writer.writeAll(text);
        if (text.len != 0 and text[text.len - 1] != '\n') try out.writer.writeByte('\n');
        try out.writer.print("struct {s} {{\n", .{name});
    } else {
        const record = Record.find(text, name) orelse return error.StructNotFound;
        if (record.is_union) return error.NotStruct;
        const start = @intFromPtr(record.body.ptr) - @intFromPtr(text.ptr);
        suffix = text[start + record.body.len ..];
        try out.writer.writeAll(text[0..start]);
        try out.writer.writeByte('\n');
    }

    for (fields.array.items) |field| {
        const id = field.object.get("name").?.string;
        const kind = std.mem.trim(u8, field.object.get("type").?.string, " ");
        try out.writer.print("    {s} {s}", .{ kind, id });
        if (field.object.get("count")) |len| try out.writer.print("[{d}]", .{len.integer});
        try out.writer.writeAll(";\n");
        if (out.written().len + suffix.len > 32768) return error.LibraryTooLarge;
    }
    try out.writer.writeAll(suffix);
    return out.written();
}
