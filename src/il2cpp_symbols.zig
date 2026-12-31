const std = @import("std");
const meta = @import("il2cpp_metadata.zig");
const Module = @import("kuna.zig").CodeModule;
const A = std.mem.Allocator;
const invalid = error.InvalidDatabase;

// 库中只存槽位名称，地址始终从原生模块重新取得。
pub const Image = struct { image: []const u8, names: []const []const u8, details: ?types.Details = null };
const types = @import("il2cpp_types.zig");
pub const Method = struct {
    name: []const u8,
    image: []const u8,
    token: u32,
    address: u64,
    signature: []const u8 = "",
    fields: []const types.Field = &.{},

    fn attach(m: *Method, details: types.Details) void {
        const info = details.slots[(m.token & 0xffffff) - 1];
        m.signature = info.signature;
        m.fields = details.layouts[info.owner].fields;
    }

    fn less(_: void, x: Method, y: Method) bool {
        if (x.address != y.address) return x.address < y.address;
        const order = std.mem.order(u8, x.image, y.image);
        return if (order == .eq) x.token < y.token else order == .lt;
    }
};

const Span = struct { start: u32, len: u32 };
const max_methods = 1_000_000;
const max_name = 4096;
const max_bytes = 48 * 1024 * 1024;

fn valid(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name or !std.unicode.utf8ValidateSlice(name)) return false;
    for (name) |ch| if (ch < 32 or ch == 127) return false;
    return true;
}

pub const Index = struct {
    arena: ?std.heap.ArenaAllocator = null,
    images: []const Image = &.{},
    methods: []const Method = &.{},
    ranges: std.AutoHashMapUnmanaged(u64, Span) = .empty,
    generation: usize = 0,
    longest: usize = 0,

    pub fn deinit(s: *Index) void {
        if (s.arena) |*arena| arena.deinit();
        s.* = .{};
    }

    pub fn at(s: *const Index, address: u64) []const Method {
        const span = s.ranges.get(address) orelse return &.{};
        return s.methods[span.start..][0..span.len];
    }

    pub fn name(s: *const Index, address: u64) ?[]const u8 {
        const span = s.ranges.get(address) orelse return null;
        return s.methods[span.start].name;
    }

    pub fn matching(s: *const Index, address: u64, query: []const u8) ?[]const u8 {
        for (s.at(address)) |m| if (std.ascii.findIgnoreCase(m.name, query) != null) return m.name;
        return null;
    }

    pub fn resolve(s: *const Index, text: []const u8) ?u64 {
        for (s.methods) |m| if (std.mem.eql(u8, m.name, text)) return m.address;
        return null;
    }

    pub fn collect(gpa: A, data: meta.Metadata, linked: usize, generation: usize, context: ?types.Context) !Index {
        if (linked == 0) return .{};
        var result: Index = .{ .arena = .init(gpa), .generation = generation };
        errdefer result.deinit();
        const a = result.arena.?.allocator();
        var images: std.ArrayList(Image) = .empty;
        var bytes: usize = 0;
        const methods = try a.alloc(Method, linked);
        var n: usize = 0;
        var detail_bytes: usize = 0;
        for (data.images) |img| {
            const start = n;
            const classes = data.classes[img.type_start..][0..img.type_count];
            var count: usize = 0;
            for (classes) |class| count += class.methods.len;
            var slots: ?[][]const u8 = null;
            for (classes) |class| for (class.methods) |m| {
                const address = m.address orelse continue;
                if (slots == null) {
                    if (!valid(img.name)) return error.InvalidName;
                    slots = try a.alloc([]const u8, count);
                    @memset(slots.?, "");
                    try images.append(a, .{ .image = try a.dupe(u8, img.name), .names = slots.? });
                }
                const len = class.namespace.len + @intFromBool(class.namespace.len > 0) + class.name.len + 2 + m.name.len;
                bytes += len;
                if (len > max_name or bytes > max_bytes) return error.SymbolsTooLarge;
                const label = try std.fmt.allocPrint(a, "{s}{s}{s}::{s}", .{ class.namespace, if (class.namespace.len == 0) "" else ".", class.name, m.name });
                if (!valid(label) or class.name.len == 0 or m.name.len == 0) return error.InvalidName;
                slots.?[(m.token & 0xffffff) - 1] = label;
                methods[n] = .{ .name = label, .image = images.items[images.items.len - 1].image, .token = m.token, .address = address };
                n += 1;
            };
            if (context) |ctx| if (slots) |names| {
                const details = try types.Details.create(a, ctx, img, names, &detail_bytes);
                images.items[images.items.len - 1].details = details;
                for (methods[start..n]) |*method| method.attach(details);
            };
        }
        std.debug.assert(n == linked);
        result.images = images.items;
        try result.build(gpa, methods);
        return result;
    }

    pub fn restore(gpa: A, saved: []const Image, modules: []const Module, generation: usize) !Index {
        if (saved.len == 0 or saved.len > modules.len) return invalid;
        var result: Index = .{ .arena = .init(gpa), .generation = generation };
        errdefer result.deinit();
        const a = result.arena.?.allocator();
        var table: std.StringHashMapUnmanaged(?[]const u64) = .empty;
        defer table.deinit(gpa);
        for (modules) |module| {
            const entry = try table.getOrPut(gpa, module.name);
            entry.value_ptr.* = if (entry.found_existing) null else module.methods;
        }
        var total: usize = 0;
        for (saved) |img| {
            total += img.names.len;
            if (total > max_methods) return invalid;
        }
        const images = try a.alloc(Image, saved.len);
        const methods = try a.alloc(Method, total);
        var n: usize = 0;
        var bytes: usize = 0;
        var detail_bytes: usize = 0;
        for (saved, images) |item, *dest| {
            const addresses = (table.get(item.image) orelse return invalid) orelse return invalid;
            _ = table.remove(item.image);
            if (addresses.len != item.names.len or !valid(item.image)) return invalid;
            const names = try a.alloc([]const u8, addresses.len);
            dest.* = .{ .image = try a.dupe(u8, item.image), .names = names };
            const start = n;
            for (item.names, addresses, names, 1..) |label, addr, *slot, rid| {
                if (addr == 0) {
                    if (label.len != 0) return invalid;
                    slot.* = "";
                    continue;
                }
                bytes += label.len;
                if (bytes > max_bytes or !valid(label) or std.mem.find(u8, label, "::") == null) return invalid;
                slot.* = try a.dupe(u8, label);
                methods[n] = .{ .name = slot.*, .image = dest.image, .token = (6 << 24) | @as(u32, @intCast(rid)), .address = addr };
                n += 1;
            }
            if (n == start) return invalid;
            if (item.details) |old| {
                const details = try old.restore(a, names, &detail_bytes);
                dest.details = details;
                for (methods[start..n]) |*method| method.attach(details);
            }
        }
        result.images = images;
        try result.build(gpa, methods[0..n]);
        return result;
    }

    fn build(s: *Index, gpa: A, methods: []Method) !void {
        const a = s.arena.?.allocator();
        var repeated: std.StringHashMapUnmanaged(bool) = .empty;
        defer repeated.deinit(gpa);
        try repeated.ensureTotalCapacity(gpa, @intCast(methods.len));
        for (methods) |m| {
            const entry = repeated.getOrPutAssumeCapacity(m.name);
            entry.value_ptr.* = entry.found_existing;
        }
        std.mem.sortUnstable(Method, methods, {}, Method.less);
        try s.ranges.ensureTotalCapacity(a, @intCast(methods.len));
        var extra: usize = 0;
        for (methods, 0..) |*m, i| {
            // 同名时才追加映像和编号，避免按参数个数猜测重载。
            if (repeated.get(m.name).?) {
                extra += m.name.len + m.image.len + 10;
                if (extra > max_bytes) return invalid;
                m.name = try std.fmt.allocPrint(a, "{s}@{s}#{x:0>8}", .{ m.name, m.image, m.token });
            }
            s.longest = @max(s.longest, m.name.len);
            const bucket = s.ranges.getOrPutAssumeCapacity(m.address);
            if (!bucket.found_existing) bucket.value_ptr.* = .{ .start = @intCast(i), .len = 0 };
            bucket.value_ptr.len += 1;
        }
        s.methods = methods;
    }
};
