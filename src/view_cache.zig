const std = @import("std");
const W = @import("workspace.zig").Workspace;
const ui = @import("nanoui").ui;
const v = @import("style.zig");

const pages = @import("page_cache.zig");
const mib = 1024 * 1024;
const limit = 8 * mib;

fn bytes(list: anytype) usize {
    return list.capacity * @sizeOf(@TypeOf(list.items[0]));
}

// 只统计能重建的数组，不碰分析页、编辑历史和折叠记录。
pub fn reclaimable(w: *const W) usize {
    if (w.dialog != null and w.dialog != .tasks) return 0;
    var total = bytes(w.find.hits) + bytes(w.listing_search.hits) + bytes(w.fields.hits) + bytes(w.fields.all);
    if (!w.groups.tree.active) {
        total += bytes(w.groups.tree.paths);
        if (w.groups.members.len == 0) total += bytes(w.groups.spans);
    }
    if (w.function_search.previous.items.len == 0) total += bytes(w.function_search.base);
    if (!w.linear.enabled) total += w.linear.starts.len * @sizeOf(usize) + bytes(w.linear.gaps.ranges);
    return total;
}

fn release(w: *W) void {
    const a = w.engine.gpa;
    w.find.hits.clearAndFree(a);
    w.find.pages = null;
    w.listing_search.hits.clearAndFree(a);
    w.fields.deinit(a);
    if (!w.groups.tree.active) {
        w.groups.tree.paths.clearAndFree(a);
        if (w.groups.members.len == 0) w.groups.spans.clearAndFree(a);
    }
    if (w.function_search.previous.items.len == 0) w.function_search.base.clearAndFree(a);
    if (!w.linear.enabled) {
        w.linear.deinit(a);
        w.linear = .{};
    }
}

const Pins = struct {
    w: *const W,

    pub fn pinned(p: Pins, key: pages.Key, page: *const @import("kuna.zig").Snapshot) bool {
        const w = p.w;
        if (w.current.address == key.address) return true;
        for (0..w.tabs.len) |i| {
            if (i != w.tabs.active and w.tabs.location(w, i).address == key.address) return true;
        }
        if (key.kind == .references and w.xrefs.pinned == key.address) return true;
        if (key.kind != .pseudocode) return false;
        return page.folds.count != page.lines.len or w.listing.expressions.hasFolds(page);
    }
};

fn blocked(w: *const W) bool {
    if (w.dialog != null and w.dialog != .tasks) return true;
    if (w.menu != null or w.database != null or w.db_diff.job != null or w.types.batch != null or w.bounds.running) return true;
    if (w.bytes.job) |job| if (job.task != null and job.scope == .cached) return true;
    return false;
}

pub fn trim(w: *W) void {
    if (w.dialog == null and reclaimable(w) >= limit) release(w);
    const s = w.pages.store orelse return;
    if (blocked(w)) return;
    const target = if (s.flush) 0 else @as(usize, w.pages.budget_mib) * mib;
    s.flush = s.flush and (s.spill.job != null or (s.spill.queue.items.len != 0 and s.spill.failure == null));
    if (w.pages.reclaim(target, Pins{ .w = w }) == 0) return;
    // 这些结果可能借用已释放的行文本或快照地址。
    w.find.pages = null;
    w.find.hits.clearRetainingCapacity();
    w.listing_search.pages = 0;
    w.listing_search.hits.clearRetainingCapacity();
    w.fields.deinit(w.engine.gpa);
    w.frame.page = null;
    w.vtables.members.invalidate();
    w.linear.dirty = true;
    w.tasks.sample_at = 0;
}

fn capacity(c: *ui.Context, n: usize) []const u8 {
    return if (n < mib) c.print("{d} KiB", .{(n + 1023) / 1024}) else c.print("{d:.1} MiB", .{@as(f64, @floatFromInt(n)) / mib});
}

fn diskControls(w: *W, c: *ui.Context) void {
    const s = w.pages.store orelse return;
    const box = ui.div(c).column().wFull().gap(6).px(10).py(8).bg(v.elevated).rounded(9);
    defer box.end();
    {
        const row = ui.div(c).row().wFull().h(20).gap(8).itemsCenter().tooltip("首次查看时从数据库读取。磁盘数值为未加载页的原始数据量。", .{});
        defer row.end();
        v.text(c, if (s.source == null) "分析缓存" else "KDB 缓存", 12, v.ink);
        v.mono(c, c.print("已加载 {d}/{d}", .{ w.pages.count() - s.remaining, w.pages.count() }), 12, v.muted);
        v.space(c);
        if (s.broken != 0) v.text(c, c.print("{d} 页读取失败", .{s.broken}), 12, v.red) else v.mono(c, c.print("磁盘 {s}", .{capacity(c, s.bytes)}), 12, v.muted);
    }
    if (s.spill.count != 0 or s.spill.job != null or s.spill.failure != null or s.last_reused != null) {
        const status = ui.div(c).row().wFull().itemsCenter().gap(6).tooltip("临时页随项目关闭清理。保存数据库后可跨会话使用。", .{});
        defer status.end();
        if (s.spill.failure != null) {
            v.text(c, "临时写入失败，已保留内存页", 12, v.gold);
            v.space(c);
            if (v.button(c, "arrow.clockwise", "重试临时写入", "", false)) {
                s.spill.retry(w.engine.gpa);
                c.changed = true;
            }
        } else if (s.spill.count > 0 or s.spill.job != null) {
            v.text(c, c.print("临时 {d} 页 · {s}", .{ s.spill.count, capacity(c, s.spill.bytes) }), 12, v.muted);
            if (s.spill.job != null) v.text(c, "写入中…", 12, v.blue);
        }
        if (s.last_reused) |n| {
            v.space(c);
            if (c.size.w >= 580 or (s.spill.count == 0 and s.spill.job == null and s.spill.failure == null)) v.text(c, c.print("上次增量保存复用 {d} 条", .{n}), 12, v.muted);
        }
    }
    const budget = @as(usize, w.pages.budget_mib) * mib;
    const over = s.memory > budget;
    {
        const row = ui.div(c).row().wFull().itemsCenter().gap(6).tooltip("统计可从数据库或临时缓存重读的函数页。打开的标签、折叠和任务用页可暂时超出预算。", .{});
        defer row.end();
        v.text(c, "页内存", 12, v.muted);
        v.mono(c, c.print("{s} / {d} MiB", .{ capacity(c, s.memory), w.pages.budget_mib }), 12, if (over) v.gold else v.mint);
        v.space(c);
        if (s.evicted > 0 and c.size.w >= 580) v.text(c, c.print("已回收 {d} 页", .{s.evicted}), 12, v.muted);
        if (blocked(w)) {
            v.text(c, "暂停回收", 12, v.muted);
        } else if (v.button(c, "", "回收闲置页", "", false)) {
            s.flush = true;
            c.changed = true;
        }
    }
    const row = ui.div(c).row().wFull().itemsCenter().gap(3).tooltip("选择此项目的缓存预算，保存数据库后生效于下次打开。", .{});
    defer row.end();
    v.text(c, "预算 MiB", 12, v.muted);
    for (pages.budgets) |value| {
        if (v.segment(c, c.print("{d}", .{value}), w.pages.budget_mib == value) and value != w.pages.budget_mib and w.database == null) {
            w.pages.budget_mib = value;
            w.saved = false;
            c.changed = true;
        }
    }
}

pub fn controls(w: *W, c: *ui.Context) void {
    diskControls(w, c);
    const n = reclaimable(w);
    if (n == 0) return;
    const bar = ui.div(c).row().wFull().h(32).gap(8).itemsCenter().tooltip("清理闲置的搜索、函数树和线性视图索引，保留分析结果和编辑记录", .{});
    defer bar.end();
    v.text(c, "闲置索引", 12, v.muted);
    v.mono(c, c.print("{d} KiB", .{(n + 1023) / 1024}), 12, v.ink);
    v.space(c);
    if (v.button(c, "", "释放缓存", "", false)) {
        release(w);
        w.tasks.sample_at = 0;
        c.changed = true;
    }
}
