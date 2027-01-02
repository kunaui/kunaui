const std = @import("std");
const W = @import("workspace.zig").Workspace;
const tools = @import("mcp_tools.zig");
const A = std.mem.Allocator;
const eq = std.mem.eql;
const mime = "application/json";
const metadata = "kunaui://project/metadata";
const cursor = "kunaui://cursor";
const selection = "kunaui://selection";
const types = "kunaui://types";
const record = "kunaui://struct/";

pub const common = .{
    .{ .uri = metadata, .name = "Project metadata", .mimeType = mime },
    .{ .uri = cursor, .name = "Current location", .mimeType = mime },
    .{ .uri = types, .name = "Local types", .description = "First page. Continue using list_local_types.", .mimeType = mime },
};
pub const live = common ++ .{.{ .uri = selection, .name = "Explicitly shared selection", .mimeType = mime }};
pub const templates = .{.{ .uriTemplate = record ++ "{name}", .name = "Structure fields", .description = "First page. Continue using list_fields.", .mimeType = mime }};

pub fn read(a: A, w: *W, uri: []const u8, headless: bool, access: tools.Access) ![]const u8 {
    if (!headless and eq(u8, uri, selection)) return w.mcp.shared.json();
    var args: std.json.Value = .{ .object = .empty };
    if (eq(u8, uri, cursor)) return tools.call(a, w, "kunaui_status", args, access);
    if (eq(u8, uri, types)) return tools.call(a, w, "list_local_types", args, access);
    if (std.mem.startsWith(u8, uri, record)) {
        const name = uri[record.len..];
        if (name.len == 0 or !@import("source.zig").identifier(name)) return error.UnknownResource;
        try args.object.put(a, "owner", .{ .string = name });
        return tools.call(a, w, "list_fields", args, access);
    }
    if (!eq(u8, uri, metadata)) return error.UnknownResource;
    const inventory = w.inventory orelse return error.NoProject;
    const obj = if (w.cached(.object)) |snap| snap.object else null;
    return std.json.Stringify.valueAlloc(a, .{
        .format = if (obj) |o| o.format else null,
        .arch = if (obj) |o| o.arch else null,
        .image_base = if (obj) |o| if (o.image_base) |base| tools.hex(base) else null else null,
        .size = if (inventory.request.stamp) |stamp| stamp.size else null,
        .functions = w.functions().len,
        .imports = if (obj) |o| o.imports.len else null,
        .exports = if (obj) |o| o.exports.len else null,
        .sections = if (obj) |o| o.sections.len else null,
        .offline = w.offline,
    }, .{});
}
