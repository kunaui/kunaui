const std = @import("std");
const meta = @import("il2cpp_metadata.zig");
const diff = @import("il2cpp_diff.zig");
const native = @import("il2cpp_pair.zig");
const kuna = @import("kuna.zig");
const types = @import("il2cpp_types.zig");

fn metadata(
    version: u32,
    classes: []const meta.Class,
    images: []const meta.Image,
) meta.Metadata {
    return .{
        .version = version,
        .classes = classes,
        .fields = &.{},
        .methods = &.{},
        .images = images,
        .literals = &.{},
    };
}

test "IL2CPP 差异报告记录新增删除和修改" {
    const old_args = [_]meta.Parameter{.{ .name = "value", .type_index = 3 }};
    const new_args = [_]meta.Parameter{.{ .name = "value", .type_index = 4 }};
    const old_fields = [_]meta.Field{.{ .name = "health", .type_index = 1, .owner = 0 }};
    const new_fields = [_]meta.Field{.{ .name = "health", .type_index = 2, .owner = 0 }};
    var old_methods = [_]meta.Method{.{
        .name = "Tick",
        .owner = 0,
        .parameters = 1,
        .token = 1,
        .address = 0x1000,
        .return_type = 1,
        .args = &old_args,
    }};
    var new_methods = [_]meta.Method{.{
        .name = "Tick",
        .owner = 0,
        .parameters = 1,
        .token = 1,
        .address = 0x1100,
        .return_type = 2,
        .args = &new_args,
    }};
    const old_classes = [_]meta.Class{
        .{ .name = "Actor", .namespace = "Game", .fields = &old_fields, .methods = &old_methods },
        .{ .name = "Gone", .namespace = "Game", .fields = &.{}, .methods = &.{} },
    };
    const new_classes = [_]meta.Class{
        .{ .name = "Actor", .namespace = "Game", .fields = &new_fields, .methods = &new_methods },
        .{ .name = "Added", .namespace = "Game", .fields = &.{}, .methods = &.{} },
    };
    const old_images = [_]meta.Image{.{ .name = "Game.dll", .type_start = 0, .type_count = 2 }};
    const new_images = [_]meta.Image{.{ .name = "Game.dll", .type_start = 0, .type_count = 2 }};

    var report = try diff.compare(std.testing.allocator, metadata(24, &old_classes, &old_images), metadata(25, &new_classes, &new_images), null);
    defer report.deinit();

    try std.testing.expectEqual(@as(usize, 1), report.counts.get(.added));
    try std.testing.expectEqual(@as(usize, 1), report.counts.get(.removed));
    try std.testing.expectEqual(@as(usize, 3), report.counts.get(.modified));
    try std.testing.expectEqual(report.total, report.rows.len);

    var saw_added = false;
    var saw_removed = false;
    var saw_field = false;
    var saw_method = false;
    var saw_version = false;
    for (report.rows) |row| {
        if (row.kind == .added) saw_added = true;
        if (row.kind == .removed) saw_removed = true;
        if (row.category == .field and row.kind == .modified) {
            saw_field = true;
            try std.testing.expectEqualStrings("type#1", row.before);
            try std.testing.expectEqualStrings("type#2", row.after);
        }
        if (row.category == .method and row.kind == .modified) {
            saw_method = true;
            try std.testing.expect(std.mem.indexOf(u8, row.before, "0x1000") != null);
            try std.testing.expect(std.mem.indexOf(u8, row.after, "0x1100") != null);
            try std.testing.expect(std.mem.indexOf(u8, row.after, "type#4 value") != null);
        }
        if (row.category == .version) {
            saw_version = true;
            try std.testing.expectEqualStrings("v24", row.before);
            try std.testing.expectEqualStrings("v25", row.after);
        }
    }
    try std.testing.expect(saw_added and saw_removed and saw_field and saw_method and saw_version);
}

test "IL2CPP 差异报告检测镜像类型数量" {
    const old_images = [_]meta.Image{.{ .name = "Assembly.dll", .type_start = 0, .type_count = 3 }};
    const new_images = [_]meta.Image{.{ .name = "Assembly.dll", .type_start = 0, .type_count = 4 }};
    var report = try diff.compare(std.testing.allocator, metadata(1, &.{}, &old_images), metadata(1, &.{}, &new_images), null);
    defer report.deinit();
    try std.testing.expectEqual(@as(usize, 1), report.counts.get(.modified));
    try std.testing.expectEqual(diff.Category.image, report.rows[0].category);
    try std.testing.expectEqualStrings("3 个类型", report.rows[0].before);
    try std.testing.expectEqualStrings("4 个类型", report.rows[0].after);
}

test "IL2CPP 重排映像和令牌后只报告新增重载，取消时不发布结果" {
    const first: meta.Method = .{ .name = "Run", .owner = 0, .parameters = 1, .token = 1, .args = &.{.{ .name = "x", .type_index = 5 }} };
    var old = [_]meta.Method{first};
    var next = [_]meta.Method{ first, first };
    next[0].args = &.{.{ .name = "x", .type_index = 3 }};
    next[1].token = 2;
    const cl: meta.Class = .{ .name = "Player", .namespace = "", .fields = &.{}, .methods = &.{} };
    var left = [_]meta.Class{ cl, cl };
    var right = [_]meta.Class{ cl, cl };
    left[0].methods = &old;
    right[1].methods = &next;
    var images = [_]meta.Image{ .{ .name = "A", .type_count = 1, .type_start = 0 }, .{ .name = "B", .type_count = 1, .type_start = 1 } };
    const after = images;
    images[0].name = "B";
    images[1].name = "A";
    const l = metadata(39, &left, &after);
    const r = metadata(39, &right, &images);
    var report = try diff.compare(std.testing.allocator, l, r, null);
    defer report.deinit();
    try std.testing.expectEqual(1, report.total);
    try std.testing.expectEqual(.added, report.rows[0].kind);
    try std.testing.expectEqualStrings("A / Player::Run", report.rows[0].title);
    var cancel = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.Cancelled, diff.compare(std.testing.allocator, l, r, &cancel));
}

const Version = struct {
    methods: [2]meta.Method = undefined,
    classes: [1]meta.Class = undefined,
    fields: [1]meta.Field = undefined,
    slots: [2]u64 = undefined,
    offsets: [1]i32 = undefined,
    rows: [1][]const i32 = undefined,
    modules: [1]kuna.CodeModule = undefined,
    descriptors: [4]types.Type = undefined,
    data: meta.Metadata = undefined,
    obj: kuna.Object = undefined,

    fn init(v: *Version, reverse: bool) void {
        v.descriptors = .{ .{ .bits = 0x120000, .class_index = 0 }, .{ .bits = 0x80000 }, .{ .bits = 0xe0000 }, .{ .bits = 0x010000 } };
        if (reverse) std.mem.swap(types.Type, &v.descriptors[1], &v.descriptors[2]);
        v.fields = .{.{ .name = "size", .type_index = if (reverse) 2 else 1, .owner = 0 }};
        for (&v.methods, 0..) |*m, i| m.* = .{ .name = "Set", .parameters = 1, .args = if (i == 0) &.{.{ .name = "x", .type_index = 1 }} else &.{.{ .name = "x", .type_index = 2 }}, .return_type = 3, .token = (6 << 24) + 1 + @as(u32, @intCast(i)), .owner = 0 };
        v.classes = .{.{ .name = "Panel", .namespace = "Demo", .byval_type = 0, .fields = &v.fields, .methods = &v.methods }};
        v.data = metadata(39, &v.classes, &.{.{ .name = "Demo.dll", .type_start = 0, .type_count = 1 }});
        v.data.methods = &v.methods;
        v.data.fields = &v.fields;
        v.slots = if (reverse) .{ 8192, 4096 } else .{ 4096, 8192 };
        v.modules = .{.{ .name = "Demo.dll", .methods = &v.slots }};
        v.offsets = .{32};
        v.rows = .{&v.offsets};
        v.obj = .{ .format = "Pe", .arch = "X86_64", .imports = &.{}, .exports = &.{}, .sections = &.{}, .symbols = &.{}, .il2cpp = &v.modules, .il2cpp_runtime = .{ .width = 8, .types = &v.descriptors, .offsets = &v.rows } };
    }
};

fn paired(l: *Version, r: *Version) !diff.Report {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const cancel = std.atomic.Value(bool).init(false);
    const pair = try native.Pair.init(arena.allocator(), a, l.data, r.data, &l.obj, &r.obj, false, &cancel);
    return diff.compareNative(a, &pair, &cancel);
}

test "IL2CPP 联合比较按解析类型匹配重排的重载，独立核对偏移和地址" {
    var l: Version = undefined;
    var r: Version = undefined;
    l.init(false);
    r.init(true);
    l.methods[0].address = 99;
    var same = try paired(&l, &r);
    defer same.deinit();
    try std.testing.expectEqual(0, same.total);
    try std.testing.expectEqual(2, same.method_pairs.len);
    for (same.method_pairs) |pair| {
        try std.testing.expect(pair.left_address != null);
        try std.testing.expect(pair.right_address != null);
    }
    try std.testing.expectEqual(2, same.coverage.?.addresses);
    try std.testing.expectEqual(1, same.coverage.?.offsets);
    r.slots[1] = 0x1020;
    r.offsets[0] = 40;
    var changed = try paired(&l, &r);
    defer changed.deinit();
    try std.testing.expectEqual(2, changed.total);
    try std.testing.expectEqual(1, changed.coverage.?.offset_changes);
    try std.testing.expectEqual(1, changed.coverage.?.address_changes);
    try std.testing.expectEqualStrings("int · 实例 +0x20", changed.rows[0].before);
    try std.testing.expectEqualStrings("int · 实例 +0x28", changed.rows[0].after);
    try std.testing.expectEqual(0, changed.rows[1].member.?);
    try std.testing.expect(std.mem.indexOf(u8, changed.rows[1].after, "int x) · flags 0x0 · VA 0x1020") != null);
    try std.testing.expectEqual(99, l.methods[0].address.?);
}

test "IL2CPP 联合比较排除单侧空槽和缺失偏移，识别相同索引下的类型变化" {
    var l: Version = undefined;
    var r: Version = undefined;
    l.init(false);
    r.init(false);
    r.slots[1] = 0;
    r.rows[0] = &.{};
    var gaps = try paired(&l, &r);
    defer gaps.deinit();
    try std.testing.expectEqual(0, gaps.total);
    try std.testing.expectEqual(1, gaps.coverage.?.addresses);
    try std.testing.expectEqual(0, gaps.coverage.?.offsets);
    r.descriptors[1].bits = 0x90000;
    var changed = try paired(&l, &r);
    defer changed.deinit();
    try std.testing.expectEqual(2, changed.total);
    try std.testing.expect(std.mem.startsWith(u8, changed.rows[0].after, "uint"));
    r.obj.il2cpp_runtime = null;
    var raw = try paired(&l, &r);
    defer raw.deinit();
    try std.testing.expect(!raw.coverage.?.typed and raw.total == 0 and raw.coverage.?.addresses == 1);
}

test "IL2CPP 联合比较拒绝错位注册表和不匹配的程序集" {
    var l: Version = undefined;
    var r: Version = undefined;
    l.init(false);
    r.init(false);
    r.descriptors[0].class_index = 7;
    try std.testing.expectError(error.OtherRuntimeMismatch, paired(&l, &r));
    r.modules[0].name = "Other.dll";
    try std.testing.expectError(error.OtherModulesMismatch, paired(&l, &r));
    l.modules[0].methods = &.{};
    try std.testing.expectError(error.CurrentModulesMismatch, paired(&l, &r));
}

test "IL2CPP 基址平移汇总为一项，签名变化和方法迁移仍可独立定位" {
    var l: Version = undefined;
    var r: Version = undefined;
    l.init(false);
    r.init(true);
    l.obj.image_base = 0;
    r.obj.image_base = 0x100000000;
    r.slots = .{ 0x100002000, 0x100001000 };
    var base = try paired(&l, &r);
    defer base.deinit();
    try std.testing.expectEqual(1, base.total);
    try std.testing.expectEqual(.base, base.rows[0].category);
    try std.testing.expectEqualStrings("0x0", base.rows[0].before);
    try std.testing.expectEqualStrings("0x100000000", base.rows[0].after);
    try std.testing.expectEqual(2, base.coverage.?.rebased);
    try std.testing.expectEqual(2, base.coverage.?.address_changes);
    try std.testing.expectEqual(0, base.coverage.?.rva_changes);
    r.slots[1] += 32;
    r.methods[0].flags = 16;
    var mixed = try paired(&l, &r);
    defer mixed.deinit();
    try std.testing.expectEqual(3, mixed.total);
    try std.testing.expectEqual(1, mixed.coverage.?.rebased);
    try std.testing.expectEqual(1, mixed.coverage.?.rva_changes);
    try std.testing.expect(mixed.rows[1].rva_changed and mixed.rows[1].member == 0);
    try std.testing.expect(std.mem.endsWith(u8, mixed.rows[1].after, "VA 0x100001020 · RVA 0x1020"));
    try std.testing.expect(!mixed.rows[2].rva_changed and mixed.rows[2].member == 1);
}

test "IL2CPP 相同 VA 可对应不同 RVA，缺少基址及地址下溢时只核对 VA" {
    var l: Version = undefined;
    var r: Version = undefined;
    l.init(false);
    r.init(false);
    l.obj.image_base = 0x1000;
    r.obj.image_base = 0x800;
    var moved = try paired(&l, &r);
    defer moved.deinit();
    try std.testing.expectEqual(0, moved.coverage.?.address_changes);
    try std.testing.expectEqual(2, moved.coverage.?.rva_changes);
    try std.testing.expect(std.mem.endsWith(u8, moved.rows[1].before, "RVA 0x0"));
    r.obj.image_base = null;
    r.slots[1] += 16;
    var legacy = try paired(&l, &r);
    defer legacy.deinit();
    try std.testing.expectEqual(1, legacy.total);
    try std.testing.expectEqual(0, legacy.coverage.?.relative);
    try std.testing.expect(!legacy.rows[0].rva_changed);
    r.obj.image_base = std.math.maxInt(u64);
    var invalid = try paired(&l, &r);
    defer invalid.deinit();
    try std.testing.expectEqual(0, invalid.coverage.?.relative);
    try std.testing.expectEqual(1, invalid.coverage.?.address_changes);
    try std.testing.expect(std.mem.indexOf(u8, invalid.rows[1].after, "RVA") == null);
}

test "IL2CPP 窄屏筛选 RVA 变化并复制两侧地址" {
    const App = @import("app.zig").State;
    const ui = @import("nanoui").ui;
    const a = std.testing.allocator;
    var l: Version = undefined;
    var r: Version = undefined;
    l.init(false);
    r.init(false);
    l.obj.image_base = 0;
    r.obj.image_base = 0x10000;
    r.slots = .{ 0x11000, 0x12030 };
    var app = App.init(a, std.testing.io);
    defer app.deinit();
    const w = &app.workspace;
    w.il2cpp.metadata = l.data;
    w.openDialog(.il2cpp_diff);
    const s = &w.il2cpp_reports;
    s.diff_report = try paired(&l, &r);
    var t: ui.Tester = undefined;
    try t.init(a, app.content(), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    t.settle(0.2);
    try @import("test_support.zig").clickTop(&t, "全部 2");
    try std.testing.expect(t.hasText("原生映像基址"));
    try t.clickText("RVA");
    t.settle(0.2);
    try std.testing.expect(t.hasText("1 项") and !t.hasText("原生映像基址"));
    try @import("test_support.zig").clickTop(&t, "复制此项");
    for ([_][]const u8{ "方法 RVA 变化", "Demo.Panel::Set", "VA 0x2000 · RVA 0x2000", "VA 0x12030 · RVA 0x2030" }) |part| {
        try std.testing.expect(std.mem.indexOf(u8, t.clipboard.items, part) != null);
    }
    try @import("test_support.zig").clickTop(&t, "全部 2");
    try std.testing.expect(t.hasText("原生映像基址") and t.hasText("2 项"));
}
