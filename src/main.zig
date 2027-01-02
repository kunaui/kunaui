const std = @import("std");
const nanoui = @import("nanoui");
const Group = @import("windows.zig").Group;

pub const panic = nanoui.panic;
pub const std_options = nanoui.std_options;

extern fn kuna_worker_main() c_int;

pub fn main(init: nanoui.Init) void {
    const process = if (nanoui.Init == std.process.Init) init.minimal else init;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const args = process.args.toSlice(arena.allocator()) catch return;
    // 分析和反编译子进程复用本程序，不初始化窗口。
    if (args.len > 1 and (std.mem.eql(u8, args[1], "--kuna-worker") or std.mem.eql(u8, args[1], "decomp_dbg") or std.mem.eql(u8, args[1], "slacomp"))) {
        std.process.exit(@intCast(kuna_worker_main()));
    }
    if (args.len > 1 and (std.mem.eql(u8, args[1], "--mcp") or std.mem.eql(u8, args[1], "--mcp-connect"))) {
        @import("mcp.zig").run(process, args) catch |err| {
            std.debug.print("Kunaui MCP: {s}\n用法: kunaui --mcp | kunaui --mcp-connect NAME | kunaui --mcp FILE [--allow-edits | --allow-source]\n不带路径时，请先在当前窗口开启名为 main 的 MCP 服务。\n", .{@errorName(err)});
            std.process.exit(1);
        };
        return;
    }
    var windows: Group = undefined;
    const app = nanoui.App.create(init, .{
        .name = "Kunaui",
        .ctx = &windows,
        .should_terminate = if (@import("builtin").os.tag == .macos) Group.shouldTerminate else null,
    }) catch return;
    windows = .{
        .app = app,
        .gpa = app.gpa,
        .io = app.io,
        .file = @import("recent.zig").storagePath(arena.allocator()) catch null,
    };
    defer windows.deinit();
    defer app.destroy();
    var startup_path: ?[]const u8 = null;
    for (args[1..]) |arg| {
        if (std.mem.startsWith(u8, arg, "-")) continue;
        startup_path = arg;
        break;
    }
    _ = windows.open(startup_path) catch return;
    if (@import("builtin").os.tag == .macos) app.onOpenFiles(&windows, Group.openFiles);
    app.run() catch return;
}
