const std = @import("std");
const meta = @import("il2cpp_metadata.zig");
const types = @import("il2cpp_types.zig");

pub const Status = enum { matched, missing, conflict, generic, candidate };
pub const Match = struct {
    status: Status,
    owner: ?usize = null,
    method: ?usize = null,
    slot: ?usize = null,
};

// MethodSpec 不是 MethodDef，不能把两者的编号混用。
pub fn at(data: meta.Metadata, owner: usize, slot: usize) Match {
    const missing: Match = .{ .status = .missing, .slot = slot };
    if (owner >= data.classes.len or slot >= data.classes[owner].slots.len) return missing;
    const encoded = data.classes[owner].slots[slot];
    switch (encoded >> 29) {
        3 => {},
        6 => return .{ .status = .generic, .slot = slot },
        else => return missing,
    }
    if (data.version >= 27 and encoded & 1 == 0) return missing;
    const id = (encoded & 0x1fffffff) >> @intFromBool(data.version >= 27);
    if (id >= data.methods.len) return missing;
    const target = data.methods[id];
    if (target.owner >= data.classes.len) return missing;
    const class = data.classes[target.owner];
    if (id < class.method_start or id - class.method_start >= class.methods.len) return missing;
    return .{ .status = .matched, .slot = slot, .owner = target.owner, .method = id - class.method_start };
}

pub fn sameSignature(a: meta.Method, b: meta.Method) bool {
    if (!std.mem.eql(u8, a.name, b.name) or a.parameters != b.parameters or a.return_type == null or a.return_type != b.return_type) return false;
    if (a.args.len != 0 and b.args.len != 0) {
        if (a.args.len != a.parameters or b.args.len != b.parameters) return false;
        for (a.args, b.args) |x, y| if (x.type_index != y.type_index) return false;
    }
    return true;
}

pub fn resolve(ctx: types.Context, owner: usize, interface_type: u32, target: meta.Method) Match {
    const missing: Match = .{ .status = .missing };
    if (owner >= ctx.data.classes.len or target.slot == 0xffff or ctx.classIndex(interface_type) != target.owner) return missing;
    const class = ctx.data.classes[owner];
    var start: ?usize = null;
    for (class.offsets) |pair| {
        if (pair.type_index != interface_type) continue;
        if (start != null and start != pair.start) return .{ .status = .conflict };
        start = pair.start;
    }
    if (start) |offset| {
        if (offset >= class.slots.len) return missing;
        return at(ctx.data, owner, offset + target.slot);
    }
    // 缺少映射时仅列出签名候选，不当作已绑定的实现。
    if (class.offsets.len > 0 or std.mem.findScalar(u32, class.interfaces, interface_type) == null) return missing;
    var result = missing;
    for (class.methods, 0..) |m, i| {
        if (!sameSignature(target, m)) continue;
        if (result.method != null) return .{ .status = .conflict };
        result = .{ .status = .matched, .owner = owner, .method = i };
    }
    return result;
}

pub fn map(ctx: types.Context, owner: usize, interface_type: u32) []const meta.Method {
    const interface = ctx.classIndex(interface_type) orelse return &.{};
    if (owner >= ctx.data.classes.len) return &.{};
    return ctx.data.classes[interface].methods;
}
