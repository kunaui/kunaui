const std = @import("std");
const kuna = @import("kuna.zig");
const mcp = @import("mcp_tools.zig");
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

    fn kind(tool: Tool) kuna.Kind {
        return switch (tool) {
            .list_functions => .functions,
            .list_strings => .strings,
            .get_disassembly => .assembly,
            .get_pseudocode, .list_variables => .pseudocode,
            .get_xrefs => .references,
        };
    }
};

const lookup = .{ .type = "object", .properties = mcp.lookup.properties, .required = .{"address"}, .additionalProperties = false };

fn Schema(comptime tool: Tool, comptime description: []const u8) type {
    return struct {
        const value = .{ .type = "function", .function = .{
            .name = @tagName(tool),
            .description = description,
            .parameters = if (tool.kind().global()) mcp.listing else lookup,
        } };
    };
}

pub const tools = .{
    Schema(.list_functions, "按原名或显示名搜索函数，返回入口地址、名称和大小。").value,
    Schema(.list_strings, "按内容搜索字符串，返回地址、编码和引用数。").value,
    Schema(.get_disassembly, "读取指定地址所在函数的反汇编、指令地址和注释。").value,
    Schema(.get_pseudocode, "读取指定地址所在函数的伪代码、行号和指令地址。").value,
    Schema(.get_xrefs, "查询指向指定精确地址的交叉引用，包括引用位置和来源函数。").value,
    Schema(.list_variables, "读取指定地址所在函数的原型、参数、局部变量及类型。").value,
};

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

pub const Reader = struct {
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
        if (req.kind == .strings) {
            const cursor = w.string_cursor;
            const reveal = w.reveal_string;
            strings.filter(w);
            w.string_cursor = @min(cursor, w.results.items.len -| 1);
            w.reveal_string = reveal;
        }
    }

    /// 每次只处理一个请求。等待时不借用当帧的参数或分配器。
    pub fn read(self: *Reader, w: *W, a: A, name: []const u8, arguments: []const u8) !?[]const u8 {
        const tool = std.meta.stringToEnum(Tool, name) orelse return error.UnknownTool;
        const kind = tool.kind();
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
        const address = if (kind.global()) 0 else try @import("mcp_source.zig").address(args.object.get("address") orelse return error.InvalidArguments);
        const access: mcp.Access = .{ .allow_edits = false, .compact = true };
        // 前台、自动分析或引用窗格抢先完成时，优先采用已有页面。
        if (mcp.call(a, w, @tagName(tool), args, access)) |json| {
            return json;
        } else |err| if (err != error.NotCached) return err;
        if (w.offline or w.inventory.?.request.stamp == null) return error.Offline;
        const req = try request(w, kind, address);
        self.pending = .{ .kind = kind, .address = req.address };
        if (w.loading == kind) return null;
        if (self.worker == null) {
            try self.start(w, req);
            return null;
        }
        try self.publish(w, req, self.worker.?.take() orelse return null);
        return try mcp.call(a, w, @tagName(tool), args, access);
    }
};
