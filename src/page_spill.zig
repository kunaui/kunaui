const std = @import("std");
const db = @import("database.zig");
const pages = @import("page_cache.zig");
const Snapshot = @import("kuna.zig").Snapshot;
const A = std.mem.Allocator;
const Io = std.Io;

const Written = struct { source: db.Source, ref: db.Ref };

// 每次只编码一页，后台不接触工作区和哈希表。
const Job = struct {
    page: *Snapshot,
    key: pages.Key,
    source: ?db.Source,
    io: Io,
    ready: std.atomic.Value(bool) = .init(false),
    task: ?Io.Future(anyerror!Written) = null,

    fn run(job: *Job) anyerror!Written {
        defer job.ready.store(true, .release);
        const a = job.page.arena.child_allocator;
        const payload = try job.page.encode(a);
        defer a.free(payload);
        const source = job.source orelse try db.Source.temporary();
        errdefer if (job.source == null) source.close();
        return .{ .source = source, .ref = try source.spill(.{
            .kind = @tagName(job.key.kind),
            .address = job.key.address,
            .payload = payload,
        }) };
    }
};

pub const State = struct {
    queue: std.ArrayList(pages.Key) = .empty,
    source: ?db.Source = null,
    job: ?Job = null,
    failure: ?anyerror = null,
    failed_key: ?pages.Key = null,
    count: usize = 0,
    bytes: usize = 0,

    pub fn deinit(self: *State, a: A) void {
        if (self.job) |*job| {
            if (job.task.?.await(job.io)) |result| self.source = result.source else |_| {}
            job.page.destroy();
        }
        if (self.source) |source| source.close();
        self.queue.deinit(a);
        self.* = .{};
    }

    pub fn enqueue(self: *State, a: A, key: pages.Key) !void {
        if (!key.kind.global()) try self.queue.append(a, key);
    }

    pub fn retry(self: *State, a: A) void {
        const key = self.failed_key orelse return;
        self.queue.append(a, key) catch @panic("OOM");
        self.failed_key = null;
        self.failure = null;
    }

    fn advance(self: *State, cache: *pages.Cache, io: Io) !void {
        if (self.job) |*job| {
            if (!job.ready.load(.acquire)) return;
            defer self.job = null;
            defer job.page.destroy();
            const result = try job.task.?.await(job.io);
            self.source = result.source;
            // 分析结果已被新版本替换时丢弃迟到的写入。
            if (cache.attachTemporary(job.key, job.page, result.ref)) {
                self.count += 1;
                self.bytes += result.ref.size;
            }
        }
        while (self.queue.pop()) |key| {
            const p = cache.unbacked(key) orelse continue;
            if (p.request.edits.len != 0) continue;
            self.job = .{ .key = key, .page = p, .source = self.source, .io = io };
            errdefer self.job = null;
            self.job.?.task = try io.concurrent(Job.run, .{&self.job.?});
            p.retain();
            return;
        }
    }

    pub fn tick(self: *State, w: anytype, c: anytype) void {
        if (self.failure != null or w.database != null or w.loading == .functions) return;
        const attempted = if (self.job) |job| job.key else null;
        self.advance(&w.pages, w.engine.io) catch |err| {
            self.failed_key = attempted;
            self.failure = err;
            w.output.add(w, true, "临时缓存写入失败，分析页已保留在内存 · {s}", .{@errorName(err)});
            return;
        };
        if (self.job != null) c.frameIn(0.03);
    }
};
