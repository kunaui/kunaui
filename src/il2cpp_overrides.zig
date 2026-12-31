const meta = @import("il2cpp_metadata.zig");
const types = @import("il2cpp_types.zig");
const dispatch = @import("il2cpp_interfaces.zig");

pub const Ref = struct { owner: usize, method: usize, interface: bool = false };

pub fn find(ctx: types.Context, owner: usize, method: meta.Method) ?Ref {
    if (owner >= ctx.data.classes.len or method.slot == 0xffff) return null;
    const class = ctx.data.classes[owner];
    // NewSlot 不重写基类方法，仍可实现接口。
    if (method.flags & 0x100 == 0) {
        var current = owner;
        for (0..64) |_| {
            current = ctx.parentIndex(current) orelse break;
            if (current == owner) return null;
            const base = ctx.data.classes[current];
            if (base.slots.len != 0) {
                const parent = dispatch.at(ctx.data, current, method.slot);
                if (parent.status != .matched or parent.owner == owner) break;
                return .{ .owner = parent.owner.?, .method = parent.method.? };
            }
            for (base.methods, 0..) |m, j| {
                if (m.slot == method.slot and dispatch.sameSignature(method, m)) return .{ .owner = current, .method = j };
            }
        }
    }
    const impl = dispatch.at(ctx.data, owner, method.slot);
    if (impl.status == .matched and (impl.owner != owner or class.methods[impl.method.?].token != method.token)) return null;
    for (class.offsets) |offset| {
        if (offset.start > method.slot) continue;
        const api = ctx.classIndex(offset.type_index) orelse continue;
        for (ctx.data.classes[api].methods, 0..) |m, j| {
            if (m.slot != method.slot - offset.start) continue;
            const result = dispatch.resolve(ctx, owner, offset.type_index, m);
            if (result.status == .matched and result.slot == method.slot) return .{ .owner = api, .method = j, .interface = true };
        }
    }
    for (class.interfaces) |interface_type| {
        const api = ctx.classIndex(interface_type) orelse continue;
        for (ctx.data.classes[api].methods, 0..) |candidate, j| {
            if (dispatch.sameSignature(method, candidate)) return .{ .owner = api, .method = j, .interface = true };
        }
    }
    return null;
}
