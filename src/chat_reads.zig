const std = @import("std");
const kuna = @import("kuna.zig");
const mcp = @import("mcp_tools.zig");
const analysis = @import("mcp_analysis.zig");
const edits = @import("mcp_source.zig");
const source = @import("source.zig");
const globals = @import("global_types.zig");
const strings = @import("strings.zig");
const W = @import("workspace.zig").Workspace;
const Key = @import("project.zig").Key;
const A = std.mem.Allocator;
const Value = std.json.Value;

// 与可导航、可编辑的 MCP 工具集隔离。
const Tool = enum {
    list_functions,
    list_strings,
    get_disassembly,
    get_pseudocode,
    get_xrefs,
    list_variables,
    trace_code,
    analyze_code,

    fn kind(tool: Tool) kuna.Kind {
        return switch (tool) {
            .list_functions => .functions,
            .list_strings => .strings,
            .get_disassembly => .assembly,
            .get_pseudocode, .list_variables => .pseudocode,
            .get_xrefs => .references,
            .trace_code => .calls,
            .analyze_code => .pseudocode,
        };
    }
};

const lookup = .{ .type = "object", .properties = mcp.lookup.properties, .required = .{"address"}, .additionalProperties = false };
const trace_schema = .{ .type = "object", .properties = .{
    .address = edits.address_field,
    .depth = .{ .type = "integer", .minimum = 1, .maximum = 4, .default = 2 },
    .limit = .{ .type = "integer", .minimum = 1, .maximum = 64, .default = 24 },
}, .required = .{"address"}, .additionalProperties = false };

fn Schema(comptime tool: Tool, comptime description: []const u8) type {
    return struct {
        const value = .{ .type = "function", .function = .{
            .name = @tagName(tool),
            .description = description,
            .parameters = if (tool.kind().global()) mcp.listing else lookup,
        } };
    };
}

const analyze_schema = .{ .type = "object", .properties = .{
    .address = edits.address_field,
    .offset = .{ .type = "integer", .minimum = 0, .default = 0, .description = "伪代码和反汇编起始行，适合分段读取大函数。" },
    .limit = .{ .type = "integer", .minimum = 1, .maximum = 100, .default = 50, .description = "每个代码页面最多返回的行数。" },
}, .required = .{"address"}, .additionalProperties = false };

fn ExtraTools(comptime index: usize) type {
    const entries = analysis.schemas ++ .{analysis.globals};
    return struct {
        const value = if (index == entries.len) .{} else .{analysis.chatTool(entries[index]).value} ++ ExtraTools(index + 1).value;
    };
}

pub const tools = .{
    Schema(.list_functions, "按原名或显示名搜索函数，返回入口地址、名称和大小。").value,
    Schema(.list_strings, "按内容搜索字符串，返回地址、编码和引用数。").value,
    Schema(.get_disassembly, "读取指定地址所在函数的反汇编、指令地址和注释。").value,
    Schema(.get_pseudocode, "读取指定地址所在函数的伪代码、行号和指令地址。").value,
    Schema(.get_xrefs, "查询指向指定精确地址的交叉引用，包括引用位置和来源函数。").value,
    Schema(.list_variables, "读取指定地址所在函数的原型、参数、局部变量及类型。").value,
    .{ .type = "function", .function = .{ .name = "trace_code", .description = "从指定函数入口自动展开有限深度的直接调用链，返回节点、调用点和是否截断。优先使用它梳理未知代码路径。", .parameters = trace_schema } },
    .{ .type = "function", .function = .{ .name = "analyze_code", .description = "汇总目标函数的伪代码、反汇编、变量、交叉引用和有界调用图。缺失页面列在 missing。", .parameters = analyze_schema } },
} ++ ExtraTools(0).value;

fn request(w: *const W, kind: kuna.Kind, address: u64) !kuna.Request {
    const project = w.inventory.?.request;
    var req: kuna.Request = .{ .kind = kind, .path = project.path, .stamp = project.stamp, .address = address, .slice = project.slice };
    if (kind == .assembly or kind == .pseudocode) {
        const f = mcp.containing(w, address) orelse return error.UnknownAddress;
        req.address = f.address;
        req.size = f.size;
        if (kind == .pseudocode and (f.manual or f.original_size != null)) req.extent = f.size;
    }
    return req;
}

fn sameLibrary(left: source.Declarations, right: source.Declarations) bool {
    if (!std.mem.eql(u8, left.text, right.text) or left.globals.len != right.globals.len) return false;
    for (left.globals, right.globals) |l, r| {
        if (l.address != r.address or !std.mem.eql(u8, l.name, r.name) or !std.mem.eql(u8, l.kind, r.kind)) return false;
    }
    return true;
}

const TraceNode = struct { address: mcp.Hex, name: []const u8, depth: u8 };
const TraceEdge = struct { from: mcp.Hex, to: mcp.Hex, site: mcp.Hex };

fn analyzeCode(a: A, w: *W, args: Value, address: u64) ![]const u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();
    const offset: usize = if (args.object.get("offset")) |v| @intCast(v.integer) else 0;
    const limit: usize = if (args.object.get("limit")) |v| @intCast(v.integer) else 50;
    const Part = struct {
        value: ?Value = null,

        fn get(alloc: A, workspace: *W, params: Value, name: []const u8) !@This() {
            const json = mcp.call(alloc, workspace, name, params, .{ .allow_edits = false, .compact = true }) catch |err| switch (err) {
                error.NotCached => return .{},
                else => return err,
            };
            return .{ .value = try std.json.parseFromSliceLeaky(Value, alloc, json, .{}) };
        }
    };
    const pseudo = try Part.get(tmp, w, args, "get_pseudocode");
    const disasm = try Part.get(tmp, w, args, "get_disassembly");
    const variables = try Part.get(tmp, w, args, "list_variables");
    const xrefs = try Part.get(tmp, w, args, "get_xrefs");
    const calls = traceCode(tmp, w, address, 2, 24) catch |err| if (err == error.NotCached) null else return err;
    const call_value: ?Value = if (calls) |json| try std.json.parseFromSliceLeaky(Value, tmp, json, .{}) else null;
    var missing: std.ArrayList([]const u8) = .empty;
    defer missing.deinit(tmp);
    for ([_]struct { name: []const u8, part: Part }{
        .{ .name = "get_pseudocode", .part = pseudo },    .{ .name = "get_disassembly", .part = disasm },
        .{ .name = "list_variables", .part = variables }, .{ .name = "get_xrefs", .part = xrefs },
    }) |item| if (item.part.value == null) try missing.append(tmp, item.name);
    if (call_value == null) try missing.append(tmp, "trace_code");
    return std.json.Stringify.valueAlloc(a, .{ .offset = offset, .limit = limit, .pseudocode = pseudo.value, .disassembly = disasm.value, .variables = variables.value, .xrefs = xrefs.value, .callgraph = call_value, .missing = missing.items }, .{});
}

fn traceCode(a: A, w: *const W, root: u64, depth: u8, limit: usize) ![]const u8 {
    const page = w.pages.get(.{ .kind = .calls, .address = 0 }) orelse return error.NotCached;
    const Queue = struct { address: u64, depth: u8 };
    var queue: std.ArrayList(Queue) = .empty;
    defer queue.deinit(a);
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer seen.deinit(a);
    var nodes: std.ArrayList(TraceNode) = .empty;
    defer nodes.deinit(a);
    var edges: std.ArrayList(TraceEdge) = .empty;
    defer edges.deinit(a);
    try queue.append(a, .{ .address = root, .depth = 0 });
    try seen.put(a, root, {});
    var truncated = false;
    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        const current = queue.items[head];
        const function = mcp.containing(w, current.address);
        try nodes.append(a, .{ .address = mcp.hex(current.address), .name = if (function) |f| w.book.name(f) else "unknown", .depth = current.depth });
        if (current.depth >= depth) continue;
        for (page.calls) |edge| {
            if (edge.from != current.address) continue;
            if (edges.items.len >= limit * 2) {
                truncated = true;
                break;
            }
            try edges.append(a, .{ .from = mcp.hex(edge.from), .to = mcp.hex(edge.to), .site = mcp.hex(edge.site) });
            if (!seen.contains(edge.to)) {
                if (queue.items.len >= limit) {
                    truncated = true;
                    continue;
                }
                try seen.put(a, edge.to, {});
                try queue.append(a, .{ .address = edge.to, .depth = current.depth + 1 });
            }
        }
    }
    return std.json.Stringify.valueAlloc(a, .{ .root = mcp.hex(root), .depth = depth, .items = nodes.items, .edges = edges.items, .next_offset = null, .truncated = truncated }, .{});
}

pub const Reader = struct {
    cached_only: bool = false,
    worker: ?kuna.Engine = null,
    pending: ?Key = null,
    library: source.Declarations = .{},

    pub fn deinit(self: *Reader, w: *W) void {
        if (self.worker) |*engine| engine.cancel();
        w.engine.gpa.free(self.library.text);
        globals.free(w.engine.gpa, self.library.globals);
        self.* = .{};
    }

    fn start(self: *Reader, w: *W, req: kuna.Request) !void {
        const gpa = w.engine.gpa;
        // 后台反编译期间用户仍可编辑类型库。
        if (req.kind == .pseudocode) {
            self.library.abi = @import("field_link.zig").targetAbi(w);
            self.library.text = try gpa.dupe(u8, w.types.text);
            self.library.globals = try globals.copy(gpa, w.types.globals);
        }
        self.worker = .{ .io = w.engine.io, .gpa = gpa };
        try self.worker.?.start(req, self.library);
    }

    fn publish(self: *Reader, w: *W, req: kuna.Request, snap: *kuna.Snapshot) !void {
        errdefer snap.destroy();
        const old = snap.request;
        if (old.kind != req.kind or old.address != req.address or old.size != req.size or old.extent != req.extent or
            !std.meta.eql(old.stamp, req.stamp) or !std.mem.eql(u8, old.path, req.path)) return error.ProjectChanged;
        if (req.kind == .pseudocode and !sameLibrary(self.library, w.types.declarations(w))) return error.ProjectChanged;
        if (snap.offline) return error.Offline;
        if (snap.problem != null) return error.AnalysisFailed;
        try w.pages.putNoClobber(w.engine.gpa, .{ .kind = req.kind, .address = req.address }, snap);
        w.saved = false;
        if (req.kind == .assembly) w.linear.dirty = true;
        if (req.kind == .object) {
            @import("globals.zig").index(w, snap.object.?);
            w.book.objc = &snap.objc_labels;
            if (w.vtables.aliases.entries.count() != 0) w.vtables.aliases.index(w, snap);
            if (snap.objc_labels.count() != 0 or w.book.cpp != null) w.filter();
            w.explorer.filter(w);
        }
        if (req.kind == .strings) {
            const cursor = w.string_cursor;
            const reveal = w.reveal_string;
            strings.filter(w);
            w.string_cursor = @min(cursor, w.results.items.len -| 1);
            w.reveal_string = reveal;
        }
    }

    fn ensure(self: *Reader, w: *W, key: Key) !bool {
        if (self.cached_only) return error.NotCached;
        if (w.offline or w.inventory.?.request.stamp == null) return error.Offline;
        const req = try request(w, key.kind, key.address);
        if (self.pending) |old| if (old.kind != req.kind or old.address != req.address) self.deinit(w);
        self.pending = .{ .kind = req.kind, .address = req.address };
        if (w.loading == key.kind) return false;
        if (self.worker == null) {
            try self.start(w, req);
            return false;
        }
        const snap = self.worker.?.take() orelse return false;
        defer self.deinit(w);
        try self.publish(w, req, snap);
        return true;
    }

    pub fn query(self: *Reader, w: *W, a: A, q: *const analysis.Query) !?[]const u8 {
        if (!self.cached_only and !w.offline and w.inventory.?.request.stamp != null) {
            while (q.needed(w)) |key| if (!try self.ensure(w, key)) return null;
        }
        return try q.run(a, w);
    }

    /// 每次只处理一个请求。等待时不借用当帧的参数或分配器。
    pub fn read(self: *Reader, w: *W, a: A, name: []const u8, arguments: []const u8) !?[]const u8 {
        const extra = std.meta.stringToEnum(analysis.Tool, name);
        const native = std.meta.stringToEnum(Tool, name);
        if (native == null and extra == null) return error.UnknownTool;
        if (w.database != null or w.loading == .functions or w.bounds.running or w.types.batch != null) return null;
        if (self.pending) |key| {
            if (w.loading == key.kind) return null;
            if (self.worker) |*engine| {
                if (!engine.ready.load(.acquire) and !w.pages.contains(key)) return null;
            }
        }
        const args = std.json.parseFromSliceLeaky(Value, a, arguments, .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.InvalidArguments,
        };
        if (args != .object) return error.InvalidArguments;
        if (extra) |tool| return self.query(w, a, &try analysis.Query.parse(w, tool, args));
        const tool = native.?;
        const kind = tool.kind();
        const address = if (kind.global() and tool != .trace_code) 0 else try edits.address(args.object.get("address") orelse return error.InvalidArguments);
        if (w.inventory == null) return error.NoProject;
        if (tool == .analyze_code or tool == .trace_code) {
            const trace = tool == .trace_code;
            const third = if (trace) "depth" else "offset";
            for (args.object.keys(), args.object.values()) |key, value| {
                if (std.mem.eql(u8, key, "address")) continue;
                if (value != .integer) return error.InvalidArguments;
                if (std.mem.eql(u8, key, "limit")) {
                    if (value.integer < 1 or value.integer > @as(i64, if (trace) 64 else 100)) return error.InvalidArguments;
                } else if (std.mem.eql(u8, key, third)) {
                    if (if (trace) value.integer < 1 or value.integer > 4 else std.math.cast(usize, value.integer) == null) return error.InvalidArguments;
                } else return error.InvalidArguments;
            }
            const f = mcp.containing(w, address) orelse return error.UnknownAddress;
            if (trace) {
                if (w.cached(.calls) == null and !try self.ensure(w, .{ .kind = .calls, .address = 0 })) return null;
                return try traceCode(a, w, f.address, if (args.object.get("depth")) |v| @intCast(v.integer) else 2, if (args.object.get("limit")) |v| @intCast(v.integer) else 24);
            }
            if (!self.cached_only and !w.offline and w.inventory.?.request.stamp != null) {
                for ([_]kuna.Kind{ .assembly, .pseudocode, .references, .calls }) |part| {
                    const key: Key = .{ .kind = part, .address = switch (part) {
                        .calls => 0,
                        .references => address,
                        else => f.address,
                    } };
                    if (w.pages.contains(key) or (part == .references and mcp.references(w, address) != null)) continue;
                    if (!try self.ensure(w, key)) return null;
                }
            }
            return try analyzeCode(a, w, args, f.address);
        }
        const access: mcp.Access = .{ .allow_edits = false, .compact = true };
        if (mcp.call(a, w, name, args, access)) |json| {
            return json;
        } else |err| if (err != error.NotCached) return err;
        if (!try self.ensure(w, .{ .kind = kind, .address = address })) return null;
        return try mcp.call(a, w, name, args, access);
    }
};
