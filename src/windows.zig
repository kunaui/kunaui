const std = @import("std");
const nanoui = @import("nanoui");
const State = @import("app.zig").State;
const W = @import("workspace.zig").Workspace;
const project = @import("project.zig");

pub fn conflict(w: *W, path: []const u8) bool {
    const group = w.windows orelse return false;
    if (!group.occupied(w, path)) return false;
    const message = "另一个窗口正在使用此数据库，请切换窗口或另存为其他文件。";
    w.error_message.set(message);
    if (w.dialog == .discard) w.dialog_error = message;
    return true;
}

// 仅主线程维护窗口。分析队列、标签和退出确认归各自工作区所有。
pub const Group = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    file: ?[]const u8,
    app: ?*nanoui.App = null,
    items: std.ArrayList(*State) = .empty,
    serial: usize = 0,

    pub fn deinit(group: *Group) void {
        while (group.items.pop()) |state| group.release(state);
        group.items.deinit(group.gpa);
    }

    pub fn open(group: *Group, path: ?[]const u8) !*State {
        const a = group.gpa;
        const state = try a.create(State);
        state.* = State.init(a, group.io);
        errdefer group.release(state);
        const w = &state.workspace;
        w.windows = group;
        w.startup_path = path;
        if (group.file) |file| {
            if (group.items.items.len > 0) {
                w.recent.file = try a.dupe(u8, file);
                w.recent.syncFrom(a, &group.items.items[0].workspace.recent);
            } else w.recent.load(a, group.io, file);
            const base = std.fs.path.dirname(file) orelse ".";
            w.recovery.init(w, base);
            const keys = try std.fs.path.join(a, &.{ base, "shortcuts.json" });
            defer a.free(keys);
            w.keys.load(a, group.io, keys);
            w.theme.load(w);
            w.fonts.load(w);
            w.toolbar.load(w);
        } else w.recent.warning = true;
        try group.items.ensureUnusedCapacity(a, 1);
        if (group.app) |app| {
            var buf: [64]u8 = undefined;
            const title = if (group.serial == 0) "Kuna" else try std.fmt.bufPrint(&buf, "Kuna · 工作区 {d}", .{group.serial + 1});
            state.window = try app.newWindow(.{
                .title = title,
                .icon = @import("style.zig").app_icon,
                .width = 1200,
                .height = 780,
                .should_close = .{ .ctx = state, .func = State.shouldClose },
                .on_close = .{ .ctx = state, .func = onClose },
                .content = .{ .view = state.content() },
            });
        }
        group.serial += 1;
        group.items.appendAssumeCapacity(state);
        return state;
    }

    // Finder 提供的路径只在回调期间有效，直接交给工作区复制。
    pub fn openFiles(ctx: *anyopaque, paths: []const []const u8) void {
        const group: *Group = @ptrCast(@alignCast(ctx));
        for (paths) |path| {
            const state = for (group.items.items) |item| {
                const w = &item.workspace;
                if (item.exit.phase == .idle and w.inventory == null and w.database == null and w.loading == null and
                    w.startup_path == null and (w.dialog == null or w.dialog == .home)) break item;
            } else group.open(null) catch |err| {
                if (group.items.items.len != 0) group.items.items[0].workspace.error_message.set(@errorName(err));
                return;
            };
            state.workspace.open(path);
            if (state.window) |window| {
                window.focus();
                window.redraw();
            }
        }
    }

    // AppKit 的退出菜单不经过窗口关闭回调，逐个走保存确认。
    pub fn shouldTerminate(ctx: ?*anyopaque) bool {
        const group: *Group = @ptrCast(@alignCast(ctx.?));
        for (group.items.items) |state| {
            state.exit.quit(&state.workspace);
            if (state.window) |window| window.redraw();
        }
        return group.items.items.len == 0;
    }
    fn onClose(ctx: *anyopaque, _: *nanoui.Window) void {
        const state: *State = @ptrCast(@alignCast(ctx));
        state.workspace.windows.?.remove(state);
    }

    pub fn remove(group: *Group, state: *State) void {
        const index = std.mem.findScalar(*State, group.items.items, state) orelse return;
        _ = group.items.swapRemove(index);
        for (group.items.items) |other| other.workspace.recent.closeWindow(&state.workspace);
        group.release(state);
    }

    fn release(group: *Group, state: *State) void {
        state.deinit();
        group.gpa.destroy(state);
    }

    // 也检查读写中的路径，防止两个窗口同时另存到新库。
    pub fn occupied(group: *const Group, w: *const W, path: []const u8) bool {
        for (group.items.items) |state| {
            const other = &state.workspace;
            if (other == w) continue;
            if (project.sameTarget(group.io, path, other.database_path.text())) return true;
            if (other.database) |job| {
                if ((job.mode == .save or job.mode == .load) and project.sameTarget(group.io, path, job.path)) return true;
            }
        }
        return false;
    }

    pub fn update(group: *Group, w: *const W, change: enum { recent, keys, theme, fonts, toolbar }) void {
        for (group.items.items) |state| {
            const other = &state.workspace;
            if (other == w) continue;
            switch (change) {
                .recent => other.recent.syncFrom(group.gpa, &w.recent),
                .keys => other.keys.custom = w.keys.custom,
                .theme => other.theme.active = w.theme.active,
                .fonts => other.fonts.apply(other, w.fonts.active),
                .toolbar => other.toolbar.load(other),
            }
            if (state.window) |window| window.redraw();
            if (state.preferences.native) |child| child.redraw();
        }
    }
};
