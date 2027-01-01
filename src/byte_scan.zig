const std = @import("std");
const kuna = @import("kuna.zig");
const W = @import("workspace.zig").Workspace;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const limit = 4096;
pub const Scope = enum { mapped, cached };

// 每一位表示一个可接受当前字节的模式位置。
pub const Pattern = struct {
    table: [256]u64 = @splat(0),
    len: usize = 0,

    pub fn parse(input: []const u8) !Pattern {
        var p: Pattern = .{};
        var any = false;
        var parts = std.mem.tokenizeAny(u8, input, " \t\r\n");
        while (parts.next()) |token| {
            const digits = if (std.ascii.startsWithIgnoreCase(token, "0x")) token[2..] else token;
            const pairs = if (std.mem.eql(u8, digits, "?")) "??" else digits;
            if (pairs.len == 0 or pairs.len % 2 != 0) return error.IncompleteByte;
            var i: usize = 0;
            while (i < pairs.len) : (i += 2) {
                if (p.len == 64) return error.PatternTooLong;
                var mask: u8 = 0;
                var value: u8 = 0;
                for (pairs[i..][0..2]) |ch| {
                    mask <<= 4;
                    value <<= 4;
                    if (ch == '?') continue;
                    mask |= 15;
                    value |= std.fmt.charToDigit(ch, 16) catch return error.InvalidDigit;
                }
                any = any or mask != 0;
                const bit = @as(u64, 1) << @intCast(p.len);
                if (mask == 255) {
                    p.table[value] |= bit;
                } else {
                    for (&p.table, 0..) |*accept, byte| {
                        if (byte & mask == value) accept.* |= bit;
                    }
                }
                p.len += 1;
            }
        }
        if (p.len == 0) return error.EmptyPattern;
        if (!any) return error.OnlyWildcards;
        return p;
    }
};

const Range = struct {
    name: []const u8,
    address: u64,
    size: u64,
    offset: u64,
    owner: ?u64 = null,
    hex: []const u8 = "",

    fn less(_: void, a: Range, b: Range) bool {
        return if (a.address == b.address) a.size > b.size else a.address < b.address;
    }
};

pub const Index = std.json.Parsed([]const Range);

pub fn mapped(a: Allocator, io: Io, path: []const u8, slice: ?@import("macho_slice.zig").Arch) !Index {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const exe = if (@import("builtin").is_test) @import("config").worker else buf[0..try std.process.executablePath(io, &buf)];
    const argv = [_][]const u8{ exe, "--kuna-worker", "gui-ranges", path };
    const result = try @import("worker_process.zig").run(a, io, &argv, 16 * 1024 * 1024, 16384, 60, slice);
    defer a.free(result.stdout);
    defer a.free(result.stderr);
    if (!result.term.success()) return error.NoMappedRanges;
    return std.json.parseFromSlice([]const Range, a, result.stdout, .{ .allocate = .alloc_always });
}

pub const Hit = struct {
    address: u64,
    bytes: [16]u8 = @splat(0),
    range: usize,

    fn less(_: void, a: Hit, b: Hit) bool {
        return a.address < b.address;
    }
};

// 工作线程只访问已固定的只读快照，释放页面前取消并等待。
pub const Job = struct {
    arena: std.heap.ArenaAllocator,
    io: Io,
    task: ?Io.Future(anyerror!void) = null,
    ready: std.atomic.Value(bool) = .init(false),
    stop: std.atomic.Value(bool) = .init(false),
    pattern: Pattern,
    scope: Scope,
    ranges: []const Range = &.{},
    index: ?Index = null,
    hits: std.ArrayList(Hit) = .empty,
    seen: std.AutoHashMapUnmanaged(u64, void) = .empty,
    truncated: bool = false,

    pub fn start(w: *W, scope: Scope, pattern: Pattern) !*Job {
        const a = w.engine.gpa;
        const job = try a.create(Job);
        job.* = .{ .arena = .init(a), .io = w.engine.io, .scope = scope, .pattern = pattern };
        errdefer job.destroy();
        if (scope == .cached) {
            var pages: std.ArrayList(Range) = .empty;
            var it = w.pages.ofKind(.hex);
            while (it.next()) |ptr| {
                const p = ptr.*;
                if (p.count() == 0) continue;
                try pages.append(job.arena.allocator(), .{ .address = p.start, .size = p.count(), .name = "缓存", .offset = 0, .owner = p.request.address, .hex = p.hex });
            }
            std.mem.sort(Range, pages.items, {}, Range.less);
            job.ranges = pages.items;
        } else if (w.bytes.index) |index| job.ranges = index.value;
        job.task = try job.io.concurrent(run, .{ job, w.inventory.?.request });
        return job;
    }

    pub fn destroy(job: *Job) void {
        if (job.task) |*task| {
            job.stop.store(true, .release);
            task.cancel(job.io) catch {};
        }
        const a = job.arena.child_allocator;
        if (job.index) |index| index.deinit();
        job.arena.deinit();
        a.destroy(job);
    }

    pub fn finish(job: *Job) !void {
        defer job.task = null;
        try job.task.?.await(job.io);
    }

    fn run(job: *Job, req: kuna.Request) anyerror!void {
        defer job.ready.store(true, .release);
        var file: ?Io.File = null;
        defer if (file) |f| f.close(job.io);
        if (job.scope == .mapped) {
            if (!std.meta.eql(try kuna.Stamp.read(job.io, req.path), req.stamp.?)) return error.SourceChanged;
            if (job.ranges.len == 0) {
                job.index = try mapped(job.arena.child_allocator, job.io, req.path, req.slice);
                job.ranges = job.index.?.value;
            }
            if (job.ranges.len == 0) return error.NoMappedRanges;
            file = try Io.Dir.cwd().openFile(job.io, req.path, .{});
        } else if (job.ranges.len == 0) return error.NoCachedBytes;
        for (job.ranges, 0..) |r, i| {
            if (r.size < job.pattern.len) continue;
            try job.scan(i, file);
            if (job.truncated) break;
        }
        if (file != null and !std.meta.eql(try kuna.Stamp.read(job.io, req.path), req.stamp.?)) return error.SourceChanged;
        std.mem.sort(Hit, job.hits.items, {}, Hit.less);
    }

    // 分块时保留前缀状态，换节后清零。环形缓冲只保留命中预览。
    fn scan(job: *Job, idx: usize, file: ?Io.File) !void {
        const r = job.ranges[idx];
        var buf: [64 * 1024]u8 = undefined;
        var tail: [64]u8 = undefined;
        var state: u64 = 0;
        const last = @as(u64, 1) << @intCast(job.pattern.len - 1);
        var pos: usize = 0;
        while (pos < r.size) {
            if (job.stop.load(.acquire)) return error.Canceled;
            const n: usize = @intCast(@min(buf.len, r.size - pos));
            const bytes = buf[0..n];
            if (r.owner != null) {
                _ = try std.fmt.hexToBytes(bytes, r.hex[pos * 2 ..][0 .. n * 2]);
            } else if (try file.?.readPositionalAll(job.io, bytes, r.offset + pos) != n) return error.SourceChanged;
            for (bytes) |b| {
                tail[pos % tail.len] = b;
                pos += 1;
                state = ((state << 1) | 1) & job.pattern.table[b];
                if (state & last == 0) continue;
                const first = pos - job.pattern.len;
                const addr = r.address + first;
                const a = job.arena.allocator();
                if ((try job.seen.getOrPut(a, addr)).found_existing) continue;
                if (job.hits.items.len == limit) {
                    job.truncated = true;
                    return;
                }
                var hit: Hit = .{ .address = addr, .range = idx };
                for (hit.bytes[0..@min(hit.bytes.len, job.pattern.len)], 0..) |*ch, j| ch.* = tail[(first + j) % tail.len];
                try job.hits.append(a, hit);
            }
        }
    }
};

test "字节搜索跨读取块保留 64 字节模式、重叠去重和分段边界" {
    const a = std.testing.allocator;
    const size = 65536 + 33;
    const hex = try a.alloc(u8, size * 2);
    defer a.free(hex);
    @memset(hex, '0');
    @memset(hex[hex.len - 130 ..], 'a');
    const full: [128]u8 = @splat('A');
    const r: Range = .{ .name = "cache", .address = 0x1000, .size = size, .offset = 0, .hex = hex, .owner = 0x1000 };
    const small: Range = .{ .name = "second", .address = 0x1000 + size, .size = 1, .offset = 0, .hex = "aa", .owner = 0x1000 + size };
    var j = Job{ .arena = .init(a), .io = std.testing.io, .pattern = try Pattern.parse(&full), .scope = .cached, .ranges = &.{ r, r, small } };
    defer j.arena.deinit();
    try j.scan(0, null);
    try j.scan(1, null);
    try j.scan(2, null);
    try std.testing.expect(j.hits.items.len == 2);
    try std.testing.expect(j.hits.items[0].address == 0x1000 + size - 65 and j.hits.items[1].address == 0x1000 + size - 64);
    try std.testing.expectEqualSlices(u8, &@as([16]u8, @splat(0xaa)), &j.hits.items[0].bytes);
    j.pattern = try Pattern.parse("00 00");
    j.hits.clearRetainingCapacity();
    j.seen.clearRetainingCapacity();
    try j.scan(0, null);
    try std.testing.expect(j.hits.items.len == limit and j.truncated and j.hits.items[limit - 1].address == 0x1000 + limit - 1);
}
