const std = @import("std");
const W = @import("workspace.zig").Workspace;
const analysis = @import("mcp_analysis.zig");
const matcher = @import("function_match.zig");
const A = std.mem.Allocator;
const Value = std.json.Value;
const Json = std.json.Stringify;

pub const Tool = enum {
    list_databases,
    select_database,
    compare_databases,

    pub fn label(tool: Tool) []const u8 {
        return switch (tool) {
            .list_databases => "列出数据库",
            .select_database => "切换数据库",
            .compare_databases => "对比数据库",
        };
    }
};

const id_field = .{ .type = "integer", .minimum = 0, .description = "ID from list_databases. Zero is the original workspace." };
pub const schemas = .{
    .{ .name = "list_databases", .description = "List available open Kunaui databases. ID 0 is the original workspace. Other databases are read-only.", .inputSchema = .{ .type = "object", .properties = struct {}{}, .additionalProperties = false } },
    .{ .name = "select_database", .description = "Select an open database for subsequent reads in this session. Other windows expose cached analysis only. Select 0 to return.", .inputSchema = .{ .type = "object", .properties = .{ .id = id_field }, .required = .{"id"}, .additionalProperties = false } },
    .{ .name = "compare_databases", .description = "Compare functions from the selected database to another open version without switching. Unmatched functions are not proof of removal. Missing code is unknown.", .inputSchema = .{ .type = "object", .properties = .{ .id = id_field, .offset = .{ .type = "integer", .minimum = 0 }, .limit = .{ .type = "integer", .minimum = 1, .maximum = 100 } }, .required = .{"id"}, .additionalProperties = false } },
};

fn number(args: Value, name: []const u8, default: ?usize) !usize {
    const val = args.object.get(name) orelse return default orelse error.InvalidArguments;
    if (val != .integer) return error.InvalidArguments;
    return std.math.cast(usize, val.integer) orelse error.InvalidArguments;
}

// Never retain a window pointer across frames. Reopening a database creates a new inventory generation.
pub const Selection = struct {
    id: usize = 0,
    external: bool = false,

    fn visible(s: Selection, home: *W, other: *W) bool {
        const shared_window = home.host != null and home.host == other.host;
        return other.inventory != null and other.database_path.text().len != 0 and (!s.external or shared_window or other.mcp.listener >= 0);
    }

    pub fn resolve(s: Selection, home: *W) !*W {
        if (s.id == 0) return home;
        const group = home.windows orelse return error.DatabaseUnavailable;
        for (group.items.items) |item| {
            const w = &item.workspace;
            if (w != home and s.visible(home, w) and w.inventory.?.generation == s.id) {
                if (item.exit.phase != .idle or w.loading == .functions or w.database != null or w.types.batch != null or w.bounds.running) return error.Busy;
                return w;
            }
        }
        return error.DatabaseUnavailable;
    }

    fn writeInfo(s: Selection, j: *Json, w: *W, id: usize) !void {
        const path = w.database_path.text();
        try j.write(.{
            .id = id,
            .name = std.fs.path.basename(if (path.len > 0) path else w.inventory.?.request.path),
            .selected = s.id == id,
            .comparison_only = id != 0,
            .active_tab = if (w.host) |host| &host.current().workspace == w else true,
            .functions = w.functions().len,
            .offline = w.offline,
            .dirty = w.book.dirty,
        });
    }

    pub fn call(s: *Selection, a: A, home: *W, tool: Tool, args: Value) ![]const u8 {
        if (args != .object) return error.InvalidArguments;
        if (home.inventory == null) return error.NoProject;
        var out: std.Io.Writer.Allocating = .init(a);
        var j: Json = .{ .writer = &out.writer };
        if (tool == .list_databases) {
            if (args.object.count() != 0) return error.InvalidArguments;
            try j.beginArray();
            try s.writeInfo(&j, home, 0);
            if (home.windows) |group| {
                for (group.items.items) |item| {
                    const w = &item.workspace;
                    if (w == home or !s.visible(home, w)) continue;
                    try s.writeInfo(&j, w, w.inventory.?.generation);
                }
            }
            try j.endArray();
        } else {
            const other: Selection = .{ .id = try number(args, "id", null), .external = s.external };
            const target = try other.resolve(home);
            if (tool == .select_database) {
                if (args.object.count() != 1) return error.InvalidArguments;
                try other.writeInfo(&j, target, other.id);
                s.* = other;
            } else {
                for (args.object.keys()) |key| {
                    if (!std.mem.eql(u8, key, "id") and !std.mem.eql(u8, key, "offset") and !std.mem.eql(u8, key, "limit")) return error.InvalidArguments;
                }
                const skip = try number(args, "offset", 0);
                const take = try number(args, "limit", 30);
                if (take == 0 or take > 100 or s.id == other.id) return error.InvalidArguments;
                const source = try s.resolve(home);
                if (home.loading == .functions or home.database != null or home.bounds.running) return error.Busy;
                try compare(a, &j, source, target, s.id, other.id, skip, take);
            }
        }
        return out.written();
    }
};

const Code = enum { identical, different, unknown };
fn compare(a: A, j: *Json, left: *W, right: *W, from: usize, to: usize, skip: usize, take: usize) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();
    const old = left.functions();
    const new = right.functions();
    const same = left.inventory.?.digest != null and std.meta.eql(left.inventory.?.digest, right.inventory.?.digest);
    const before = try matcher.snapshot(tmp, &left.pages);
    const after = try matcher.snapshot(tmp, &right.pages);
    const aligned = try matcher.compare(tmp, old, new, before, after, same);
    try j.beginObject();
    try j.objectField("from");
    try j.write(from);
    try j.objectField("to");
    try j.write(to);
    try j.objectField("items");
    try j.beginArray();
    var matched: usize = 0;
    var total: usize = 0;
    var next: ?usize = null;
    for (0..old.len + new.len) |index| {
        const lhs = if (index < old.len) old[index] else null;
        if (lhs == null and aligned.used[index - old.len]) continue;
        const pair = if (lhs != null) aligned.pairs[index] else null;
        const rhs = if (pair) |p| new[p.index] else if (lhs == null) new[index - old.len] else null;
        if (pair != null) matched += 1;
        defer total += 1;
        if (total < skip) continue;
        if (total - skip >= take or j.writer.end >= 10 * 1024) {
            if (next == null) next = total;
            continue;
        }
        const code: Code = if (pair) |p| blk: {
            if (lhs.?.size != rhs.?.size) break :blk .different;
            if (p.identical) break :blk .identical;
            const l = before.get(lhs.?.address) orelse break :blk .unknown;
            const r = after.get(rhs.?.address) orelse break :blk .unknown;
            if (l.len == 0 or r.len == 0) break :blk .unknown;
            for (0..@min(l.len, r.len)) |i| {
                if (l[i].address -| lhs.?.address != r[i].address -| rhs.?.address) break :blk .unknown;
                if (l[i].bytes.len == 0 or r[i].bytes.len == 0) break :blk .unknown;
                if (!std.ascii.eqlIgnoreCase(l[i].bytes, r[i].bytes)) break :blk .different;
            }
            break :blk .unknown;
        } else .unknown;
        try j.write(.{ .before = if (lhs) |f| analysis.functionInfo(left, f) else null, .after = if (rhs) |f| analysis.functionInfo(right, f) else null, .basis = if (pair) |p| p.basis else null, .code = code });
    }
    try j.endArray();
    try j.objectField("matched");
    try j.write(matched);
    try j.objectField("moved");
    try j.write(aligned.moved);
    try j.objectField("only_before");
    try j.write(old.len - matched);
    try j.objectField("only_after");
    try j.write(new.len - matched);
    try j.objectField("next_offset");
    try j.write(next);
    try j.endObject();
}
