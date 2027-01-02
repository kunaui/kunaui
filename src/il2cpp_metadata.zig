const std = @import("std");
const A = std.mem.Allocator;
const max_records = 1_000_000;
const invalid = error.InvalidMetadata;

pub const Field = struct { name: []const u8, type_index: i32, owner: usize };
pub const Parameter = struct { name: []const u8, type_index: u32 };
pub const Method = struct {
    name: []const u8,
    owner: usize,
    parameters: u16,
    token: u32,
    address: ?u64 = null,
    return_type: ?u32 = null,
    args: []const Parameter = &.{},
    flags: u16 = 0,
    slot: u16 = 0xffff,
};
pub const Image = struct { name: []const u8, type_start: u32, type_count: u32 };
pub const Literal = struct { text: []const u8, length: u32 };
pub const InterfaceOffset = struct { type_index: u32, start: u32 };
pub const Class = struct {
    name: []const u8,
    namespace: []const u8,
    fields: []const Field,
    methods: []Method,
    byval_type: ?u32 = null,
    parent: ?u32 = null,
    parent_type: ?u32 = null,
    method_start: u32 = 0,
    slots: []const u32 = &.{},
    offsets: []const InterfaceOffset = &.{},
    value_type: bool = false,
    interfaces: []const u32 = &.{},
};

// 字符串借用原文件，成员和参数切片借用各自的全局表。
pub const Metadata = struct {
    version: u32,
    classes: []const Class,
    fields: []const Field,
    methods: []const Method,
    images: []const Image,
    literals: []const Literal,
    parameter_defs: []const Parameter = &.{},
    interface_defs: []const u32 = &.{},
    generic_parameters: []const []const u8 = &.{},
    virtual_methods: []const u32 = &.{},
    interface_offsets: []const InterfaceOffset = &.{},
    usage_lists: []const u8 = "",
    usage_pairs: []const u8 = "",
    field_refs: []const u8 = "",

    pub fn deinit(data: Metadata, a: A) void {
        a.free(data.literals);
        a.free(data.images);
        a.free(data.classes);
        a.free(data.methods);
        a.free(data.parameter_defs);
        a.free(data.interface_defs);
        a.free(data.generic_parameters);
        a.free(data.virtual_methods);
        a.free(data.interface_offsets);
        a.free(data.fields);
    }
};

fn word(bytes: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, bytes[at..][0..4], .little);
}

fn half(bytes: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, bytes[at..][0..2], .little);
}

fn index(bytes: []const u8, at: usize, width: usize) u32 {
    return switch (width) {
        1 => bytes[at],
        2 => half(bytes, at),
        4 => word(bytes, at),
        else => unreachable,
    };
}

fn optionalType(bytes: []const u8, at: usize, width: usize) ?u32 {
    const value = index(bytes, at, width);
    const sentinel: u32 = switch (width) {
        1 => 0xff,
        2 => 0xffff,
        4 => 0xffffffff,
        else => unreachable,
    };
    return if (value == sentinel) null else value;
}

const Table = struct {
    bytes: []const u8,
    count: ?usize,

    fn read(file: []const u8, modern: bool, slot: usize) !Table {
        const at = 8 + slot * @as(usize, if (modern) 12 else 8);
        const start: usize = word(file, at);
        const size: usize = word(file, at + 4);
        if (start > file.len or size > file.len - start) return invalid;
        if (size != 0 and start < (if (modern) @as(usize, 380) else 176)) return invalid;
        return .{ .bytes = file[start..][0..size], .count = if (modern) word(file, at + 8) else null };
    }

    fn rows(t: Table, stride: usize) !usize {
        if (t.bytes.len % stride != 0) return invalid;
        const n = t.bytes.len / stride;
        if (n > max_records or (t.count != null and t.count.? != n)) return invalid;
        return n;
    }

    fn name(t: Table, offset: usize) ![]const u8 {
        if (offset >= t.bytes.len) return invalid;
        const tail = t.bytes[offset..];
        const end = std.mem.findScalar(u8, tail[0..@min(tail.len, 65536)], 0) orelse return invalid;
        if (!std.unicode.utf8ValidateSlice(tail[0..end])) return invalid;
        return tail[0..end];
    }
};

fn readLiterals(a: A, offsets: Table, blob: Table) ![]Literal {
    const modern = offsets.count != null;
    const n = try offsets.rows(if (modern) 4 else 8);
    const count = if (modern) n -| 1 else n;
    if (modern) {
        // 最后一个偏移是数据区终点，相邻值相等表示空串。
        if (blob.count.? != count) return invalid;
        if (n == 0) {
            if (blob.bytes.len != 0) return invalid;
        } else if (word(offsets.bytes, 0) != 0 or word(offsets.bytes, (n - 1) * 4) != blob.bytes.len) return invalid;
    }
    const literals = try a.alloc(Literal, count);
    errdefer a.free(literals);
    for (literals, 0..) |*item, i| {
        const start: usize = word(offsets.bytes, if (modern) i * 4 else i * 8 + 4);
        if (start > blob.bytes.len) return invalid;
        const len: usize = if (modern) std.math.sub(usize, word(offsets.bytes, i * 4 + 4), start) catch return invalid else word(offsets.bytes, i * 8);
        if (len > blob.bytes.len - start) return invalid;
        const text = blob.bytes[start..][0..len];
        if (!std.unicode.utf8ValidateSlice(text)) return invalid;
        item.* = .{ .text = text, .length = @intCast(len) };
    }
    return literals;
}

const Layout = struct {
    field: usize,
    parameter: usize,
    method: usize,
    class: usize,
    image: usize,
    member_offset: usize,
    owner_width: usize = 4,
    type_width: usize = 4,
    byval_offset: usize = 8,
    parent_offset: usize,
    interface_start_offset: usize = 44,
    interface_count_offset: usize = 68,
    image_slot: usize,

    fn legacy(version: u32, file: []const u8) Layout {
        // v24 的几个子版本共用版本号。
        const late = version > 24 or (version == 24 and word(file, 8) == 264);
        const attr = !late and (version < 24 or word(file, 164) % 104 == 0 and word(file, 52) % 56 == 0 and word(file, 180) % 32 == 0);
        var start: usize = 32;
        if (version <= 24) start += 4;
        if (!late) start += 8;
        if (attr) start += 4;
        if (version <= 22) start += if (version >= 21) @as(usize, 16) else 8;
        return .{
            .field = if (!attr or version < 19) 12 else 16,
            .parameter = if (attr) 16 else 12,
            .byval_offset = if (attr) 12 else 8,
            .parent_offset = if (attr) 24 else if (version <= 24) 20 else 16,
            .interface_start_offset = start + 24,
            .interface_count_offset = start + 48,
            .method = if (version >= 31) 36 else if (late) 32 else if (attr) 56 else 52,
            .class = start + @as(usize, if (version >= 19) 56 else 52),
            .image = if (!attr) 40 else if (version == 24) 32 else if (version >= 19) 24 else 20,
            .member_offset = start,
            .image_slot = if (late) 20 else 21,
        };
    }

    fn modern(fields: Table, parameters: Table, methods: Table, types: Table, images: Table) !Layout {
        // 字段和参数共用类型索引宽度，任一表都可能为空。
        const typed = if (fields.bytes.len != 0) fields else parameters;
        for ([_]usize{ 2, 4, 1 }) |type_width| {
            if (typed.bytes.len != typed.count.? * (8 + type_width)) continue;
            for ([_]usize{ 2, 4, 1 }) |generic_width| {
                const start = 12 + type_width * 3 + generic_width;
                if (types.bytes.len != types.count.? * (start + 56)) continue;
                for ([_]usize{ 2, 4, 1 }) |owner| {
                    const method = 24 + owner + type_width + generic_width;
                    const image = 32 + owner * 2;
                    if (methods.bytes.len != methods.count.? * method or images.bytes.len != images.count.? * image) continue;
                    if (types.count.? > @as(usize, switch (owner) {
                        1 => 255,
                        2 => 65535,
                        else => max_records,
                    })) continue;
                    return .{
                        .field = 8 + type_width,
                        .parameter = 8 + type_width,
                        .method = method,
                        .class = start + 56,
                        .image = image,
                        .member_offset = start,
                        .owner_width = owner,
                        .type_width = type_width,
                        .parent_offset = 8 + type_width * 2,
                        .interface_start_offset = start + 20,
                        .interface_count_offset = start + 44,
                        .image_slot = 20,
                    };
                }
            }
        }
        return error.UnsupportedLayout;
    }
};

fn range(comptime T: type, items: []T, first: u32, count: usize) ![]T {
    if (first == 0xffffffff and count == 0) return items[0..0];
    if (first > items.len or count > items.len - first) return invalid;
    return items[first..][0..count];
}

fn checkpoint(cancel: ?*const std.atomic.Value(bool), progress: ?*std.atomic.Value(u8), value: u8) !void {
    if (cancel) |flag| if (flag.load(.acquire)) return error.Cancelled;
    if (progress) |value_ptr| value_ptr.store(value, .release);
}

pub fn parse(a: A, bytes: []const u8) !Metadata {
    return parseCancelable(a, bytes, null, null);
}

pub fn parseCancelable(a: A, bytes: []const u8, cancel: ?*const std.atomic.Value(bool), progress: ?*std.atomic.Value(u8)) !Metadata {
    try checkpoint(cancel, progress, 14);
    if (bytes.len < 8 or word(bytes, 0) != 0xFAB11BAF) return error.BadMagic;
    const version = word(bytes, 4);
    const modern = version == 39;
    if (!modern and (version < 16 or version > 31)) return error.UnsupportedVersion;
    if (bytes.len < @as(usize, if (modern) 380 else 184)) return invalid;
    const strings = try Table.read(bytes, modern, 2);
    const methods = try Table.read(bytes, modern, 5);
    const parameters = try Table.read(bytes, modern, 10);
    const fields = try Table.read(bytes, modern, 11);
    const types = try Table.read(bytes, modern, 19);
    const interfaces = try Table.read(bytes, modern, 16);
    const layout = if (modern) try Layout.modern(fields, parameters, methods, types, try Table.read(bytes, true, 20)) else Layout.legacy(version, bytes);
    const images = try Table.read(bytes, modern, layout.image_slot);
    const nf = try fields.rows(layout.field);
    const np = try parameters.rows(layout.parameter);
    const nm = try methods.rows(layout.method);
    const nt = try types.rows(layout.class);
    const interface_width = if (modern) layout.type_width else 4;
    const interface_count = if (interfaces.bytes.len == 0) 0 else try interfaces.rows(interface_width);
    const ni = try images.rows(layout.image);
    try checkpoint(cancel, progress, 22);
    const literals = try readLiterals(a, try Table.read(bytes, modern, 0), try Table.read(bytes, modern, 1));
    errdefer a.free(literals);
    const fs = try a.alloc(Field, nf);
    errdefer a.free(fs);
    for (fs, 0..) |*f, i| {
        if ((i & 0x3ff) == 0) try checkpoint(cancel, progress, 24 + @as(u8, @intCast(@min(@as(usize, 18), i * 18 / @max(nf, 1)))));
        const row = fields.bytes[i * layout.field ..];
        f.* = .{ .name = try strings.name(word(row, 0)), .type_index = @bitCast(index(row, 4, layout.type_width)), .owner = nt };
    }
    const args = try a.alloc(Parameter, np);
    errdefer a.free(args);
    for (args, 0..) |*arg, i| {
        if ((i & 0x3ff) == 0) try checkpoint(cancel, progress, 43);
        const row = parameters.bytes[i * layout.parameter ..];
        arg.* = .{
            .name = try strings.name(word(row, 0)),
            .type_index = index(row, layout.parameter - layout.type_width, layout.type_width),
        };
    }
    const return_offset = 4 + layout.owner_width;
    // v31 起返回类型后多一个返回参数令牌。
    const args_offset = return_offset + layout.type_width + @as(usize, if (version >= 31) 4 else 0);
    const ms = try a.alloc(Method, nm);
    errdefer a.free(ms);
    for (ms, 0..) |*m, i| {
        if ((i & 0x3ff) == 0) try checkpoint(cancel, progress, 48 + @as(u8, @intCast(@min(@as(usize, 16), i * 16 / @max(nm, 1)))));
        const row = methods.bytes[i * layout.method ..];
        const count = half(row, layout.method - 2);
        m.* = .{
            .name = try strings.name(word(row, 0)),
            .owner = index(row, 4, layout.owner_width),
            .parameters = count,
            .token = word(row, layout.method - 12),
            .return_type = optionalType(row, return_offset, layout.type_width),
            .args = if (np == 0) &.{} else try range(Parameter, args, word(row, args_offset), count),
            .flags = half(row, layout.method - 8),
            .slot = half(row, layout.method - 4),
        };
    }
    const interface_defs = try a.alloc(u32, interface_count);
    errdefer a.free(interface_defs);
    for (interface_defs, 0..) |*item, j| item.* = index(interfaces.bytes, j * interface_width, interface_width);
    const interface_seen = try a.alloc(bool, interface_count);
    defer a.free(interface_seen);
    @memset(interface_seen, false);
    const classes = try a.alloc(Class, nt);
    errdefer a.free(classes);
    // 父类引用的是运行时类型，先反查唯一的定义。
    var owners: std.AutoHashMapUnmanaged(u32, ?u32) = .empty;
    defer owners.deinit(a);
    try owners.ensureTotalCapacity(a, @intCast(nt));
    var used_fields: usize = 0;
    var used_methods: usize = 0;
    var used_interfaces: usize = 0;
    for (classes, 0..) |*class, i| {
        if ((i & 0x3ff) == 0) try checkpoint(cancel, progress, 66 + @as(u8, @intCast(@min(@as(usize, 14), i * 14 / @max(nt, 1)))));
        const row = types.bytes[i * layout.class ..];
        const members = row[layout.member_offset..];
        const field_slice = try range(Field, fs, word(members, 0), half(members, 36));
        const method_slice = try range(Method, ms, word(members, 4), half(members, 32));
        const interface_first = word(members, layout.interface_start_offset - layout.member_offset);
        const interface_count_for_class = half(members, layout.interface_count_offset - layout.member_offset);
        const interface_slice = if (interfaces.bytes.len == 0) interface_defs[0..0] else try range(u32, interface_defs, interface_first, interface_count_for_class);
        const interface_start: usize = @intCast(interface_first);
        for (interface_slice, 0..) |_, j| {
            if (interface_seen[interface_start + j]) return invalid;
            interface_seen[interface_start + j] = true;
        }
        const byval = optionalType(row, layout.byval_offset, layout.type_width);
        if (byval) |id| {
            const entry = owners.getOrPutAssumeCapacity(id);
            entry.value_ptr.* = if (entry.found_existing) null else @intCast(i);
        }
        for (field_slice) |*f| {
            if (f.owner != nt) return invalid;
            f.owner = i;
        }
        for (method_slice) |m| if (m.owner != i) return invalid;
        used_fields += field_slice.len;
        used_methods += method_slice.len;
        used_interfaces += interface_slice.len;
        class.* = .{
            .name = try strings.name(word(row, 0)),
            .namespace = try strings.name(word(row, 4)),
            .fields = field_slice,
            .methods = method_slice,
            .byval_type = byval,
            .parent_type = optionalType(row, layout.parent_offset, layout.type_width),
            .value_type = word(members, 48) & 1 != 0,
            .interfaces = interface_slice,
        };
    }
    if (used_fields != nf or used_methods != nm or used_interfaces != interface_count) return invalid;
    for (classes, 0..) |*class, i| {
        const parent = owners.get(class.parent_type orelse continue) orelse continue;
        if (parent) |id| if (id != i) {
            class.parent = id;
        };
    }
    const imgs = try a.alloc(Image, ni);
    errdefer a.free(imgs);
    var covered: usize = 0;
    for (imgs, 0..) |*image, i| {
        const row = images.bytes[i * layout.image ..];
        const start = index(row, 8, layout.owner_width);
        const count = index(row, 8 + layout.owner_width, layout.owner_width);
        if (start != covered or count > nt - covered) return invalid;
        image.* = .{ .name = try strings.name(word(row, 0)), .type_start = start, .type_count = count };
        covered += count;
    }
    if (ni != 0 and covered != nt) return invalid;
    var result: Metadata = .{ .version = version, .classes = classes, .fields = fs, .methods = ms, .images = imgs, .literals = literals, .parameter_defs = args, .interface_defs = interface_defs };
    const slot = layout.image_slot + 2;
    if (version == 24) {
        result.usage_lists = optionalPairs(bytes, modern, slot);
        result.usage_pairs = optionalPairs(bytes, modern, slot + 1);
        result.field_refs = optionalPairs(bytes, modern, slot + 2);
    } else if (version >= 27) result.field_refs = optionalPairs(bytes, modern, slot);
    return result;
}

fn optionalPairs(bytes: []const u8, modern: bool, slot: usize) []const u8 {
    const end = 8 + (slot + 1) * @as(usize, if (modern) 12 else 8);
    if (bytes.len < end or word(bytes, 8) < end) return "";
    const table = Table.read(bytes, modern, slot) catch return "";
    _ = table.rows(8) catch return "";
    return table.bytes;
}
