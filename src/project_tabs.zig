const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const State = @import("app.zig").State;
const W = @import("workspace.zig").Workspace;
const Group = @import("windows.zig").Group;
const v = @import("style.zig");

// The native window and its callbacks outlive any individual document.
pub const Host = struct {
    group: *Group,
    items: std.ArrayList(*State) = .empty,
    active: usize = 0,
    close_one: bool = false,
    removing: bool = false,
    first: usize = 0,
    visible: usize = 0,

    pub fn current(h: *Host) *State {
        return h.items.items[h.active];
    }

    pub fn detach(h: *Host, state: *State) void {
        const i = std.mem.findScalar(*State, h.items.items, state).?;
        _ = h.items.orderedRemove(i);
        if (h.items.items.len == 0) {
            const a = h.group.gpa;
            h.items.deinit(a);
            a.destroy(h);
            return;
        }
        if (i < h.active or h.active == h.items.items.len) h.active -= 1;
        h.visible = 0;
    }

    pub fn shouldClose(ctx: *anyopaque, window: *nanoui.Window) bool {
        const h: *Host = @ptrCast(@alignCast(ctx));
        const state = h.current();
        if (h.items.items.len == 1 and state.exit.request(&state.workspace)) return true;
        h.quit();
        window.redraw();
        return false;
    }

    pub fn quit(h: *Host) void {
        h.close_one = false;
        const s = h.current();
        s.exit.quit(&s.workspace);
    }

    fn activate(h: *Host, c: *ui.Context, index: usize) void {
        if (index == h.active) return;
        h.current().bar.current = null;
        h.active = index;
        h.visible = 0;
        c.focusId(0);
        c.changed = true;
        c.frameIn(0);
    }

    pub fn command(h: *Host, c: *ui.Context, action: @import("commands.zig").Action) void {
        const state = h.current();
        if (state.exit.phase != .idle or h.removing or state.workspace.dialog != null) return;
        const n = h.items.items.len;
        switch (action) {
            .new_project_tab => {
                _ = h.group.addTab(h, null) catch |err| {
                    state.workspace.error_message.set(c.print("无法新建项目标签 · {s}", .{@errorName(err)}));
                    return;
                };
                h.activate(c, n);
            },
            .close_project_tab => if (n > 1) {
                h.close_one = true;
                state.exit.quit(&state.workspace);
                c.changed = true;
            },
            .next_project_tab => h.activate(c, (h.active + 1) % n),
            .prev_project_tab => h.activate(c, (h.active + n - 1) % n),
            else => unreachable,
        }
    }

    pub fn finish(h: *Host, state: *State, c: *ui.Context) void {
        if (state != h.current()) return;
        if (state.exit.phase == .idle) {
            h.close_one = false;
            return;
        }
        if (state.exit.phase != .ready) return;
        if (h.items.items.len == 1) return state.exit.finishFrame(&state.workspace, c, state.window);
        // Defer destruction until this frame's text and widget data have been consumed.
        h.removing = true;
        c.focusId(0);
        c.frameIn(0);
    }

    pub fn view(h: *Host, c: *ui.Context) void {
        if (h.removing) {
            h.removing = false;
            h.group.remove(h.current());
            if (!h.close_one) h.quit();
            h.close_one = false;
        }
        const state = h.current();
        for (h.items.items) |other| {
            if (other == state) continue;
            const w = &other.workspace;
            w.sync();
            w.mcp.poll(w, c);
            w.chat.poll(w, c);
            w.recovery.tick(w, c);
            if (w.database != null or w.loading != null) c.frameIn(0.05);
        }
        state.view(c);
    }

    pub fn strip(h: *Host, c: *ui.Context) void {
        const state = h.current();
        const w = &state.workspace;
        const n = h.items.items.len;
        if (n == 1 and w.inventory == null) return;
        const bar = ui.div(c).row().wFull().h(36).px(6).gap(4).itemsCenter().bg(v.panel).clip();
        defer bar.end();
        const room = @max(90, c.size.w - 52);
        const paging = room < @as(f32, @floatFromInt(n)) * 132 and n > 1;
        const space = @max(76, room - (if (paging) @as(f32, 70) else 0));
        const count = if (paging) @max(1, @as(usize, @intFromFloat(space / 132))) else n;
        if (h.visible != count) {
            h.first = @min(n - count, (h.active + 1) -| count);
            h.visible = count;
        }
        const width = @min(232, space / @as(f32, @floatFromInt(count)) - 4);
        if (paging and v.tool(c, "chevron.left", "向左浏览项目", h.first > 0)) h.first -|= 1;
        var select: ?usize = null;
        var close = false;
        for (h.items.items[h.first..][0..count], h.first..) |item, i| {
            const doc = &item.workspace;
            const selected = item == state;
            const path = if (doc.database_path.text().len != 0) doc.database_path.text() else if (doc.inventory) |inv| inv.request.path else if (doc.database) |job| job.path else "";
            const title = if (path.len != 0) std.fs.path.basename(path) else if (doc.loading != null) "正在打开…" else "新项目";
            ui.keyInt(c, @intFromPtr(item));
            const row = ui.div(c).row().w(width).h(29).itemsCenter().rounded(5).bg(if (selected) v.bg else v.panel).clip();
            const tab = ui.div(c).row().w(0).grow().hFull().itemsCenter().px(7).gap(6).hover(v.hover).control().tooltip(if (path.len == 0) title else path, .{});
            const color = if (selected) v.accent else v.muted;
            ui.icon(c, "doc", .{ .size = 14, .color = color });
            const label = ui.div(c).row().w(0).grow().clip();
            ui.text(c, title, .{ .size = 13, .color = if (selected) v.ink else v.muted, .truncate = .ellipsis });
            label.end();
            if (doc.book.dirty or doc.mcp.approval != null) ui.div(c).size(6, 6).rounded(3).bg(v.gold).end();
            c.addA11y(tab.index, .tab, title, if (doc.book.dirty) "未保存" else "项目", selected, true);
            if (tab.clicked()) select = i;
            tab.end();
            if (n > 1) {
                const x = ui.div(c).row().size(24, 25).center().rounded(5).hover(v.hover).control().tooltip(w.keys.tip(c, "关闭项目标签", .close_project_tab), .{});
                ui.icon(c, "xmark", .{ .size = 12, .color = v.muted });
                c.addA11y(x.index, .button, "关闭项目标签", title, false, true);
                if (x.clicked()) {
                    select = i;
                    close = true;
                }
                x.end();
            }
            row.end();
        }
        if (paging and v.tool(c, "chevron.right", "向右浏览项目", h.first + count < n)) h.first += 1;
        const add = v.tool(c, "plus", w.keys.tip(c, "新建项目标签", .new_project_tab), true);
        if (state.exit.phase != .idle or w.dialog != null or w.menu != null) return;
        if (add) return h.command(c, .new_project_tab);
        if (select) |i| h.activate(c, i);
        if (close) h.command(c, .close_project_tab);
    }
};
