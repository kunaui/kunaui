const std = @import("std");
const meta = @import("il2cpp_metadata.zig");
const A = std.mem.Allocator;
const Writer = std.Io.Writer;
const invalid = error.InvalidDatabase;
const max_text = 4096;
const max_size = 48 * 1024 * 1024;

pub const Type = struct {
    bits: u32,
    class_index: ?u32 = null,
    element: ?u32 = null,
    definition: ?u32 = null,
    generic_args: []const u32 = &.{},
    parameter: ?u32 = null,

    fn kind(t: Type) u8 {
        return @truncate(t.bits >> 16);
    }
};

pub const Runtime = struct {
    width: u8,
    types: []const Type,
    offsets: []const []const i32,
    usages: []const [2]u64 = &.{},
    usage_slots: []const u64 = &.{},
    method_specs: []const u32 = &.{},

    fn get(r: Runtime, i: u32) ?Type {
        return if (i < r.types.len) r.types[i] else null;
    }

    // 类型数量相同还不够，逐个核对元数据中的自身类型。
    pub fn matches(r: Runtime, data: meta.Metadata) bool {
        if ((r.width != 4 and r.width != 8) or r.offsets.len != data.classes.len or data.version < 24) return false;
        var verified = false;
        for (data.classes, 0..) |class, i| {
            const t = r.get(class.byval_type orelse return false) orelse return false;
            switch (t.kind()) {
                0x11, 0x12 => {
                    if ((t.class_index orelse return false) != i) return false;
                    verified = true;
                },
                1...0x0e, 0x16, 0x18, 0x19, 0x1c => {},
                else => return false,
            }
        }
        return verified;
    }
};

const generics = @import("il2cpp_generics.zig");

pub const Context = struct {
    data: meta.Metadata,
    runtime: Runtime,

    pub fn classIndex(ctx: Context, type_index: u32) ?usize {
        const item = ctx.runtime.get(type_index) orelse return null;
        const index = switch (item.kind()) {
            0x11, 0x12 => item.class_index orelse return null,
            0x15 => item.definition orelse return null,
            else => return null,
        };
        return if (index < ctx.data.classes.len) index else null;
    }

    pub fn parentIndex(ctx: Context, owner: usize) ?usize {
        if (owner >= ctx.data.classes.len) return null;
        const class = ctx.data.classes[owner];
        if (class.parent) |i| return if (i != owner and i < ctx.data.classes.len) i else null;
        const parent = ctx.classIndex(class.parent_type orelse return null) orelse return null;
        return if (parent != owner) parent else null;
    }

    fn writeSignature(ctx: Context, out: *Writer, method: meta.Method, label: []const u8) !void {
        if (method.flags & 0x10 != 0) try out.writeAll("static ");
        try generics.write(ctx, out, method.return_type orelse return error.NoReturnType);
        try out.print(" {s}(", .{label});
        if (method.args.len != method.parameters) return error.MissingParameters;
        for (method.args, 0..) |arg, j| {
            if (j != 0) try out.writeAll(", ");
            try generics.write(ctx, out, arg.type_index);
            if (arg.name.len > 0) try out.print(" {s}", .{arg.name});
        }
        try out.writeByte(')');
    }

    pub fn signature(ctx: Context, buf: *Buffer, method: meta.Method, label: []const u8) []const u8 {
        var out = Writer.fixed(buf);
        ctx.writeSignature(&out, method, label) catch return "";
        return checked(out.buffered());
    }

    pub fn field(ctx: Context, buf: *Buffer, owner: usize, j: usize) Field {
        const class = ctx.data.classes[owner];
        const f = class.fields[j];
        const index: u32 = @bitCast(f.type_index);
        var info: Field = .{};
        var out = Writer.fixed(buf);
        generics.write(ctx, &out, index) catch return info;
        out.print(" {s}", .{f.name}) catch return info;
        info.declaration = checked(out.buffered());
        const slot = ctx.location(owner, j);
        info.storage = slot.storage;
        info.offset = slot.offset;
        return info;
    }

    pub fn location(ctx: Context, owner: usize, j: usize) Field {
        const class = ctx.data.classes[owner];
        const index: u32 = @bitCast(class.fields[j].type_index);
        var info: Field = .{};
        const t = ctx.runtime.get(index) orelse return info;
        info.storage = if (t.bits & 0x40 != 0) .constant else if (t.bits & 0x10 != 0) .static else if (class.value_type) .value else .instance;
        const row = ctx.runtime.offsets[owner];
        if (info.storage == .constant or row.len < class.fields.len) return info;
        const raw = row[j];
        if (raw < 0) {
            if (raw == -1 and info.storage == .static) info.storage = .thread;
            return info;
        }
        const header: i32 = 2 * @as(i32, ctx.runtime.width);
        if (info.storage != .static and raw < header) return info;
        info.offset = @intCast(if (info.storage == .value) raw - header else raw);
        return info;
    }
};

// 按行导出，签名缓冲区只在本次写入期间有效。
pub const Export = struct {
    classes: []const meta.Class,
    ctx: ?Context,

    pub fn jsonStringify(self: Export, j: *std.json.Stringify) std.json.Stringify.Error!void {
        const ctx = self.ctx orelse return j.write(self.classes);
        var buf: Buffer = undefined;
        try j.beginArray();
        for (self.classes, 0..) |class, i| {
            try j.beginObject();
            inline for (.{ "name", "namespace", "byval_type", "value_type", "parent_type", "interfaces", "slots", "offsets" }) |key| {
                try j.objectField(key);
                try j.write(@field(class, key));
            }
            try j.objectField("parent");
            try j.write(ctx.parentIndex(i));
            try j.objectField("fields");
            try j.beginArray();
            for (class.fields, 0..) |f, k| {
                const field = ctx.field(&buf, i, k);
                try j.write(.{ .name = f.name, .owner = f.owner, .type_index = f.type_index, .declaration = field.declaration, .storage = field.storage, .offset = field.offset });
            }
            try j.endArray();
            try j.objectField("methods");
            try j.beginArray();
            for (class.methods) |m| {
                try j.beginObject();
                inline for (@typeInfo(meta.Method).@"struct".field_names) |name| {
                    try j.objectField(name);
                    try j.write(@field(m, name));
                }
                try j.objectField("signature");
                const text = ctx.signature(&buf, m, m.name);
                try j.write(if (text.len != 0) text else null);
                try j.endObject();
            }
            try j.endArray();
            try j.endObject();
        }
        try j.endArray();
    }
};

pub const Buffer = [max_text]u8;
fn checked(s: []const u8) []const u8 {
    for (s) |ch| if (ch < 32 or ch == 127) return "";
    return s;
}

pub const Field = struct {
    declaration: []const u8 = "",
    storage: enum { unknown, instance, value, static, thread, constant } = .unknown,
    offset: ?u32 = null,

    pub fn label(f: Field) []const u8 {
        return switch (f.storage) {
            .unknown => "字段",
            .instance => "实例",
            .value => "值类型",
            .static => "静态",
            .thread => "线程静态",
            .constant => "常量",
        };
    }
};

pub const Info = struct { signature: []const u8 = "", owner: u32 = 0 };
pub const Layout = struct { fields: []const Field = &.{} };

// 每个类型的字段只保留一份，不保存元数据原文。
pub const Details = struct {
    slots: []const Info,
    layouts: []const Layout,

    pub fn create(a: A, ctx: Context, img: meta.Image, names: []const []const u8, budget: *usize) !Details {
        const slots = try a.alloc(Info, names.len);
        @memset(slots, .{});
        const layouts = try a.alloc(Layout, img.type_count);
        @memset(layouts, .{});
        var buf: Buffer = undefined;
        for (layouts, 0..) |*layout, i| {
            const owner = img.type_start + i;
            const class = ctx.data.classes[owner];
            var linked = false;
            for (class.methods) |m| {
                if (m.address == null) continue;
                linked = true;
                const slot = (m.token & 0xffffff) - 1;
                const signature = ctx.signature(&buf, m, names[slot]);
                slots[slot] = .{ .owner = @intCast(i), .signature = try copyText(a, signature, budget) };
            }
            if (!linked or class.fields.len == 0) continue;
            const fields = try a.alloc(Field, class.fields.len);
            for (fields, 0..) |*f, j| {
                f.* = ctx.field(&buf, owner, j);
                f.declaration = try copyText(a, f.declaration, budget);
            }
            layout.fields = fields;
        }
        return .{ .slots = slots, .layouts = layouts };
    }

    fn copyText(a: A, s: []const u8, budget: *usize) ![]const u8 {
        budget.* += s.len;
        if (budget.* > max_size or s.len > max_text or checked(s).len != s.len) return invalid;
        return a.dupe(u8, s);
    }

    pub fn eql(d: Details, other: Details) bool {
        if (d.slots.len != other.slots.len or d.layouts.len != other.layouts.len) return false;
        for (d.slots, other.slots) |x, y| if (x.owner != y.owner or !std.mem.eql(u8, x.signature, y.signature)) return false;
        for (d.layouts, other.layouts) |x, y| {
            if (x.fields.len != y.fields.len) return false;
            for (x.fields, y.fields) |l, r| {
                if (l.offset != r.offset or l.storage != r.storage or !std.mem.eql(u8, l.declaration, r.declaration)) return false;
            }
        }
        return true;
    }

    pub fn restore(d: Details, a: A, names: []const []const u8, budget: *usize) !Details {
        if (d.slots.len != names.len or d.layouts.len == 0 or d.layouts.len > 1_000_000) return invalid;
        const slots = try a.alloc(Info, names.len);
        for (slots, d.slots, names) |*dest, item, name| {
            if (item.owner >= d.layouts.len or (name.len == 0 and item.signature.len != 0)) return invalid;
            dest.* = .{ .owner = item.owner, .signature = try copyText(a, item.signature, budget) };
        }
        const layouts = try a.alloc(Layout, d.layouts.len);
        for (layouts, d.layouts) |*layout, old| {
            if (old.fields.len > std.math.maxInt(u16)) return invalid;
            const fields = try a.dupe(Field, old.fields);
            for (fields) |*f| {
                if (f.offset != null and (f.storage == .constant or f.storage == .thread or f.storage == .unknown)) return invalid;
                f.declaration = try copyText(a, f.declaration, budget);
            }
            layout.* = .{ .fields = fields };
        }
        return .{ .slots = slots, .layouts = layouts };
    }
};
