const std = @import("std");
const kuna = @import("kuna.zig");
const strings = @import("strings.zig");
const Note = @import("notes.zig").Note;
const Workspace = @import("workspace.zig").Workspace;
const Allocator = std.mem.Allocator;
const Json = std.json.Stringify;
const Value = std.json.Value;

const source = @import("source.zig");
const edits = @import("mcp_source.zig");
const analysis = @import("mcp_analysis.zig");
const layout = @import("type_layout.zig");
pub const Tool = enum { kunaui_status, list_functions, list_strings, get_disassembly, get_pseudocode, get_xrefs, list_annotations, list_variables, list_local_types, list_fields, list_globals, list_global_usages, suggest_prototype, navigate, rename, set_comment };
const Detail = @import("mcp_activity.zig").Detail;
const views = [_]kuna.Kind{ .assembly, .pseudocode, .references, .graph, .hex, .strings, .calls, .object };
const address_field = edits.address_field;
const offset_field = .{ .type = "integer", .minimum = 0, .default = 0 };
const limit_field = .{ .type = "integer", .minimum = 1, .maximum = 100, .default = 50 };
pub const listing = .{
    .type = "object",
    .properties = .{
        .query = .{ .type = "string", .maxLength = 256, .description = "Case-insensitive substring (ASCII)." },
        .offset = offset_field,
        .limit = limit_field,
    },
    .additionalProperties = false,
};
pub const lookup = .{
    .type = "object",
    .properties = .{ .address = address_field, .offset = offset_field, .limit = limit_field },
    .additionalProperties = false,
};
const navigation = .{
    .type = "object",
    .properties = .{
        .address = address_field,
        .view = .{ .type = "string", .@"enum" = views, .default = "assembly" },
        .message = .{ .type = "string", .maxLength = 64, .description = "Optional short explanation shown beside the live GUI location. Not saved as a comment." },
    },
    .required = .{"address"},
    .additionalProperties = false,
};

/// 地址始终使用十六进制字符串，避免客户端丢失高位。
pub const schemas = .{
    .{ .name = "kunaui_status", .description = "Current project, cache counts and location.", .inputSchema = .{ .type = "object", .properties = struct {}{}, .additionalProperties = false } },
    .{ .name = "list_functions", .description = "Search functions by original or displayed name.", .inputSchema = listing },
    .{ .name = "list_strings", .description = "Search cached strings. Navigate to the strings view to populate the index.", .inputSchema = listing },
    .{ .name = "get_disassembly", .description = "Cached instructions for the function at address (default current). Navigate to assembly first if missing.", .inputSchema = lookup },
    .{ .name = "get_pseudocode", .description = "Cached source lines and instruction mappings at address (default current). Navigate to pseudocode first if missing.", .inputSchema = lookup },
    .{ .name = "get_xrefs", .description = "Cached incoming references to an exact address (default current). Navigate to references first if missing.", .inputSchema = lookup },
    .{ .name = "list_annotations", .description = "Search aliases, comments and bookmark labels.", .inputSchema = listing },
    .{ .name = "list_variables", .description = "Read cached C prototype, edit count, parameters and locals. Use the returned entry address and exact variables for edits.", .inputSchema = lookup },
    .{ .name = "list_globals", .description = "Search globals using query/offset/limit, or use queries for one or more filter/offset/count pages. Do not mix formats.", .inputSchema = .{
        .type = "object",
        .properties = .{ .query = listing.properties.query, .offset = offset_field, .limit = limit_field, .queries = analysis.queries },
        .additionalProperties = false,
    } },
    .{ .name = "list_global_usages", .description = "List occurrences of an exact data address in cached pseudocode. Optional access matches one inferred expression kind exactly. Line and token are one-based. Instruction is null if not mapped.", .inputSchema = .{
        .type = "object",
        .properties = .{ .address = address_field, .offset = offset_field, .limit = limit_field, .access = .{ .type = "string", .@"enum" = .{ "read", "write", "read_write", "address", "unknown" } } },
        .required = .{"address"},
        .additionalProperties = false,
    } },
    .{ .name = "suggest_prototype", .description = "Preview signature evidence from cached direct callers. Does not apply edits.", .inputSchema = .{ .type = "object", .properties = .{ .address = address_field }, .required = .{"address"}, .additionalProperties = false } },
    .{ .name = "list_local_types", .description = "Search C declarations in the local type library.", .inputSchema = listing },
    .{ .name = "list_fields", .description = "List simple fields of a local struct tag or typedef. Offsets are ABI estimates, null if unknown.", .inputSchema = .{
        .type = "object",
        .properties = .{ .owner = edits.identifier, .offset = offset_field, .limit = limit_field },
        .required = .{"owner"},
        .additionalProperties = false,
    } },
    .{ .name = "navigate", .description = "Open a known project address in a workspace view. Use a function address for strings, object or calls.", .inputSchema = navigation },
} ++ analysis.schemas;

const annotations = .{
    .{ .name = "rename", .description = "Set a function-entry or global symbol alias without navigating. Empty name restores the original. Up to 128 UTF-8 bytes, no whitespace.", .inputSchema = .{
        .type = "object",
        .properties = .{ .address = address_field, .name = .{ .type = "string", .maxLength = 128 } },
        .required = .{ "address", "name" },
        .additionalProperties = false,
    } },
    .{ .name = "set_comment", .description = "Set a function, instruction or global address comment. Use append=true to add a line. Empty comment clears it. Up to 4096 UTF-8 bytes total.", .inputSchema = .{
        .type = "object",
        .properties = .{ .address = address_field, .comment = .{ .type = "string", .maxLength = 4096 }, .append = .{ .type = "boolean", .default = false } },
        .required = .{ "address", "comment" },
        .additionalProperties = false,
    } },
};

const save = .{
    .{ .name = "save_database", .description = "Save pending edits and workspace to the fixed project database. No path arguments.", .inputSchema = .{ .type = "object", .properties = struct {}{}, .additionalProperties = false } },
};
const source_tools = edits.schemas ++ @import("mcp_struct.zig").schemas;
const undo = .{.{ .name = "undo_edit", .description = "Undo the most recent MCP transaction in this workspace, including a whole batch. Reject conflicting local changes.", .inputSchema = .{ .type = "object", .properties = struct {}{}, .additionalProperties = false } }};
const annotate = [_][]const u8{ "rename", "set_comment" };
const all = annotate ++ [_][]const u8{ "rename_variable", "set_variable_type", "set_prototype", "set_global_type", "rename_field", "create_struct", "update_struct" };
fn Batch(comptime names: []const []const u8) type {
    return struct {
        const schema = .{
            .name = "batch_edit",
            .description = "Apply 1–32 edits in order as one transaction. Each item uses a tool name and its arguments. Only the listed edit tools are accepted.",
            .inputSchema = .{ .type = "object", .additionalProperties = false, .required = .{"edits"}, .properties = .{
                .edits = .{ .type = "array", .minItems = 1, .maxItems = 32, .items = .{
                    .type = "object",
                    .required = .{ "name", "arguments" },
                    .additionalProperties = false,
                    .properties = .{ .name = .{ .type = "string", .@"enum" = names }, .arguments = .{ .type = "object" } },
                } },
            } },
        };
    };
}
pub const editable = schemas ++ annotations ++ .{Batch(&annotate).schema} ++ undo;
pub const persistent = editable ++ save;
pub const with_source = schemas ++ annotations ++ source_tools ++ .{Batch(&all).schema} ++ undo;
pub const persistent_source = with_source ++ save;

const Args = struct {
    query: []const u8 = "",
    offset: usize = offset_field.default,
    limit: usize = limit_field.default,
    address: ?u64 = null,
    view: kuna.Kind = .assembly,
    text: ?[]const u8 = null,
    append: bool = false,
    owner_name: ?[]const u8 = null,
    mode: ?@import("access.zig").Kind = null,

    fn parse(tool: Tool, args: Value) !Args {
        var p: Args = .{};
        const list = tool == .list_functions or tool == .list_strings or tool == .list_annotations or tool == .list_local_types or tool == .list_globals;
        const get = tool == .get_disassembly or tool == .get_pseudocode or tool == .get_xrefs or tool == .list_variables or tool == .list_global_usages;
        const paged = list or get or tool == .list_fields;
        const edit = tool == .rename or tool == .set_comment;
        for (args.object.keys(), args.object.values()) |key, value| {
            if (list and std.mem.eql(u8, key, "query")) {
                if (value != .string or value.string.len > 4 * listing.properties.query.maxLength) return error.InvalidArguments;
                const len = std.unicode.utf8CountCodepoints(value.string) catch return error.InvalidArguments;
                if (len > listing.properties.query.maxLength) return error.InvalidArguments;
                p.query = value.string;
            } else if (tool == .list_global_usages and std.mem.eql(u8, key, "access")) {
                if (value != .string) return error.InvalidArguments;
                p.mode = std.meta.stringToEnum(@import("access.zig").Kind, value.string) orelse return error.InvalidArguments;
            } else if (tool == .list_fields and std.mem.eql(u8, key, "owner")) {
                if (value != .string or !source.identifier(value.string)) return error.InvalidArguments;
                p.owner_name = value.string;
            } else if (paged and std.mem.eql(u8, key, "offset")) {
                if (value != .integer or value.integer < 0) return error.InvalidArguments;
                p.offset = std.math.cast(usize, value.integer) orelse return error.InvalidArguments;
            } else if (paged and std.mem.eql(u8, key, "limit")) {
                if (value != .integer or value.integer < limit_field.minimum or value.integer > limit_field.maximum) return error.InvalidArguments;
                p.limit = @intCast(value.integer);
            } else if ((tool == .rename and std.mem.eql(u8, key, "name")) or (tool == .set_comment and std.mem.eql(u8, key, "comment"))) {
                if (value != .string) return error.InvalidArguments;
                const trimmed = std.mem.trim(u8, value.string, " \r\n\t");
                if (value.string.len > 0 and trimmed.len == 0) return error.InvalidArguments;
                p.text = trimmed;
            } else if (tool == .set_comment and std.mem.eql(u8, key, "append")) {
                if (value != .bool) return error.InvalidArguments;
                p.append = value.bool;
            } else if ((get or edit or tool == .navigate or tool == .suggest_prototype) and std.mem.eql(u8, key, "address")) {
                p.address = try edits.address(value);
            } else if (tool == .navigate and std.mem.eql(u8, key, "message")) {
                if (value != .string or value.string.len > 256 or (std.unicode.utf8CountCodepoints(value.string) catch return error.InvalidArguments) > 64) return error.InvalidArguments;
                p.text = value.string;
            } else if (tool == .navigate and std.mem.eql(u8, key, "view")) {
                if (value != .string) return error.InvalidArguments;
                for (views) |view| {
                    if (std.mem.eql(u8, @tagName(view), value.string)) {
                        p.view = view;
                        break;
                    }
                } else return error.InvalidArguments;
            } else return error.InvalidArguments;
        }
        if (tool == .list_fields and p.owner_name == null) return error.InvalidArguments;
        if ((tool == .navigate or tool == .list_global_usages or tool == .suggest_prototype or edit) and p.address == null) return error.InvalidArguments;
        if (edit and (p.text == null or (p.append and p.text.?.len == 0))) return error.InvalidArguments;
        return p;
    }
};

pub const Hex = struct {
    address: u64,

    pub fn jsonStringify(h: Hex, j: *Json) Json.Error!void {
        var buf: [18]u8 = undefined;
        try j.write(std.fmt.bufPrint(&buf, "0x{x}", .{h.address}) catch unreachable);
    }
};

pub fn hex(addr: u64) Hex {
    return .{ .address = addr };
}

// 与 openAt 一致，重叠函数优先取起点最近的一个。
pub fn containing(w: *const Workspace, addr: u64) ?kuna.Function {
    var best: ?kuna.Function = null;
    for (w.functions()) |f| {
        if (addr == f.address) return f;
        if (addr > f.address and addr - f.address < f.size and (best == null or best.?.address < f.address)) best = f;
    }
    return best;
}
fn owner(w: *const Workspace, addr: u64) ?u64 {
    return (containing(w, addr) orelse return null).address;
}

fn known(w: *const Workspace, addr: u64, view: kuna.Kind) bool {
    if (owner(w, addr) != null) return true;
    if (view != .references and view != .hex) return false;
    if (strings.known(w, addr)) return true;
    const obj = w.cached(.object) orelse return false;
    for (w.explorer.globals.items) |i| if (obj.object.?.symbols[i].address == addr) return true;
    return false;
}

// 直接借用索引，不调用会重设前台引用页的 indexed。
pub fn references(w: *const Workspace, addr: u64) ?[]const kuna.Reference {
    if (w.cached(.strings)) |page| {
        if (strings.lookup(page, addr)) |item| if (item.xrefs) |refs| return refs;
    }
    const page = w.pages.get(.{ .kind = .references, .address = addr }) orelse return null;
    return page.references;
}

pub const Access = struct { allow_edits: bool, allow_source: bool = false, detail: ?*Detail = null, compact: bool = false };

fn status(a: Allocator, w: *const Workspace, access: Access) ![]const u8 {
    const loaded = w.inventory != null;
    return Json.valueAlloc(a, .{
        .loaded = loaded,
        .offline = w.offline,
        .busy = w.loading != null or w.database != null,
        .view = if (loaded) w.current.kind else null,
        .address = if (loaded) hex(w.current.address) else null,
        .selected_address = if (loaded) hex(w.selected_address) else null,
        .navigation_paused = w.mcp.paused,
        .review_required = access.allow_edits and w.mcp.require_review,
        .selection_shared = w.mcp.shared.available(),
        .selected_line = if (loaded and w.current.kind == .pseudocode and w.panels.code_line != null) w.panels.code_line.? + 1 else null,
        .function_name = if (loaded and w.current.symbol != null) w.book.name(w.functions()[w.current.symbol.?]) else null,
        .functions = w.functions().len,
        .strings = if (w.cached(.strings)) |page| page.strings.len else null,
        .annotations = w.book.rows.items.len,
        .allow_edits = access.allow_edits,
        .allow_source = access.allow_source,
        .undo_depth = if (access.allow_edits) w.mcp.history.len else 0,
        .dirty = w.book.dirty,
        .cached_pages = w.pages.count(),
    }, .{});
}

fn contains(text: []const u8, query: []const u8) bool {
    return std.ascii.findIgnoreCase(text, query) != null;
}

fn matches(w: *const Workspace, row: anytype, query: []const u8) bool {
    return switch (@TypeOf(row)) {
        kuna.Function => contains(row.name, query) or contains(w.book.name(row), query) or w.book.managed.matching(row.address, query) != null,
        kuna.StringEntry => contains(row.text, query),
        usize => blk: {
            const symbol = w.cached(.object).?.object.?.symbols[row];
            break :blk contains(symbol.name, query) or contains(w.book.at(symbol.address.?).alias, query) or contains(@import("global_types.zig").get(w, symbol.address.?), query);
        },
        []const u8 => contains(row, query),
        Note => contains(row.alias, query) or contains(row.comment, query) or contains(row.label, query),
        else => unreachable,
    };
}

const Result = struct {
    detail: ?*Detail,
    w: *const Workspace,
    args: Args,
    address: ?u64 = null,
    source: ?*const kuna.Snapshot = null,
    offsets: ?*const layout.Offsets = null,
    truncated: bool = false,
    compact: bool,

    fn text(r: *Result, s: []const u8) []const u8 {
        var end: usize = if (r.compact) 480 else 1024;
        if (s.len <= end) return s;
        r.truncated = true;
        while (end > 0 and s[end] & 0xc0 == 0x80) end -= 1;
        return s[0..end];
    }

    fn writeRow(r: *Result, j: *Json, row: anytype, index: usize) Json.Error!void {
        const book = &r.w.book;
        switch (@TypeOf(row)) {
            kuna.Function => try j.write(.{
                .address = hex(row.address),
                .name = r.text(book.name(row)),
                .original_name = r.text(row.name),
                .size = row.size,
            }),
            usize => {
                const symbol = r.w.cached(.object).?.object.?.symbols[row];
                const addr = symbol.address.?;
                const alias = book.at(addr).alias;
                const kind = @import("global_types.zig").get(r.w, addr);
                try j.write(.{ .address = hex(addr), .name = r.text(if (alias.len == 0) symbol.name else alias), .original_name = r.text(symbol.name), .size = symbol.size, .type = if (kind.len == 0) null else kind });
            },
            kuna.StringEntry => try j.write(.{
                .address = hex(row.address),
                .text = r.text(row.text),
                .encoding = r.text(row.encoding),
                .section = if (row.section) |s| r.text(s) else null,
                .xrefs_count = row.xrefs_count,
            }),
            Note => try j.write(.{
                .address = hex(row.address),
                .owner = hex(row.owner),
                .alias = r.text(row.alias),
                .comment = row.comment,
                .marked = row.marked,
                .label = r.text(row.label),
                .data = row.data,
            }),
            kuna.Instruction => try j.write(.{
                .address = hex(row.address),
                .bytes = r.text(row.bytes),
                .mnemonic = r.text(row.mnemonic),
                .operands = r.text(row.operands),
                .comment = r.text(book.at(row.address).comment),
            }),
            source.Local => {
                const token = r.source.?.index.tokens[row.token];
                try j.write(.{ .name = r.text(token.text), .type = r.text(row.type_name), .parameter = token.is("parameter"), .line = row.line + 1, .uses = row.uses });
            },
            layout.Member => {
                const name = layout.fieldName(row.name);
                const slot = if (r.offsets) |o| o.slots.get(name) else null;
                try j.write(.{ .name = name, .type = r.text(row.kind), .declarator = r.text(row.name), .offset = if (slot) |s| s.offset else null, .size = if (slot) |s| s.size.bytes else null });
            },
            []const u8 => {
                if (r.source == null) return j.write(.{ .declaration = row });
                const addresses = r.source.?.sourceAddresses(index);
                var buf: [32]Hex = undefined;
                const mapped = buf[0..@min(buf.len, addresses.len)];
                for (mapped, 0..) |*item, i| item.* = hex(addresses[i]);
                if (mapped.len < addresses.len) r.truncated = true;
                try j.write(.{ .line = index + 1, .text = r.text(row), .addresses = mapped });
            },
            @import("usages.zig").Hit => {
                const snap = row.page(r.w).?;
                try j.write(.{
                    .function = hex(row.function),
                    .line = row.line + 1,
                    .token = row.token - snap.index.starts[row.line] + 1,
                    .access = @tagName(row.mode),
                    .instruction = if (row.address) |ip| hex(ip) else null,
                    .text = r.text(snap.lines[row.line]),
                });
            },
            kuna.Reference => try j.write(.{
                .address = hex(row.address),
                .kind = r.text(row.kind),
                .instruction = r.text(row.instruction),
                .from_function = if (row.from_function) |f| .{ .address = hex(f.address), .name = r.text(book.name(f)) } else null,
            }),
            else => @compileError("不支持的查询类型"),
        }
    }

    fn page(r: *Result, a: Allocator, rows: anytype) Json.Error![]const u8 {
        var out: std.Io.Writer.Allocating = .init(a);
        var j: Json = .{ .writer = &out.writer };
        try j.beginObject();
        if (r.address) |addr| {
            try j.objectField("address");
            try j.write(hex(addr));
        }
        if (@TypeOf(rows) == []const source.Local) {
            const snap = r.source.?;
            try j.objectField("edit_count");
            try j.write(snap.request.edits.len);
            try j.objectField("prototype");
            if (source.Header.from(snap)) |header| {
                const line = header.line;
                const value = if (header.insert.len == 0) line else std.mem.concat(a, u8, &.{ line[0..header.position], header.insert, line[header.position..] }) catch return error.WriteFailed;
                try j.write(r.text(value));
            } else try j.write(null);
        }
        try j.objectField("items");
        try j.beginArray();
        const p = r.args;
        const start = if (p.query.len == 0) @min(p.offset, rows.len) else 0;
        var offset = start;
        var returned: usize = 0;
        var next: ?usize = null;
        for (rows[start..], start..) |row, index| {
            if (p.query.len != 0 and !matches(r.w, row, p.query)) continue;
            defer offset += 1;
            if (offset < p.offset) continue;
            // 为下一条记录预留 JSON 转义空间。
            if (offset - p.offset >= p.limit or out.written().len >= 37 * 1024) {
                next = offset;
                break;
            }
            const before = out.writer.end;
            const truncated = r.truncated;
            try r.writeRow(&j, row, index);
            // 首条最多四个转义字段，后续整条回退并保留分页游标。
            if (r.compact and returned != 0 and out.writer.end > 12 * 1024 - 64) {
                out.writer.end = before;
                r.truncated = truncated;
                next = offset;
                break;
            }
            returned += 1;
        }
        try j.endArray();
        if (r.detail) |d| d.count = returned;
        try j.objectField("next_offset");
        try j.write(next);
        try j.objectField("truncated");
        try j.write(r.truncated);
        try j.endObject();
        return out.written();
    }
};

fn instruction(w: *const Workspace, base: u64, addr: u64) !void {
    const assembly = w.pages.get(.{ .kind = .assembly, .address = base });
    if (assembly) |page| {
        if (page.instructionAt(addr)) |i| if (page.instructions[i].address == addr) return;
    }
    if (w.pages.get(.{ .kind = .pseudocode, .address = base })) |page| {
        if (page.sourceLine(addr) != null) return;
    }
    if (w.pages.get(.{ .kind = .graph, .address = base })) |page| {
        for (page.blocks) |block| for (block.instructions) |ins| {
            if (ins.address == addr) return;
        };
    }
    return if (assembly == null) error.NotCached else error.UnknownAddress;
}

// 只用显式地址解析目标，不借用界面选中项或输入框。
pub fn stageNote(a: Allocator, w: *Workspace, name: []const u8, args: Value, staged: *std.ArrayList(Note)) !void {
    const tool = if (std.mem.eql(u8, name, "rename")) Tool.rename else Tool.set_comment;
    try prepareNote(a, w, tool, try Args.parse(tool, args), staged);
}

fn prepareNote(a: Allocator, w: *Workspace, tool: Tool, p: Args, staged: *std.ArrayList(Note)) !void {
    const addr = p.address.?;
    w.map.prepare(w);
    if (w.map.imports.contains(addr)) return error.UnknownAddress;
    const global = @import("globals.zig").original(w, addr);
    const f = w.map.function(w, addr);
    const base = if (global != null) addr else if (f) |func| func.address else return error.UnknownAddress;
    const note = for (staged.items) |*item| {
        if (item.address == addr) break item;
    } else blk: {
        try staged.append(a, w.book.at(addr));
        break :blk &staged.items[staged.items.len - 1];
    };
    note.owner = base;
    note.data = global != null;
    if (tool == .rename) {
        if (addr != base) return error.NotSymbolStart;
        const alias = if (std.mem.eql(u8, global orelse f.?.name, p.text.?)) "" else p.text.?;
        if (std.mem.eql(u8, note.alias, alias)) return;
        try @import("alias.zig").validate(w, addr, alias);
        if (alias.len != 0) for (staged.items) |other| {
            if (other.address != addr and std.mem.eql(u8, other.alias, alias)) return error.NameInUse;
        };
        note.alias = alias;
    } else {
        if (base != addr) try instruction(w, base, addr);
        const text = if (p.append and note.comment.len != 0) try std.mem.concat(a, u8, &.{ note.comment, "\n", p.text.? }) else p.text.?;
        try @import("notes.zig").validateComment(text);
        note.comment = text;
    }
}

pub const Annotation = struct { address: u64, owner: u64, staged: ?edits.Staged };

pub fn prepareChange(a: Allocator, w: *Workspace, tool: Tool, args: Value) !Annotation {
    if (w.inventory == null) return error.NoProject;
    if (w.busy() or w.database != null or w.dialog != null or w.menu != null) return error.Busy;
    var staged: std.ArrayList(Note) = .empty;
    try prepareNote(a, w, tool, try Args.parse(tool, args), &staged);
    const note = staged.items[0];
    const tx = try @import("mcp_history.zig").Transaction.create(w, staged.items, &.{}, w.types.text);
    if (tx) |transaction| {
        errdefer transaction.abort();
        try transaction.prepareReview(w);
    }
    return .{ .address = note.address, .owner = note.owner, .staged = if (tx) |transaction| .{ .tx = transaction } else null };
}

pub fn noteResult(a: Allocator, w: *Workspace, addr: u64, base: u64, changed: bool) ![]const u8 {
    const f = w.map.function(w, addr);
    const global = @import("globals.zig").original(w, addr);
    const after = w.book.at(addr);
    return Json.valueAlloc(a, .{
        .address = hex(addr),
        .owner = hex(base),
        .changed = changed,
        .dirty = w.book.dirty,
        .name = if (global) |original| w.book.label(addr, original) else w.book.name(f.?),
        .alias = after.alias,
        .comment = after.comment,
        .marked = after.marked,
    }, .{});
}

/// 返回的 JSON 随请求释放，只有 navigate 会切换页面。
pub fn call(a: Allocator, w: *Workspace, name: []const u8, args: Value, access: Access) ![]const u8 {
    const tool = std.meta.stringToEnum(Tool, name) orelse return error.UnknownTool;
    if (!access.allow_edits and (tool == .rename or tool == .set_comment)) return error.ReadOnly;
    if (tool == .rename or tool == .set_comment) {
        const note = try prepareChange(a, w, tool, args);
        if (note.staged) |staged| _ = try staged.apply(w);
        if (access.detail) |d| d.changed = note.staged != null;
        return noteResult(a, w, note.address, note.owner, note.staged != null);
    }
    const p = try Args.parse(tool, args);
    if (tool == .kunaui_status) return status(a, w, access);
    if (w.inventory == null) return error.NoProject;
    const addr = p.address orelse w.current.address;
    if (access.detail) |d| {
        d.view = switch (tool) {
            .get_disassembly => .assembly,
            .get_pseudocode, .list_variables, .suggest_prototype => .pseudocode,
            .get_xrefs => .references,
            .list_global_usages => .object,
            .navigate => p.view,
            else => null,
        };
        if (tool == .navigate) d.describe(p.text orelse "");
    }
    var r: Result = .{ .w = w, .args = p, .detail = access.detail, .compact = access.compact };
    const result = switch (tool) {
        .kunaui_status => unreachable,
        .rename, .set_comment => unreachable,
        .list_functions => r.page(a, w.functions()),
        .list_globals => if (w.cached(.object) != null) r.page(a, w.explorer.globals.items) else return error.NotCached,
        .list_global_usages => blk: {
            const usages = @import("usages.zig");
            var hits: std.ArrayList(usages.Hit) = .empty;
            var filter: @import("access.zig").Filter = .{ .mode = p.mode };
            try usages.collect(a, w, addr, &hits, &filter);
            r.address = addr;
            break :blk r.page(a, hits.items);
        },
        .suggest_prototype => return @import("mcp_proposal.zig").read(a, w, addr),
        .list_strings => r.page(a, (w.cached(.strings) orelse return error.NotCached).strings),
        .list_annotations => r.page(a, w.book.rows.items),
        .list_local_types => r.page(a, try source.declarations(a, w.types.text)),
        .list_fields => blk: {
            const record = @import("struct_editor.zig").Record.find(w.types.text, p.owner_name.?) orelse return error.UnknownStruct;
            if (record.is_union) return error.UnsupportedStruct;
            const body = std.mem.trim(u8, record.body, " \t\r\n");
            var fields: std.ArrayList(layout.Member) = .empty;
            var it = std.mem.tokenizeScalar(u8, body, ';');
            while (it.next()) |entry| try fields.append(a, layout.member(entry) orelse return error.UnsupportedStruct);
            if (w.cached(.object)) |snapshot| {
                const obj = snapshot.object.?;
                if (layout.Abi.detect(obj.format, obj.arch)) |abi| {
                    const offsets = try layout.index(a, abi, w.types.text);
                    r.offsets = offsets.getPtr(record.name);
                }
            }
            break :blk r.page(a, fields.items);
        },
        .get_disassembly, .get_pseudocode, .list_variables => blk: {
            const kind: kuna.Kind = if (tool == .get_disassembly) .assembly else .pseudocode;
            const snapshot = w.pages.get(.{ .kind = kind, .address = addr }) orelse
                w.pages.get(.{ .kind = kind, .address = owner(w, addr) orelse return error.UnknownAddress }) orelse return error.NotCached;
            r.address = snapshot.request.address;
            r.source = snapshot;
            r.truncated = snapshot.truncated;
            if (tool == .list_variables) break :blk r.page(a, snapshot.index.locals);
            break :blk if (kind == .assembly) r.page(a, snapshot.instructions) else r.page(a, snapshot.lines);
        },
        .get_xrefs => blk: {
            r.address = addr;
            break :blk r.page(a, references(w, addr) orelse return error.NotCached);
        },
        .navigate => {
            if (w.mcp.paused) return error.NavigationPaused;
            if (w.busy() or w.database != null or w.dialog != null or w.menu != null) return error.Busy;
            if (!known(w, addr, p.view)) return error.UnknownAddress;
            if (w.offline) {
                const key = switch (p.view) {
                    .strings, .calls, .object => 0,
                    .references => if (references(w, addr) != null) null else return error.NotCached,
                    .hex => if (w.current.kind == .object) addr else owner(w, addr) orelse addr,
                    else => owner(w, addr) orelse addr,
                };
                if (key) |address| if (!w.pages.contains(.{ .kind = p.view, .address = address })) return error.NotCached;
            }
            w.openAt(addr, p.view);
            return Json.valueAlloc(a, .{ .address = hex(addr), .view = p.view }, .{});
        },
    };
    return result catch return error.OutOfMemory;
}
