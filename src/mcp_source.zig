const std = @import("std");
const source = @import("source.zig");
const fields = @import("rename_field.zig");
const prototype = @import("prototype.zig");
const Snapshot = @import("kuna.zig").Snapshot;
const W = @import("workspace.zig").Workspace;
const A = std.mem.Allocator;
const Value = std.json.Value;
const eql = std.mem.eql;

const history = @import("mcp_history.zig");
const structs = @import("mcp_struct.zig");
pub const Tool = enum { rename_variable, set_variable_type, set_global_type, set_prototype, undo_source_edit, rename_field, create_struct, update_struct, batch_edit, undo_edit };
pub const address_field = .{ .type = "string", .pattern = "^0[xX][0-9a-fA-F]{1,16}$" };
pub const identifier = .{ .type = "string", .pattern = "^[a-zA-Z_][a-zA-Z0-9_]{0,127}$" };
const declaration = .{ .type = "string", .minLength = 1, .maxLength = 1024 };

fn Schema(comptime Properties: type) type {
    const names = @typeInfo(Properties).@"struct".field_names;
    return struct {
        name: []const u8,
        description: []const u8,
        inputSchema: struct {
            type: []const u8 = "object",
            properties: Properties,
            required: @TypeOf(names) = names,
            additionalProperties: bool = false,
        },
    };
}

fn schema(comptime tool: Tool, description: []const u8, properties: anytype) Schema(@TypeOf(properties)) {
    return .{ .name = @tagName(tool), .description = description, .inputSchema = .{ .properties = properties } };
}

pub const schemas = .{
    schema(.rename_variable, "Rename a uniquely declared local or parameter at a cached function entry. Use list_variables first.", .{ .address = address_field, .variable = identifier, .name = identifier }),
    schema(.set_variable_type, "Set a local or parameter C type at a cached function entry.", .{ .address = address_field, .variable = identifier, .type = declaration }),
    schema(.set_global_type, "Set a global C type by exact list_globals address. Empty type clears the declaration. Revalidates cached pseudocode.", .{ .address = address_field, .type = .{ .type = "string", .maxLength = 128 } }),
    schema(.set_prototype, "Set a C prototype using the original function name. Replaces prior parameter edits.", .{ .address = address_field, .prototype = declaration }),
    schema(.undo_source_edit, "Recompile without the last variable or prototype edit at a cached function entry.", .{ .address = address_field }),
    schema(.rename_field, "Rename an unambiguous local struct field. Revalidates all cached pseudocode before committing.", .{ .owner = identifier, .field = identifier, .name = identifier }),
};

pub fn address(value: Value) !u64 {
    if (value != .string) return error.InvalidArguments;
    const text = value.string;
    if (text.len < 3 or text.len > 18 or !std.ascii.startsWithIgnoreCase(text, "0x")) return error.InvalidArguments;
    for (text[2..]) |ch| if (!std.ascii.isHex(ch)) return error.InvalidArguments;
    return std.fmt.parseInt(u64, text[2..], 16) catch error.InvalidArguments;
}

fn argument(args: Value, key: []const u8) ![]const u8 {
    const val = args.object.get(key) orelse return error.InvalidArguments;
    if (val != .string or val.string.len == 0 or val.string.len > 1024) return error.InvalidArguments;
    return val.string;
}

fn id(args: Value, key: []const u8) ![]const u8 {
    const name = try argument(args, key);
    if (!source.identifier(name)) return error.InvalidArguments;
    return name;
}

// Kuna 的断言按名字寻址。同名声明即使编号不同也不可编辑。
pub fn local(page: *const Snapshot, name: []const u8) !source.Token {
    var found: ?source.Token = null;
    for (page.index.locals, 0..) |entry, i| {
        const token = page.index.tokens[entry.token];
        if (!eql(u8, token.text, name)) continue;
        if (found != null or page.index.localId(token) != i) return error.AmbiguousVariable;
        found = token;
    }
    return found orelse error.UnknownVariable;
}

fn makeEdit(a: A, page: *const Snapshot, tool: Tool, args: Value, staged: []const source.Edit) !source.Edit {
    if (tool == .set_prototype) {
        for (staged) |edit| if (edit.parameter or edit.kind == .prototype) return error.PrototypeConflict;
        const text = prototype.value(try argument(args, "prototype"));
        const parsed = try source.Signature.parse(a, text);
        if (parsed.address != null or !eql(u8, parsed.name, prototype.original(page))) return error.PrototypeNameMismatch;
        if (source.Header.from(page)) |header| if (header.matches(parsed.value)) return error.Unchanged;
        return .{ .kind = .prototype, .value = parsed.value };
    }
    return variableEdit(page, tool == .rename_variable, args, staged);
}

pub fn variableEdit(page: *const Snapshot, rename: bool, args: Value, staged: []const source.Edit) !source.Edit {
    // 按逆序还原批内改名前的声明，再用当前名字生成断言。
    const variable = try id(args, "variable");
    var original = variable;
    var i = staged.len;
    while (i != 0) {
        i -= 1;
        const previous = staged[i];
        if (previous.kind != .name) continue;
        if (eql(u8, previous.target, original)) return error.UnknownVariable;
        if (eql(u8, previous.value, original)) original = previous.target;
    }
    const token = try local(page, original);
    if (token.is("parameter")) for (staged) |edit| {
        if (edit.kind == .prototype) return error.PrototypeConflict;
    };
    const value = if (rename) try id(args, "name") else std.mem.trim(u8, try argument(args, "type"), " \t");
    if (rename) {
        if (fields.keyword(value)) return error.ReservedIdentifier;
        for (staged) |edit| if (edit.kind == .name and eql(u8, edit.value, value)) return error.NameInUse;
        if (@import("pseudocode.zig").nameTaken(page, value)) return error.NameInUse;
    } else {
        if (std.mem.findAny(u8, value, "#/:=") != null) return error.InvalidType;
        if (eql(u8, value, page.index.typeOf(token))) return error.Unchanged;
    }
    return .{ .kind = if (rename) .name else .type, .target = variable, .value = value, .parameter = token.is("parameter") };
}

const Plan = struct {
    a: A,
    text: []const u8,
    notes: std.ArrayList(@import("notes.zig").Note) = .empty,
    code: std.ArrayList(history.Code) = .empty,
    globals: std.ArrayList(@import("global_types.zig").Change) = .empty,
    checks: std.ArrayList(fields.Check) = .empty,

    fn add(self: *Plan, w: *W, tool: Tool, args: Value) !void {
        if (w.offline) return error.SourceUnavailable;
        inline for (schemas) |item| {
            if (eql(u8, @tagName(tool), item.name) and args.object.count() != item.inputSchema.required.len) return error.InvalidArguments;
        }
        switch (tool) {
            .set_global_type => {
                const addr = try address(args.object.get("address") orelse return error.InvalidArguments);
                const kind = args.object.get("type") orelse return error.InvalidArguments;
                if (kind != .string or kind.string.len > 128) return error.InvalidArguments;
                try @import("global_types.zig").stage(self.a, w, addr, kind.string, &self.globals);
            },
            .create_struct, .update_struct => self.text = try structs.apply(self.a, self.text, tool == .create_struct, args),
            .rename_field => {
                const owner = try id(args, "owner");
                const field = try id(args, "field");
                const target = fields.Target.inLibrary(self.text, owner, field) orelse return error.UnknownOrAmbiguousField;
                const name = try id(args, "name");
                if (target.validate(self.text, name)) |reason| {
                    w.types.message.set(reason);
                    return error.FieldRejected;
                }
                self.text = try target.replace(self.a, self.text, name);
                for (self.checks.items) |*check| {
                    if (eql(u8, check.record.name, target.record.name) and eql(u8, check.new, field)) {
                        check.new = name;
                        return;
                    }
                }
                if (fields.Target.find(w, owner, field)) |old| try self.checks.append(self.a, .{ .record = old.record, .old = old.name, .new = name });
            },
            .undo_edit, .batch_edit => return error.InvalidArguments,
            else => try self.function(w, tool, args),
        }
    }

    fn function(self: *Plan, w: *W, tool: Tool, args: Value) !void {
        const addr = try address(args.object.get("address") orelse return error.InvalidArguments);
        const page = w.pages.get(.{ .kind = .pseudocode, .address = addr }) orelse return error.NotCached;
        const old = page.request.edits;
        const item = for (self.code.items) |*entry| {
            if (entry.address == addr) break entry;
        } else blk: {
            try self.code.append(self.a, .{ .address = addr, .edits = .{ .before = old, .after = old } });
            break :blk &self.code.items[self.code.items.len - 1];
        };
        if (tool == .undo_source_edit) {
            if (old.len == 0) return error.NothingToUndo;
            item.edits.after = old[0 .. old.len - 1];
            return;
        }
        const current = item.edits.after;
        if (current.len >= source.limit) return error.TooManyEdits;
        const edit = try makeEdit(self.a, page, tool, args, current[old.len..]);
        if (!edit.valid()) return error.InvalidEdit;
        item.edits.after = try std.mem.concat(self.a, source.Edit, &.{ current, &.{edit} });
    }

    fn batch(self: *Plan, w: *W, args: Value, allow_source: bool) !void {
        const edits = args.object.get("edits") orelse return error.InvalidArguments;
        if (args.object.count() != 1 or edits != .array or edits.array.items.len == 0 or edits.array.items.len > 32) return error.InvalidArguments;
        for (edits.array.items) |item| {
            if (item != .object or item.object.count() != 2) return error.InvalidArguments;
            const name = try argument(item, "name");
            const input = item.object.get("arguments") orelse return error.InvalidArguments;
            if (input != .object) return error.InvalidArguments;
            if (eql(u8, name, "rename") or eql(u8, name, "set_comment")) {
                try @import("mcp_tools.zig").stageNote(self.a, w, name, input, &self.notes);
            } else {
                if (!allow_source) return error.ReadOnly;
                const tool = std.meta.stringToEnum(Tool, name) orelse return error.InvalidArguments;
                if (tool == .undo_source_edit) return error.InvalidArguments;
                try self.add(w, tool, input);
            }
        }
    }
};

pub const Outcome = enum { unchanged, committed, pending };

pub const Staged = struct {
    tx: history.Transaction,
    checks: []const fields.Check = &.{},

    // 交给后台后由事务队列负责释放。
    pub fn apply(self: Staged, w: *W) !Outcome {
        const tx = self.tx;
        errdefer tx.abort();
        if (w.busy() or w.database != null or w.dialog != null or w.menu != null) return error.Busy;
        try tx.check(w);
        if (!tx.needsSource()) {
            tx.commit(w);
            return .committed;
        }
        if (w.offline) return error.SourceUnavailable;
        if (w.functions().len == 0) return error.NoFunctions;
        w.types.applyTransaction(w, tx, self.checks);
        return .pending;
    }
};

pub fn prepare(a: A, w: *W, tool: Tool, args: Value, allow_source: bool) !?Staged {
    if (!allow_source and tool != .batch_edit and tool != .undo_edit) return error.ReadOnly;
    if (w.inventory == null) return error.NoProject;
    if (w.busy() or w.database != null or w.dialog != null or w.menu != null) return error.Busy;
    var plan = Plan{ .a = a, .text = w.types.text };
    const tx = if (tool == .undo_edit) blk: {
        if (args.object.count() != 0) return error.InvalidArguments;
        break :blk try w.mcp.history.undo(allow_source);
    } else blk: {
        if (tool == .batch_edit) try plan.batch(w, args, allow_source) else try plan.add(w, tool, args);
        break :blk try history.Transaction.withGlobals(w, plan.notes.items, plan.code.items, plan.text, plan.globals.items) orelse return null;
    };
    errdefer tx.abort();
    if (tx.reverse) try tx.check(w) else try tx.prepareReview(w);
    if (w.offline and tx.needsSource()) return error.SourceUnavailable;
    return .{ .tx = tx, .checks = plan.checks.items };
}

pub fn start(a: A, w: *W, tool: Tool, args: Value, allow_source: bool) !Outcome {
    const staged = try prepare(a, w, tool, args, allow_source) orelse return .unchanged;
    return staged.apply(w);
}
