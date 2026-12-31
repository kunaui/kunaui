const std = @import("std");
const os = @import("builtin").os.tag;
const Allocator = std.mem.Allocator;
const path = std.fs.path;

// Windows 的 CRT 环境变量受当前代码页影响，直接读取宽字符环境块。
fn windowsDir(a: Allocator, comptime name: []const u8) !?[]u8 {
    const env: std.process.Environ = .{ .block = .global };
    const wide = env.getWindows(std.unicode.utf8ToUtf16LeStringLiteral(name)) orelse return null;
    if (!path.isAbsoluteWindowsWtf16(wide)) return null;
    return try std.unicode.wtf16LeToWtf8Alloc(a, wide);
}

pub fn home(a: Allocator) ![]const u8 {
    if (os == .windows) return try windowsDir(a, "USERPROFILE") orelse error.NoHomeDirectory;
    const dir = std.c.getenv("HOME") orelse return error.NoHomeDirectory;
    return a.dupe(u8, std.mem.span(dir));
}

// 拖放可能给出绝对路径或已转义的 file URL，返回值只在当前帧内使用。
pub fn dropped(a: Allocator, value: []const u8) ![]const u8 {
    if (path.isAbsolute(value)) return value;
    const uri = try std.Uri.parse(value);
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "file")) return error.InvalidPath;
    const raw = try uri.path.toRawMaybeAlloc(a);
    if (std.mem.findScalar(u8, raw, 0) != null) return error.InvalidPath;
    if (uri.host) |component| {
        const host = try component.toRawMaybeAlloc(a);
        if (host.len > 0 and !std.ascii.eqlIgnoreCase(host, "localhost")) {
            if (os != .windows or std.mem.findAny(u8, host, "/\\\x00") != null) return error.InvalidPath;
            return std.mem.concat(a, u8, &.{ "\\\\", host, raw });
        }
    }
    if (os == .windows and raw.len > 1 and raw[0] == '/' and path.getWin32PathType(u8, raw[1..]) == .drive_absolute) return raw[1..];
    if (!path.isAbsolute(raw)) return error.InvalidPath;
    return raw;
}
pub fn file(a: Allocator, kind: enum { state, cache }, name: []const u8) ![]u8 {
    if (os == .windows) {
        if (try windowsDir(a, "LOCALAPPDATA")) |base| {
            defer a.free(base);
            return path.join(a, &.{ base, "Kunaui", if (kind == .cache) "Cache" else "", name });
        }
        const profile = try home(a);
        defer a.free(profile);
        return path.join(a, &.{ profile, "AppData", "Local", "Kunaui", if (kind == .cache) "Cache" else "", name });
    }
    if (os != .macos) {
        if (std.c.getenv(if (kind == .state) "XDG_STATE_HOME" else "XDG_CACHE_HOME")) |value| {
            const base = std.mem.span(value);
            if (path.isAbsolute(base)) return path.join(a, &.{ base, "kunaui", name });
        }
    }
    const base = std.mem.span(std.c.getenv("HOME") orelse return error.NoHomeDirectory);
    if (os == .macos) return path.join(a, &.{ base, "Library", if (kind == .state) "Application Support" else "Caches", "Kunaui", name });
    return path.join(a, &.{ base, if (kind == .state) ".local/state" else ".cache", "kunaui", name });
}
