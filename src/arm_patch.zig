const std = @import("std");
const kuna = @import("kuna.zig");
const scan = @import("byte_scan.zig");
const segment = @import("segment.zig");
const assembler = @import("arm_assemble.zig");
const regions = @import("arm_region.zig");
const method = @import("method_compile.zig");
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
    region: ?regions.Region = null,
    listing: []const u8 = "",
    landing_branch: ?u32 = null,

    pub fn size(e: Entry) u64 {
        return if (e.region) |r| r.original.len * 4 else 4;
    }

    pub fn clone(e: Entry, a: Allocator) !Entry {
        var copy = e;
        copy.text = try a.dupe(u8, e.text);
        errdefer a.free(copy.text);
        copy.listing = try a.dupe(u8, e.listing);
        errdefer a.free(copy.listing);
        if (e.region) |r| copy.region = try r.clone(a);
        return copy;
    }

    pub fn deinit(e: Entry, a: Allocator) void {
        a.free(e.text);
        a.free(e.listing);
        if (e.region) |r| r.deinit(a);
    }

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
    draft: ?Entry = null,
    request: ?method.Request = null,
    compiler_error: method.Diagnostic = .{},
    assembly: ?[]const u8 = null,
    batch: []Entry = &.{},
    addition: ?segment.Spec = null,
    segment_address: u64 = 0,
    segment_offset: u64 = 0,
    data_address: u64 = 0,
    data_offset: u64 = 0,
    placement: ?regions.Placement = null,
    adapted: bool = false,
    opaque_types: usize = 0,
    text_padding: bool = false,
    shift: u64 = 0,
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

    pub fn compileMethod(a: Allocator, io: Io, src: Source, request: method.Request) !*Job {
        const job = try a.create(Job);
        job.* = .{ .a = a, .io = io, .src = src };
        errdefer job.destroy();
        job.request = try request.clone(a);
        job.task = try io.concurrent(run, .{job});
        return job;
    }

    fn compile(job: *Job, input: method.Request) !void {
        var request = input;
        var arena = std.heap.ArenaAllocator.init(job.a);
        defer arena.deinit();
        if (request.ios) {
            const file = try Io.Dir.cwd().openFile(job.io, job.src.path, .{});
            defer file.close(job.io);
            request.arm64e = try segment.authenticated(job.io, file);
            if (request.arm64e) {
                const symbols = try arena.allocator().dupe(method.Symbol, request.symbols);
                try @import("method_auth.zig").resolve(arena.allocator(), job.io, file, job.src.stamp.size, symbols);
                request.symbols = symbols;
            }
        }
        const result = try method.compile(arena.allocator(), job.io, request, &job.compiler_error);
        if (job.stop.load(.acquire)) return error.Canceled;
        job.adapted = result.adapted;
        job.opaque_types = result.opaque_types;
        const moved = request.force_rebuild or result.words.len > request.original.len or result.pool.len != 0 or result.data.len != 0 or regions.landing(request.original) != null;
        const region: regions.Region = .{
            .original = if (moved and regions.landing(request.original) == null) request.original[0..@min(1, request.original.len)] else request.original,
            .words = result.words,
            .calls = result.calls,
            .pool = result.pool,
            .data = result.data,
            .data_delta = if (result.data.len != 0) request.data_delta else 0,
            .imports = result.imports,
            .pointers = result.pointers,
            .tls = result.tls,
            .arm64e = request.arm64e,
            .force_rebuild = request.force_rebuild,
            .refs = result.refs,
            .method = .{ .owner = request.owner, .code = request.code, .whole = true },
            .name = if (moved) request.name else "",
            .delta = if (moved) request.delta else 0,
        };
        try region.validate(request.address);
        const entry: Entry = .{ .address = request.address, .offset = 0, .before = regions.bytes(request.original[0]), .after = undefined, .text = "ARM64 method", .region = region };
        job.draft = try entry.clone(job.a);
        job.assembly = try job.a.dupe(u8, result.assembly);
    }

    pub fn prepare(a: Allocator, io: Io, src: Source, address: u64, text: []const u8, region: regions.Region) !*Job {
        try region.validate(address);
        if (text.len == 0 or text.len > assembler.max_input) return error.InstructionTooLong;
        const job = try a.create(Job);
        job.* = .{ .a = a, .io = io, .src = src };
        errdefer job.destroy();
        const entry: Entry = .{ .address = address, .offset = 0, .before = regions.bytes(region.original[0]), .after = undefined, .text = text, .region = region };
        job.draft = try entry.clone(a);
        job.task = try io.concurrent(run, .{job});
        return job;
    }

    pub fn save(a: Allocator, io: Io, src: Source, patches: []const Entry, path: []const u8, addition: ?segment.Spec) !*Job {
        if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null or @import("project.zig").isDatabase(path)) return error.InvalidDestination;
        if (std.mem.eql(u8, src.path, path)) return error.PathAlreadyExists;
        try regions.checkSlots(a, patches);
        const code = try regions.addition(patches);
        if (code != null and addition != null) return error.SegmentConflict;
        const extra = code orelse addition;
        if (extra) |spec| try spec.validate() else if (patches.len == 0) return error.NoChange;
        const job = try a.create(Job);
        job.* = .{ .a = a, .io = io, .src = src };
        errdefer job.destroy();
        job.batch = try a.dupe(Entry, patches);
        if (extra) |spec| job.addition = .{ .name = try a.dupe(u8, spec.name), .size = spec.size, .writable = spec.writable, .executable = spec.executable, .data_size = spec.data_size, .force_rebuild = spec.force_rebuild };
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
        if (job.draft) |entry| entry.deinit(job.a);
        if (job.request) |request| request.deinit(job.a);
        if (job.assembly) |assembly| job.a.free(assembly);
        if (job.placement) |p| job.a.free(p.body);
        if (job.addition) |spec| job.a.free(spec.name);
        job.a.free(job.batch);
        job.a.destroy(job);
    }

    fn run(job: *Job) anyerror!void {
        defer job.ready.store(true, .release);
        const io = job.io;
        const src = job.src;
        if (job.destination) |path| return job.copy(path);
        if (job.request) |request| try job.compile(request);
        if (job.draft) |*entry| {
            try src.check(io);
            const file = try Io.Dir.cwd().openFile(io, src.path, .{});
            defer file.close(io);
            try segment.checkCode(io, file, src.stamp.size);
            const index = try scan.mapped(job.a, io, src.path, src.slice);
            defer index.deinit();
            entry.offset = try fileOffset(&index, entry.address, src.stamp.size);
            const r = entry.region.?;
            var arena = std.heap.ArenaAllocator.init(job.a);
            defer arena.deinit();
            const layout = if (r.moved()) try job.layoutFor(arena.allocator(), file, r.spec(), &.{entry.*}) else null;
            if (layout) |plan| {
                job.text_padding = plan.text_padding;
                job.shift = plan.shift;
                job.segment_address = plan.address;
                job.segment_offset = plan.offset;
            }
            if (layout) |p| {
                job.data_address = p.data_address;
                job.data_offset = p.data_offset;
            }
            job.placement = try place(job.a, r, entry.address, layout);
            entry.after = regions.bytes(job.placement.?.site[0]);
            try job.verifyEntry(file, &index, entry.*, layout);
            if (r.whole() and !r.moved()) {
                const words = job.placement.?.site[0..r.words.len];
                if (try method.disassemble(arena.allocator(), io, words)) |lines| entry.listing = try job.a.dupe(u8, lines);
            } else if (r.whole() and regions.landing(r.original) != null) {
                entry.landing_branch = job.placement.?.site[1];
            }
            return src.check(io);
        }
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

    // ARM64 branches, ADR and ADRP are invariant under a uniform page slide.
    // Resolve them in database coordinates, including references into the image.
    fn place(a: Allocator, r: regions.Region, address: u64, layout: ?segment.Plan) !regions.Placement {
        const p = layout orelse return r.placed(a, address, 0, 0);
        return r.placed(a, address, p.address - p.shift, p.data_address -| p.shift);
    }

    fn verifyEntry(job: *Job, file: Io.File, index: *const scan.Index, e: Entry, layout: ?segment.Plan) !void {
        const size = job.src.stamp.size;
        if (e.region) |r| {
            try r.validate(e.address);
            if (r.whole() and r.arm64e != try segment.authenticated(job.io, file)) return error.UnknownPointerAuth;
            for (r.calls) |call| if (!call.imported) {
                _ = try fileOffset(index, call.target, size);
            };
        }
        if (size -| e.offset < e.size()) return error.MappingChanged;
        if (layout) |plan| {
            const site = e.offset + plan.shift;
            if (e.offset < plan.origin + plan.cut) return error.MappingChanged;
            if (plan.text_padding) {
                if (e.offset < plan.offset + plan.padding_size and e.offset + e.size() > plan.offset) return error.OverlappingPatches;
                if (e.offset < plan.data_offset + plan.data_padding and e.offset + e.size() > plan.data_offset) return error.OverlappingPatches;
            } else if (site + e.size() > plan.offset) return error.OverlappingPatches;
            for (plan.writes) |edit| {
                if (site < edit.offset + edit.bytes.len and site + e.size() > edit.offset) return error.OverlappingPatches;
            }
        }
        if (e.region) |r| {
            const placement = job.placement orelse try place(job.a, r, e.address, layout);
            defer if (job.placement == null) job.a.free(placement.body);
            if ((!r.moved() and !std.mem.eql(u8, &e.after, &regions.bytes(placement.site[0]))) or !std.mem.eql(u8, &e.before, &regions.bytes(r.original[0]))) return error.MappingChanged;
            for (r.original, 0..) |word, i| {
                const off = e.offset + i * 4;
                if (off != try fileOffset(index, e.address + i * 4, size)) return error.MappingChanged;
                try verify(file, job.io, off, regions.bytes(word));
            }
        } else {
            if (e.offset != try fileOffset(index, e.address, size)) return error.MappingChanged;
            if (std.mem.eql(u8, &e.before, &e.after)) return error.NoChange;
            try verify(file, job.io, e.offset, e.before);
        }
    }

    fn layoutFor(job: *Job, a: Allocator, file: Io.File, spec: segment.Spec, entries: []const Entry) !segment.Plan {
        var plan_spec = spec;
        var bindings: std.ArrayList(segment.Binding) = .empty;
        var pointers: std.ArrayList(@import("method_reloc.zig").Pointer) = .empty;
        for (entries) |e| {
            const r = e.region orelse continue;
            if (r.imports == 0 and r.pointers.len == 0) continue;
            const list = try @import("method_tls.zig").bindings(a, r.method.?.code, r.data_delta, r.tls);
            if (list.len != r.imports) return error.InvalidRegion;
            try bindings.appendSlice(a, list);
            for (r.pointers) |item| {
                var p = item;
                p.offset += r.data_delta;
                if (p.target.location == .binding) {
                    var b = list[p.target.value / 8];
                    b.offset = p.offset;
                    b.auth = p.auth;
                    try bindings.append(a, b);
                    continue;
                }
                p.target.value += switch (p.target.location) {
                    .pool => r.poolOffset(),
                    .code => r.delta,
                    .data => r.data_delta,
                    else => @as(u64, 0),
                };
                try pointers.append(a, p);
            }
        }
        plan_spec.bindings = bindings.items;
        plan_spec.pointers = pointers.items;
        return segment.plan(a, job.io, file, job.src.stamp.size, plan_spec);
    }

    pub fn copy(job: *Job, path: []const u8) !void {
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
        for (job.batch) |e| if (e.region != null) {
            try segment.checkCode(io, file, src.stamp.size);
            break;
        };
        const layout = if (job.addition) |spec| try job.layoutFor(arena.allocator(), file, spec, job.batch) else null;
        // 数据库中的偏移不能替代原文件映射，别名地址也可能重叠。
        const index = if (job.batch.len > 0) try scan.mapped(job.a, io, src.path, src.slice) else null;
        defer if (index) |idx| idx.deinit();
        std.mem.sort(Entry, job.batch, {}, Entry.byOffset);
        var end: u64 = 0;
        for (job.batch) |entry| {
            if (job.stop.load(.acquire)) return error.Canceled;
            try job.verifyEntry(file, &index.?, entry, layout);
            if (entry.offset < end) return error.OverlappingPatches;
            end = entry.offset + entry.size();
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
            if (layout != null and layout.?.macho) {
                const p = layout.?;
                // Leave holes for the extended header, new segments and rebuilt
                // linkedit. A universal binary's remaining slices move together.
                const cut = p.origin + p.cut;
                const start = @min(bytes.len, cut -| pos);
                const end_copy = @min(bytes.len, @min(p.source_end, p.offset - p.shift) -| pos);
                const tail = @min(bytes.len, p.source_end -| pos);
                if (start != 0) try out.file.writePositionalAll(io, bytes[0..start], pos);
                if (start < end_copy) try out.file.writePositionalAll(io, bytes[start..end_copy], pos + start + p.shift);
                if (tail < bytes.len) try out.file.writePositionalAll(io, bytes[tail..], pos + tail + p.tail_shift);
            } else try out.file.writeStreamingAll(io, bytes);
            pos += bytes.len;
        }
        var digest: kuna.Digest = undefined;
        hash.final(&digest);
        if (!std.mem.eql(u8, &digest, &src.digest)) return error.SourceChanged;
        try src.check(io);
        if (layout) |plan| {
            job.text_padding = plan.text_padding;
            job.shift = plan.shift;
            job.segment_address = plan.address;
            job.segment_offset = plan.offset;
            job.data_address = plan.data_address;
            job.data_offset = plan.data_offset;
            try out.file.setLength(io, plan.file_size);
            // 其他格式可能复用原文件内的空闲空间。
            var at = if (plan.text_padding or plan.macho) src.stamp.size else plan.offset;
            const limit = @min(src.stamp.size, if (plan.data_offset != 0) plan.data_offset + job.addition.?.data_size else at + job.addition.?.size);
            if (at < limit) @memset(&buf, 0);
            while (at < limit) {
                const len = @min(buf.len, limit - at);
                try out.file.writePositionalAll(io, buf[0..len], at);
                at += len;
            }
        }
        for (job.batch) |entry| {
            if (entry.region) |r| {
                const placement = try place(job.a, r, entry.address, layout);
                defer job.a.free(placement.body);
                try placement.write(out.file, io, entry.offset + job.shift, job.segment_offset, job.data_offset, r);
            } else try out.file.writePositionalAll(io, &entry.after, entry.offset + job.shift);
        }
        // Write loader fixups after raw data so chained pointers survive export.
        if (layout) |plan| for (plan.writes) |edit| try out.file.writePositionalAll(io, edit.bytes, edit.offset);
        try out.file.sync(io);
        if (job.stop.load(.acquire)) return error.Canceled;
        try out.link(io);
    }
};
