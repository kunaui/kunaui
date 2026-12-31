const std = @import("std");
const kuna = @import("kuna.zig");
const meta = @import("il2cpp_metadata.zig");
const types = @import("il2cpp_types.zig");
const generic = @import("il2cpp_generics.zig");
const links = @import("il2cpp_links.zig");
const A = std.mem.Allocator;
const Cancel = std.atomic.Value(bool);

pub const Input = struct {
    current: []const u8,
    other: []const u8,
    cached: ?*kuna.Snapshot = null,
};

pub const Coverage = struct {
    typed: bool = false,
    addresses: usize = 0,
    offsets: usize = 0,
    address_changes: usize = 0,
    relative: usize = 0,
    rva_changes: usize = 0,
    rebased: usize = 0,
    offset_changes: usize = 0,
    unresolved: usize = 0,
};

// 有效期仅限本次比较。未解析的类型保留索引。
pub const Side = struct {
    data: meta.Metadata,
    runtime: ?types.Runtime = null,
    names: []const []const u8 = &.{},
    image_base: ?u64 = null,

    pub fn rva(s: *const Side, address: u64) ?u64 {
        const base = s.image_base orelse return null;
        return if (address >= base) address - base else null;
    }

    pub fn context(s: Side) ?types.Context {
        return .{ .data = s.data, .runtime = s.runtime orelse return null };
    }

    pub fn name(s: *const Side, index: u32) ?[]const u8 {
        if (index >= s.names.len or s.names[index].len == 0) return null;
        return s.names[index];
    }

    pub fn field(s: *const Side, owner: usize, member: usize) types.Field {
        const ctx = s.context() orelse return .{};
        var buf: types.Buffer = undefined;
        var info = ctx.field(&buf, owner, member);
        info.declaration = "";
        return info;
    }

    fn prepare(s: *Side, a: A, cancel: *const Cancel) !void {
        const ctx = s.context() orelse return;
        const names = try a.alloc([]const u8, ctx.runtime.types.len);
        var buf: types.Buffer = undefined;
        var budget: usize = 32 * 1024 * 1024;
        for (names, 0..) |*out, i| {
            if (cancel.load(.acquire)) return error.Cancelled;
            out.* = "";
            const index: u32 = @intCast(i);
            if (generic.resolve(ctx, index) != .resolved) continue;
            const text = generic.typeName(ctx, index, &buf);
            if (text.len == 0 or text.len > budget) continue;
            budget -= text.len;
            out.* = try a.dupe(u8, text);
        }
        s.names = names;
    }
};

pub const Pair = struct {
    left: Side,
    right: Side,

    // 复用当前索引时只读。另选原生文件时，地址写入独立的方法表。
    pub fn init(a: A, scratch: A, current: meta.Metadata, other: meta.Metadata, left: *const kuna.Object, right: *const kuna.Object, cached: bool, cancel: *const Cancel) !Pair {
        var pair: Pair = .{
            .left = .{ .data = current, .image_base = left.image_base },
            .right = .{ .data = other, .image_base = right.image_base },
        };
        if (cancel.load(.acquire)) return error.Cancelled;
        if (!cached) {
            const classes = try a.dupe(meta.Class, current.classes);
            const methods = try a.alloc(meta.Method, current.methods.len);
            var pos: usize = 0;
            for (classes) |*cl| {
                const rows = methods[pos..][0..cl.methods.len];
                @memcpy(rows, cl.methods);
                cl.methods = rows;
                pos += rows.len;
            }
            pair.left.data.classes = classes;
            pair.left.data.methods = methods;
            if (try links.bind(scratch, pair.left.data, left.il2cpp orelse &.{}) == 0) return error.CurrentModulesMismatch;
        }
        if (try links.bind(scratch, other, right.il2cpp orelse &.{}) == 0) return error.OtherModulesMismatch;
        if (left.il2cpp_runtime) |runtime| {
            if (!runtime.matches(current)) return error.CurrentRuntimeMismatch;
            pair.left.runtime = runtime;
        }
        if (right.il2cpp_runtime) |runtime| {
            if (!runtime.matches(other)) return error.OtherRuntimeMismatch;
            pair.right.runtime = runtime;
        }
        if (pair.left.runtime != null and pair.right.runtime != null) {
            try pair.left.prepare(a, cancel);
            try pair.right.prepare(a, cancel);
        } else {
            pair.left.runtime = null;
            pair.right.runtime = null;
        }
        return pair;
    }
};
