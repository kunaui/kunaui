const std = @import("std");
const kuna = @import("kuna.zig");
const W = @import("workspace.zig").Workspace;
const Key = @import("project.zig").Key;
const mcp = @import("mcp_tools.zig");
const code = @import("analysis_reads.zig");
const A = std.mem.Allocator;
const Value = std.json.Value;
const Json = std.json.Stringify;
const eq = std.mem.eql;
const max_batch = 8;
const max_rows = 100;
const target = .{ .type = "string", .maxLength = 256, .description = "Hexadecimal address or exact function name." };
const targets = .{ .anyOf = .{ target, .{ .type = "array", .items = target, .minItems = 1, .maxItems = max_batch } } };
const offset = .{ .type = "integer", .minimum = 0, .default = 0 };
const count = .{ .type = "integer", .minimum = 0, .default = max_rows, .description = "Page size, capped at 100. Zero requests the largest page." };
const limit = .{ .type = "integer", .minimum = 1, .default = max_rows };
const page = .{ .type = "object", .properties = .{ .filter = .{ .type = "string", .maxLength = 256, .description = "Case-insensitive substring or * and ? glob." }, .offset = offset, .count = count }, .additionalProperties = false };
pub const queries = .{ .anyOf = .{ page, .{ .type = "array", .items = page, .minItems = 1, .maxItems = max_batch } } };
const lists = .{ .type = "object", .properties = .{ .queries = queries }, .required = .{"queries"}, .additionalProperties = false };
const multi = .{ .type = "object", .properties = .{ .addrs = targets, .limit = limit }, .required = .{"addrs"}, .additionalProperties = false };

pub const Tool = enum {
    list_funcs,
    list_globals,
    imports,
    lookup_funcs,
    decompile,
    disasm,
    xrefs_to,
    callees,
    get_string,

    pub fn label(tool: Tool) []const u8 {
        return switch (tool) {
            .list_funcs => "筛选函数",
            .list_globals => "筛选全局变量",
            .imports => "读取导入表",
            .lookup_funcs => "定位函数",
            .decompile => "反编译",
            .disasm => "反汇编",
            .xrefs_to => "查询交叉引用",
            .callees => "读取被调函数",
            .get_string => "读取字符串",
        };
    }
};

fn descriptor(comptime tool: Tool, comptime description: []const u8, comptime schema: anytype) type {
    return struct {
        const value = .{ .name = @tagName(tool), .description = description, .inputSchema = schema };
    };
}

pub const globals = descriptor(.list_globals, "Filter global data symbols in one or more pages.", lists).value;
pub const schemas = .{
    descriptor(.list_funcs, "List functions by name filter with offset/count pagination. Returns data and next_offset for each query.", lists).value,
    descriptor(.imports, "List imported names, modules and known addresses.", .{ .type = "object", .properties = .{ .offset = offset, .count = count }, .additionalProperties = false }).value,
    descriptor(.lookup_funcs, "Resolve addresses, original names or aliases to functions in order. Accepts an array or comma-separated names.", .{ .type = "object", .properties = .{ .queries = targets }, .required = .{"queries"}, .additionalProperties = false }).value,
    descriptor(.decompile, "Read pseudocode by name or address. Continue at cursor.next.", .{ .type = "object", .properties = .{ .addr = target, .offset = offset, .max_lines = limit, .include_addresses = .{ .type = "boolean", .default = true } }, .required = .{"addr"}, .additionalProperties = false }).value,
    descriptor(.disasm, "Read instructions by name or address. Continue at cursor.next.", .{ .type = "object", .properties = .{ .addr = target, .offset = offset, .max_instructions = limit, .include_total = .{ .type = "boolean", .default = false } }, .required = .{"addr"}, .additionalProperties = false }).value,
    descriptor(.xrefs_to, "List incoming references for each exact target.", multi).value,
    descriptor(.callees, "List unique direct callees for each function.", multi).value,
    descriptor(.get_string, "Read indexed strings at exact addresses.", .{ .type = "object", .properties = .{ .addrs = targets }, .required = .{"addrs"}, .additionalProperties = false }).value,
};

pub fn chatTool(comptime item: anytype) type {
    return struct {
        pub const value = .{ .type = "function", .function = .{ .name = item.name, .description = item.description, .parameters = item.inputSchema } };
    };
}

fn keys(obj: Value, allowed: []const []const u8) !void {
    if (obj != .object) return error.InvalidArguments;
    for (obj.object.keys()) |key| {
        for (allowed) |candidate| {
            if (eq(u8, candidate, key)) break;
        } else return error.InvalidArguments;
    }
}

fn number(obj: Value, key: []const u8, default: usize) !usize {
    const val = obj.object.get(key) orelse return default;
    if (val != .integer) return error.InvalidArguments;
    return std.math.cast(usize, val.integer) orelse error.InvalidArguments;
}

fn string(val: Value) ![]const u8 {
    if (val != .string or val.string.len > 1024 or (std.unicode.utf8CountCodepoints(val.string) catch return error.InvalidArguments) > 256) return error.InvalidArguments;
    return val.string;
}

fn resolve(w: *const W, name: []const u8) ?u64 {
    if (std.ascii.startsWithIgnoreCase(name, "0x")) return @import("mcp_source.zig").address(.{ .string = name }) catch null;
    for (w.functions()) |f| if (eq(u8, name, f.name) or eq(u8, name, w.book.name(f))) return f.address;
    if (std.mem.startsWith(u8, name, "sub_")) return std.fmt.parseInt(u64, name[4..], 16) catch null;
    return null;
}

fn matches(name: []const u8, pattern: []const u8) bool {
    if (std.mem.findAny(u8, pattern, "*?") == null) return std.ascii.findIgnoreCase(name, pattern) != null;
    var p: usize = 0;
    var i: usize = 0;
    var star: ?usize = null;
    var start: usize = 0;
    while (i < name.len) {
        if (p < pattern.len and pattern[p] == '*') {
            p += 1;
            star = p;
            start = i;
        } else if (p < pattern.len and (pattern[p] == '?' or std.ascii.toLower(pattern[p]) == std.ascii.toLower(name[i]))) {
            p += 1;
            i += 1;
        } else if (star) |retry| {
            p = retry;
            start += 1;
            i = start;
        } else return false;
    }
    return std.mem.trimStart(u8, pattern[p..], "*").len == 0;
}

const Filter = struct {
    pattern: []const u8 = "",
    skip: usize = 0,
    take: usize = max_rows,

    fn parse(obj: Value, imports: bool) !Filter {
        try keys(obj, if (imports) &.{ "offset", "count" } else &.{ "filter", "offset", "count" });
        const n = try number(obj, "count", max_rows);
        return .{ .pattern = if (obj.object.get("filter")) |v| try string(v) else "", .skip = try number(obj, "offset", 0), .take = if (n == 0) max_rows else @min(n, max_rows) };
    }
};

pub const Target = struct { name: []const u8, address: ?u64 };
pub const Query = struct {
    tool: Tool,
    filters: [max_batch]Filter = undefined,
    targets: [max_batch]Target = undefined,
    len: usize = 0,
    skip: usize = 0,
    take: usize = max_rows,
    include: bool = false,

    fn add(q: *Query, w: *const W, raw: []const u8) !void {
        const name = std.mem.trim(u8, raw, " \t\n\r");
        if (q.len == max_batch or name.len == 0) return error.InvalidArguments;
        q.targets[q.len] = .{ .name = name, .address = resolve(w, name) };
        q.len += 1;
    }

    pub fn parse(w: *const W, tool: Tool, args: Value) !Query {
        if (w.inventory == null) return error.NoProject;
        var q: Query = .{ .tool = tool };
        switch (tool) {
            .imports => q.filters[0] = try Filter.parse(args, true),
            .list_funcs, .list_globals => {
                try keys(args, &.{"queries"});
                const val = args.object.get("queries") orelse return error.InvalidArguments;
                const items: []const Value = if (val == .array) val.array.items else &.{val};
                if (items.len == 0 or items.len > max_batch) return error.InvalidArguments;
                for (items, 0..) |item, i| q.filters[i] = try Filter.parse(item, false);
                q.len = items.len;
            },
            .decompile, .disasm => {
                const pseudo = tool == .decompile;
                const size = if (pseudo) "max_lines" else "max_instructions";
                const flag = if (pseudo) "include_addresses" else "include_total";
                try keys(args, &.{ "addr", "offset", size, flag });
                try q.add(w, try string(args.object.get("addr") orelse return error.InvalidArguments));
                q.skip = try number(args, "offset", 0);
                q.take = @min(max_rows, try number(args, size, max_rows));
                const include = args.object.get(flag) orelse Value{ .bool = pseudo };
                if (include != .bool or q.take == 0) return error.InvalidArguments;
                q.include = include.bool;
            },
            .lookup_funcs, .get_string, .xrefs_to, .callees => {
                const key = if (tool == .lookup_funcs) "queries" else "addrs";
                try keys(args, if (tool == .xrefs_to or tool == .callees) &.{ key, "limit" } else &.{key});
                q.take = @min(max_rows, try number(args, "limit", max_rows));
                const val = args.object.get(key) orelse return error.InvalidArguments;
                if (val == .array) {
                    for (val.array.items) |item| try q.add(w, try string(item));
                } else {
                    var it = std.mem.splitScalar(u8, try string(val), ',');
                    while (it.next()) |item| try q.add(w, item);
                }
                if (q.len == 0 or q.take == 0) return error.InvalidArguments;
            },
        }
        return q;
    }

    pub fn needed(q: *const Query, w: *const W) ?Key {
        const kind: kuna.Kind = switch (q.tool) {
            .imports, .list_globals => .object,
            .callees => .calls,
            .get_string => .strings,
            .decompile => .pseudocode,
            .disasm => .assembly,
            .xrefs_to => .references,
            else => return null,
        };
        if (kind.global()) return if (w.cached(kind) == null) .{ .kind = kind, .address = 0 } else null;
        for (q.targets[0..q.len]) |t| {
            const addr = t.address orelse continue;
            if (kind == .references) {
                if (mcp.references(w, addr) == null) return .{ .kind = kind, .address = addr };
            } else {
                const f = mcp.containing(w, addr) orelse continue;
                const key: Key = .{ .kind = kind, .address = f.address };
                if (!w.pages.contains(key)) return key;
            }
        }
        return null;
    }

    pub fn run(q: *const Query, a: A, w: *const W) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(a);
        var j: Json = .{ .writer = &out.writer };
        if (q.tool == .imports) {
            try writePage(&j, w, q.tool, q.filters[0]);
        } else if (q.tool == .decompile or q.tool == .disasm) {
            try code.function(a, &j, w, q);
        } else {
            try j.beginArray();
            for (0..q.len) |i| switch (q.tool) {
                .list_funcs, .list_globals => try writePage(&j, w, q.tool, q.filters[i]),
                else => try code.targetResult(a, &j, w, q, q.targets[i]),
            };
            try j.endArray();
        }
        return out.written();
    }
};

pub fn clipped(text: []const u8, cap: usize) []const u8 {
    if (text.len <= cap) return text;
    var end = cap;
    while (end > 0 and text[end] & 0xc0 == 0x80) end -= 1;
    return text[0..end];
}

pub fn functionInfo(w: *const W, f: kuna.Function) FunctionInfo {
    return .{ .addr = mcp.hex(f.address), .name = clipped(w.book.name(f), 256), .size = mcp.hex(f.size) };
}
const FunctionInfo = struct { addr: mcp.Hex, name: []const u8, size: mcp.Hex };

fn writePage(j: *Json, w: *const W, tool: Tool, filter: Filter) !void {
    const obj = if (tool == .list_funcs) null else (w.cached(.object) orelse return error.NotCached).object.?;
    const total = switch (tool) {
        .imports => obj.?.imports.len,
        .list_globals => w.explorer.globals.items.len,
        .list_funcs => w.functions().len,
        else => unreachable,
    };
    try j.beginObject();
    try j.objectField("data");
    try j.beginArray();
    const begin = if (filter.pattern.len == 0) @min(filter.skip, total) else 0;
    var matched = begin;
    var next: ?usize = null;
    const start = j.writer.end;
    for (begin..total) |i| {
        const item = switch (tool) {
            .imports => obj.?.imports[i],
            .list_globals => obj.?.symbols[w.explorer.globals.items[i]],
            else => null,
        };
        const original = if (item) |it| it.name else w.functions()[i].name;
        const name = if (item) |it| blk: {
            const alias = if (tool == .list_globals) w.book.at(it.address.?).alias else "";
            break :blk if (alias.len > 0) alias else original;
        } else w.book.name(w.functions()[i]);
        if (!matches(original, filter.pattern) and !matches(name, filter.pattern)) continue;
        defer matched += 1;
        if (matched < filter.skip) continue;
        if (matched - filter.skip == filter.take or j.writer.end - start >= 8 * 1024) {
            next = matched;
            break;
        }
        switch (tool) {
            .list_funcs => try j.write(functionInfo(w, w.functions()[i])),
            .list_globals => try j.write(.{ .addr = mcp.hex(item.?.address.?), .name = clipped(name, 256) }),
            .imports => try j.write(.{ .addr = if (item.?.address) |addr| mcp.hex(addr) else null, .imported_name = clipped(name, 256), .module = clipped(item.?.detail, 256) }),
            else => unreachable,
        }
    }
    try j.endArray();
    try j.objectField("next_offset");
    try j.write(next);
    try j.endObject();
}
