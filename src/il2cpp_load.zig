const std = @import("std");
const meta = @import("il2cpp_metadata.zig");
const diff = @import("il2cpp_diff.zig");
const native = @import("il2cpp_pair.zig");
const kuna = @import("kuna.zig");
const A = std.mem.Allocator;

pub const Stage = enum(u8) { reading, parsing, indexing, linking, done, cancelled };
pub const Owned = struct { arena: std.heap.ArenaAllocator, metadata: meta.Metadata, path: []const u8, indices: []usize };

const ui = @import("nanoui").ui;
const v = @import("style.zig");

pub const Job = struct {
    gpa: A,
    arena: std.heap.ArenaAllocator,
    io: std.Io,
    path: []const u8,
    task: ?std.Io.Future(anyerror!void) = null,
    done: std.atomic.Value(bool) = .init(false),
    cancelled: std.atomic.Value(bool) = .init(false),
    progress: std.atomic.Value(u8) = .init(0),
    stage: std.atomic.Value(Stage) = .init(.reading),
    failure: ?anyerror = null,
    metadata: ?meta.Metadata = null,
    indices: []usize = &.{},
    baseline: ?meta.Metadata = null,
    sources: ?native.Input = null,
    comparison: ?diff.Report = null,

    pub fn start(gpa: A, io: std.Io, path: []const u8) !*Job {
        return launch(gpa, io, path, null, null);
    }

    // 比较期间借用当前元数据，工作区暂缓重绑地址。
    pub fn launch(gpa: A, io: std.Io, path: []const u8, baseline: ?meta.Metadata, input: ?native.Input) !*Job {
        const job = try gpa.create(Job);
        job.* = .{ .gpa = gpa, .arena = .init(gpa), .io = io, .path = "", .baseline = baseline };
        errdefer job.destroy();
        job.path = try job.arena.allocator().dupe(u8, path);
        if (input) |src| {
            const a = job.arena.allocator();
            job.sources = .{ .current = try a.dupe(u8, src.current), .other = try a.dupe(u8, src.other), .cached = src.cached };
            if (src.cached) |page| page.retain();
        }
        job.task = try io.concurrent(run, .{job});
        return job;
    }
    fn checkpoint(job: *Job, stage: Stage, value: u8) !void {
        if (job.cancelled.load(.acquire)) {
            job.stage.store(.cancelled, .release);
            return error.Cancelled;
        }
        job.stage.store(stage, .release);
        job.progress.store(value, .release);
    }
    fn run(job: *Job) anyerror!void {
        defer job.done.store(true, .release);
        job.runImpl() catch |err| {
            job.failure = err;
            if (err == error.Cancelled) job.stage.store(.cancelled, .release);
        };
    }
    fn runImpl(job: *Job) anyerror!void {
        const a = job.arena.allocator();
        try job.checkpoint(.reading, 4);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(job.io, job.path, a, .limited(512 * 1024 * 1024));
        try job.checkpoint(.parsing, 12);
        const data = try meta.parseCancelable(a, bytes, &job.cancelled, &job.progress);
        if (job.sources) |src| {
            try job.checkpoint(.linking, 83);
            const page = src.cached orelse kuna.Snapshot.readObject(job.gpa, job.io, src.current) catch return error.CurrentNative;
            defer if (src.cached == null) page.destroy();
            try job.checkpoint(.linking, 88);
            const same = std.mem.eql(u8, src.current, src.other) and src.cached == null;
            const other = if (same) page else kuna.Snapshot.readObject(job.gpa, job.io, src.other) catch return error.OtherNative;
            defer if (!same) other.destroy();
            try job.checkpoint(.linking, 92);
            const pair = try native.Pair.init(a, job.gpa, job.baseline.?, data, &page.object.?, &other.object.?, src.cached != null, &job.cancelled);
            try job.checkpoint(.indexing, 96);
            job.comparison = try diff.compareNative(job.gpa, &pair, &job.cancelled);
            return job.checkpoint(.done, 100);
        }
        try job.checkpoint(.indexing, 86);
        if (job.baseline) |left| {
            job.comparison = try diff.compare(job.gpa, left, data, &job.cancelled);
            return job.checkpoint(.done, 100);
        }
        job.metadata = data;
        job.indices = try a.alloc(usize, @max(data.images.len, data.classes.len, data.literals.len));
        for (job.indices, 0..) |*index, i| {
            if (job.cancelled.load(.acquire)) return error.Cancelled;
            index.* = i;
            if ((i & 0x3ff) == 0) {
                const value = 86 + @as(u8, @intCast(@min(@as(usize, 12), i * 12 / @max(job.indices.len, 1))));
                job.progress.store(value, .release);
            }
        }
        try job.checkpoint(.linking, 99);
        job.stage.store(.done, .release);
        job.progress.store(100, .release);
    }
    pub fn cancel(job: *Job) void {
        job.cancelled.store(true, .release);
        if (job.sources != null) if (job.task) |*task| task.cancel(job.io) catch {};
    }
    pub fn isBusy(job: *const Job) bool {
        return !job.done.load(.acquire);
    }
    pub fn percent(job: *const Job) u8 {
        return job.progress.load(.acquire);
    }
    pub fn currentStage(job: *const Job) Stage {
        return job.stage.load(.acquire);
    }
    pub fn finishComparison(job: *Job) !diff.Report {
        defer job.destroy();
        job.task.?.await(job.io) catch |err| return err;
        job.task = null;
        if (job.cancelled.load(.acquire)) return error.Cancelled;
        if (job.failure) |err| return err;
        const report = job.comparison.?;
        job.comparison = null;
        return report;
    }
    pub fn finish(job: *Job) !Owned {
        job.task.?.await(job.io) catch {};
        if (job.cancelled.load(.acquire)) job.failure = error.Cancelled;
        if (job.failure) |err| {
            const gpa = job.gpa;
            job.arena.deinit();
            gpa.destroy(job);
            return err;
        }
        const data = job.metadata orelse {
            const gpa = job.gpa;
            job.arena.deinit();
            gpa.destroy(job);
            return error.InvalidMetadata;
        };
        const owned: Owned = .{ .arena = job.arena, .metadata = data, .path = job.path, .indices = job.indices };
        const gpa = job.gpa;
        job.arena = undefined;
        gpa.destroy(job);
        return owned;
    }
    pub fn destroy(job: *Job) void {
        if (job.isBusy()) job.cancel();
        if (job.task) |*task| task.await(job.io) catch {};
        if (job.comparison) |*report| report.deinit();
        if (job.sources) |src| if (src.cached) |page| page.destroy();
        job.arena.deinit();
        job.gpa.destroy(job);
    }
};

pub fn viewProgress(job: *Job, c: *ui.Context) bool {
    const title = ui.div(c).row().wFull().itemsCenter().gap(8);
    v.text(c, if (job.sources != null) "正在联合比较 IL2CPP 版本" else if (job.baseline != null) "正在比较 IL2CPP 元数据" else "正在加载 IL2CPP 元数据", 14, v.ink);
    v.space(c);
    v.mono(c, c.print("{d}%", .{job.percent()}), 13, v.gold);
    title.end();
    const track = ui.div(c).row().wFull().h(6).rounded(3).bg(v.border);
    const width = if (track.interaction().rect) |rect| rect.w else 0;
    ui.div(c).w(width * @as(f32, @floatFromInt(job.percent())) / 100.0).hFull().rounded(3).bg(v.accent).end();
    track.end();
    const row = ui.div(c).row().wFull().itemsCenter().gap(8);
    v.text(c, stageLabel(job), 12, v.muted);
    v.space(c);
    const clicked = v.button(c, "xmark", if (job.baseline != null) "取消比较" else "取消加载", "Esc", false);
    row.end();
    return clicked;
}

pub fn stageLabel(job: *const Job) []const u8 {
    if (job.cancelled.load(.acquire)) return "正在取消";
    return switch (job.currentStage()) {
        .reading => "读取文件",
        .parsing => "解析表结构",
        .indexing => if (job.baseline != null) "匹配类型与成员" else "建立索引",
        .linking => if (job.sources == null) "整理关联" else if (job.percent() < 88) "读取当前原生文件" else if (job.percent() < 92) "读取对比原生文件" else "核对方法与字段布局",
        .done => "已完成",
        .cancelled => "已取消",
    };
}
