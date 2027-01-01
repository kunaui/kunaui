const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const tools = @import("tool_discovery.zig");

pub const max_input = 256;
pub const Bytes = [4]u8;

pub const Diagnostic = struct {
    buf: [192]u8 = undefined,
    len: usize = 0,

    pub fn text(d: *const Diagnostic) []const u8 {
        return d.buf[0..d.len];
    }

    fn capture(d: *Diagnostic, stderr: []const u8) void {
        const tag = "error: ";
        const start = (mem.find(u8, stderr, tag) orelse return) + tag.len;
        const line = mem.sliceTo(stderr[start..], '\n');
        d.len = @min(line.len, d.buf.len);
        @memcpy(d.buf[0..d.len], line[0..d.len]);
    }
};

const Relative = struct {
    bits: u6,
    unit: u16 = 4,
};

fn relative(op: []const u8, operands: []const u8) ?Relative {
    const eq = std.ascii.eqlIgnoreCase;
    if (eq(op, "b") or eq(op, "bl")) return .{ .bits = 26 };
    if (eq(op, "tbz") or eq(op, "tbnz")) return .{ .bits = 14 };
    if (eq(op, "cbz") or eq(op, "cbnz") or std.ascii.startsWithIgnoreCase(op, "b.") or std.ascii.startsWithIgnoreCase(op, "bc.")) return .{ .bits = 19 };
    if (op.len == 3 and std.ascii.toLower(op[0]) == 'b') {
        for ([_][]const u8{ "eq", "ne", "cs", "hs", "cc", "lo", "mi", "pl", "vs", "vc", "hi", "ls", "ge", "lt", "gt", "le", "al", "nv" }) |cc| {
            if (eq(op[1..], cc)) return .{ .bits = 19 };
        }
    }
    if (eq(op, "adr")) return .{ .bits = 21, .unit = 1 };
    if (eq(op, "adrp")) return .{ .bits = 21, .unit = 4096 };
    if ((eq(op, "ldr") or eq(op, "ldrsw") or eq(op, "prfm")) and mem.findScalar(u8, operands, '[') == null) return .{ .bits = 19 };
    return null;
}

// 只接受一条指令。禁止伪指令、标签、语句分隔符、引号和文件引用。
fn prepare(buf: []u8, input: []const u8, pc: u64) ![]const u8 {
    if (input.len > max_input) return error.InstructionTooLong;
    const line = mem.trim(u8, input, " \t");
    if (line.len == 0 or !std.ascii.isAlphabetic(line[0])) return error.InvalidInstruction;
    for (line) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and mem.findScalar(u8, " \t,._#![]{}+-", ch) == null) return error.InvalidInstruction;
    }
    const end = mem.findAny(u8, line, " \t") orelse line.len;
    for (line[0..end]) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '.') return error.InvalidInstruction;
    }
    const rel = relative(line[0..end], line[end..]) orelse return std.fmt.bufPrint(buf, "{s}\n", .{line});
    // 界面输入的是目标虚拟地址。LLVM 的立即数表示相对于本条指令的字节偏移。
    const last = if (mem.findScalarLast(u8, line, ',')) |i| i + 1 else end;
    var addr = mem.trim(u8, line[last..], " \t");
    if (addr.len > 0 and addr[0] == '#') addr = mem.trimStart(u8, addr[1..], " \t");
    const target = std.fmt.parseInt(u64, addr, 0) catch return error.InvalidTarget;
    if (target % rel.unit != 0) return error.UnalignedTarget;
    const base = if (rel.unit == 4096) pc & ~@as(u64, 4095) else pc;
    const delta = @as(i128, target) - base;
    const limit = @as(i128, rel.unit) << (rel.bits - 1);
    if (delta < -limit or delta >= limit) return error.TargetOutOfRange;
    return std.fmt.bufPrint(buf, "{s} #{d}\n", .{ line[0..last], delta });
}

// 符号重定位和多指令展开都不能直接写入四字节槽位。
fn encoding(output: []const u8) !Bytes {
    const marker = "encoding: [";
    const start = (mem.find(u8, output, marker) orelse return error.NoEncoding) + marker.len;
    const end = mem.findScalarPos(u8, output, start, ']') orelse return error.NoEncoding;
    if (mem.find(u8, output[end..], marker) != null) return error.NoEncoding;
    var values = mem.splitScalar(u8, output[start..end], ',');
    var bytes: Bytes = undefined;
    for (&bytes) |*byte| {
        const token = mem.trim(u8, values.next() orelse return error.NoEncoding, " \t");
        if (token.len != 4 or !mem.startsWith(u8, token, "0x")) return error.NoEncoding;
        byte.* = std.fmt.parseInt(u8, token[2..], 16) catch return error.NoEncoding;
    }
    if (values.next() != null) return error.NoEncoding;
    return bytes;
}

pub fn assemble(a: mem.Allocator, io: Io, input: []const u8, pc: u64, diagnostic: *Diagnostic) !Bytes {
    diagnostic.len = 0;
    var buf: [max_input + 32]u8 = undefined;
    const line = try prepare(&buf, input, pc);
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const llvm_mc = tools.executable(io, arena.allocator(), "llvm-mc", "KUNA_LLVM_MC") catch |err| switch (err) {
        error.InvalidAbsolutePath, error.ToolNotFound => return error.NoAssembler,
        else => return err,
    };
    var child = std.process.spawn(io, .{
        .argv = &.{ llvm_mc, "-triple=aarch64", "-mattr=+v8.5a,+crypto", "-show-encoding" },
        .create_no_window = true,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch |err| switch (err) {
        error.FileNotFound => return error.NoAssembler,
        else => return err,
    };
    defer child.kill(io);
    try child.stdin.?.writeStreamingAll(io, line);
    child.stdin.?.close(io);
    child.stdin = null;
    var storage: Io.File.MultiReader.Buffer(2) = undefined;
    var streams: Io.File.MultiReader = undefined;
    streams.init(a, io, storage.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer streams.deinit();
    while (streams.fill(1024, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } })) |_| {
        if (streams.reader(0).buffered().len + streams.reader(1).buffered().len > 16384) return error.StreamTooLong;
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => return err,
    }
    try streams.checkAnyError();
    if (!(try child.wait(io)).success()) {
        diagnostic.capture(streams.reader(1).buffered());
        return error.AssemblyFailed;
    }
    return encoding(streams.reader(0).buffered());
}
