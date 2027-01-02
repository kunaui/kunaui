const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const v = @import("style.zig");
const structs = @import("il2cpp_structs.zig");
const Context = @import("il2cpp_types.zig").Context;
const Abi = @import("type_layout.zig").Abi;
const Snapshot = @import("kuna.zig").Snapshot;

// 原生页可在解析期间被替换。元数据由浏览器持有，销毁前等待此任务退出。
const Job = struct {
    page: *Snapshot,
    io: std.Io,
    gpa: std.mem.Allocator,
    task: ?std.Io.Future(anyerror!structs.Catalog) = null,
    cancelled: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),

    fn run(job: *Job, ctx: Context, abi: Abi) anyerror!structs.Catalog {
        defer job.done.store(true, .release);
        return structs.generate(job.gpa, ctx, abi, &job.cancelled);
    }

    fn start(w: *W, page: *Snapshot, ctx: Context) !*Job {
        const abi = @import("field_link.zig").targetAbi(w) orelse return error.UnknownLayout;
        const job = try w.engine.gpa.create(Job);
        errdefer w.engine.gpa.destroy(job);
        job.* = .{ .page = page, .io = w.engine.io, .gpa = w.engine.gpa };
        job.task = try job.io.concurrent(run, .{ job, ctx, abi });
        page.retain();
        return job;
    }

    fn finish(job: *Job) !structs.Catalog {
        defer job.gpa.destroy(job);
        defer job.page.destroy();
        return job.task.?.await(job.io);
    }
};

pub const State = struct {
    job: ?*Job = null,
    generation: ?usize = null,
    message: []const u8 = "",

    pub fn deinit(s: *State) void {
        if (s.job) |job| {
            const a = job.gpa;
            job.cancelled.store(true, .release);
            var result = job.finish() catch return;
            result.deinit(a);
        }
    }

    pub fn sync(s: *State, w: *W, c: *ui.Context) void {
        if (s.job) |job| {
            if (!job.done.load(.acquire)) return c.frameIn(0.05);
            // 引擎和保存任务借用旧类型库。已打开的编辑器也要保留原选择。
            if (w.loading != null or w.database != null or w.dialog == .structures or w.dialog == .retype or w.dialog == .pointer_guess or w.dialog == .find) return;
            const current = w.cached(.object) == job.page;
            s.job = null;
            var next = job.finish() catch |err| return s.failure(w, err);
            if (!current) {
                next.deinit(w.engine.gpa);
                c.changed = true;
                return;
            }
            const old = &w.types.managed;
            if (next.text.len == 0) {
                next.deinit(w.engine.gpa);
                return s.failure(w, error.UnknownLayout);
            }
            if (old.layout_hash == next.layout_hash and std.mem.eql(u8, old.text, next.text) and old.data.eql(next.data)) {
                old.skipped = next.skipped;
                next.deinit(w.engine.gpa);
                return;
            }
            if (w.cached(.strings)) |page| {
                if (page.native_strings) |native| page.strings = native;
            }
            old.deinit(w.engine.gpa);
            old.* = next;
            w.types.sequence +%= 1;
            w.types.committed = w.types.sequence;
            w.book.dirty = true;
            w.book.revision +%= 1;
            w.recovery.changed();
            w.saved = false;
            @import("strings.zig").syncManaged(w);
            w.load();
            w.output.add(w, false, "IL2CPP · 已添加 {d} 个结构体 · 跳过 {d} 个布局 · {d} 个原型 · {d} 个数据引用", .{ old.definitions.count(), old.skipped, old.data.prototypes.len, old.data.usages.len });
            return;
        }
        const ctx = w.il2cpp.context(w) orelse return;
        const page = w.cached(.object).?;
        if (s.generation == page.generation) return;
        s.generation = page.generation;
        s.message = "";
        s.job = Job.start(w, page, ctx) catch |err| return s.failure(w, err);
        c.frameIn(0.05);
    }

    fn failure(s: *State, w: *W, err: anyerror) void {
        s.message = "无法生成结构体，请检查目标架构与字段布局。";
        w.output.add(w, true, "IL2CPP · 结构体导入失败 · {s}", .{@errorName(err)});
    }

    pub fn view(s: *const State, w: *W, c: *ui.Context) void {
        if (s.message.len != 0) return ui.text(c, s.message, .{ .size = 12, .wrap = true, .color = v.gold });
        if (s.job != null) return v.text(c, "正在生成 IL2CPP 结构体…", 12, v.muted);
        if (!w.il2cpp.typed) return;
        const lib = &w.types.managed;
        ui.text(c, c.print("结构体 {d} · 跳过 {d} · 原型 {d} · 数据引用 {d}", .{ lib.definitions.count(), lib.skipped, lib.data.prototypes.len, lib.data.usages.len }), .{ .size = 12, .wrap = true, .color = if (lib.skipped > 0) v.gold else v.mint });
    }
};
