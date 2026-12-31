const std = @import("std");
const seg = @import("segment.zig");
const macho = @import("segment_macho.zig");
const m = std.macho;
const io = std.testing.io;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const same = std.testing.expectEqualSlices;
const bad = std.testing.expectError;
const fixtures = @import("config").root ++ "/tests/fixtures/macho-lc-main/";
const spec: seg.Spec = .{ .name = "__EXTRA", .size = 37, .writable = true };

fn get(comptime T: type, bytes: []const u8, at: usize) T {
    return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .little);
}

fn put(comptime T: type, bytes: []u8, at: usize, n: T) void {
    std.mem.writeInt(T, bytes[at..][0..@sizeOf(T)], n, .little);
}

fn find(bytes: []const u8, kind: m.LC, name: ?[]const u8) ![]const u8 {
    var at: usize = 32;
    for (0..get(u32, bytes, 16)) |_| {
        const cmd = bytes[at..][0..get(u32, bytes, at + 4)];
        if (get(u32, cmd, 0) == @backingInt(kind)) {
            if (name == null or std.mem.eql(u8, std.mem.sliceTo(cmd[8..24], 0), name.?)) return cmd;
        }
        at += cmd.len;
    }
    return error.MissingCommand;
}

fn apply(a: std.mem.Allocator, file: std.Io.File, settings: seg.Spec) ![]const u8 {
    const size = try file.length(io);
    const plan = try macho.plan(a, io, file, size, settings);
    const out = try a.alloc(u8, @intCast(plan.file_size));
    const end: usize = @intCast(size);
    try equal(end, try file.readPositionalAll(io, out[0..end], 0));
    @memset(out[end..], 0);
    const off: usize = @intCast(plan.offset);
    @memset(out[off..][0..@intCast(settings.size)], 0);
    for (plan.writes) |write| {
        const pos: usize = @intCast(write.offset);
        @memcpy(out[pos..][0..write.bytes.len], write.bytes);
    }
    const added = try find(out, .SEGMENT_64, settings.name);
    try equal(152, added.len);
    try equal(plan.address, get(u64, added, 24));
    try equal(plan.offset, get(u64, added, 40));
    try equal(@as(u32, if (settings.writable) 3 else 1), get(u32, added, 56));
    try equal(get(u32, added, 56), get(u32, added, 60));
    try equal(1, get(u32, added, 64));
    try same(u8, settings.name, std.mem.sliceTo(added[72..88], 0));
    try same(u8, added[8..24], added[88..104]);
    try equal(plan.address, get(u64, added, 104));
    try equal(settings.size, get(u64, added, 112));
    try equal(plan.offset, get(u32, added, 120));
    try expect(std.mem.allEqual(u8, out[off..][0..@intCast(get(u64, added, 48))], 0));
    return out;
}

test "Mach-O · 真实 ARM64 映像保留原节内容，移动符号、绑定信息和签名原文" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const file = try std.Io.Dir.cwd().openFile(io, fixtures ++ "go-arm64-stripped", .{});
    defer file.close(io);
    const old = try seg.read(a, io, file, 0, @intCast(try file.length(io)));
    const new = try apply(a, file, spec);
    const before = try find(old, .SEGMENT_64, "__LINKEDIT");
    const link = try find(new, .SEGMENT_64, "__LINKEDIT");
    const added = try find(new, .SEGMENT_64, spec.name);
    const off: usize = @intCast(get(u64, before, 40));
    try equal(get(u32, old, 16) + 1, get(u32, new, 16));
    try equal(get(u32, old, 20) + 152, get(u32, new, 20));
    try equal(off, get(u64, added, 40));
    try equal(get(u64, before, 24), get(u64, added, 24));
    try equal(16384, get(u64, added, 32));
    try equal(16384, get(u64, added, 48));
    try equal(off + 16384, get(u64, link, 40));
    try equal(get(u64, before, 24) + 16384, get(u64, link, 24));
    try same(u8, old[4096..off], new[4096..off]);
    try same(u8, old[off..], new[off + 16384 ..]);
    for ([_]m.LC{ .SYMTAB, .DYSYMTAB, .DYLD_INFO_ONLY, .CODE_SIGNATURE }, [_]usize{ 8, 56, 8, 8 }) |kind, field| {
        const prev = get(u32, try find(old, kind, null), field);
        try expect(prev >= off);
        try equal(prev + 16384, get(u32, try find(new, kind, null), field));
    }
}

test "Mach-O · 真实 ARM64 映像仅剩 32 字节时不覆盖代码" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const file = try std.Io.Dir.cwd().openFile(io, fixtures ++ "c-arm64-apple-stripped", .{});
    defer file.close(io);
    try bad(error.NoHeaderSpace, macho.plan(arena.allocator(), io, file, try file.length(io), spec));
}

const text = 32;
const linkedit = text + 152;
const chains = linkedit + 72;
const functions = chains + 16;
const header_end = functions + 16;
const page = 4096;
const image_base = 0x100000000;

fn image() [page + 96]u8 {
    var bytes: [page + 96]u8 = @splat(0);
    put(u32, &bytes, 0, m.MH_MAGIC_64);
    put(u32, &bytes, 4, m.CPU_TYPE_X86_64);
    put(u32, &bytes, 12, m.MH_EXECUTE);
    put(u32, &bytes, 16, 4);
    put(u32, &bytes, 20, header_end - text);
    put(u32, &bytes, text, @backingInt(m.LC.SEGMENT_64));
    put(u32, &bytes, text + 4, 152);
    @memcpy(bytes[text + 8 ..][0..6], "__TEXT");
    put(u64, &bytes, text + 24, image_base);
    put(u64, &bytes, text + 32, page);
    put(u64, &bytes, text + 48, page);
    put(u32, &bytes, text + 56, 5);
    put(u32, &bytes, text + 60, 5);
    put(u32, &bytes, text + 64, 1);
    @memcpy(bytes[text + 72 ..][0..6], "__text");
    @memcpy(bytes[text + 88 ..][0..6], "__TEXT");
    put(u64, &bytes, text + 104, image_base + 512);
    put(u64, &bytes, text + 112, 32);
    put(u32, &bytes, text + 120, 512);
    put(u32, &bytes, linkedit, @backingInt(m.LC.SEGMENT_64));
    put(u32, &bytes, linkedit + 4, 72);
    @memcpy(bytes[linkedit + 8 ..][0..10], "__LINKEDIT");
    put(u64, &bytes, linkedit + 24, image_base + page);
    put(u64, &bytes, linkedit + 32, page);
    put(u64, &bytes, linkedit + 40, page);
    put(u64, &bytes, linkedit + 48, 96);
    put(u32, &bytes, linkedit + 56, 1);
    put(u32, &bytes, linkedit + 60, 1);
    put(u32, &bytes, chains, @backingInt(m.LC.DYLD_CHAINED_FIXUPS));
    put(u32, &bytes, chains + 4, 16);
    put(u32, &bytes, chains + 8, page);
    put(u32, &bytes, chains + 12, 80);
    put(u32, &bytes, functions, @backingInt(m.LC.FUNCTION_STARTS));
    put(u32, &bytes, functions + 4, 16);
    put(u32, &bytes, functions + 8, page + 80);
    put(u32, &bytes, functions + 12, 16);
    put(u32, &bytes, page + 4, 32);
    put(u32, &bytes, page + 8, 72);
    put(u32, &bytes, page + 12, 72);
    put(u32, &bytes, page + 20, 1);
    put(u32, &bytes, page + 32, 2);
    put(u32, &bytes, page + 36, 16);
    put(u32, &bytes, page + 48, 24);
    put(u16, &bytes, page + 52, 4096);
    put(u16, &bytes, page + 54, 2);
    put(u16, &bytes, page + 68, 1);
    put(u16, &bytes, page + 70, 0xffff);
    bytes[page + 80] = 1;
    return bytes;
}

fn exportImage(a: std.mem.Allocator, input: []const u8, settings: seg.Spec) ![]const u8 {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "input", .data = input });
    const file = try tmp.dir.openFile(io, "input", .{});
    defer file.close(io);
    return apply(a, file, settings);
}

test "Mach-O · x86_64 跨页只读段扩展链式修复表，保留其后的函数表" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const bytes = image();
    const new = try exportImage(arena.allocator(), &bytes, .{ .name = "extra", .size = page + 1, .writable = false });
    const base = 3 * page;
    try equal(base + 112, new.len);
    try equal(base, get(u64, try find(new, .SEGMENT_64, "__LINKEDIT"), 40));
    try equal(112, get(u64, try find(new, .SEGMENT_64, "__LINKEDIT"), 48));
    const cmd = try find(new, .DYLD_CHAINED_FIXUPS, null);
    try equal(base, get(u32, cmd, 8));
    try equal(96, get(u32, cmd, 12));
    try equal(88, get(u32, new, base + 8));
    try equal(88, get(u32, new, base + 12));
    try equal(3, get(u32, new, base + 32));
    try equal(32, get(u32, new, base + 36));
    try equal(0, get(u64, new, base + 40));
    try same(u8, bytes[page + 48 ..], new[base + 64 ..]);
    try equal(base + 96, get(u32, try find(new, .FUNCTION_STARTS, null), 8));
}

test "Mach-O · 无链接表时在末尾添加段，头部空间刚好容纳一个段和节" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var bytes = image();
    put(u32, &bytes, 16, 1);
    put(u32, &bytes, 20, 152);
    @memset(bytes[linkedit..header_end], 0);
    put(u64, &bytes, text + 104, image_base + linkedit + 152);
    put(u32, &bytes, text + 120, linkedit + 152);
    bytes[linkedit + 152] = 0xc3;
    const new = try exportImage(arena.allocator(), bytes[0..page], spec);
    try equal(2 * page, new.len);
    try equal(0xc3, new[linkedit + 152]);
    try equal(image_base + page, get(u64, try find(new, .SEGMENT_64, spec.name), 24));
}

test "Mach-O · 拒绝脏填充、重名、命令越界、非末尾链接表及超出链接表的数据" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes = image();
    try bad(error.DuplicateSegment, exportImage(a, &bytes, .{ .name = "__TEXT", .size = 1, .writable = false }));
    bytes[header_end + 151] = 1;
    try bad(error.NoHeaderSpace, exportImage(a, &bytes, spec));
    bytes = image();
    put(u32, &bytes, chains + 4, 0xfffffff8);
    try bad(error.InvalidBinary, exportImage(a, &bytes, spec));
    bytes = image();
    put(u64, &bytes, linkedit + 48, 95);
    try bad(error.UnsupportedFormat, exportImage(a, &bytes, spec));
    bytes = image();
    put(u32, &bytes, functions + 8, page + 81);
    try bad(error.InvalidBinary, exportImage(a, &bytes, spec));
    bytes = image();
    put(u32, &bytes, page + 32, 3);
    try bad(error.UnsupportedFormat, exportImage(a, &bytes, spec));
    bytes = image();
    put(u32, &bytes, page + 48, 25);
    try bad(error.InvalidBinary, exportImage(a, &bytes, spec));
    bytes = image();
    put(u32, &bytes, functions, 0x7fffffff);
    try bad(error.UnsupportedFormat, exportImage(a, &bytes, spec));
    bytes = image();
    put(u64, &bytes, linkedit + 24, 0xfffffffffffff000);
    try bad(error.AddressOverflow, exportImage(a, &bytes, spec));
}
