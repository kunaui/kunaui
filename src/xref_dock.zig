const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const W = @import("workspace.zig").Workspace;
const C = ui.Context;
const v = @import("style.zig");

pub const State = struct {
    pinned: ?u64 = null,
    target: ?u64 = null,
    worker: ?kuna.Engine = null,
    failed: ui.TextBuffer = .{},
    since: f64 = 0,

    pub fn deinit(s: *State, _: std.mem.Allocator) void {
        s.stop();
        s.failed.deinit();
    }

    pub fn stop(s: *State) void {
        if (s.worker) |*engine| engine.cancel();
        s.worker = null;
    }

    pub fn toggle(s: *State, w: *W) void {
        const d = &w.layouts.xrefs;
        w.layouts.aux = .{};
        d.visible = !d.visible;
        if (!d.visible) s.stop() else w.layouts.variables_front = false;
        w.saved = false;
    }

    pub fn pin(s: *State, w: *W, address: u64) void {
        w.layouts.aux = .{};
        w.layouts.variables_front = false;
        s.pinned = address;
        w.layouts.xrefs.visible = true;
        w.saved = false;
    }

    pub fn selection(w: *const W) ?u64 {
        if (@import("globals.zig").addressOf(w)) |addr| return addr;
        switch (w.current.kind) {
            .object => return if (w.explorer.selected(w)) |item| item.address else null,
            .strings => return if (w.results.items.len != 0) w.page().?.strings[w.results.items[w.string_cursor]].address else null,
            .hex => return w.panels.byte orelse w.selected_address,
            .pseudocode => {
                const page = w.page() orelse return null;
                if (w.source.selected(page)) |token| if (token.function) |addr| return addr;
                if (w.panels.code_line) |line| {
                    if (page.sourceSlot(line, w.selected_address) == null) return w.current.address;
                }
                return w.selected_address;
            },
            .assembly, .graph => return w.selected_address,
            else => return w.current.address,
        }
    }

    // 停在同一地址后才查询。结果按请求地址入库，不覆盖前台快照。
    pub fn sync(s: *State, w: *W, c: *C) ?*kuna.Snapshot {
        return s.resolve(w, c, s.pinned orelse selection(w), false);
    }

    pub fn resolve(s: *State, w: *W, c: *C, address: ?u64, graph: bool) ?*kuna.Snapshot {
        if (address != s.target) {
            s.target = address;
            s.since = c.time;
            s.failed.clear();
            if (s.worker) |*e| e.cancel();
        }
        const addr = address orelse return null;
        const key = @import("project.zig").Key{ .kind = .references, .address = addr };
        if (@import("strings.zig").indexed(w, addr, .dock) orelse w.pages.get(key)) |page| {
            s.stop();
            if (s.failed.text().len != 0) s.failed.clear();
            return page;
        }
        if (w.database != null or w.loading == .functions) return null;
        if (s.worker) |*engine| {
            if (engine.task != null) {
                c.frameIn(0.05);
                const snap = engine.take() orelse return null;
                w.output.record(w, snap);
                if (snap.problem) |err| {
                    s.failed.set(err);
                    snap.destroy();
                    return null;
                }
                w.pages.putNoClobber(w.engine.gpa, key, snap) catch @panic("OOM");
                w.saved = false;
                return snap;
            }
        }
        if (w.offline or s.failed.text().len != 0 or w.loading != null or (!graph and w.dialog != null)) return null;
        if (!graph and c.time - s.since < 0.18) {
            c.frameIn(0.05);
            return null;
        }
        const inv = w.inventory.?;
        if (s.worker == null) s.worker = .{ .io = w.engine.io, .gpa = w.engine.gpa };
        s.worker.?.start(.{ .kind = .references, .path = inv.request.path, .stamp = inv.request.stamp, .address = addr }, .{}) catch |err| {
            s.failed.set(@errorName(err));
            return null;
        };
        c.frameIn(0.05);
        return null;
    }

    pub fn lock(s: *State, w: *W, c: *C, small: bool) void {
        const pinned = s.pinned != null;
        const button = ui.div(c).row().h(26).gap(4).px(7).itemsCenter().rounded(5).bg(if (pinned) v.selected else v.panel).hover(v.hover).control().tooltip(if (pinned) "恢复跟随当前地址" else "固定当前引用目标", .{});
        ui.icon(c, if (pinned) "lock" else "lock.open", .{ .size = 13, .color = if (pinned) v.mint else v.muted });
        if (!small) v.text(c, if (pinned) "已固定" else "跟随", 12, if (pinned) v.mint else v.muted);
        if (button.clicked()) {
            s.pinned = if (pinned) null else s.target;
            w.saved = false;
        }
        button.end();
    }

    pub fn results(s: *State, w: *W, c: *C, page: ?*const kuna.Snapshot, width: f32) void {
        if (s.target) |addr| {
            const bar = ui.div(c).row().px(10).gap(8).h(32).wFull().itemsCenter().hover(v.hover).control().tooltip("在交叉引用视图中打开", .{});
            defer bar.end();
            v.mono(c, c.print("0x{x}", .{addr}), 13, v.mint);
            const name = ui.div(c).row().grow().w(0).clip();
            if (w.map.function(w, addr)) |f| v.text(c, w.book.name(f), 12, v.muted);
            name.end();
            ui.icon(c, "chevron.right", .{ .size = 13, .color = v.muted });
            if (bar.clicked()) {
                c.focusId(0);
                return w.openAt(addr, .references);
            }
        }
        v.rule(c);
        if (page == null or page.?.references.len == 0) {
            const msg = ui.div(c).column().grow().wFull().px(10).gap(4).center().clip();
            defer msg.end();
            const err = s.failed.text();
            const text = if (s.target == null) "请选择有地址的条目" else if (page != null) "没有指向该地址的引用" else if (w.offline) "离线 · 该地址未缓存引用" else if (err.len != 0) err else "正在查找引用…";
            ui.text(c, text, .{ .size = 12, .color = if (err.len == 0) v.muted else v.red, .wrap = true });
            if (err.len != 0 and !w.offline and v.tool(c, "arrow.clockwise", "重新查找引用", true)) s.failed.clear();
            return;
        }
        const stacked = width < 700;
        const height: f32 = if (stacked) 54 else 32;
        const refs = page.?.references;
        ui.keyInt(c, s.target.?);
        var rows = ui.list(c, .{ .count = refs.len, .row_height = height });
        defer rows.end();
        while (rows.next()) |i| {
            const ref = refs[i];
            const active = w.selected_address == ref.address;
            const row = ui.div(c).row().h(height).wFull().itemsCenter().bg(if (active) v.selected else v.bg).hover(v.hover).control().tooltip(ref.instruction, .{});
            defer row.end();
            ui.div(c).hFull().w(3).bg(if (active) v.mint else v.bg.alpha(0)).end();
            const body = (if (stacked) ui.div(c).column().justifyCenter().gap(4) else ui.div(c).row().itemsCenter().gap(16)).w(0).grow().px(9).clip();
            defer body.end();
            const info = ui.div(c).row().itemsCenter().gap(10).clip();
            _ = if (stacked) info.wFull() else info.w(@min(460, width * 0.5));
            v.mono(c, c.print("0x{x}", .{ref.address}), 12, if (active) v.mint else v.blue);
            v.mono(c, ref.kind, 11, v.purple);
            if (ref.from_function) |f| v.text(c, w.book.name(f), 12, v.ink);
            info.end();
            ui.text(c, ref.instruction, .{ .mono = true, .size = 12, .color = v.muted, .truncate = .ellipsis });
            if (row.clicked()) {
                c.focusId(0);
                w.openAt(ref.address, .assembly);
                return;
            }
        }
    }
};
