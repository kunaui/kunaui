const std = @import("std");
const builtin = @import("builtin");

const Dir = std.Io.Dir;

/// Compares paths without changing the filesystem. Existing aliases use file
/// identity. Missing names use the volume's actual case-sensitivity setting.
pub fn sameTarget(io: std.Io, lhs: []const u8, rhs: []const u8) bool {
    if (lhs.len == 0 or rhs.len == 0) return false;
    if (std.mem.eql(u8, lhs, rhs)) return true;

    const os = builtin.os.tag;
    if (os != .windows and os != .macos) return comparePosix(io, lhs, rhs);

    const left = Dir.cwd().statFile(io, lhs, .{}) catch null;
    const right = Dir.cwd().statFile(io, rhs, .{}) catch null;
    if (left != null and right != null) {
        return left.?.kind == right.?.kind and left.?.inode == right.?.inode;
    }
    if (os == .windows) return compareWindowsMissing(lhs, rhs);
    return compareMacMissing(io, lhs, rhs);
}

fn comparePosix(io: std.Io, lhs: []const u8, rhs: []const u8) bool {
    const left_name = std.fs.path.basename(lhs);
    const right_name = std.fs.path.basename(rhs);
    if (!std.mem.eql(u8, left_name, right_name)) return false;
    var left_dir: [Dir.max_path_bytes]u8 = undefined;
    var right_dir: [Dir.max_path_bytes]u8 = undefined;
    const left_len = Dir.cwd().realPathFile(io, std.fs.path.dirname(lhs) orelse ".", &left_dir) catch return false;
    const right_len = Dir.cwd().realPathFile(io, std.fs.path.dirname(rhs) orelse ".", &right_dir) catch return false;
    return std.mem.eql(u8, left_dir[0..left_len], right_dir[0..right_len]);
}

fn compareWindowsMissing(lhs: []const u8, rhs: []const u8) bool {
    return std.os.windows.eqlIgnoreCaseWtf8(lhs, rhs);
}

fn compareMacMissing(io: std.Io, lhs: []const u8, rhs: []const u8) bool {
    var left_buf: [Dir.max_path_bytes + 1]u8 = undefined;
    var right_buf: [Dir.max_path_bytes + 1]u8 = undefined;
    const left = macParent(io, lhs, &left_buf) orelse return false;
    const right = macParent(io, rhs, &right_buf) orelse return false;
    if (left.sensitive != right.sensitive) return false;
    const dirs_equal = if (left.sensitive)
        std.mem.eql(u8, left.path, right.path)
    else
        std.ascii.eqlIgnoreCase(left.path, right.path);
    if (!dirs_equal) return false;

    const left_name = std.fs.path.basename(lhs);
    const right_name = std.fs.path.basename(rhs);
    return if (left.sensitive) std.mem.eql(u8, left_name, right_name) else std.ascii.eqlIgnoreCase(left_name, right_name);
}

const MacParent = struct { path: []const u8, sensitive: bool };

fn macParent(io: std.Io, path: []const u8, buf: *[Dir.max_path_bytes + 1]u8) ?MacParent {
    const parent = std.fs.path.dirname(path) orelse ".";
    const len = Dir.cwd().realPathFile(io, parent, buf[0..Dir.max_path_bytes]) catch return null;
    buf[len] = 0;
    const resolved = buf[0..len :0];
    const pc_case_sensitive = 11; // Darwin _PC_CASE_SENSITIVE
    const value = pathconf(resolved.ptr, pc_case_sensitive);
    if (value < 0) return null;
    return .{ .path = resolved, .sensitive = value != 0 };
}

extern "c" fn pathconf(path: [*:0]const u8, name: c_int) c_long;
