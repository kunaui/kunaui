const std = @import("std");
const meta = @import("il2cpp_metadata.zig");
const types = @import("il2cpp_types.zig");

pub const Format = enum { json, h };

fn identifier(out: *std.Io.Writer, text: []const u8) !void {
    for (text) |ch| try out.writeByte(if (std.ascii.isAlphanumeric(ch)) ch else '_');
}

pub fn exportFile(io: std.Io, path: []const u8, data: meta.Metadata, ctx: ?types.Context, format: Format, layouts: []const u8) !void {
    if (std.mem.trim(u8, path, " \t").len == 0 or std.mem.findAny(u8, path, "\x00\r\n") != null) return error.InvalidPath;
    if (@import("project.zig").isDatabase(path)) return error.ReservedPath;
    var file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600) });
    defer file.deinit(io);
    var buffer: [16384]u8 = undefined;
    var writer = file.file.writer(io, &buffer);
    const out = &writer.interface;
    switch (format) {
        .json => {
            const classes = types.Export{ .classes = data.classes, .ctx = ctx };
            try std.json.Stringify.value(.{ .version = data.version, .images = data.images, .types = classes, .strings = data.literals }, .{}, out);
            try out.writeByte('\n');
        },
        .h => if (layouts.len != 0) {
            const runtime = (ctx orelse return error.InvalidMetadata).runtime;
            try out.print("// IL2CPP v{d} · {d}-bit\n#pragma once\n\n", .{ data.version, runtime.width * 8 });
            try out.writeAll(layouts);
        } else {
            try out.print("// IL2CPP v{d} 字段占位声明，不代表运行时布局。\n#pragma once\n\n", .{data.version});
            for (data.classes, 0..) |class, i| {
                try out.print("struct Il2Cpp_{d}_", .{i});
                try identifier(out, class.name);
                if (class.fields.len == 0) {
                    try out.writeAll(";\n");
                    continue;
                }
                try out.writeAll(" {\n");
                for (class.fields, 0..) |f, j| {
                    try out.print("    void *f{d}_", .{j});
                    try identifier(out, f.name);
                    try out.writeAll(";\n");
                }
                try out.writeAll("};\n");
            }
        },
    }
    try out.flush();
    try file.file.sync(io);
    try file.link(io);
}
