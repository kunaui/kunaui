const std = @import("std");
const ui = @import("nanoui").ui;
const v = @import("style.zig");
const chat = @import("chat.zig");
const W = @import("workspace.zig").Workspace;
const Set = @import("chat_targets.zig").Set;
const A = std.mem.Allocator;
const C = ui.Context;
const limit = 6;

pub const Task = struct {
    id: u64,
    prompt: []const u8,
    scope: Set,
};

pub const SavedTask = struct {
    id: u64,
    prompt: []const u8,
    addresses: []const u64 = &.{},
    call_sites: []const u64 = &.{},

    fn validate(task: *const SavedTask) !void {
        if (task.id == 0 or task.prompt.len == 0 or task.prompt.len > 8192 or task.addresses.len == 0 or task.addresses.len > @import("chat_targets.zig").limit) return error.InvalidDatabase;
        if (task.call_sites.len != 0 and task.call_sites.len + 1 != task.addresses.len) return error.InvalidDatabase;
    }
};

pub const SavedQueue = struct {
    serial: u64 = 0,
    endpoint: []const u8 = "",
    model: []const u8 = "",
    managed: bool = false,
    tasks: []const SavedTask = &.{},

    pub fn validate(saved: *const SavedQueue) !void {
        if (saved.tasks.len > limit or saved.endpoint.len > 4096 or saved.model.len > 4096) return error.InvalidDatabase;
        var previous: u64 = 0;
        for (saved.tasks) |*task| {
            try task.validate();
            if (task.id <= previous or task.id > saved.serial) return error.InvalidDatabase;
            previous = task.id;
        }
        if (saved.tasks.len == 0 and (saved.endpoint.len != 0 or saved.model.len != 0)) return error.InvalidDatabase;
    }
};
pub const Queue = struct {
    items: [limit]Task = undefined,
    len: usize = 0,
    serial: u64 = 0,
    visible: bool = false,
    running: bool = false,
    active: ?u64 = null,
    notice: ?[]const u8 = null,
    endpoint: []const u8 = "",
    model: []const u8 = "",
    managed: bool = false,
    pub fn snapshot(q: *const Queue, a: A) !SavedQueue {
        const tasks = try a.alloc(SavedTask, q.len);
        errdefer a.free(tasks);
        for (q.items[0..q.len], tasks) |task, *saved| {
            saved.* = .{ .id = task.id, .prompt = try a.dupe(u8, task.prompt), .addresses = try a.dupe(u64, task.scope.addresses()), .call_sites = if (task.scope.sites) |sites| try a.dupe(u64, sites[0 .. task.scope.len - 1]) else &.{} };
        }
        return .{ .serial = q.serial, .endpoint = try a.dupe(u8, q.endpoint), .model = try a.dupe(u8, q.model), .managed = q.managed, .tasks = tasks };
    }
    pub fn restore(q: *Queue, a: A, saved: *const SavedQueue) !void {
        try saved.validate();
        q.clear(a);
        q.serial = saved.serial;
        q.endpoint = try a.dupe(u8, saved.endpoint);
        errdefer a.free(q.endpoint);
        q.model = try a.dupe(u8, saved.model);
        errdefer a.free(q.model);
        q.managed = saved.managed;
        for (saved.tasks, 0..) |saved_task, i| {
            var scope: Set = .{};
            @memcpy(scope.entries[0..saved_task.addresses.len], saved_task.addresses);
            scope.len = saved_task.addresses.len;
            if (saved_task.call_sites.len != 0) {
                var sites: [@import("chat_targets.zig").limit - 1]u64 = undefined;
                @memcpy(sites[0..saved_task.call_sites.len], saved_task.call_sites);
                scope.sites = sites;
            }
            q.items[i] = .{ .id = saved_task.id, .prompt = try a.dupe(u8, saved_task.prompt), .scope = scope };
            q.len += 1;
        }
        q.running = false;
        q.active = null;
        q.notice = if (q.len != 0) "已恢复分析队列，队列已暂停。请显式重试。" else null;
    }

    pub fn clear(q: *Queue, a: A) void {
        while (q.len > 0) q.remove(a, q.len - 1);
        q.running = false;
        q.active = null;
        q.notice = null;
    }

    pub fn remove(q: *Queue, a: A, index: usize) void {
        a.free(q.items[index].prompt);
        q.len -= 1;
        std.mem.copyForwards(Task, q.items[index..q.len], q.items[index + 1 .. q.len + 1]);
        if (q.len == 0) {
            a.free(q.endpoint);
            a.free(q.model);
            q.endpoint = "";
            q.model = "";
            q.running = false;
            q.active = null;
            q.notice = null;
        }
    }

    fn matches(q: *const Queue, s: *const chat.State) bool {
        return q.managed == s.route.active and std.mem.eql(u8, q.endpoint, s.endpoint()) and std.mem.eql(u8, q.model, s.modelName());
    }

    // 每项只保留问题、入口和调用点。密钥在实际发送前读取。
    pub fn enqueue(q: *Queue, w: *W) void {
        const s = &w.chat;
        if (!s.agent_mode or s.context != null or s.write_owner != null) {
            s.problem = "队列只接受只读函数分析，请先移除附件和写入授权。";
            return;
        }
        if (q.len == limit) {
            s.problem = "已有 6 个等待任务，请先执行或移除任务。";
            return;
        }
        const text = chat.trim(s.draft.text());
        if (text.len == 0 or text.len > 8192) {
            s.problem = "请输入 8 KiB 以内的分析问题。";
            return;
        }
        if (!s.ready() or s.route.blocked or (q.len != 0 and !q.matches(s))) {
            s.problem = "请先确认连接，队列中的任务须使用同一模型和服务。";
            return;
        }
        var scope = s.targets;
        if (scope.len == 0) {
            if (w.symbol()) |f| scope.add(f.address) catch unreachable;
        }
        if (scope.len == 0 or !scope.valid(w)) {
            s.problem = "请先选择有效的函数入口。";
            return;
        }
        const a = w.engine.gpa;
        if (q.len == 0) {
            q.endpoint = a.dupe(u8, s.endpoint()) catch @panic("OOM");
            q.model = a.dupe(u8, s.modelName()) catch @panic("OOM");
            q.managed = s.route.active;
        }
        q.serial += 1;
        q.items[q.len] = .{ .id = q.serial, .prompt = a.dupe(u8, text) catch @panic("OOM"), .scope = scope };
        q.len += 1;
        s.targets = .{};
        s.problem = null;
        s.draft.clear();
        s.draft.focus();
    }

    pub fn toggle(q: *Queue, c: *C) void {
        q.running = !q.running;
        q.notice = null;
        if (q.running) q.visible = false;
        c.changed = true;
    }

    pub fn pause(q: *Queue, msg: []const u8) void {
        q.running = false;
        if (q.len > 0) q.notice = msg;
    }

    pub fn dispatch(q: *Queue, w: *W, c: *C) void {
        const s = &w.chat;
        if (!q.running or q.len == 0 or s.settings or s.confirm_rewind or s.rewinding or s.archive.visible or s.archive.pending != null or s.target_editor.visible) return;
        if (w.busy() or w.database != null or w.menu != null or s.job != null or (w.dialog != null and w.dialog != .tasks)) return;
        const key = s.route.refresh(w, c, true);
        if (!q.matches(s) or !s.ready() or s.route.blocked or (s.route.active and key == null)) return q.pause("模型或连接已变化，未发送任务。请恢复原连接后再开始。");
        const task = &q.items[0];
        if (!task.scope.valid(w)) return q.pause("函数入口已失效，请移除该任务后继续。");
        s.start(w, task.prompt, key, task) catch return q.pause("启动失败，任务已保留。请检查连接后重试。");
        q.active = task.id;
        c.changed = true;
    }

    pub fn finish(q: *Queue, a: A, id: ?u64, success: bool) void {
        const task_id = id orelse return;
        if (q.active != task_id) return;
        q.active = null;
        if (success) {
            for (q.items[0..q.len], 0..) |task, i| if (task.id == task_id) {
                q.remove(a, i);
                break;
            };
            q.notice = null;
        } else {
            q.running = false;
            q.notice = "任务未完成，原问题和函数范围已保留。点击「重试任务」继续。";
        }
    }
};

fn line(c: *C, text: []const u8, color: ui.Color) void {
    ui.text(c, text, .{ .size = 13, .line_height = 19, .color = color, .wrap = true });
}

pub fn phase(w: *W, c: *C, run: *const @import("chat_agent.zig").Run) []const u8 {
    const turn = &w.chat.turns[w.chat.count - 1];
    const trace = run.trace;
    return if (w.chat.stopping) "停止中" else if (run.started) trace.steps[trace.count - 1].label else if (run.pending.len != 0) "查询中" else if (turn.len != 0) c.print("已生成 {d} B", .{turn.len}) else if (run.rounds > 0) "整理结果" else "等待模型";
}

pub fn progress(w: *W, c: *C) void {
    const s = &w.chat;
    const run = s.run orelse return;
    const turn = &s.turns[s.count - 1];
    const trace = run.trace;
    const bar = ui.div(c).row().wFull().itemsCenter().px(12).h(32).gap(7).bg(v.selected);
    defer bar.end();
    ui.div(c).size(6, 6).roundedFull().bg(if (s.stopping) v.gold else v.mint).end();
    if (turn.task_id) |id| v.mono(c, c.print("#{d}", .{id}), 12, v.accent);
    v.text(c, phase(w, c, run), 12, v.ink);
    v.space(c);
    if (run.rounds != 0) v.text(c, c.print("第 {d} 轮", .{run.rounds}), 12, v.muted);
    if (trace.targets.len > 0) v.text(c, c.print("读取 {d}/{d}", .{ trace.seen.len, trace.targets.len }), 12, v.accent) else v.text(c, c.print("调用 {d} 次", .{trace.count}), 12, v.accent);
}

pub fn view(w: *W, c: *C) void {
    const s = &w.chat;
    const q = &s.queue;
    const panel = ui.div(c).column().wFull().grow().p(12).gap(10);
    defer panel.end();
    const head = ui.div(c).row().itemsCenter().wFull().gap(6);
    ui.text(c, "分析队列", .{ .size = 17, .weight = .semibold, .color = v.ink });
    v.space(c);
    if (v.button(c, "", "返回对话", "", false)) {
        q.visible = false;
        s.draft.focus();
    }
    head.end();
    if (q.len != 0) {
        ui.text(c, c.print("{s} · {d} 项等待", .{ q.model, q.len }), .{ .size = 13, .color = v.accent, .truncate = .ellipsis });
        line(c, "按顺序独立查询，只读。暂停后当前任务会执行完毕。", v.muted);
    }
    if (q.notice) |msg| line(c, msg, v.gold);
    const list = ui.div(c).column().wFull().grow().gap(8).scrollY();
    if (s.job != null) {
        const t = &s.turns[s.count - 1];
        line(c, c.print("进行中 · {s}", .{t.prompt}), v.mint);
        if (v.discardButton(c, "停止生成")) s.stop();
    }
    if (q.len == 0) line(c, "在对话中选择函数，输入问题后点「排队」。最多等待 6 项，清空对话会移除队列。", v.muted);
    for (q.items[0..q.len], 0..) |*task, i| {
        ui.keyInt(c, task.id);
        const card = ui.div(c).column().wFull().px(10).py(8).gap(5).rounded(9).bg(v.elevated);
        const row = ui.div(c).row().itemsCenter().wFull().gap(6);
        v.mono(c, c.print("#{d}", .{task.id}), 13, v.accent);
        v.text(c, if (q.active == task.id) "进行中" else if (task.scope.sites != null) "调用链" else "只读", 12, if (q.active == task.id) v.mint else v.muted);
        v.space(c);
        const first = q.active == null and i > 0 and v.button(c, "", "置顶", "", false);
        const remove = q.active != task.id and v.button(c, "", "移除", "", false);
        row.end();
        line(c, task.prompt, v.ink);
        var addresses: std.ArrayList(u8) = .empty;
        for (task.scope.addresses()) |addr| addresses.print(c.alloc(), "0x{x}  ", .{addr}) catch @panic("OOM");
        line(c, addresses.items, v.muted);
        card.end();
        if (first or remove) {
            if (remove) q.remove(w.engine.gpa, i) else {
                const copy = task.*;
                std.mem.copyBackwards(Task, q.items[1 .. i + 1], q.items[0..i]);
                q.items[0] = copy;
            }
            c.changed = true;
            break;
        }
    }
    list.end();
    if (q.len != 0) {
        const foot = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer foot.end();
        if (v.button(c, "", "清空等待", "", false)) return q.clear(w.engine.gpa);
        v.space(c);
        if (v.button(c, "", if (q.running) "暂停队列" else if (q.notice != null) "重试任务" else "开始队列", "", !q.running)) {
            q.toggle(c);
        }
    }
}
