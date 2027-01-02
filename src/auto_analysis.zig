const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const W = @import("workspace.zig").Workspace;
const v = @import("style.zig");

const Stage = struct { kind: kuna.Kind, name: []const u8, unit: []const u8 };
pub const stages = [_]Stage{
    .{ .kind = .object, .name = "文件结构", .unit = "条目" },
    .{ .kind = .strings, .name = "字符串", .unit = "字符串" },
    .{ .kind = .calls, .name = "调用关系", .unit = "调用点" },
    .{ .kind = .graph, .name = "控制流图", .unit = "基本块" },
    .{ .kind = .pseudocode, .name = "伪代码", .unit = "行" },
    .{ .kind = .references, .name = "交叉引用", .unit = "引用" },
    .{ .kind = .hex, .name = "十六进制", .unit = "字节" },
};

pub const Queue = struct {
    entry: usize = 0,
    index: usize = stages.len,
    running: bool = false,
    paused: bool = false,
    errors: [stages.len]?[]const u8 = @splat(null),

    pub fn init(w: *const W, restored: bool) Queue {
        if (w.functions().len == 0) return .{};
        var q: Queue = .{ .index = 0 };
        for (w.functions(), 0..) |f, i| {
            if (std.mem.eql(u8, f.name, "main")) {
                q.entry = i;
                break;
            }
        }
        // 旧库按实际缓存恢复，用户继续分析前不读取原文件。
        if (restored) {
            if (q.complete(w) == stages.len) q.index = stages.len else q.paused = true;
        }
        return q;
    }

    pub fn deinit(q: *Queue, a: std.mem.Allocator) void {
        for (q.errors) |msg| if (msg) |text| a.free(text);
        q.* = .{};
    }

    fn key(q: *const Queue, w: *const W, stage: Stage) @import("project.zig").Key {
        return .{ .kind = stage.kind, .address = if (stage.kind.global()) 0 else w.functions()[q.entry].address };
    }

    fn ready(q: *const Queue, w: *const W, stage: Stage) bool {
        return (stage.kind.global() or w.functions().len != 0) and w.pages.contains(q.key(w, stage));
    }

    pub fn finished(q: *const Queue, w: *const W) bool {
        return q.complete(w) == stages.len;
    }

    fn complete(q: *const Queue, w: *const W) usize {
        var n: usize = 0;
        for (stages) |stage| n += @intFromBool(q.ready(w, stage));
        return n;
    }

    pub fn failed(q: *const Queue) usize {
        var total: usize = 0;
        for (q.errors) |msg| total += @intFromBool(msg != null);
        return total;
    }

    pub fn progress(q: *const Queue, c: *ui.Context) []const u8 {
        return c.print("自动分析 {d}/{d}", .{ q.index + 1, stages.len });
    }

    pub fn pause(q: *Queue, w: *W) void {
        if (q.running) {
            w.engine.cancel();
            w.loading = null;
            q.running = false;
        }
        q.paused = true;
    }

    fn restart(q: *Queue, w: *W, retry: bool) void {
        if (retry) {
            for (&q.errors) |*msg| {
                if (msg.*) |text| w.engine.gpa.free(text);
                msg.* = null;
            }
        }
        q.paused = false;
        q.index = 0;
        q.schedule(w);
    }

    pub fn completedCount(q: *const Queue, w: *const W) usize {
        return q.complete(w);
    }

    pub fn retryFailed(q: *Queue, w: *W) void {
        if (q.running or q.failed() == 0 or w.functions().len == 0) return;
        q.restart(w, true);
    }

    pub fn continueAnalysis(q: *Queue, w: *W) void {
        if (q.running or !q.paused or w.functions().len == 0) return;
        q.restart(w, false);
    }

    pub fn schedule(q: *Queue, w: *W) void {
        if (q.paused or q.index == stages.len or w.loading != null or w.database != null or w.types.batch != null) return;
        if (w.dialog == .il2cpp and w.cached(.object) != null and @import("il2cpp_browser.zig").State.detected(w) and
            (w.il2cpp.metadata == null or w.il2cpp.structures.job != null)) return;
        const inv = w.inventory.?;
        const f = inv.functions[q.entry];
        while (q.index < stages.len) : (q.index += 1) {
            const stage = stages[q.index];
            if (q.errors[q.index] != null or q.ready(w, stage)) continue;
            w.engine.start(.{
                .kind = stage.kind,
                .path = inv.request.path,
                .stamp = inv.request.stamp,
                .address = if (stage.kind.global()) 0 else f.address,
                .size = f.size,
                .extent = if (stage.kind == .pseudocode and (f.manual or f.original_size != null)) f.size else null,
            }, w.types.declarations(w)) catch |err| {
                q.errors[q.index] = w.engine.gpa.dupe(u8, @errorName(err)) catch @panic("OOM");
                w.output.add(w, true, "{s} · {s}", .{ stage.name, @errorName(err) });
                continue;
            };
            q.running = true;
            w.loading = stage.kind;
            return;
        }
    }

    // 前台同一任务成功时也移除此前的错误。
    pub fn record(q: *Queue, w: *W, snap: *const kuna.Snapshot) void {
        if (snap.request.kind == .functions or w.functions().len == 0) return;
        if (!snap.request.kind.global() and snap.request.address != w.functions()[q.entry].address) return;
        for (stages, 0..) |stage, i| {
            if (stage.kind != snap.request.kind) continue;
            if (q.ready(w, stage) and snap.problem != null) return;
            if (q.errors[i]) |old| w.engine.gpa.free(old);
            q.errors[i] = if (snap.problem) |msg| w.engine.gpa.dupe(u8, msg) catch @panic("OOM") else null;
            if (q.running) {
                q.running = false;
                q.index += 1;
            }
            return;
        }
    }
};

pub fn view(w: *W, c: *ui.Context) void {
    if (w.functions().len == 0) return v.text(c, "暂无函数，可按 P 创建函数。", 14, v.muted);
    const q = &w.auto;
    const n = q.complete(w);
    const compact = c.size.w < 580;
    const failures = q.failed();
    const entry = w.functions()[q.entry];
    {
        const line = ui.div(c).row().wFull().itemsCenter().gap(9);
        defer line.end();
        v.mono(c, c.print("{d} / {d}", .{ n, stages.len }), 16, v.mint);
        v.text(c, if (n == stages.len) "全部完成" else if (q.paused) "已暂停" else if (q.running) "分析中" else if (w.busy()) "等待前台任务" else "部分失败", 13, if (n == stages.len) v.mint else v.gold);
        v.space(c);
        if (n < stages.len and !q.running and failures > 0 and v.button(c, "", "重试失败项", "", true)) q.retryFailed(w);
        if (n < stages.len and q.paused) {
            if (v.button(c, "", "继续分析", "", false)) q.continueAnalysis(w);
        } else if (n < stages.len and q.index < stages.len and v.button(c, "", "暂停分析", "", false)) q.pause(w);
    }
    {
        const track = ui.div(c).row().wFull().h(5).gap(4);
        defer track.end();
        for (stages, 0..) |stage, i| {
            const color = if (q.ready(w, stage)) v.mint else if (q.errors[i] != null) v.red else if (q.running and q.index == i) v.gold else v.border;
            ui.div(c).w(0).grow().hFull().rounded(3).bg(color).end();
        }
    }
    const list = ui.div(c).column().wFull().grow().scrollY().gap(5);
    defer list.end();
    for (stages, 0..) |stage, i| {
        if (i == 0 or i == 3) {
            const group = ui.div(c).row().wFull().h(28).gap(8).itemsCenter().clip();
            defer group.end();
            v.text(c, if (i == 0) "文件索引" else "入口函数", 12, v.muted);
            if (i == 0) {
                v.mono(c, std.fs.path.basename(w.inventory.?.request.path), 12, v.blue);
            } else {
                v.mono(c, c.print("0x{x}", .{entry.address}), 12, v.blue);
                v.text(c, w.book.name(entry), 12, v.ink);
            }
        }
        const available = q.ready(w, stage);
        const active = w.loading == stage.kind and (stage.kind.global() or (if (q.running) q.index == i else w.current.address == entry.address));
        const issue = q.errors[i];
        const color = if (available) v.mint else if (active) v.gold else if (issue != null) v.red else v.faint;
        ui.key(c, stage.name);
        const row = ui.div(c).row().wFull().h(44).px(if (compact) 9 else 14).gap(9).itemsCenter().rounded(7).bg(v.elevated).hover(if (available) v.hover else v.elevated).control();
        defer row.end();
        ui.div(c).size(6, 6).roundedFull().bg(color).end();
        v.text(c, stage.name, 13, v.ink);
        if (available) {
            v.space(c);
            if (w.pages.resident(q.key(w, stage))) |snap| {
                v.text(c, c.print("{d} {s}", .{ snap.count(), stage.unit }), 12, v.muted);
                v.text(c, if (snap.truncated) "不完整" else "已完成", 12, if (snap.truncated) v.gold else color);
            } else v.text(c, "已存入 KDB", 12, color);
            ui.icon(c, "chevron.right", .{ .size = 12, .color = v.faint });
            if (row.clicked()) {
                w.dismiss(c);
                if (stage.kind == .object or stage.kind == .strings) w.switchTo(stage.kind) else w.navigate(.{ .kind = stage.kind, .address = entry.address, .symbol = q.entry });
                return;
            }
        } else if (issue != null and !active) {
            const message = ui.div(c).row().w(0).grow().clip().tooltip(issue.?, .{});
            ui.text(c, std.mem.sliceTo(issue.?, '\n'), .{ .size = 12, .color = v.red, .truncate = .ellipsis });
            message.end();
            if (v.tool(c, "doc.on.doc", "复制错误", true)) c.clipboard.write(c.clipboard.ctx, issue.?);
        } else {
            v.space(c);
            v.text(c, if (active) "分析中…" else if (q.paused) "已暂停" else "等待中", 12, color);
        }
    }
}
