const std = @import("std");
const Io = std.Io;
const source = @import("source.zig");

// 类型库和参数只在子进程运行期间有效。
pub fn analyze(scratch: std.mem.Allocator, io: Io, req: @import("kuna.zig").Request, library: source.Declarations) !std.process.RunResult {
    return analyzeWithArgs(scratch, io, req, library, &.{});
}

pub fn analyzeWithArgs(scratch: std.mem.Allocator, io: Io, req: @import("kuna.zig").Request, library: source.Declarations, extra: []const []const u8) !std.process.RunResult {
    var args = std.heap.ArenaAllocator.init(scratch);
    defer args.deinit();
    const a = args.allocator();
    const exe = if (@import("builtin").is_test) @import("config").worker else try std.process.executablePathAlloc(io, a);
    const addr = if (req.kind.global()) "" else try std.fmt.allocPrint(a, "0x{x}", .{req.address});
    const span = if (req.size == 0) addr else try std.fmt.allocPrint(a, "{s}-0x{x}", .{ addr, req.address +| req.size });
    var plain = library;
    plain.automatic = null;
    const base_argv: []const []const u8 = switch (req.kind) {
        .functions => &.{ exe, "--kuna-worker", "functions", req.path, "--json" },
        .assembly => &.{ exe, "--kuna-worker", "disassemble", req.path, span, "--as", "code", "--json" },
        .pseudocode => source.arguments(a, exe, req.path, addr, req.extent, req.edits, library) catch |err| {
            if (err == error.LibraryTooLarge and library.automatic != null) return analyzeWithArgs(scratch, io, req, plain, extra);
            return err;
        },
        .references => &.{ exe, "--kuna-worker", "xrefs", req.path, "--to", addr, "--json" },
        .graph => &.{ exe, "--kuna-worker", "raw-pcode", req.path, span, "--follow", "--json" },
        .strings => &.{ exe, "--kuna-worker", "gui-strings", req.path },
        .hex => &.{ exe, "--kuna-worker", "read", req.path, span, "--json" },
        .object => &.{ exe, "--kuna-worker", "gui-object", req.path },
        .calls => &.{ exe, "--kuna-worker", "gui-calls", req.path },
    };
    const argv = if (extra.len == 0) base_argv else try std.mem.concat(a, []const u8, &.{ base_argv, extra });
    const result = try run(scratch, io, argv, 64 * 1024 * 1024, 1024 * 1024, 150, req.slice);
    // 自动推导不能阻断原本能打开的函数，用户提交的断言仍然严格检查。
    if (library.automatic != null and !result.term.success() and std.mem.find(u8, result.stdout, "rejected") != null) {
        scratch.free(result.stdout);
        scratch.free(result.stderr);
        return analyzeWithArgs(scratch, io, req, plain, extra);
    }
    return result;
}

fn withSlice(a: std.mem.Allocator, argv: []const []const u8, slice: ?@import("macho_slice.zig").Arch) ![]const []const u8 {
    const selected = slice orelse return argv;
    const result = try a.alloc([]const u8, argv.len + 2);
    @memcpy(result[0..2], argv[0..2]);
    result[2] = "--gui-slice";
    result[3] = @tagName(selected);
    @memcpy(result[4..], argv[2..]);
    return result;
}

// CreateProcessW 的命令行含终止符最多 32767 个 UTF-16 单元。
// 用引号和反斜杠全需转义时的上限，避免对每个参数再编码一遍。
fn fitsCommandLine(argv: []const []const u8) bool {
    var units: usize = 0;
    for (argv) |arg| {
        units += arg.len * 2 + 3;
        if (units > 32767) return false;
    }
    return true;
}

pub fn run(a: std.mem.Allocator, io: Io, argv: []const []const u8, out_limit: usize, err_limit: usize, seconds: u32, slice: ?@import("macho_slice.zig").Arch) !std.process.RunResult {
    const command = try withSlice(a, argv, slice);
    defer if (slice != null) a.free(command);
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(seconds), .clock = .awake } };
    if (@import("builtin").os.tag != .windows or fitsCommandLine(command)) {
        return std.process.run(a, io, .{
            .argv = command,
            .stdout_limit = .limited(out_limit),
            .stderr_limit = .limited(err_limit),
            .timeout = timeout,
        });
    }

    // 类型库和历史修改可能很大。只通过匿名管道传给子进程，不落盘。
    var child = try std.process.spawn(io, .{
        .argv = &.{ command[0], "--kuna-worker", "gui-args" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);
    var buf: [8192]u8 = undefined;
    var input = child.stdin.?.writerStreaming(io, &buf);
    try std.json.Stringify.value(command[1..], .{}, &input.interface);
    try input.interface.flush();
    child.stdin.?.close(io);
    child.stdin = null;

    var storage: Io.File.MultiReader.Buffer(2) = undefined;
    var streams: Io.File.MultiReader = undefined;
    streams.init(a, io, storage.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer streams.deinit();
    while (streams.fill(1024, timeout)) |_| {
        if (streams.reader(0).bufferedLen() > out_limit or streams.reader(1).bufferedLen() > err_limit) return error.StreamTooLong;
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => return err,
    }
    try streams.checkAnyError();
    const term = try child.wait(io);
    const stdout = try streams.toOwnedSlice(0);
    errdefer a.free(stdout);
    return .{ .term = term, .stdout = stdout, .stderr = try streams.toOwnedSlice(1) };
}
