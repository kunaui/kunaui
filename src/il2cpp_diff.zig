const std = @import("std");
const meta = @import("il2cpp_metadata.zig");
const native = @import("il2cpp_pair.zig");
const Side = native.Side;
const A = std.mem.Allocator;
const Order = std.math.Order;
const Cancel = std.atomic.Value(bool);
pub const MaxRows = 10_000;
const max_text = 16 * 1024 * 1024;

pub const Kind = enum { added, removed, modified };
pub const Category = enum { version, base, image, class, field, method };
pub const Change = struct {
    kind: Kind,
    category: Category,
    title: []const u8,
    before: []const u8,
    after: []const u8,
    owner: ?usize = null,
    member: ?usize = null,
    rva_changed: bool = false,
};

pub const MethodPair = struct {
    title: []const u8,
    owner: usize,
    left_member: usize,
    right_member: usize,
    left_address: ?u64,
    right_address: ?u64,
};

pub const Report = struct {
    rows: []const Change = &.{},
    method_pairs: []const MethodPair = &.{},
    counts: std.EnumArray(Kind, usize) = .initFill(0),
    total: usize = 0,
    truncated: bool = false,
    coverage: ?native.Coverage = null,
    arena: ?std.heap.ArenaAllocator = null,

    pub fn deinit(report: *Report) void {
        if (report.arena) |*arena| arena.deinit();
        report.* = .{};
    }
};

const ClassRef = struct {
    image: []const u8 = "",
    index: usize,
    class: *const meta.Class,

    fn order(l: ClassRef, r: ClassRef) Order {
        const image = std.mem.order(u8, l.image, r.image);
        if (image != .eq) return image;
        const ns = std.mem.order(u8, l.class.namespace, r.class.namespace);
        if (ns != .eq) return ns;
        return std.mem.order(u8, l.class.name, r.class.name);
    }
    fn less(_: void, l: ClassRef, r: ClassRef) bool {
        return switch (l.order(r)) {
            .lt => true,
            .gt => false,
            .eq => l.index < r.index,
        };
    }
};

fn classRefs(a: A, data: meta.Metadata) ![]ClassRef {
    const refs = try a.alloc(ClassRef, data.classes.len);
    for (data.classes, refs, 0..) |*cl, *ref, i| ref.* = .{ .index = i, .class = cl };
    for (data.images) |img| {
        if (img.type_start > refs.len or img.type_count > refs.len - img.type_start) continue;
        for (refs[img.type_start..][0..img.type_count]) |*ref| ref.image = img.name;
    }
    std.mem.sortUnstable(ClassRef, refs, {}, ClassRef.less);
    return refs;
}

fn orderType(a: *const Side, b: *const Side, x: u32, y: u32) Order {
    const l = a.name(x);
    const r = b.name(y);
    if (l != null and r != null) return std.mem.order(u8, l.?, r.?);
    if (l != null) return .lt;
    if (r != null) return .gt;
    return std.math.order(x, y);
}

fn signature(a: *const Side, b: *const Side, l: meta.Method, r: meta.Method) Order {
    if (l.parameters != r.parameters) return std.math.order(l.parameters, r.parameters);
    if (l.args.len != r.args.len) return std.math.order(l.args.len, r.args.len);
    for (l.args, r.args) |x, y| {
        const order = orderType(a, b, x.type_index, y.type_index);
        if (order != .eq) return order;
    }
    return .eq;
}

fn lessMember(side: *const Side, items: anytype, i: usize, j: usize) bool {
    const l = items[i];
    const r = items[j];
    const cmp = std.mem.order(u8, l.name, r.name);
    if (cmp != .eq) return cmp == .lt;
    if (@TypeOf(l) == meta.Method) {
        const args = signature(side, side, l, r);
        if (args != .eq) return args == .lt;
        if (l.token != r.token) return l.token < r.token;
    }
    return i < j;
}

const Indices = struct {
    side: *const Side,
    sorted: std.ArrayList(usize) = .empty,
    unmatched: std.ArrayList(usize) = .empty,
    fn deinit(s: *Indices, a: A) void {
        s.sorted.deinit(a);
        s.unmatched.deinit(a);
    }
    fn prepare(s: *Indices, a: A, items: anytype) ![]const usize {
        try s.sorted.resize(a, items.len);
        for (s.sorted.items, 0..) |*idx, i| idx.* = i;
        const Sort = struct {
            rows: @TypeOf(items),
            side: *const Side,
            fn less(ctx: @This(), i: usize, j: usize) bool {
                return lessMember(ctx.side, ctx.rows, i, j);
            }
        };
        std.mem.sortUnstable(usize, s.sorted.items, Sort{ .rows = items, .side = s.side }, Sort.less);
        return s.sorted.items;
    }
};

fn printType(w: *std.Io.Writer, side: *const Side, index: ?u32) !void {
    if (index) |i| if (side.name(i)) |name| return w.writeAll(name);
    try w.print("type#{?}", .{index});
}

fn describe(a: A, side: *const Side, value: anytype, member: ?usize, address: bool) ![]const u8 {
    const x = value orelse return "";
    switch (@TypeOf(x)) {
        u32 => return std.fmt.allocPrint(a, "v{d}", .{x}),
        u64 => return std.fmt.allocPrint(a, "0x{x}", .{x}),
        meta.Image => return std.fmt.allocPrint(a, "{d} 个类型", .{x.type_count}),
        meta.Class => {
            var out: std.Io.Writer.Allocating = .init(a);
            const w = &out.writer;
            try w.writeAll(if (x.value_type) "值类型" else "引用类型");
            if (x.parent_type) |id| {
                try w.writeAll(" · 父类型 ");
                try printType(w, side, id);
            }
            for (x.interfaces, 0..) |id, i| {
                try w.writeAll(if (i == 0) " · 接口 " else ", ");
                try printType(w, side, id);
            }
            return out.written();
        },
        meta.Field => {
            if (side.runtime == null) return std.fmt.allocPrint(a, "type#{d}", .{x.type_index});
            var out: std.Io.Writer.Allocating = .init(a);
            const w = &out.writer;
            try printType(w, side, @as(u32, @bitCast(x.type_index)));
            const info = side.field(x.owner, member.?);
            try w.print(" · {s}", .{info.label()});
            if (info.offset) |off| try w.print(" +0x{x}", .{off}) else try w.writeAll(" · 无可核对偏移");
            return out.written();
        },
        meta.Method => {
            var out: std.Io.Writer.Allocating = .init(a);
            const w = &out.writer;
            try printType(w, side, x.return_type);
            try w.writeAll(" (");
            for (x.args, 0..) |arg, i| {
                if (i > 0) try w.writeAll(", ");
                try printType(w, side, arg.type_index);
                try w.print(" {s}", .{arg.name});
            }
            if (x.parameters > x.args.len) try w.print("{d} 个参数", .{x.parameters});
            try w.print(") · flags 0x{x}", .{x.flags});
            if (x.slot != 0xffff) try w.print(" · 槽 {d}", .{x.slot});
            if (address) {
                if (x.address) |va| {
                    try w.print(" · VA 0x{x}", .{va});
                    if (side.rva(va)) |rva| try w.print(" · RVA 0x{x}", .{rva});
                } else try w.writeAll(" · 无关联地址");
            }
            return out.written();
        },
        else => unreachable,
    }
}

const Builder = struct {
    gpa: A,
    a: A,
    cancel: ?*const Cancel,
    rows: std.ArrayList(Change) = .empty,
    method_pairs: std.ArrayList(MethodPair) = .empty,
    report: Report = .{},
    bytes: usize = 0,
    left: Indices,
    right: Indices,

    fn sameType(b: *Builder, x: ?u32, y: ?u32) bool {
        if (x == null or y == null) return x == y;
        const l = b.left.side.name(x.?);
        const r = b.right.side.name(y.?);
        if (l != null and r != null) return std.mem.eql(u8, l.?, r.?);
        if (b.report.coverage) |*coverage| coverage.unresolved += 1;
        return x == y;
    }

    fn sameClass(b: *Builder, l: meta.Class, r: meta.Class) bool {
        if (l.value_type != r.value_type or !b.sameType(l.parent_type, r.parent_type) or l.interfaces.len != r.interfaces.len) return false;
        for (l.interfaces, r.interfaces) |x, y| if (!b.sameType(x, y)) return false;
        return true;
    }

    const Move = enum { none, va, rva };

    // 双方都能还原 RVA 时只比较相对位置，基址单独报告。
    fn movement(b: *Builder, l: meta.Method, r: meta.Method) Move {
        const x = l.address orelse return .none;
        const y = r.address orelse return .none;
        const absolute: Move = if (x == y) .none else .va;
        const cov = if (b.report.coverage) |*coverage| coverage else return absolute;
        cov.addresses += 1;
        cov.address_changes += @intFromBool(x != y);
        const lx = b.left.side.rva(x) orelse return absolute;
        const ry = b.right.side.rva(y) orelse return absolute;
        cov.relative += 1;
        if (lx != ry) {
            cov.rva_changes += 1;
            return .rva;
        }
        cov.rebased += @intFromBool(x != y);
        return .none;
    }

    fn sameMethod(b: *Builder, l: meta.Method, r: meta.Method) bool {
        var same = b.sameType(l.return_type, r.return_type) and l.flags == r.flags and l.slot == r.slot;
        if (l.parameters != r.parameters or l.args.len != r.args.len) return false;
        for (l.args, r.args) |x, y| {
            if (!b.sameType(x.type_index, y.type_index) or !std.mem.eql(u8, x.name, y.name)) same = false;
        }
        return same;
    }

    fn sameField(b: *Builder, l: meta.Field, r: meta.Field, i: usize, j: usize) bool {
        const same = b.sameType(@as(u32, @bitCast(l.type_index)), @as(u32, @bitCast(r.type_index)));
        const coverage = if (b.report.coverage) |*cov| cov else return same;
        if (!coverage.typed) return same;
        const x = b.left.side.field(l.owner, i);
        const y = b.right.side.field(r.owner, j);
        if (x.storage != .unknown and y.storage != .unknown and x.storage != y.storage) return false;
        if (x.offset == null or y.offset == null) return same;
        coverage.offsets += 1;
        if (x.offset == y.offset) return same;
        coverage.offset_changes += 1;
        return false;
    }

    fn check(b: *Builder) !void {
        if (b.cancel) |flag| if (flag.load(.acquire)) return error.Cancelled;
    }

    fn emit(b: *Builder, comptime cat: Category, old: anytype, new: @TypeOf(old), ref: ?ClassRef, owner: ?usize, member: ?usize, other: ?usize, movement_kind: Move) !void {
        try b.check();
        const kind: Kind = if (old == null) .added else if (new == null) .removed else .modified;
        b.report.total += 1;
        b.report.counts.getPtr(kind).* += 1;
        if (b.rows.items.len >= MaxRows or b.bytes >= max_text) return;
        const x = old orelse new.?;
        const title = switch (cat) {
            .version => "元数据版本",
            .base => "原生映像基址",
            .image => try b.a.dupe(u8, x.name),
            else => blk: {
                const item = ref.?;
                const cl = item.class;
                break :blk try std.fmt.allocPrint(b.a, "{s}{s}{s}{s}{s}{s}{s}", .{ item.image, if (item.image.len == 0) "" else " / ", cl.namespace, if (cl.namespace.len == 0) "" else ".", cl.name, if (cat == .class) "" else "::", if (cat == .class) "" else x.name });
            },
        };
        const address = b.report.coverage != null or (cat == .method and old != null and new != null and old.?.address != null and new.?.address != null);
        const before = try describe(b.a, b.left.side, old, member, address);
        const after = try describe(b.a, b.right.side, new, other, address);
        b.bytes += title.len + before.len + after.len;
        try b.rows.append(b.a, .{ .kind = kind, .category = cat, .title = title, .before = before, .after = after, .owner = owner, .member = member, .rva_changed = movement_kind == .rva });
    }

    fn pair(b: *Builder, comptime T: type, ref: ClassRef, owner: ?usize, l: []const T, r: []const T, i: ?usize, j: ?usize) !void {
        const old: ?T = if (i) |n| l[n] else null;
        const new: ?T = if (j) |n| r[n] else null;
        var move: Move = .none;
        if (old != null and new != null) {
            if (T == meta.Method) {
                move = b.movement(old.?, new.?);
                const title = try std.fmt.allocPrint(b.a, "{s}{s}{s}::{s}", .{
                    ref.class.namespace,
                    if (ref.class.namespace.len == 0) "" else ".",
                    ref.class.name,
                    old.?.name,
                });
                try b.method_pairs.append(b.a, .{
                    .title = title,
                    .owner = owner orelse ref.index,
                    .left_member = i.?,
                    .right_member = j.?,
                    .left_address = old.?.address,
                    .right_address = new.?.address,
                });
                if (b.sameMethod(old.?, new.?) and move == .none) return;
            } else if (b.sameField(old.?, new.?, i.?, j.?)) return;
        }
        try b.emit(if (T == meta.Method) .method else .field, old, new, ref, owner, i, j, move);
    }

    // 先配对参数类型相同的重载，剩余各一项时才判为签名变化。
    fn members(b: *Builder, comptime T: type, ref: ClassRef, owner: ?usize, l: []const T, r: []const T) !void {
        const ls = try b.left.prepare(b.gpa, l);
        const rs = try b.right.prepare(b.gpa, r);
        var i: usize = 0;
        var j: usize = 0;
        while (i < l.len or j < r.len) {
            const order: Order = if (i == l.len) .gt else if (j == r.len) .lt else std.mem.order(u8, l[ls[i]].name, r[rs[j]].name);
            if (order == .lt) {
                try b.pair(T, ref, owner, l, r, ls[i], null);
                i += 1;
            } else if (order == .gt) {
                try b.pair(T, ref, owner, l, r, null, rs[j]);
                j += 1;
            } else if (T == meta.Field) {
                try b.pair(T, ref, owner, l, r, ls[i], rs[j]);
                i += 1;
                j += 1;
            } else {
                const name = l[ls[i]].name;
                const left = &b.left.unmatched;
                const right = &b.right.unmatched;
                left.clearRetainingCapacity();
                right.clearRetainingCapacity();
                while (true) {
                    const has_l = i < l.len and std.mem.eql(u8, l[ls[i]].name, name);
                    const has_r = j < r.len and std.mem.eql(u8, r[rs[j]].name, name);
                    if (!has_l and !has_r) break;
                    const args: Order = if (!has_l) .gt else if (!has_r) .lt else signature(b.left.side, b.right.side, l[ls[i]], r[rs[j]]);
                    switch (args) {
                        .eq => try b.pair(T, ref, owner, l, r, ls[i], rs[j]),
                        .lt => try left.append(b.gpa, ls[i]),
                        .gt => try right.append(b.gpa, rs[j]),
                    }
                    if (args != .gt) i += 1;
                    if (args != .lt) j += 1;
                }
                if (left.items.len == 1 and right.items.len == 1) {
                    try b.pair(T, ref, owner, l, r, left.items[0], right.items[0]);
                } else {
                    for (left.items) |n| try b.pair(T, ref, owner, l, r, n, null);
                    for (right.items) |n| try b.pair(T, ref, owner, l, r, null, n);
                }
            }
        }
    }
};

pub fn compare(a: A, left: meta.Metadata, right: meta.Metadata, cancel: ?*const Cancel) !Report {
    return build(a, &.{ .left = .{ .data = left }, .right = .{ .data = right } }, false, cancel);
}

pub fn compareNative(a: A, pair: *const native.Pair, cancel: *const Cancel) !Report {
    return build(a, pair, true, cancel);
}

fn build(a: A, pair: *const native.Pair, paired: bool, cancel: ?*const Cancel) !Report {
    const left = pair.left.data;
    const right = pair.right.data;
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    var b: Builder = .{ .a = arena.allocator(), .gpa = a, .cancel = cancel, .left = .{ .side = &pair.left }, .right = .{ .side = &pair.right } };
    if (paired) b.report.coverage = .{ .typed = pair.left.runtime != null and pair.right.runtime != null };
    defer b.left.deinit(a);
    defer b.right.deinit(a);
    try b.check();
    if (left.version != right.version) try b.emit(.version, @as(?u32, left.version), right.version, null, null, null, null, .none);
    const base = pair.left.image_base;
    const other = pair.right.image_base;
    if (base != null and other != null and base != other) try b.emit(.base, base, other, null, null, null, null, .none);
    const li = try b.left.prepare(a, left.images);
    const ri = try b.right.prepare(a, right.images);
    var i: usize = 0;
    var j: usize = 0;
    while (i < li.len or j < ri.len) {
        const order: Order = if (i == li.len) .gt else if (j == ri.len) .lt else std.mem.order(u8, left.images[li[i]].name, right.images[ri[j]].name);
        const l: ?meta.Image = if (order != .gt) left.images[li[i]] else null;
        const r: ?meta.Image = if (order != .lt) right.images[ri[j]] else null;
        if (order != .eq or l.?.type_count != r.?.type_count) try b.emit(.image, l, r, null, null, null, null, .none);
        if (l != null) i += 1;
        if (r != null) j += 1;
    }
    const ls = try classRefs(a, left);
    defer a.free(ls);
    try b.check();
    const rs = try classRefs(a, right);
    defer a.free(rs);
    i = 0;
    j = 0;
    while (i < ls.len or j < rs.len) {
        try b.check();
        const order: Order = if (i == ls.len) .gt else if (j == rs.len) .lt else ls[i].order(rs[j]);
        const ref = if (order == .gt) rs[j] else ls[i];
        const owner = if (order == .gt) null else ls[i].index;
        const l: ?meta.Class = if (order != .gt) ls[i].class.* else null;
        const r: ?meta.Class = if (order != .lt) rs[j].class.* else null;
        if (order != .eq or !b.sameClass(l.?, r.?)) try b.emit(.class, l, r, ref, owner, null, null, .none);
        try b.members(meta.Field, ref, owner, if (l) |cl| cl.fields else &.{}, if (r) |cl| cl.fields else &.{});
        try b.members(meta.Method, ref, owner, if (l) |cl| cl.methods else &.{}, if (r) |cl| cl.methods else &.{});
        if (l != null) i += 1;
        if (r != null) j += 1;
    }
    b.report.rows = b.rows.items;
    b.report.method_pairs = b.method_pairs.items;
    b.report.truncated = b.report.total > b.rows.items.len;
    b.report.arena = arena;
    return b.report;
}
