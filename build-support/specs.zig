const std = @import("std");
const Dir = std.Io.Dir;
const stamp = "target/.kunaui-specs";

// 由构建脚本在 decompiler 目录运行，所有平台共用相同的增量规则。
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const compiler = args[1];
    if (!try needsCompile(init.gpa, io, compiler)) return;
    var child = try std.process.spawn(io, .{ .argv = &.{ compiler, "-a", "../specs" } });
    defer child.kill(io);
    if (!(try child.wait(io)).success()) return error.SpecCompilationFailed;
    try Dir.cwd().writeFile(io, .{ .sub_path = stamp, .data = "" });
}

fn needsCompile(allocator: std.mem.Allocator, io: std.Io, compiler: []const u8) !bool {
    const previous = Dir.cwd().statFile(io, stamp, .{}) catch |err| switch (err) {
        error.FileNotFound => return true,
        else => return err,
    };
    const time = previous.mtime.nanoseconds;
    if ((try Dir.cwd().statFile(io, compiler, .{})).mtime.nanoseconds > time) return true;

    const dir = try Dir.cwd().openDir(io, "../specs", .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const name = entry.basename;
        const spec = std.mem.endsWith(u8, name, ".slaspec");
        if (!spec and !std.mem.endsWith(u8, name, ".sinc")) continue;
        if ((try entry.dir.statFile(io, name, .{})).mtime.nanoseconds > time) return true;
        if (spec) {
            const output = entry.dir.statFile(io, name[0 .. name.len - "spec".len], .{}) catch |err| switch (err) {
                error.FileNotFound => return true,
                else => return err,
            };
            if (output.size == 0) return true;
        }
    }
    return false;
}
