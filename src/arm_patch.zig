const std = @import("std");
const kuna = @import("kuna.zig");
const scan = @import("byte_scan.zig");
const segment = @import("segment.zig");
const assembler = @import("arm_assemble.zig");
const Bytes = assembler.Bytes;
const Io = std.Io;
const Allocator = std.mem.Allocator;

// 与十六进制搜索共用加载器映射，偏移已包含通用 Mach-O 的切片基址。
pub fn fileOffset(index: *const scan.Index, address: u64, size: u64) !u64 {
    if (address % 4 != 0) return error.UnalignedTarget;
    var found: ?u64 = null;
    for (index.value) |range| {
        if (address < range.address or range.size -| (address - range.address) < 4) continue;
        if (size -| range.offset < range.size) return error.UnmappedInstruction;
        const offset = range.offset + (address - range.address);
        if (found != null and found.? != offset) return error.AmbiguousMapping;
        found = offset;
    }
    return found orelse error.UnmappedInstruction;
}

pub const Source = struct {
    path: []const u8,
    stamp: kuna.Stamp,
    digest: kuna.Digest,
    slice: ?@import("macho_slice.zig").Arch = null,

    pub fn from(inv: *const kuna.Snapshot) ?Source {
        return .{ .path = inv.request.path, .stamp = inv.request.stamp orelse return null, .digest = inv.digest orelse return null, .slice = inv.request.slice };
    }

    fn check(src: Source, io: Io) !void {
        if (!std.meta.eql(src.stamp, try kuna.Stamp.read(io, src.path))) return error.SourceChanged;
    }
};

fn verify(file: Io.File, io: Io, offset: u64, before: Bytes) !void {
    var old: Bytes = undefined;
    if (try file.readPositionalAll(io, &old, offset) != old.len or !std.mem.eql(u8, &old, &before)) return error.SourceChanged;
}

pub const Original = struct { address: u64, before: Bytes };

pub const Entry = struct {
    address: u64,
    offset: u64,
    before: Bytes,
    after: Bytes,
    text: []const u8,

    fn byOffset(_: void, a: Entry, b: Entry) bool {
        return a.offset < b.offset;
    }
};

pub const Preview = struct {
    offset: u64,
    after: Bytes,
};

pub const Job = struct {
    io: Io,
    a: Allocator,
    src: Source,
    original: Original = undefined,
    batch: []Entry = &.{},
    addition: ?segment.Spec = null,
    segment_address: u64 = 0,
    segment_offset: u64 = 0,
    destination: ?[]const u8 = null,
    input: [assembler.max_input]u8 = undefined,
    len: usize = 0,
    offset: ?u64 = null,
    after: Bytes = undefined,
    diagnostic: assembler.Diagnostic = .{},
    index: ?scan.Index = null,
    ready: std.atomic.Value(bool) = .init(false),
    stop: std.atomic.Value(bool) = .init(false),
    task: ?Io.Future(anyerror!void) = null,

    // 原文件路径属于 inventory，在清理工作区之前一定先回收任务。
    pub fn preview(a: Allocator, io: Io, src: Source, original: Original, input: []const u8, index: ?scan.Index) !*Job {
        if (input.len > assembler.max_input) return error.InstructionTooLong;
        const job = try a.create(Job);
        job.* = .{ .a = a, .io = io, .src = src, .original = original, .len = input.len };
        errdefer job.destroy();
        @memcpy(job.input[0..input.len], input);
        if (index) |idx| job.offset = try fileOffset(&idx, original.address, src.stamp.size);
        job.task = try io.concurrent(run, .{job});
        return job;
    }

    pub fn save(a: Allocator, io: Io, src: Source, patches: []const Entry, path: []const u8, addition: ?segment.Spec) !*Job {
        if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null or @import("project.zig").isDatabase(path)) return error.InvalidDestination;
        if (std.mem.eql(u8, src.path, path)) return error.PathAlreadyExists;
        if (addition) |spec| try spec.validate() else if (patches.len == 0) return error.NoChange;
        const job = try a.create(Job);
        job.* = .{ .a = a, .io = io, .src = src };
        errdefer job.destroy();
        job.batch = try a.dupe(Entry, patches);
        if (addition) |spec| job.addition = .{ .name = try a.dupe(u8, spec.name), .size = spec.size, .writable = spec.writable };
        job.destination = try a.dupe(u8, path);
        job.task = try io.concurrent(run, .{job});
        return job;
    }

    pub fn finish(job: *Job) !void {
        defer job.task = null;
        try job.task.?.await(job.io);
    }

    pub fn destroy(job: *Job) void {
        if (job.task) |*task| {
            job.stop.store(true, .release);
            task.cancel(job.io) catch {};
        }
        if (job.index) |index| index.deinit();
        if (job.destination) |path| job.a.free(path);
        if (job.addition) |spec| job.a.free(spec.name);
        job.a.free(job.batch);
        job.a.destroy(job);
    }

    fn run(job: *Job) anyerror!void {
        defer job.ready.store(true, .release);
        const io = job.io;
        const src = job.src;
        if (job.destination) |path| return job.copy(path);
        job.after = try assembler.assemble(job.a, io, job.input[0..job.len], job.original.address, &job.diagnostic);
        if (job.offset == null) {
            try src.check(io);
            job.index = try scan.mapped(job.a, io, src.path, src.slice);
            job.offset = try fileOffset(&job.index.?, job.original.address, src.stamp.size);
        }
        try src.check(io);
        const file = try Io.Dir.cwd().openFile(io, src.path, .{});
        defer file.close(io);
        try verify(file, io, job.offset.?, job.original.before);
    }

    fn copy(job: *Job, path: []const u8) !void {
        const io = job.io;
        const src = job.src;
        try src.check(io);
        const cwd = Io.Dir.cwd();
        const file = try cwd.openFile(io, src.path, .{});
        defer file.close(io);
        if (cwd.statFile(io, path, .{ .follow_symlinks = false })) |_| {
            return error.PathAlreadyExists;
        } else |err| if (err != error.FileNotFound) return err;
        var arena = std.heap.ArenaAllocator.init(job.a);
        defer arena.deinit();
        const layout = if (job.addition) |spec| try segment.plan(arena.allocator(), io, file, src.stamp.size, spec) else null;
        // 数据库中的偏移不能替代原文件映射，别名地址也可能重叠。
        const index = if (job.batch.len > 0) try scan.mapped(job.a, io, src.path, src.slice) else null;
        defer if (index) |idx| idx.deinit();
        std.mem.sort(Entry, job.batch, {}, Entry.byOffset);
        var end: u64 = 0;
        for (job.batch) |entry| {
            if (job.stop.load(.acquire)) return error.Canceled;
            if (entry.offset != try fileOffset(&index.?, entry.address, src.stamp.size)) return error.MappingChanged;
            if (entry.offset < end) return error.OverlappingPatches;
            if (layout) |plan| {
                if (entry.offset + 4 > plan.offset) return error.OverlappingPatches;
                for (plan.writes) |edit| {
                    if (entry.offset < edit.offset + edit.bytes.len and entry.offset + 4 > edit.offset) return error.OverlappingPatches;
                }
            }
            if (std.mem.eql(u8, &entry.before, &entry.after)) return error.NoChange;
            try verify(file, io, entry.offset, entry.before);
            end = entry.offset + 4;
        }
        const permissions: Io.File.Permissions = if (@import("builtin").os.tag == .windows)
            .default_file
        else
            .fromMode(((try file.stat(io)).permissions.toMode() & 0o777) | 0o400);
        var out = try cwd.createFileAtomic(io, path, .{ .permissions = permissions });
        defer out.deinit(io);
        // 边复制边核对原始指纹。临时文件只在校验通过后改写，并以排他方式发布。
        var hash = std.crypto.hash.Blake3.init(.{});
        var buf: [64 * 1024]u8 = undefined;
        var pos: u64 = 0;
        while (pos < src.stamp.size) {
            if (job.stop.load(.acquire)) return error.Canceled;
            const bytes = buf[0..@intCast(@min(buf.len, src.stamp.size - pos))];
            if (try file.readPositionalAll(io, bytes, pos) != bytes.len) return error.SourceChanged;
            hash.update(bytes);
            try out.file.writeStreamingAll(io, bytes);
            pos += bytes.len;
        }
        var digest: kuna.Digest = undefined;
        hash.final(&digest);
        if (!std.mem.eql(u8, &digest, &src.digest)) return error.SourceChanged;
        try src.check(io);
        if (layout) |plan| {
            job.segment_address = plan.address;
            job.segment_offset = plan.offset;
            try out.file.setLength(io, plan.file_size);
            // Mach-O 的新段可能复用原链接信息区域，扩展区由系统补零。
            var at = plan.offset;
            const limit = @min(src.stamp.size, at + job.addition.?.size);
            if (at < limit) @memset(&buf, 0);
            while (at < limit) {
                const len = @min(buf.len, limit - at);
                try out.file.writePositionalAll(io, buf[0..len], at);
                at += len;
            }
            for (plan.writes) |edit| try out.file.writePositionalAll(io, edit.bytes, edit.offset);
        }
        for (job.batch) |entry| try out.file.writePositionalAll(io, &entry.after, entry.offset);
        try out.file.sync(io);
        if (job.stop.load(.acquire)) return error.Canceled;
        try out.link(io);
    }
};
