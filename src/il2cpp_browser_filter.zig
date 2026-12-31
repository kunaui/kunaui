const std = @import("std");
const meta = @import("il2cpp_metadata.zig");

pub const Section = enum { types, images, strings };

pub fn contains(text: []const u8, query: []const u8) bool {
    return std.ascii.findIgnoreCase(text, query) != null;
}

pub fn matches(class: meta.Class, query: []const u8) bool {
    if (contains(class.name, query) or contains(class.namespace, query)) return true;
    for (class.fields) |field| if (contains(field.name, query)) return true;
    for (class.methods) |method| if (contains(method.name, query)) return true;
    return false;
}

pub fn apply(data: meta.Metadata, section: Section, image: ?usize, query: []const u8, indices: []usize) usize {
    const selected_image = if (image) |index| data.images[index] else null;
    const start: usize = if (selected_image) |item| item.type_start else 0;
    const size: usize = switch (section) {
        .types => if (selected_image) |item| item.type_count else data.classes.len,
        .images => data.images.len,
        .strings => data.literals.len,
    };
    var count: usize = 0;
    for (start..start + size) |index| {
        if (query.len != 0 and !switch (section) {
            .types => matches(data.classes[index], query),
            .images => contains(data.images[index].name, query),
            .strings => contains(data.literals[index].text, query),
        }) continue;
        indices[count] = index;
        count += 1;
    }
    return count;
}

test "浏览器过滤忽略大小写并搜索成员" {
    const fields = [_]meta.Field{.{ .name = "Health", .type_index = 0, .owner = 0 }};
    var methods = [_]meta.Method{.{ .name = "Reset", .owner = 0, .parameters = 0, .token = 0 }};
    const class = meta.Class{
        .name = "Player",
        .namespace = "Game",
        .fields = &fields,
        .methods = &methods,
    };
    try std.testing.expect(contains("GlobalMetadata", "metadata"));
    try std.testing.expect(matches(class, "health"));
    try std.testing.expect(matches(class, "reset"));
    try std.testing.expect(!matches(class, "enemy"));
}

test "浏览器过滤按映像范围返回类型" {
    var empty_methods: [0]meta.Method = .{};
    const classes = [_]meta.Class{
        .{ .name = "First", .namespace = "", .fields = &.{}, .methods = &empty_methods },
        .{ .name = "Second", .namespace = "", .fields = &.{}, .methods = &empty_methods },
    };
    const images = [_]meta.Image{.{ .name = "Game", .type_start = 1, .type_count = 1 }};
    const data = meta.Metadata{
        .version = 38,
        .classes = &classes,
        .fields = &.{},
        .methods = &.{},
        .images = &images,
        .literals = &.{},
    };
    var indices: [2]usize = undefined;
    const count = apply(data, .types, 0, "", &indices);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqual(@as(usize, 1), indices[0]);
}
