const std = @import("std");
const types = @import("il2cpp_types.zig");
const layout = @import("type_layout.zig");
const A = std.mem.Allocator;
const max_bytes = 48 * 1024 * 1024;
const max_decl = 32768;
const max_depth = 64;
const Cancel = std.atomic.Value(bool);
const bindings = @import("il2cpp_bindings.zig");

// 一行一个定义，按值依赖在前。独立于手写声明的容量和撤销记录。
pub const Catalog = struct {
    text: []const u8 = "",
    definitions: std.StringHashMapUnmanaged([]const u8) = .empty,
    skipped: usize = 0,
    storage: ?std.heap.ArenaAllocator = null,
    data: bindings.Data = .{},
    literals: std.AutoHashMapUnmanaged(u32, u64) = .empty,
    strings_generation: ?usize = null,
    layout_hash: u64 = 0,
    models: @import("structure_index.zig").Index = .{},
    inherited: []const []const u8 = &.{},
    merged: []@import("kuna.zig").StringEntry = &.{},

    pub fn deinit(self: *Catalog, a: A) void {
        if (self.storage) |arena| arena.deinit();
        a.free(self.merged);
        self.definitions.deinit(a);
        a.free(self.text);
        self.* = .{};
    }

    fn indexLiterals(self: *Catalog) !void {
        const a = self.storage.?.allocator();
        for (self.data.usages) |u| if (u.literal) |i| {
            const entry = try self.literals.getOrPut(a, i);
            if (!entry.found_existing) entry.value_ptr.* = u.address;
        };
    }
    const Saved = struct { text: []const u8, data: bindings.Data, abi: ?layout.Abi = null, inherited: []const []const u8 = &.{} };

    pub fn encode(self: *const Catalog, a: A) ![]const u8 {
        if (self.models.abi == null and self.data.prototypes.len == 0 and self.data.usages.len == 0) return self.text;
        return std.json.Stringify.valueAlloc(a, Saved{ .text = self.text, .data = self.data, .abi = self.models.abi, .inherited = self.inherited }, .{});
    }
    pub fn restore(a: A, text: []const u8) !Catalog {
        if (std.mem.startsWith(u8, text, "{")) {
            var arena = std.heap.ArenaAllocator.init(a);
            errdefer arena.deinit();
            const saved = try std.json.parseFromSliceLeaky(Saved, arena.allocator(), text, .{ .allocate = .alloc_always });
            if (saved.text.len > max_bytes) return error.InvalidDatabase;
            try saved.data.validate();
            var result = try index(a, try a.dupe(u8, saved.text));
            result.data = saved.data;
            result.storage = arena;
            arena = .init(a);
            errdefer result.deinit(a);
            try result.indexLiterals();
            if (saved.abi) |abi| {
                var scratch = std.heap.ArenaAllocator.init(a);
                defer scratch.deinit();
                try result.buildModels(scratch.allocator(), abi, saved.inherited);
            }
            return result;
        }
        if (text.len == 0 or text.len > max_bytes) return error.InvalidDatabase;
        return index(a, try a.dupe(u8, text));
    }

    fn buildModels(self: *Catalog, temp: A, abi: layout.Abi, inherited: []const []const u8) !void {
        self.inherited = inherited;
        for (inherited) |name| {
            if (!self.definitions.contains(name)) return error.InvalidDatabase;
            self.layout_hash = std.hash.Wyhash.hash(self.layout_hash, name);
        }
        self.models = try @import("structure_index.zig").Index.managedIndex(self.storage.?.allocator(), temp, abi, self.text, inherited);
    }

    pub fn migrate(self: *Catalog, a: A, obj: @import("kuna.zig").Object, images: []const @import("il2cpp_symbols.zig").Image) !void {
        if (self.models.abi != null or self.text.len == 0) return;
        const abi = layout.Abi.detect(obj.format, obj.arch) orelse return;
        if (obj.il2cpp_runtime) |runtime| try self.upgradeDelegate(a, runtime.width);
        if (self.storage == null) self.storage = .init(a);
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const inherited = try @import("structure_index.zig").legacyOwners(self.storage.?.allocator(), scratch.allocator(), self, images);
        try self.buildModels(scratch.allocator(), abi, inherited);
    }

    // 旧库的 delegates 只记录了指针，按原目标位宽补齐数组布局。
    fn upgradeDelegate(self: *Catalog, a: A, width: u8) !void {
        if (self.definitions.contains("System_Delegate_array") or !self.definitions.contains("System_Delegate_o")) return;
        const line = self.definitions.get("System_MulticastDelegate_o") orelse return;
        const field = "void * delegates;";
        const pos = std.mem.find(u8, line, field) orelse return;
        const at = @intFromPtr(line.ptr) - @intFromPtr(self.text.ptr) + pos;
        const size = switch (width) {
            4 => "unsigned int",
            8 => "unsigned long long",
            else => return,
        };
        const array = try std.fmt.allocPrint(a, array_format, .{ "System_Delegate", size, "System_Delegate" });
        defer a.free(array);
        const pointer = "struct System_Delegate_array * delegates;";
        if (self.text.len + array.len + pointer.len - field.len > max_bytes) return;
        const next = try index(a, try std.mem.concat(a, u8, &.{ array, self.text[0..at], pointer, self.text[at + field.len ..] }));
        self.definitions.deinit(a);
        a.free(self.text);
        self.text = next.text;
        self.definitions = next.definitions;
        self.layout_hash = next.layout_hash;
    }

    fn index(a: A, owned: []const u8) !Catalog {
        var result: Catalog = .{ .text = owned, .layout_hash = std.hash.Wyhash.hash(0, owned) };
        errdefer result.deinit(a);
        var lines = std.mem.tokenizeScalar(u8, owned, '\n');
        while (lines.next()) |line| {
            if (line.len > max_decl or !std.mem.endsWith(u8, line, " };")) return error.InvalidDatabase;
            const def = layout.Structure.parse(line) orelse return error.InvalidDatabase;
            if (def.count == 0 or result.definitions.count() >= 2_000_000) return error.InvalidDatabase;
            const entry = try result.definitions.getOrPut(a, def.name);
            if (entry.found_existing) return error.InvalidDatabase;
            entry.value_ptr.* = line;
        }
        return result;
    }
};

// 每次只给工作进程发送被引用的声明及其按值依赖，手写声明优先。
const Selection = struct {
    a: A,
    catalog: *const Catalog,
    args: *std.ArrayList([]const u8),
    seen: Names = .empty,
    bytes: usize = 0,

    fn include(s: *Selection, name: []const u8, depth: usize) anyerror!void {
        const line = s.catalog.definitions.get(name) orelse return;
        if ((try s.seen.getOrPut(s.a, name)).found_existing) return;
        s.bytes += line.len;
        if (depth > max_depth or s.bytes > max_decl) return error.LibraryTooLarge;
        var fields = std.mem.tokenizeScalar(u8, layout.Structure.parse(line).?.body, ';');
        while (fields.next()) |field| {
            const kind = layout.member(field).?.kind;
            if (!std.mem.startsWith(u8, kind, "struct ")) continue;
            const tag = std.mem.trimEnd(u8, kind[7..], " *");
            // 数组必须同时提供元素定义，才能继续解析下标后的成员。
            if (tag.len == kind.len - 7 or std.mem.endsWith(u8, tag, "_array") or std.mem.endsWith(u8, name, "_array")) try s.include(tag, depth + 1);
        }
        try s.args.appendSlice(s.a, &.{ "--assert", try std.mem.concat(s.a, u8, &.{ "typedef ", line }) });
    }

    fn scan(s: *Selection, text: []const u8) !void {
        var words = std.mem.tokenizeAny(u8, text, " \t\r\n*(),;{}[]");
        while (words.next()) |name| try s.include(name, 0);
    }
};

pub fn arguments(a: A, args: *std.ArrayList([]const u8), catalog: *const Catalog, local: []const []const u8, library: @import("source.zig").Declarations, edits: []const @import("source.zig").Edit) !void {
    var s: Selection = .{ .a = a, .catalog = catalog, .args = args };
    for (local) |decl| {
        const end = std.mem.findScalar(u8, decl, '{') orelse decl.len;
        var words = std.mem.tokenizeAny(u8, decl[0..end], " *;");
        while (words.next()) |word| try s.seen.put(a, word, {});
        if (std.mem.findScalarLast(u8, decl, '}')) |pos| try s.seen.put(a, std.mem.trim(u8, decl[pos + 1 ..], " ;"), {});
    }
    for (edits) |edit| if (edit.kind == .type or edit.kind == .prototype) try s.scan(edit.value);
    for (library.globals) |g| try s.scan(g.kind);
    if (library.automatic) |p| try s.scan(p);
    for (edits) |edit| for (edit.related) |tag| try s.include(tag, 0);
}
fn clean(buf: []u8, text: []const u8) []const u8 {
    var n: usize = 0;
    if (text.len == 0 or std.ascii.isDigit(text[0])) {
        buf[0] = '_';
        n = 1;
    }
    for (text[0..@min(text.len, buf.len - n)]) |ch| {
        buf[n] = if (std.ascii.isAlphanumeric(ch)) ch else '_';
        n += 1;
    }
    return buf[0..n];
}

const Names = std.StringHashMapUnmanaged(void);
fn unique(a: A, used: *Names, base: []const u8, id: usize) ![]const u8 {
    var name = base;
    var suffix = id;
    while (used.contains(name)) : (suffix += 1) name = try std.fmt.allocPrint(a, "{s}_{d}", .{ base, suffix });
    try used.putNoClobber(a, name, {});
    return name;
}

const Class = struct {
    name: []const u8,
    tag: []const u8,
    visited: bool = false,
    array: ?[]const u8 = null,
};
const Member = struct {
    offset: u32,
    name: []const u8,
    type_index: u32,
    fn before(_: void, lhs: Member, rhs: Member) bool {
        return lhs.offset < rhs.offset;
    }
};

pub const array_format = "struct {s}_array {{ void *klass; void *monitor; void *bounds; {s} max_length; struct {s}_o *m_Items[65535]; }};\n";

fn arrayElement(ctx: types.Context, index: u32) ?usize {
    const element = ctx.runtime.types[index].element orelse return null;
    const owner = ctx.classIndex(element) orelse return null;
    if (ctx.runtime.types[element].bits >> 16 & 255 != 0x12 or ctx.data.classes[owner].value_type) return null;
    return owner;
}

const Builder = struct {
    ctx: types.Context,
    classes: []Class,
    abi_types: layout.Types,
    gpa: A,
    arena: A,
    out: std.ArrayList(u8) = .empty,
    skipped: usize = 0,
    cancel: ?*const Cancel,

    fn fieldType(b: *Builder, a: A, index: u32, depth: usize) anyerror!?[]const u8 {
        const ty = b.ctx.runtime.types[index];
        const kind: u8 = @truncate(ty.bits >> 16);
        const primitive = bindings.primitive;
        if (kind >= 2 and kind < primitive.len) return primitive[kind];
        switch (kind) {
            0x0e => return "struct System_String_o *",
            0x1d => {
                const owner = arrayElement(b.ctx, index) orelse return "void *";
                return b.classes[owner].array orelse "void *";
            },
            0x0f, 0x14, 0x18, 0x19, 0x1b, 0x1c => return "void *",
            0x11, 0x12, 0x15 => {
                const target = b.ctx.classIndex(index) orelse return null;
                const tag = b.classes[target].tag;
                if (kind == 0x12 or (kind == 0x15 and !b.ctx.data.classes[target].value_type)) return try std.fmt.allocPrint(a, "struct {s} *", .{tag});
                if (kind == 0x15 or !b.ctx.data.classes[target].value_type or depth >= max_depth) return null;
                try b.instance(target, depth + 1);
                if (!b.abi_types.tags.contains(tag)) return null;
                return try std.fmt.allocPrint(a, "struct {s}", .{tag});
            },
            else => return null,
        }
    }

    fn instance(b: *Builder, owner: usize, depth: usize) anyerror!void {
        if (b.classes[owner].visited) return;
        b.classes[owner].visited = true;
        try b.record(owner, false, depth);
    }

    fn record(b: *Builder, owner: usize, static: bool, depth: usize) !void {
        if (b.cancel) |flag| if (flag.load(.acquire)) return error.Cancelled;
        const class = b.ctx.data.classes[owner];
        var scratch = std.heap.ArenaAllocator.init(b.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        var members: std.ArrayList(Member) = .empty;
        var i = owner;
        var chain: [max_depth]usize = undefined;
        var n: usize = 0;
        while (true) {
            if (n == chain.len or std.mem.findScalar(usize, chain[0..n], i) != null) {
                b.skipped += 1;
                return;
            }
            chain[n] = i;
            n += 1;
            for (b.ctx.data.classes[i].fields, 0..) |f, j| {
                const loc = b.ctx.location(i, j);
                if (loc.storage == .thread or loc.storage == .constant or (loc.storage == .static) != static) continue;
                const offset = loc.offset orelse {
                    b.skipped += 1;
                    return;
                };
                if (members.items.len >= max_decl / 4) {
                    b.skipped += 1;
                    return;
                }
                try members.append(a, .{ .offset = offset, .name = f.name, .type_index = @intCast(f.type_index) });
            }
            if (static or class.value_type) break;
            i = b.ctx.parentIndex(i) orelse break;
        }
        const header = !static and !class.value_type;
        if (members.items.len == 0 and !header) return;
        std.mem.sortUnstable(Member, members.items, {}, Member.before);
        const tag = if (static) try std.mem.concat(a, u8, &.{ b.classes[owner].name, "_StaticFields" }) else b.classes[owner].tag;
        var line: std.Io.Writer.Allocating = .init(a);
        const out = &line.writer;
        try out.print("struct {s} {{", .{tag});
        var used: Names = .empty;
        var l: layout.Layout = .{};
        if (header) {
            try out.writeAll(" void *klass; void *monitor;");
            for ([_][]const u8{ "klass", "monitor" }) |id| {
                try used.put(a, id, {});
                _ = l.add(&b.abi_types, "void *", id);
            }
        }
        for (members.items, 0..) |m, j| {
            const kind = try b.fieldType(a, m.type_index, depth) orelse {
                b.skipped += 1;
                return;
            };
            if (m.offset < l.end or m.offset > 64 * 1024 * 1024) {
                b.skipped += 1;
                return;
            }
            if (m.offset > l.end) {
                const gap = m.offset - l.end;
                const pad = try unique(a, &used, try std.fmt.allocPrint(a, "_pad{x}", .{l.end}), j);
                try out.print(" unsigned char {s}[{d}];", .{ pad, gap });
                l.end = m.offset;
            }
            var buf: [96]u8 = undefined;
            const raw = clean(&buf, m.name);
            const name = try unique(a, &used, if (@import("rename_field.zig").keyword(raw)) try std.mem.concat(a, u8, &.{ "_", raw }) else try a.dupe(u8, raw), j);
            const slot = l.add(&b.abi_types, kind, name) orelse return error.UnknownLayout;
            if (slot.offset != m.offset or line.written().len > max_decl) {
                b.skipped += 1;
                return;
            }
            try out.print(" {s} {s};", .{ kind, name });
        }
        try out.writeAll(" };");
        if (line.written().len > max_decl) {
            b.skipped += 1;
            return;
        }
        if (b.out.items.len + line.written().len + 1 > max_bytes) return error.LibraryTooLarge;
        try b.out.appendSlice(b.gpa, line.written());
        try b.out.append(b.gpa, '\n');
        if (!static) try b.abi_types.tags.put(b.arena, tag, l.finish(b.abi_types.abi).?.size);
    }
};

pub fn generate(gpa: A, ctx: types.Context, abi: layout.Abi, cancel: ?*const Cancel) !Catalog {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const abi_types: layout.Types = .{ .abi = abi };
    if (abi_types.resolve("void *", "").?.bytes != ctx.runtime.width or !ctx.runtime.matches(ctx.data)) return error.UnknownLayout;
    const classes = try a.alloc(Class, ctx.data.classes.len);
    var used: Names = .empty;
    for (ctx.data.classes, classes, 0..) |class, *info, i| {
        if (cancel) |flag| if (flag.load(.acquire)) return error.Cancelled;
        var prefix: [40]u8 = undefined;
        var leaf: [55]u8 = undefined;
        const name = clean(&leaf, class.name);
        const base = if (class.namespace.len == 0) try a.dupe(u8, name) else try std.mem.concat(a, u8, &.{ clean(&prefix, class.namespace), "_", name });
        const id = try unique(a, &used, base, i);
        info.* = .{ .name = id, .tag = try std.mem.concat(a, u8, &.{ id, "_o" }) };
    }
    var b: Builder = .{ .ctx = ctx, .classes = classes, .abi_types = abi_types, .gpa = gpa, .arena = a, .cancel = cancel };
    defer b.out.deinit(gpa);
    for (ctx.runtime.types, 0..) |ty, i| {
        if (ty.bits >> 16 & 255 != 0x1d) continue;
        const owner = arrayElement(ctx, @intCast(i)) orelse continue;
        const element = &classes[owner];
        if (element.array != null) continue;
        element.array = try std.fmt.allocPrint(a, "struct {s}_array *", .{element.name});
        try b.out.print(gpa, array_format, .{ element.name, if (ctx.runtime.width == 8) "unsigned long long" else "unsigned int", element.name });
        if (b.out.items.len > max_bytes) return error.LibraryTooLarge;
    }
    for (classes, 0..) |_, i| {
        try b.instance(i, 0);
        if (ctx.data.classes[i].fields.len > 0) try b.record(i, true, 0);
    }
    var result = try Catalog.index(gpa, try b.out.toOwnedSlice(gpa));
    result.skipped = b.skipped;
    errdefer result.deinit(gpa);
    result.data = try bindings.build(gpa, ctx, classes, &result, cancel);
    try result.indexLiterals();
    // 派生类没有新增实例字段时，只从其基类推断公共布局。
    var inherited: std.ArrayList([]const u8) = .empty;
    for (classes, 0..) |class, i| {
        const parent = ctx.parentIndex(i) orelse continue;
        const child_line = result.definitions.get(class.tag) orelse continue;
        const base_line = result.definitions.get(classes[parent].tag) orelse continue;
        if (!std.mem.eql(u8, child_line[7 + class.tag.len ..], base_line[7 + classes[parent].tag.len ..])) continue;
        try inherited.append(a, child_line[7..][0..class.tag.len]);
    }
    try result.buildModels(a, abi, try result.storage.?.allocator().dupe([]const u8, inherited.items));
    return result;
}
