const std = @import("std");
const A = std.mem.Allocator;
const types = @import("il2cpp_types.zig");
const source = @import("source.zig");
const meta = @import("il2cpp_metadata.zig");
const Context = types.Context;
const Cancel = std.atomic.Value(bool);
const max_bytes = 32 * 1024 * 1024;

pub const Prototype = struct { address: u64, value: []const u8 };
pub const Usage = struct {
    address: u64,
    label: []const u8,
    literal: ?u32 = null,
    text: []const u8 = "",
};
pub const Data = struct {
    prototypes: []const Prototype = &.{},
    usages: []const Usage = &.{},

    pub fn eql(d: Data, other: Data) bool {
        if (d.prototypes.len != other.prototypes.len or d.usages.len != other.usages.len) return false;
        for (d.prototypes, other.prototypes) |x, y| if (x.address != y.address or !std.mem.eql(u8, x.value, y.value)) return false;
        for (d.usages, other.usages) |x, y| if (x.address != y.address or x.literal != y.literal or !std.mem.eql(u8, x.label, y.label) or !std.mem.eql(u8, x.text, y.text)) return false;
        return true;
    }

    pub fn validate(d: Data) !void {
        var bytes: usize = 0;
        var prev: u64 = 0;
        for (d.prototypes) |p| {
            if (p.address <= prev or !(source.Edit{ .kind = .prototype, .value = p.value }).valid()) return error.InvalidDatabase;
            for (p.value) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.findScalar(u8, "_ *(),", ch) == null) return error.InvalidDatabase;
            bytes += p.value.len;
            prev = p.address;
        }
        prev = 0;
        for (d.usages) |u| {
            if (u.address <= prev or u.label.len == 0 or u.label.len > 4096 or std.mem.findAny(u8, u.label, "\x00\n\r") != null) return error.InvalidDatabase;
            bytes += u.label.len + u.text.len;
            prev = u.address;
        }
        if (bytes > max_bytes) return error.InvalidDatabase;
    }

    pub fn prototype(d: Data, address: u64) ?[]const u8 {
        const i = std.sort.binarySearch(Prototype, d.prototypes, address, Order(Prototype).compare) orelse return null;
        return d.prototypes[i].value;
    }

    pub fn usage(d: Data, address: u64) ?Usage {
        const i = std.sort.binarySearch(Usage, d.usages, address, Order(Usage).compare) orelse return null;
        return d.usages[i];
    }
};

fn Order(comptime T: type) type {
    return struct {
        fn compare(addr: u64, item: T) std.math.Order {
            return std.math.order(addr, item.address);
        }
        fn before(_: void, x: T, y: T) bool {
            return x.address < y.address;
        }
    };
}

// 不为共享入口猜测签名，也不把多个互相冲突的元数据用途绑定到同一地址。
fn unique(comptime T: type, rows: []T) []const T {
    std.mem.sortUnstable(T, rows, {}, Order(T).before);
    var n: usize = 0;
    var i: usize = 0;
    while (i < rows.len) {
        const first = i;
        i += 1;
        while (i < rows.len and rows[i].address == rows[first].address) i += 1;
        if (i == first + 1) {
            rows[n] = rows[first];
            n += 1;
        }
    }
    return rows[0..n];
}

pub const primitive = [_][]const u8{ "", "void", "unsigned char", "unsigned short", "signed char", "unsigned char", "short", "unsigned short", "int", "unsigned int", "long long", "unsigned long long", "float", "double" };

fn ctype(out: *std.Io.Writer, ctx: Context, classes: anytype, lib: anytype, idx: u32, result: bool) !void {
    if (idx >= ctx.runtime.types.len) return error.Unresolved;
    const ty = ctx.runtime.types[idx];
    const kind: u8 = @truncate(ty.bits >> 16);
    const byref: u32 = if (ctx.data.version >= 28) 1 << 29 else if (ctx.data.version < 27) 1 << 30 else (1 << 29) | (1 << 30);
    const ref = ty.bits & byref != 0;
    switch (kind) {
        1 => if (result and !ref) try out.writeAll("void") else return error.Unresolved,
        2...13 => try out.writeAll(primitive[kind]),
        0x0e => try out.writeAll(if (lib.definitions.contains("System_String_o")) "System_String_o *" else "void *"),
        0x1d => {
            const owner = if (ty.element) |element| ctx.classIndex(element) else null;
            try out.writeAll(if (owner) |i| classes[i].array orelse "void *" else "void *");
        },
        0x0f, 0x14, 0x18, 0x19, 0x1b, 0x1c => try out.writeAll("void *"),
        0x11, 0x12, 0x15 => {
            const i = ctx.classIndex(idx) orelse return error.Unresolved;
            const tag = classes[i].tag;
            if (ctx.data.classes[i].value_type and kind == 0x15) return error.Unresolved;
            if (lib.definitions.contains(tag)) try out.writeAll(tag) else if (kind == 0x11) return error.Unresolved else try out.writeAll("void");
            if (kind != 0x11) try out.writeAll(" *");
        },
        else => return error.Unresolved,
    }
    if (ref) try out.writeByte('*');
}

fn signature(out: *std.Io.Writer, ctx: Context, classes: anytype, lib: anytype, m: meta.Method) !void {
    if (m.owner >= classes.len or m.args.len != m.parameters or m.args.len > 64) return error.Unresolved;
    try ctype(out, ctx, classes, lib, m.return_type orelse return error.Unresolved, true);
    try out.print(" il2cpp_{x}(", .{m.token});
    if (m.flags & 0x10 == 0) {
        const tag = classes[m.owner].tag;
        if (!lib.definitions.contains(tag)) return error.Unresolved;
        try out.print("{s} *__this, ", .{tag});
    }
    for (m.args, 0..) |arg, j| {
        try ctype(out, ctx, classes, lib, arg.type_index, false);
        try out.print(" arg{d}", .{j});
        if (source.identifier(arg.name) and arg.name.len <= 64) try out.print("_{s}", .{arg.name});
        try out.writeAll(", ");
    }
    try out.writeAll("const void *__method)");
}

fn word(bytes: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, bytes[at..][0..4], .little);
}

const Collector = struct {
    a: A,
    ctx: Context,
    budget: usize = max_bytes,
    rows: std.ArrayList(Usage) = .empty,

    fn add(s: *Collector, address: u64, token: u32, modern: bool) !void {
        if (address == 0 or address % s.ctx.runtime.width != 0 or (modern and token & 1 == 0)) return;
        const index = (token & 0x1fffffff) >> @intFromBool(modern);
        const kind = token >> 29;
        const data = s.ctx.data;
        var buf: [4096]u8 = undefined;
        var name: types.Buffer = undefined;
        var item: Usage = .{ .address = address, .label = "" };
        item.label = switch (kind) {
            1, 2 => blk: {
                if (@import("il2cpp_generics.zig").resolve(s.ctx, index) != .resolved) return;
                const t = @import("il2cpp_generics.zig").typeName(s.ctx, index, &name);
                if (t.len == 0) return;
                break :blk std.fmt.bufPrint(&buf, "{s}_{s}", .{ t, if (kind == 1) "TypeInfo" else "Type" }) catch return;
            },
            3, 6 => blk: {
                const specs = s.ctx.runtime.method_specs;
                const id = if (kind == 3) index else if (index < specs.len) specs[index] else return;
                if (id >= data.methods.len) return;
                const m = data.methods[id];
                if (m.owner >= data.classes.len) return;
                const owner = @import("il2cpp_inheritance.zig").fullName(data.classes[m.owner], &name);
                if (owner.len == 0) return;
                break :blk std.fmt.bufPrint(&buf, "{s}::{s}_{s}", .{ owner, m.name, if (kind == 3) "MethodInfo" else "MethodRef" }) catch return;
            },
            4 => blk: {
                if (index >= data.field_refs.len / 8) return;
                const record = data.field_refs[index * 8 ..];
                const owner = s.ctx.classIndex(word(record, 0)) orelse return;
                const class = data.classes[owner];
                const j = word(record, 4);
                if (j >= class.fields.len) return;
                const tag = @import("il2cpp_inheritance.zig").fullName(class, &name);
                if (tag.len == 0) return;
                break :blk std.fmt.bufPrint(&buf, "{s}::{s}_FieldInfo", .{ tag, class.fields[j].name }) catch return;
            },
            5 => blk: {
                if (index >= data.literals.len) return;
                const text = data.literals[index].text;
                item.literal = index;
                item.text = text;
                var n = @min(text.len, 160);
                while (n < text.len and text[n] & 0xc0 == 0x80) n -= 1;
                var out = std.Io.Writer.fixed(&buf);
                // 槽可在运行时为空。保留变量语义，文本仅作注释。
                try out.print("StringLiteral_{d} /* ", .{index});
                var escaped: [1024]u8 = undefined;
                var quoted = std.Io.Writer.fixed(&escaped);
                try std.json.Stringify.value(text[0..n], .{}, &quoted);
                var parts = std.mem.splitSequence(u8, quoted.buffered(), "*/");
                try out.writeAll(parts.first());
                while (parts.next()) |part| {
                    try out.writeAll("*\\/");
                    try out.writeAll(part);
                }
                if (n < text.len) try out.writeAll("…");
                try out.writeAll(" */");
                break :blk out.buffered();
            },
            else => return,
        };
        if (std.mem.findAny(u8, item.label, "\x00\n\r") != null or item.label.len + item.text.len > s.budget) return;
        s.budget -= item.label.len + item.text.len;
        item.label = try s.a.dupe(u8, item.label);
        item.text = try s.a.dupe(u8, item.text);
        try s.rows.append(s.a, item);
    }
};

pub fn build(gpa: A, ctx: Context, classes: anytype, lib: anytype, cancel: ?*const Cancel) !Data {
    lib.storage = .init(gpa);
    const a = lib.storage.?.allocator();
    var s: Collector = .{ .a = a, .ctx = ctx };
    var protos: std.ArrayList(Prototype) = .empty;
    defer protos.deinit(gpa);
    var buffer: [1024]u8 = undefined;
    for (ctx.data.methods) |m| {
        const address = m.address orelse continue;
        if (cancel) |flag| if (flag.load(.acquire)) return error.Cancelled;
        var out = std.Io.Writer.fixed(&buffer);
        const value = if (signature(&out, ctx, classes, lib, m)) |_| out.buffered() else |_| "";
        if (value.len > s.budget) return error.LibraryTooLarge;
        s.budget -= value.len;
        try protos.append(gpa, .{ .address = address, .value = try a.dupe(u8, value) });
    }
    const distinct = unique(Prototype, protos.items);
    var count: usize = 0;
    for (distinct) |p| if (p.value.len > 0) {
        protos.items[count] = p;
        count += 1;
    };
    if (ctx.data.version >= 27) {
        for (ctx.runtime.usages) |pair| {
            if (cancel) |flag| if (flag.load(.acquire)) return error.Cancelled;
            if (pair[1] <= std.math.maxInt(u32)) try s.add(pair[0], @intCast(pair[1]), true);
        }
    } else if (ctx.data.version == 24) {
        const pairs = ctx.data.usage_pairs;
        const slots = ctx.runtime.usage_slots;
        var visited: usize = 0;
        for (0..ctx.data.usage_lists.len / 8) |i| {
            const start = word(ctx.data.usage_lists, 8 * i);
            const len = word(ctx.data.usage_lists, 8 * i + 4);
            if (start > pairs.len / 8 or len > pairs.len / 8 - start) continue;
            visited += len;
            if (visited > pairs.len / 8) break;
            for (start..start + len) |j| {
                const dest = word(pairs, 8 * j);
                if (dest < slots.len) try s.add(slots[dest], word(pairs, 8 * j + 4), false);
            }
        }
    }
    return .{ .prototypes = try a.dupe(Prototype, protos.items[0..count]), .usages = unique(Usage, s.rows.items) };
}
