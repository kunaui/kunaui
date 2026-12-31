const std = @import("std");
const ui = @import("nanoui").ui;
const workspace = @import("workspace.zig");
const W = workspace.Workspace;
const C = ui.Context;
const v = @import("style.zig");
const auto = @import("auto_analysis.zig");
const loader = @import("il2cpp_load.zig");
const Job = @import("project.zig").Job;
const Mode = @FieldType(Job, "mode");
const Kind = enum { foreground, analysis, metadata, comparison, ai, database };

pub fn eta(seconds: u64, current: usize, total: usize) ?u64 {
    if (seconds == 0 or current == 0 or total <= current) return null;
    const remaining = total - current;
    return (std.math.mul(u64, seconds, remaining) catch std.math.maxInt(u64)) / current;
}

const Timer = struct {
    since: ?f64 = null,
    seconds: u64 = 0,

    fn tick(t: *Timer, now: f64, active: bool) void {
        if (t.since) |start| t.seconds = @intFromFloat(@max(0, now - start));
        if (active and t.since == null) t.* = .{ .since = now };
        if (!active) t.since = null;
    }
};

const Index = struct {
    path: ui.TextBuffer = .{},
    error_text: ui.TextBuffer = .{},
    pub fn start(s: *Index, path: []const u8) void {
        s.path.set(path);
        s.error_text.clear();
    }
    pub fn fail(s: *Index, message: []const u8) void {
        s.error_text.set(message);
    }
};

const Database = struct {
    path: ui.TextBuffer = .{},
    mode: ?Mode = null,
    failure: ?anyerror = null,
    pub fn record(s: *Database, job: *const Job, failure: ?anyerror) void {
        s.mode = job.mode;
        s.path.set(job.resolved orelse job.path);
        s.failure = failure;
    }
};

pub const State = struct {
    origin: ?workspace.Dialog = null,
    details: bool = false,
    index: Index = .{},
    database: Database = .{},
    timers: std.EnumArray(Kind, Timer) = .initFill(.{}),
    rss: ?usize = null,
    sample_at: f64 = 0,

    pub fn reset(s: *State) void {
        s.index.path.deinit();
        s.index.error_text.deinit();
        s.database.path.deinit();
        s.* = .{};
    }

    // 暂存原对话框，保留输入、比较基线和筛选位置。
    pub fn open(s: *State, w: *W) void {
        if (w.dialog) |d| switch (d) {
            .il2cpp, .il2cpp_diff, .il2cpp_diagnostics => {},
            .relink, .discard => if (w.database == null) return,
            else => return,
        };
        s.origin = w.dialog;
        s.details = false;
        s.sample_at = 0;
        w.menu = null;
        w.dialog = .tasks;
    }

    pub fn restore(s: *State, w: *W) void {
        w.dialog = s.origin;
        s.origin = null;
        s.details = false;
    }

    pub fn tick(s: *State, w: *const W, c: *C) void {
        s.timers.getPtr(.foreground).tick(c.time, w.busy() and w.loading != .functions);
        s.timers.getPtr(.analysis).tick(c.time, w.auto.running or w.loading == .functions);
        s.timers.getPtr(.metadata).tick(c.time, w.il2cpp.job != null);
        s.timers.getPtr(.comparison).tick(c.time, w.il2cpp_reports.job != null or readingMethod(w));
        s.timers.getPtr(.ai).tick(c.time, w.chat.job != null or w.chat.queue.running);
        s.timers.getPtr(.database).tick(c.time, w.database != null);
        if (w.dialog == .tasks and @import("builtin").os.tag == .linux) {
            if (c.time >= s.sample_at) {
                s.rss = resident(w.engine.io);
                s.sample_at = c.time + 1;
            }
            c.frameIn(1);
        }
    }
};

fn resident(io: std.Io) ?usize {
    if (@import("builtin").os.tag != .linux) return null;
    var buf: [512]u8 = undefined;
    const data = std.Io.Dir.cwd().readFile(io, "/proc/self/statm", &buf) catch return null;
    var parts = std.mem.tokenizeScalar(u8, data, ' ');
    _ = parts.next();
    const pages = std.fmt.parseInt(usize, parts.next() orelse return null, 10) catch return null;
    return pages * std.heap.pageSize() / (1024 * 1024);
}

fn readingMethod(w: *const W) bool {
    const engines = w.il2cpp_reports.method.engines;
    return engines[0] != null or engines[1] != null;
}

pub fn badge(w: *W, c: *C) void {
    const tag = ui.div(c).row().itemsCenter().gap(6).px(5).h(28).rounded(5).hover(v.hover).control().tooltip(w.keys.tip(c, "任务中心", .tasks), .{});
    defer tag.end();
    v.text(c, if (w.auto.running) w.auto.progress(c) else "任务中心", 12, if (w.auto.running) v.gold else v.muted);
    if (w.auto.failed() > 0) v.text(c, c.print("{d} 项失败", .{w.auto.failed()}), 12, v.red) else if (w.auto.paused) v.text(c, "已暂停", 12, v.gold);
    if (tag.clicked()) w.openDialog(.tasks);
}

const Card = struct {
    title: []const u8,
    detail: []const u8,
    status: []const u8,
    color: ui.Color,
    action: ?[]const u8 = null,
    secondary: ?[]const u8 = null,
    link: bool = true,
    progress: ?f32 = null,
};
const Action = enum { none, open, primary, secondary };
fn card(w: *W, c: *C, kind: Kind, item: Card) Action {
    ui.key(c, @tagName(kind));
    const box = ui.div(c).column().wFull().px(12).py(10).gap(6).rounded(9).bg(v.elevated);
    defer box.end();
    const link = ui.div(c).column().wFull().gap(5).rounded(5);
    if (item.link) _ = link.hover(v.hover).control();
    const header = ui.div(c).row().wFull().itemsCenter().gap(7);
    ui.div(c).size(7, 7).roundedFull().bg(item.color).end();
    ui.text(c, item.title, .{ .size = 14, .weight = .semibold, .color = v.ink });
    v.space(c);
    const timer = w.tasks.timers.get(kind);
    if (timer.since != null or timer.seconds > 0) v.mono(c, c.print("{d}:{d:0>2}", .{ timer.seconds / 60, timer.seconds % 60 }), 12, v.muted);
    v.text(c, item.status, 12, item.color);
    if (item.link) ui.icon(c, "chevron.right", .{ .size = 12, .color = v.faint });
    header.end();
    const detail = ui.div(c).row().wFull().clip().tooltip(item.detail, .{});
    ui.text(c, std.mem.sliceTo(item.detail, '\n'), .{ .size = 12, .color = v.muted, .truncate = .ellipsis });
    detail.end();
    link.end();
    if (item.progress) |fraction| {
        const track = ui.div(c).row().wFull().h(4).rounded(2).bg(v.border);
        if (track.interaction().rect) |rect| ui.div(c).w(rect.w * fraction).hFull().rounded(2).bg(item.color).end();
        track.end();
    }
    if (item.action) |action| {
        const buttons = ui.div(c).row().wFull().itemsCenter().gap(6);
        defer buttons.end();
        if (v.button(c, "", action, "", false)) return .primary;
        if (item.secondary) |other| if (v.button(c, "", other, "", false)) return .secondary;
    }
    return if (item.link and link.clicked()) .open else .none;
}

fn foreground(w: *W, c: *C) void {
    if (!w.busy() or w.loading == .functions) return;
    const name: []const u8 = switch (w.loading.?) {
        .assembly => "反汇编",
        .functions => unreachable,
        else => |kind| for (auto.stages) |stage| {
            if (stage.kind == kind) break stage.name;
        } else unreachable,
    };
    const direct = w.tasks.origin == null and w.types.batch == null and !w.bounds.running;
    const action = card(w, c, .foreground, .{
        .title = "Kuna 前台分析",
        .detail = if (w.loading.?.global()) name else c.print("{s} · 0x{x}", .{ name, w.current.address }),
        .status = "分析中",
        .color = v.gold,
        .action = if (direct) "取消分析" else null,
    });
    if (action == .primary) w.cancel();
    if (action == .open) w.dismiss(c);
}

fn analysis(w: *W, c: *C) void {
    const index = &w.tasks.index;
    if (index.path.text().len > 0) {
        const running = w.loading == .functions;
        const failure = index.error_text.text();
        const action = card(w, c, .analysis, .{
            .title = "Kuna 函数索引",
            .detail = if (failure.len > 0) failure else std.fs.path.basename(index.path.text()),
            .status = if (running) "读取中" else if (failure.len != 0) "失败" else "已取消",
            .color = if (failure.len != 0) v.red else v.gold,
            .action = if (running) "取消索引" else if (w.database == null and w.tasks.origin == null) "重试索引" else null,
            .link = w.tasks.origin == null,
        });
        if (action == .primary) {
            if (running) return w.cancel();
            const path = c.alloc().dupe(u8, index.path.text()) catch @panic("OOM");
            w.dismiss(c);
            w.open(path);
        } else if (action == .open) w.dismiss(c);
        return;
    }
    if (w.inventory == null) return;
    const q = &w.auto;
    const total = auto.stages.len;
    const n = q.completedCount(w);
    const failed = q.failed();
    const available = w.functions().len > 0;
    const ready = w.database == null and available;
    const detail = if (!available) "暂无函数，可按 P 创建函数。" else blk: {
        for (q.errors) |err| if (err) |msg| break :blk c.print("{s}", .{msg});
        const base = c.print("{d}/{d} 阶段 · 剩余 {d} · {s}", .{ n, total, total - n, if (q.running) auto.stages[q.index].name else w.book.name(w.functions()[q.entry]) });
        if (failed > 0) break :blk c.print("失败 {d} 项 · 可重试 · {s}", .{ failed, base });
        if (n == total) break :blk c.print("全部阶段已完成 · {s}", .{base});
        if (q.paused) break :blk c.print("任务已暂停，可继续 · {s}", .{base});
        break :blk base;
    };
    const result = card(w, c, .analysis, .{
        .title = "Kuna 自动分析",
        .detail = detail,
        .status = if (!available) "无函数" else if (q.running) "分析中" else if (failed > 0) "部分失败" else if (q.paused) "已暂停" else if (n == total) "全部完成" else "等待中",
        .color = if (failed > 0) v.red else if (n == total) v.mint else v.gold,
        .action = if (!ready or n == total) null else if (q.running) "暂停分析" else if (failed > 0) "重试失败项" else if (q.paused) "继续分析" else "暂停分析",
        .progress = if (available) @as(f32, @floatFromInt(n)) / total else null,
        .link = ready and w.tasks.origin == null,
    });
    if (result == .open) w.tasks.details = true;
    if (result == .primary) {
        if (q.running or (!q.paused and failed == 0)) return q.pause(w);
        if (failed > 0) q.retryFailed(w) else q.continueAnalysis(w);
        w.tasks.details = w.tasks.origin == null;
    }
}

fn unity(w: *W, c: *C, compare: bool) void {
    const il = &w.il2cpp;
    const r = &w.il2cpp_reports;
    const m = &r.method;
    const method = compare and m.pair != null;
    const origin = w.tasks.origin;
    const job = if (compare) r.job else il.job;
    const problem = if (method) m.problem orelse "" else if (compare) r.problem else if (il.metadata == null) il.error_text else "";
    const busy = job != null or (method and readingMethod(w));
    const stopped = if (job) |j| j.cancelled.load(.acquire) else false;
    const ready = if (method) m.prepared else if (compare) r.diff_report != null else il.metadata != null;
    const title = if (method) "方法代码比较" else if (compare) "IL2CPP 版本差异" else "IL2CPP 元数据";
    const detail = if (job) |j| c.print("{s} · {d}% · {s}", .{ loader.stageLabel(j), j.percent(), std.fs.path.basename(j.path) }) else if (problem.len != 0) problem else if (method) m.pair.?.title else if (compare) blk: {
        if (r.diff_report) |report| break :blk c.print("{d} 项变化 · {d} 个配对方法", .{ report.rows.len, report.method_pairs.len });
        break :blk if (il.metadata == null) "请先加载元数据" else "选择对比版本";
    } else if (il.metadata) |data| c.print("v{d} · {d} 类型 · {d} 方法", .{ data.version, data.classes.len, data.methods.len }) else "选择 global-metadata.dat";
    const can_open = (origin == null or (if (compare) origin == .il2cpp_diff else origin == .il2cpp or origin == .il2cpp_diagnostics)) and w.database == null and w.loading != .functions and (!compare or il.metadata != null);
    const retry = problem.len != 0 and !ready and can_open and (if (compare) origin == .il2cpp_diff else origin == .il2cpp);
    const cancelled = std.mem.startsWith(u8, problem, "已取消");
    const result = card(w, c, if (compare) .comparison else .metadata, .{
        .title = title,
        .detail = detail,
        .status = if (stopped) "取消中" else if (busy) "处理中" else if (cancelled) "已取消" else if (problem.len > 0) "失败" else if (ready) "已完成" else "未启动",
        .color = if (busy or cancelled) v.gold else if (problem.len > 0) v.red else if (ready) v.mint else v.muted,
        .action = if (stopped) null else if (busy) (if (compare) "取消比较" else "取消加载") else if (retry) (if (compare) "重新比较" else "重新解析") else null,
        .progress = if (job) |j| @as(f32, @floatFromInt(j.percent())) / 100 else null,
        .link = can_open,
    });
    if (result == .open) {
        w.dismiss(c);
        if (origin == null) w.openDialog(if (compare) .il2cpp_diff else .il2cpp);
    } else if (result == .primary) {
        if (job) |j| return j.cancel();
        if (method) return if (busy) m.stop(w) else m.start(w);
        if (compare) return r.start(w, c);
        il.load(w, w.input.text()) catch {
            il.error_text = "无法开始解析，请检查路径。";
        };
    }
}

fn agent(w: *W, c: *C) void {
    const chat = &w.chat;
    const q = &chat.queue;
    const active = chat.job != null;
    const waiting = q.len -| @as(usize, @intFromBool(q.active != null));
    const turn = if (chat.count != 0) &chat.turns[chat.count - 1] else null;
    const problem = if (turn) |t| t.problem else null;
    const detail = if (active) c.print("{s} · 等待 {d} 项", .{ if (chat.run) |run| @import("chat_queue.zig").phase(w, c, run) else "正在生成", waiting }) else problem orelse q.notice orelse if (q.len > 0) c.print("{d} 项等待 · {s}", .{ waiting, q.model }) else if (turn != null) "查看最近的回答" else "暂无排队任务";
    const control: ?[]const u8 = if (q.len == 0) null else if (q.running) "暂停队列" else if (w.tasks.origin != null or w.database != null or w.loading == .functions) null else if (q.notice != null) "重试任务" else "开始队列";
    const result = card(w, c, .ai, .{
        .title = "AI 分析队列",
        .detail = detail,
        .status = if (chat.stopping) "停止中" else if (active) "生成中" else if (q.running) "排队中" else if (q.len != 0) "已暂停" else if (problem != null) "未完成" else if (turn != null) "已完成" else "空闲",
        .color = if (active or q.len > 0) v.gold else if (problem != null) v.red else if (turn != null) v.mint else v.muted,
        .action = if (chat.stopping) null else if (active) "停止生成" else control,
        .secondary = if (active and q.running) control else null,
        .link = w.inventory != null and w.tasks.origin == null and w.database == null and w.loading != .functions,
    });
    switch (result) {
        .open => {
            w.dismiss(c);
            if (!chat.visible) chat.toggle(c);
            chat.queue.visible = q.len != 0;
            if (q.visible and chat.ready()) chat.settings = false;
        },
        .primary => {
            if (active) return chat.stop();
            chat.configure();
            if (!q.running and (chat.settings or chat.archive.visible or chat.target_editor.visible or chat.confirm_rewind or chat.rewinding)) {
                w.dismiss(c);
                if (!chat.visible) chat.toggle(c);
                return;
            }
            const retry = q.notice != null;
            q.toggle(c);
            if (retry) q.dispatch(w, c);
        },
        .secondary => q.toggle(c),
        .none => {},
    }
}

fn database(w: *W, c: *C) void {
    const last = &w.tasks.database;
    const job = w.database;
    const mode = if (job) |j| j.mode else last.mode;
    const path = if (job) |j| j.path else last.path.text();
    const phase = if (job) |j| j.progress.phase.load(.acquire) else null;
    const failure = if (job == null) last.failure else null;
    const title: []const u8 = if (mode) |op| switch (op) {
        .load => "打开数据库",
        .save => "保存数据库",
        .relink => "关联原文件",
        .autosave => "自动保存草稿",
    } else "项目数据库";
    const name = std.fs.path.basename(path);
    const progress = if (job) |j| blk: {
        const total = j.progress.total.load(.acquire);
        const current = j.progress.completed.load(.acquire);
        break :blk if (total == 0) null else @as(f32, @floatFromInt(@min(current, total))) / @as(f32, @floatFromInt(total));
    } else null;
    const detail = if (failure) |err| c.print("{s} · {s}", .{ name, if (err == error.Cancelled) "操作已取消" else @errorName(err) }) else if (job) |j| blk: {
        const total = j.progress.total.load(.acquire);
        const current = j.progress.completed.load(.acquire);
        const stage = switch (j.progress.stage.load(.acquire)) {
            .validating => "校验",
            .staging => "复制基础库",
            .scanning => "扫描记录",
            .encoding => "编码",
            .committing => "提交",
            .reading => "读取",
        };
        const left = if (phase == .working) eta(w.tasks.timers.get(.database).seconds, current, total) else null;
        if (total == 0) break :blk c.print("{s} · {s}", .{ stage, name });
        if (left) |seconds| break :blk c.print("{s} · {d}/{d} 项 · 预计剩余 {d}:{d:0>2} · {s}", .{ stage, current, total, seconds / 60, seconds % 60, name });
        break :blk c.print("{s} · {d}/{d} 项 · {s}", .{ stage, current, total, name });
    } else if (mode != null) name else if (w.inventory != null) "保存当前工作区" else "打开数据库或恢复草稿";
    const can_retry = w.tasks.origin == null and w.loading == null and job == null;
    const cancelled = if (failure) |err| err == error.Cancelled else false;
    const result = card(w, c, .database, .{
        .title = title,
        .detail = detail,
        .status = if (phase) |p| switch (p) {
            .working => "处理中",
            .committing => "提交中",
            .cancelled => "取消中",
        } else if (cancelled) "已取消" else if (failure != null) "失败" else if (w.offline) "离线" else if (mode != null) "已完成" else "空闲",
        .color = if (job != null or cancelled) v.gold else if (failure != null) v.red else if (mode != null) v.mint else v.muted,
        .progress = progress,
        .action = if (phase == .working) "取消操作" else if (can_retry and failure != null) "重试操作" else null,
        .link = can_retry or w.tasks.origin == .discard or w.tasks.origin == .relink,
    });
    if (result == .primary and job != null) {
        _ = job.?.progress.cancel();
        return;
    }
    if (result == .none) return;
    w.dismiss(c);
    if (w.dialog != null) return;
    if (failure != null) switch (mode.?) {
        .load => return w.open(path),
        .save, .relink => {
            w.openDialog(if (mode == .save) .save else .relink);
            w.input.set(path);
            return;
        },
        .autosave => {
            w.recovery.due = c.time;
            return;
        },
    };
    w.openDialog(if (w.inventory == null or mode == .autosave) .recovery else if (w.offline) .relink else if (mode == null) .save else .overview);
}

pub fn view(w: *W, c: *C) void {
    if (w.tasks.details) {
        if (v.button(c, "chevron.left", "全部任务", "", false)) {
            w.tasks.details = false;
            return;
        }
        return auto.view(w, c);
    }
    const top = ui.div(c).row().wFull().gap(8).itemsCenter();
    const running = @as(usize, @intFromBool(w.loading != null)) + @intFromBool(w.il2cpp.job != null) + @intFromBool(w.il2cpp_reports.job != null or readingMethod(w)) + @intFromBool(w.chat.job != null) + @intFromBool(w.database != null);
    v.text(c, if (running > 0) c.print("{d} 项运行中", .{running}) else "当前没有后台任务", 13, if (running > 0) v.gold else v.muted);
    v.space(c);
    if (w.tasks.rss) |rss| v.mono(c, c.print("RSS {d} MiB", .{rss}), 12, v.muted);
    top.end();
    @import("view_cache.zig").controls(w, c);
    const list = ui.div(c).column().wFull().grow().gap(8).scrollY();
    defer list.end();
    foreground(w, c);
    if (w.dialog != .tasks) return;
    analysis(w, c);
    if (w.dialog != .tasks) return;
    if (w.database != null or w.tasks.database.failure != null) database(w, c);
    if (w.dialog != .tasks) return;
    unity(w, c, false);
    if (w.dialog != .tasks) return;
    unity(w, c, true);
    if (w.dialog != .tasks) return;
    agent(w, c);
    if (w.dialog == .tasks and w.database == null and w.tasks.database.failure == null) database(w, c);
}
