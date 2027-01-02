const std = @import("std");
const kuna = @import("kuna.zig");
const arm = @import("arm_patch.zig");
const regions = @import("arm_region.zig");
const worker = @import("worker_process.zig");
const W = @import("workspace.zig").Workspace;
const A = std.mem.Allocator;

// Both the source page and the patch set can be replaced during navigation.
pub const Origin = struct { generation: usize, revision: u64 };

fn belongs(p: arm.Entry, raw: *const kuna.Snapshot, size: u64) bool {
    if (p.region) |r| if (r.method) |method| return method.owner == raw.request.address;
    return (p.address >= raw.request.address and p.address - raw.request.address < size) or raw.sourceLinks(p.address).len != 0;
}

fn extent(w: *const W, raw: *const kuna.Snapshot) u64 {
    const addr = raw.request.address;
    if (raw.request.extent) |size| return size;
    if (w.current.address == addr) if (w.symbol()) |f| return @max(4, f.size);
    for (w.functions()) |f| if (f.address == addr) return @max(4, f.size);
    return @max(4, raw.request.size);
}

pub fn affected(w: *const W, raw: *const kuna.Snapshot) bool {
    const size = extent(w, raw);
    for (w.arm_edit.patches.rows.items) |p| if (belongs(p, raw, size)) return true;
    return false;
}

pub const Input = struct {
    storage: std.heap.ArenaAllocator,
    source: arm.Source,
    entries: []arm.Entry,
    expanded: bool,

    pub fn capture(gpa: A, w: *const W, raw: *const kuna.Snapshot) !Input {
        var storage = std.heap.ArenaAllocator.init(gpa);
        errdefer storage.deinit();
        const a = storage.allocator();
        const size = extent(w, raw);
        const rows = w.arm_edit.patches.rows.items;
        const expanded = for (rows) |p| {
            if (p.region) |r| if (r.moved() and belongs(p, raw, size)) break true;
        } else false;
        var entries: std.ArrayList(arm.Entry) = .empty;
        for (rows) |p| {
            if (!expanded and !belongs(p, raw, size)) continue;
            try entries.append(a, try p.clone(a));
        }
        var src = arm.Source.from(w.inventory.?) orelse return error.SourceUnavailable;
        src.path = try a.dupe(u8, src.path);
        return .{ .storage = storage, .source = src, .entries = entries.items, .expanded = expanded };
    }

    pub fn analyze(input: Input, scratch: A, io: std.Io, snap: *kuna.Snapshot, library: @import("source.zig").Declarations) !std.process.RunResult {
        var arena = std.heap.ArenaAllocator.init(scratch);
        defer arena.deinit();
        const a = arena.allocator();
        var req = snap.request;
        if (!input.expanded) {
            // Kuna applies these strict assertions to the loaded image before lifting.
            var extra: std.ArrayList([]const u8) = .empty;
            for (input.entries) |p| {
                const directive = if (p.region) |r| blk: {
                    const placed = try r.placed(a, p.address, 0, 0);
                    const bytes = std.mem.sliceAsBytes(placed.site[0..r.original.len]);
                    break :blk try std.fmt.allocPrint(a, "bytes 0x{x} {x}", .{ p.address, bytes });
                } else try std.fmt.allocPrint(a, "bytes 0x{x} {x}", .{ p.address, &p.after });
                try extra.appendSlice(a, &.{ "--assert", directive });
            }
            return worker.analyzeWithArgs(scratch, io, req, library, extra.items);
        }

        // An overlay cannot create mappings. Use the exporter's verified layout
        // for the full patch set, then remove the private analysis image.
        var id: [16]u8 = undefined;
        io.random(&id);
        const dir = try @import("desktop_paths.zig").file(a, .cache, "analysis");
        const cwd = std.Io.Dir.cwd();
        _ = try cwd.createDirPathStatus(io, dir, if (@import("builtin").os.tag == .windows) .default_dir else .fromMode(0o700));
        const path = try std.fs.path.join(a, &.{ dir, try std.fmt.allocPrint(a, "{x}.bin", .{&id}) });
        var job: arm.Job = .{ .a = scratch, .io = io, .src = input.source, .batch = input.entries, .addition = try regions.addition(input.entries) };
        try job.copy(path);
        defer cwd.deleteFile(io, path) catch {};
        req.path = path;
        req.address += job.shift;
        snap.patch_shift = job.shift;
        for (input.entries) |p| {
            const r = p.region orelse continue;
            if (!r.whole() or !r.moved() or r.method.?.owner != snap.request.address) continue;
            // The original entry is just a trampoline. Lift the implementation.
            req.address = job.segment_address + r.delta;
            req.extent = r.words.len * 4;
            break;
        }
        return worker.analyze(scratch, io, req, library);
    }
};
