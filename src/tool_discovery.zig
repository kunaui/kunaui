const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Error = error{ InvalidAbsolutePath, ToolNotFound };

fn absolute(path: []const u8) bool {
    return std.fs.path.isAbsolute(path);
}

fn usable(io: Io, path: []const u8) bool {
    Io.Dir.accessAbsolute(io, path, .{ .execute = true }) catch return false;
    return true;
}

pub fn executable(io: Io, a: Allocator, name: []const u8, override_name: [:0]const u8) ![]const u8 {
    if (std.c.getenv(override_name.ptr)) |raw| {
        const path = std.mem.span(raw);
        if (!absolute(path) or !usable(io, path)) return error.InvalidAbsolutePath;
        return path;
    }
    var candidates = std.ArrayList([]const u8).empty;
    defer candidates.deinit(a);
    if (std.c.getenv("PATH")) |raw| {
        const separator: u8 = if (@import("builtin").os.tag == .windows) ';' else ':';
        var entries = std.mem.splitScalar(u8, std.mem.span(raw), separator);
        while (entries.next()) |entry| {
            const dir = std.mem.trim(u8, entry, " \t\"");
            if (dir.len == 0 or !absolute(dir)) continue;
            try candidates.append(a, try std.fs.path.join(a, &.{ dir, name }));
        }
    }
    if (@import("builtin").os.tag == .macos) {
        for ([_][]const u8{ "/usr/bin", "/opt/homebrew/bin", "/usr/local/bin", "/opt/homebrew/opt/llvm/bin", "/usr/local/opt/llvm/bin" }) |dir| {
            try candidates.append(a, try std.fs.path.join(a, &.{ dir, name }));
        }
    } else if (@import("builtin").os.tag == .linux) {
        for ([_][]const u8{ "/usr/bin", "/usr/local/bin" }) |dir| {
            try candidates.append(a, try std.fs.path.join(a, &.{ dir, name }));
        }
    }
    for (candidates.items) |path| if (usable(io, path)) return path;
    return error.ToolNotFound;
}

test "tool discovery recognizes absolute paths" {
    try std.testing.expect(absolute(if (@import("builtin").os.tag == .windows) "C:\\python.exe" else "/usr/bin/python3"));
    try std.testing.expect(!absolute("python3"));
}
