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
    @memset(out, 0);
    if (plan.shift != 0) {
        const cut = plan.cut;
        try equal(cut, try file.readPositionalAll(io, out[0..cut], 0));
        const body = out[cut + plan.shift .. @min(plan.offset, end + plan.shift)];
        try equal(body.len, try file.readPositionalAll(io, body, cut));
    } else try equal(end, try file.readPositionalAll(io, out[0..end], 0));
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
    try equal(@as(u32, if (settings.executable) 5 else if (settings.writable) 3 else 1), get(u32, added, 56));
    try equal(@as(u32, if (settings.executable) 0x80000400 else 0), get(u32, added, 136));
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
    _ = try apply(a, file, .{ .name = ".comi", .size = 12, .writable = false, .executable = true });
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
    const result = try macho.plan(arena.allocator(), io, file, try file.length(io), .{ .name = ".comi", .size = 32, .executable = true, .writable = false });
    try expect(result.text_padding and result.offset >= 1516 and result.offset + 32 <= 16384);
    try equal(try file.length(io), result.file_size);
    const rebuilt = try macho.plan(arena.allocator(), io, file, try file.length(io), .{ .name = ".comi", .size = 16384, .executable = true, .writable = false });
    try equal(16384, rebuilt.shift);
    try equal(65536, rebuilt.offset);
    try equal(0x100010000, rebuilt.address);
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

test "Mach-O · ARM64 与 ARM64e 动态库加载命令和独立可写页的绑定链" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]bool{ false, true }) |auth| {
        const orig = image();
        const p = 16384;
        var bytes: [p + 96]u8 = @splat(0);
        @memcpy(bytes[0..page], orig[0..page]);
        @memcpy(bytes[p..], orig[page..]);
        put(u32, &bytes, 4, m.CPU_TYPE_ARM64);
        put(u64, &bytes, text + 32, p);
        put(u64, &bytes, text + 48, p);
        put(u64, &bytes, linkedit + 24, image_base + p);
        put(u64, &bytes, linkedit + 32, p);
        put(u64, &bytes, linkedit + 40, p);
        put(u32, &bytes, chains + 8, p);
        put(u32, &bytes, functions + 8, p + 80);
        put(u16, &bytes, p + 52, p);
        put(u64, &bytes, text + 104, image_base + 1024);
        put(u32, &bytes, text + 120, 1024);
        put(u32, &bytes, 8, if (auth) 2 else 0);
        put(u16, &bytes, p + 54, if (auth) 9 else 6);
        const settings: seg.Spec = .{ .name = ".comi", .size = 16, .writable = false, .executable = true, .data_size = 16, .bindings = &.{
            .{ .library = "@rpath/libscale.dylib", .symbol = "scale_value", .offset = 8 },
            .{ .library = "@rpath/libscale.dylib", .symbol = "other", .offset = 0 },
        } };
        var compact = bytes;
        const first = header_end + 144;
        put(u64, &compact, text + 104, image_base + first);
        put(u32, &compact, text + 120, first);
        var tmp_compact = std.testing.tmpDir(.{});
        defer tmp_compact.cleanup();
        try tmp_compact.dir.writeFile(io, .{ .sub_path = "compact", .data = &compact });
        const opened = try tmp_compact.dir.openFile(io, "compact", .{});
        defer opened.close(io);
        const compact_plan = try macho.plan(a, io, opened, compact.len, .{ .name = ".comi", .size = 32, .data_size = 16, .writable = false, .executable = true });
        try expect(!compact_plan.text_padding);
        try equal(p, compact_plan.offset);
        try equal(p * 2, compact_plan.data_offset);
        for (compact_plan.writes) |write| if (write.offset == 32) {
            try equal(first, write.offset + write.bytes.len);
            try equal(72, get(u32, write.bytes, 152 + 4));
            try equal(0, get(u32, write.bytes, 152 + 64));
        };
        const new = try exportImage(a, &bytes, settings);
        const rw = try find(new, .SEGMENT_64, ".kdata");
        try equal(3, get(u32, rw, 60));
        const lc = try find(new, .LOAD_DYLIB, null);
        try same(u8, "@rpath/libscale.dylib", std.mem.sliceTo(lc[24..], 0));
        const fix = try find(new, .DYLD_CHAINED_FIXUPS, null);
        const data = new[get(u32, fix, 8)..][0..get(u32, fix, 12)];
        try equal(2, get(u32, data, 16));
        try equal(4, get(u32, data, 32));
        const section = 32 + get(u32, data, 44);
        try equal(0, get(u16, data, section + 22));
        const at = get(u64, rw, 40);
        try equal(@as(u64, if (auth) 0xc008000000000001 else 0x8010000000000001), get(u64, new, at));
        try equal(@as(u64, if (auth) 0xc000000000000000 else 0x8000000000000000), get(u64, new, at + 8));
        var pointer_spec = settings;
        pointer_spec.bindings = &.{};
        pointer_spec.pointers = &.{ .{ .offset = 0, .target = .{ .location = .data, .value = 8 } }, .{ .offset = 8, .target = .{ .location = .code, .value = 0 }, .auth = if (auth) 0 else null } };
        const ptr_image = try exportImage(a, &bytes, pointer_spec);
        try equal(@as(u64, if (auth) 0x800000000000 else 0x1000000000000) * 16 + p * 2 + 8, get(u64, ptr_image, at));
        try equal(@as(u64, if (auth) 0x8000000000000000 else 0) | p, get(u64, ptr_image, at + 8));
        if (auth) {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "auth", .data = new });
            const f = try tmp.dir.openFile(io, "auth", .{});
            defer f.close(io);
            var syms = [_]@import("method_compile.zig").Symbol{ .{ .name = "other", .kind = .slot, .address = get(u64, rw, 24) }, .{ .name = "missing", .kind = .slot, .address = get(u64, rw, 24) + 16 } };
            try @import("method_auth.zig").resolve(a, io, f, new.len, &syms);
            try equal(@as(?u20, 0), syms[0].auth);
            try equal(@as(?u20, null), syms[1].auth);
        }
    }
}
test "Mach-O · 零头部和零节尾空间下重建 ARM64e 认证指针与导出地址" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = 16384;
    const orig = image();
    var bytes: [p * 2 + 112]u8 = @splat(0);
    @memcpy(bytes[0..linkedit], orig[0..linkedit]);
    @memcpy(bytes[linkedit + 72 ..][0 .. header_end - linkedit], orig[linkedit..header_end]);
    @memcpy(bytes[p * 2 ..][0..96], orig[page..]);
    const first = header_end + 72 + 16;
    put(u32, &bytes, 4, m.CPU_TYPE_ARM64);
    put(u32, &bytes, 8, 2);
    put(u32, &bytes, 16, 6);
    put(u32, &bytes, 20, first - 32);
    put(u64, &bytes, text + 32, p);
    put(u64, &bytes, text + 48, p);
    put(u64, &bytes, text + 104, image_base + first);
    put(u64, &bytes, text + 112, p - first);
    put(u32, &bytes, text + 120, first);
    put(u32, &bytes, text + 136, 0x80000400);
    put(u32, &bytes, first, 0x10000000 | ((0x200000 - first) >> 2) << 5);
    for (0..2) |i| {
        const at = linkedit + i * 72;
        put(u32, &bytes, at, @backingInt(m.LC.SEGMENT_64));
        put(u32, &bytes, at + 4, 72);
        put(u64, &bytes, at + 24, image_base + p * (i + 1));
        put(u64, &bytes, at + 32, p);
        put(u64, &bytes, at + 40, p * (i + 1));
        put(u64, &bytes, at + 48, if (i == 0) p else 112);
    }
    @memcpy(bytes[linkedit + 8 ..][0..6], "__DATA");
    put(u32, &bytes, chains + 72 + 8, p * 2);
    put(u32, &bytes, functions + 72 + 8, p * 2 + 80);
    put(u32, &bytes, first - 16, @backingInt(m.LC.DYLD_EXPORTS_TRIE));
    put(u32, &bytes, first - 12, 16);
    put(u32, &bytes, first - 8, p * 2 + 96);
    put(u32, &bytes, first - 4, 16);
    const info = bytes[p * 2 ..];
    put(u32, info, 32, 3);
    put(u32, info, 36, 0);
    put(u32, info, 40, 16);
    put(u16, info, 52, p);
    put(u16, info, 54, 9);
    put(u64, info, 56, p);
    put(u16, info, 70, 0);
    info[80] = 128 | (first & 127);
    info[81] = first >> 7;
    @memcpy(info[96..][0..11], &[_]u8{ 0, 1, '_', 'f', 0, 6, 3, 0, info[80], info[81], 0 });
    const auth: u64 = 0x8005234500000000;
    put(u64, &bytes, p, auth | first);
    const settings: seg.Spec = .{ .name = ".comi", .writable = false, .executable = true, .size = 32, .data_size = 8, .bindings = &.{.{ .offset = 0, .library = "@rpath/libscale.dylib", .symbol = "scale_value" }} };
    const out = try exportImage(a, &bytes, settings);
    try equal(auth | (p + first), get(u64, out, p * 2));
    try equal(0x10000000 | ((0x200000 - first - p) >> 2) << 5, get(u32, out, p + first));
    const fix = try find(out, .DYLD_CHAINED_FIXUPS, null);
    const data = out[get(u32, fix, 8)..];
    const starts = get(u32, data, 4);
    try equal(5, get(u32, data, starts));
    try equal(p * 2, get(u64, data, starts + get(u32, data, starts + 8) + 8));
    const trie = try find(out, .DYLD_EXPORTS_TRIE, null);
    const symbols = out[get(u32, trie, 8)..];
    var pos: usize = 5;
    const uleb = @import("macho_exports.zig").uleb;
    const child = try uleb(symbols, &pos);
    pos = child + 2;
    try equal(p + first, try uleb(symbols, &pos));
    info[101] = 0;
    try bad(error.InvalidBinary, exportImage(a, &bytes, settings));
    info[101] = 6;
    put(u16, info, 70, p - 4);
    try bad(error.InvalidBinary, exportImage(a, &bytes, settings));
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

    // A standalone ARM64 image can have neither linkedit nor header slack.
    put(u32, &bytes, 4, m.CPU_TYPE_ARM64);
    put(u64, &bytes, text + 104, image_base + linkedit);
    put(u64, &bytes, text + 112, page - linkedit);
    put(u32, &bytes, text + 120, linkedit);
    const rebuilt = try exportImage(arena.allocator(), bytes[0..page], .{ .name = ".comi", .size = 16, .executable = true, .writable = false });
    try equal(0xc3, rebuilt[16384 + linkedit + 152]);
    try equal(image_base + 32768, get(u64, try find(rebuilt, .SEGMENT_64, ".comi"), 24));
}

test "Mach-O · 通用映像扩容后移动后续切片，保留 x86_64 字节和对齐" {
    const patch = @import("arm_patch.zig");
    const kuna = @import("kuna.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = std.Io.Dir.cwd();
    const arm = try cwd.readFileAlloc(io, fixtures ++ "c-arm64-apple-stripped", a, .limited(65536));
    const intel = try cwd.readFileAlloc(io, fixtures ++ "c-x86_64-apple-stripped", a, .limited(65536));
    const origin = 0x4000;
    const next = 0x14000;
    const fat = try a.alloc(u8, next + intel.len);
    @memset(fat, 0);
    const header = [_]u32{ 0xcafebabe, 2, m.CPU_TYPE_ARM64, 0, origin, @intCast(arm.len), 14, m.CPU_TYPE_X86_64, 3, next, @intCast(intel.len), 14 };
    for (header, 0..) |value, i| std.mem.writeInt(u32, fat[i * 4 ..][0..4], value, .big);
    @memcpy(fat[origin..][0..arm.len], arm);
    @memcpy(fat[next..], intel);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "universal", .data = fat });
    const path = try tmp.dir.realPathFileAlloc(io, "universal", a);
    const output = try std.mem.concat(a, u8, &.{ path, ".out" });
    const stamp = try kuna.Stamp.read(io, path);
    const src: patch.Source = .{ .path = path, .stamp = stamp, .digest = try kuna.fingerprint(io, path, stamp), .slice = .arm64 };
    const job = try patch.Job.prepare(a, io, src, 0x100000560, "mov w0, 7", .{ .original = &.{get(u32, arm, 0x560)}, .words = &.{0x528000e0}, .name = ".comi", .force_rebuild = true });
    defer job.destroy();
    try job.finish();
    try equal(origin + 0x560, job.draft.?.offset);
    const copy = try patch.Job.save(a, io, src, &.{job.draft.?}, output, null);
    defer copy.destroy();
    try copy.finish();
    const result = try tmp.dir.readFileAlloc(io, "universal.out", a, .limited(256 * 1024));
    const intel_start = std.mem.readInt(u32, result[36..40], .big);
    try expect(intel_start > next and intel_start % 16384 == 0);
    try same(u8, intel, result[intel_start..][0..intel.len]);
    const slice = result[origin..][0..std.mem.readInt(u32, result[20..24], .big)];
    try equal(0x4560, get(u64, try find(slice, .MAIN, null), 8));
    try equal(0x528000e0, get(u32, slice, 0x10000));
    try equal(get(u64, arm, 0x8000) + 0x4000, get(u64, slice, 0xc000));
    try bad(error.MissingCommand, find(slice, .CODE_SIGNATURE, null));
    const idx = try @import("byte_scan.zig").mapped(a, io, output, .arm64);
    defer idx.deinit();
    try equal(origin + 0x4560, try patch.fileOffset(&idx, 0x100004560, result.len));
    std.mem.writeInt(u32, fat[28..32], m.CPU_TYPE_ARM64, .big);
    try tmp.dir.writeFile(io, .{ .sub_path = "ambiguous", .data = fat });
    const file = try tmp.dir.openFile(io, "ambiguous", .{});
    defer file.close(io);
    try bad(error.AmbiguousMapping, seg.checkCode(io, file, fat.len));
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
