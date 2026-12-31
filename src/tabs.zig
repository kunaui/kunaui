const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const Location = @import("workspace.zig").Location;
const kuna = @import("kuna.zig");
const Allocator = std.mem.Allocator;
const layout = @import("tab_layout.zig");
const limit = layout.limit;
const split = @import("tab_split.zig");
const strip = @import("tab_strip.zig");
const links = @import("pane_links.zig");

// 活动页借用工作区历史，切走时才分配副本。
pub const Tab = struct {
    history: []Location = &.{},
    cursor: usize = 0,
    tree: bool = false,
    source_line: ?usize = null,
};

pub const Saved = struct {
    entries: []const Tab,
    active: usize,
    pair: ?layout.Pair = null,
    nodes: []const layout.Node = &.{},

    pub fn validate(s: Saved, functions: []const kuna.Function) !void {
        if (s.entries.len > limit or s.active >= s.entries.len) return error.InvalidDatabase;
        if (s.nodes.len != 0) {
            if (s.pair != null) return error.InvalidDatabase;
            try layout.validate(s.nodes, s.entries.len, s.active);
        }
        if (s.pair) |p| {
            if (p.peer >= s.entries.len or p.peer == s.active or !(p.ratio >= 0.25 and p.ratio <= 0.75)) return error.InvalidDatabase;
        }
        for (s.entries, 0..) |tab, i| {
            if (i == s.active) {
                if (tab.history.len != 0) return error.InvalidDatabase;
                continue;
            }
            if (tab.history.len > 128 or tab.cursor >= tab.history.len) return error.InvalidDatabase;
            for (tab.history) |loc| {
                if (loc.kind == .functions) return error.InvalidDatabase;
                if (loc.symbol) |idx| {
                    if (idx >= functions.len or functions[idx].address != loc.address) return error.InvalidDatabase;
                }
            }
        }
    }
};

pub const Tabs = struct {
    entries: [limit]Tab = @splat(.{}),
    len: usize = 1,
    active: usize = 0,
    tree: layout.Layout = .{},
    previews: [limit]split.Preview = @splat(.{}),
    drag: ?strip.Drag = null,
    resize: ?split.Resize = null,
    links: links.Selection = .{},

    pub fn location(self: *const Tabs, w: *const W, index: usize) Location {
        if (index == self.active) return w.current;
        const tab = &self.entries[index];
        return tab.history[tab.cursor];
    }

    pub fn clearViewports(self: *Tabs) void {
        for (self.previews[0..self.len]) |*p| p.viewport = null;
    }

    pub fn deinit(self: *Tabs, a: Allocator) void {
        for (self.previews[0..self.len]) |*p| p.diagram.deinit();
        for (self.entries[0..self.len]) |t| a.free(t.history);
        self.* = .{};
    }

    pub fn save(self: *const Tabs, a: Allocator, w: *const W) !?Saved {
        if (self.len == 1 and !w.calls.show_tree) return null;
        const entries = try a.dupe(Tab, self.entries[0..self.len]);
        for (entries) |*tab| tab.history = try a.dupe(Location, tab.history);
        entries[self.active].tree = w.calls.show_tree;
        return .{
            .entries = entries,
            .active = self.active,
            .nodes = if (self.tree.count == 1) &.{} else try a.dupe(layout.Node, self.tree.nodes[0..self.tree.count]),
        };
    }

    pub fn restore(self: *Tabs, w: *W, saved: Saved) void {
        self.len = saved.entries.len;
        self.active = saved.active;
        self.tree.restore(saved.nodes, saved.pair, self.len, self.active);
        for (saved.entries, self.entries[0..self.len]) |src, *dest| {
            dest.* = src;
            dest.history = w.engine.gpa.dupe(Location, src.history) catch @panic("OOM");
        }
        w.calls.show_tree = saved.entries[saved.active].tree;
    }

    fn park(self: *Tabs, w: *W) void {
        const history = w.engine.gpa.dupe(Location, w.history[0..w.length]) catch @panic("OOM");
        history[w.cursor] = w.current;
        history[w.cursor].focus = w.selected_address;
        history[w.cursor].byte = w.panels.byte;
        self.previews[self.active].cursor = @import("variables.zig").Cursor.capture(w);
        self.entries[self.active] = .{ .history = history, .cursor = w.cursor, .tree = w.calls.show_tree, .source_line = if (w.current.kind == .pseudocode) w.panels.code_line else null };
    }

    fn resumeTab(self: *Tabs, w: *W, idx: usize) void {
        self.active = idx;
        self.tree.focus(idx);
        const cursor = self.previews[idx].cursor;
        self.previews[idx].diagram.deinit();
        self.previews[idx] = .{};
        const dest = self.entries[idx];
        w.length = dest.history.len;
        @memcpy(w.history[0..w.length], dest.history);
        w.engine.gpa.free(dest.history);
        self.entries[idx] = .{};
        w.cursor = dest.cursor;
        w.calls.show_tree = dest.tree;
        w.visit(w.history[w.cursor]);
        cursor.restore(w);
        if (w.current.kind == .pseudocode and cursor.page_id == null) {
            if (dest.source_line) |i| {
                if (w.page()) |p| {
                    if (i < p.lines.len and (p.sourceAddresses(i).len == 0 or p.sourceSlot(i, w.selected_address) != null)) {
                        w.panels.code_line = i;
                        w.source.reveal = i;
                    }
                }
            }
        }
    }

    pub fn add(self: *Tabs, w: *W) void {
        if (w.length == 0 or w.loading == .functions or w.database != null) return;
        if (self.len == limit) return w.error_message.set("最多打开 32 个标签，请先关闭一个。");
        self.drag = null;
        self.resize = null;
        self.park(w);
        self.tree.add(self.active, self.len);
        self.active = self.len;
        self.entries[self.len] = .{};
        self.len += 1;
        w.history[0] = w.current;
        w.cursor = 0;
        w.length = 1;
        @import("block_history.zig").observe(w);
        w.saved = false;
    }

    pub fn activate(self: *Tabs, w: *W, idx: usize) void {
        if (idx == self.active or w.loading == .functions or w.database != null) return;
        self.drag = null;
        self.resize = null;
        self.park(w);
        self.resumeTab(w, idx);
    }

    pub fn cancelDrag(self: *Tabs, c: *ui.Context) bool {
        if ((self.drag == null and self.resize == null) or (!c.shortcut(.{ .key = ui.Shortcut.escape }) and c.input.key != .escape)) return false;
        self.drag = null;
        self.resize = null;
        c.input.key = null;
        c.changed = true;
        return true;
    }

    pub fn toggleSplit(self: *Tabs, w: *W) void {
        if (self.len < 2 or w.loading == .functions or w.database != null) return;
        self.drag = null;
        self.resize = null;
        self.clearViewports();
        if (self.tree.count > 1) {
            self.tree.merge(self.len, self.active);
        } else self.tree.place((self.active + 1) % self.len, self.active, .right);
        w.saved = false;
    }

    pub fn cycle(self: *Tabs, w: *W, forward: bool) void {
        self.activate(w, (self.active + if (forward) @as(usize, 1) else self.len - 1) % self.len);
    }

    pub fn close(self: *Tabs, w: *W, idx: usize) void {
        if (self.len == 1 or w.loading == .functions or w.database != null) return;
        const next = self.tree.close(idx);
        w.block_history.close(w.engine.gpa, idx);
        self.clearViewports();
        self.previews[idx].diagram.deinit();
        w.engine.gpa.free(self.entries[idx].history);
        self.len -= 1;
        std.mem.copyForwards(Tab, self.entries[idx..self.len], self.entries[idx + 1 .. self.len + 1]);
        self.entries[self.len] = .{};
        std.mem.copyForwards(split.Preview, self.previews[idx..self.len], self.previews[idx + 1 .. self.len + 1]);
        self.previews[self.len] = .{};
        if (idx == self.active) {
            self.resumeTab(w, next);
        } else if (idx < self.active) self.active -= 1;
        self.drag = null;
        self.resize = null;
        w.saved = false;
    }

    fn move(self: *Tabs, from: usize, to: usize) void {
        const preview = self.previews[from];
        const entry = self.entries[from];
        if (from < to) {
            std.mem.copyForwards(Tab, self.entries[from..to], self.entries[from + 1 .. to + 1]);
            std.mem.copyForwards(split.Preview, self.previews[from..to], self.previews[from + 1 .. to + 1]);
        } else {
            std.mem.copyBackwards(Tab, self.entries[to + 1 .. from + 1], self.entries[to..from]);
            std.mem.copyBackwards(split.Preview, self.previews[to + 1 .. from + 1], self.previews[to..from]);
        }
        self.active = layout.moved(self.active, from, to);
        self.tree.reorder(from, to);
        self.entries[to] = entry;
        self.previews[to] = preview;
        for (self.previews[0..self.len]) |*p| p.visible = 0;
    }

    // 单窗格沿用顶部标签栏；分屏后每个窗格有自己的标签栏。
    pub fn view(self: *Tabs, w: *W, c: *ui.Context) void {
        const list = w.show_list and @import("side_panel.zig").available(w, c) < 740;
        if (!list and self.tree.count > 1) return;
        strip.update(w, c);
        const action = strip.view(w, c, .{ .mask = layout.all(self.len), .front = self.active }, c.size.w);
        self.apply(w, c, action);
        if (list and !c.input.down) self.drag = null;
    }

    pub fn apply(self: *Tabs, w: *W, c: *ui.Context, action: strip.Action) void {
        if (action == .none or strip.disabled(w, c)) return;
        c.focusId(0);
        c.changed = true;
        const source = self.drag;
        self.drag = null;
        self.resize = null;
        switch (action) {
            .none => unreachable,
            .activate => |id| self.activate(w, id),
            .jump => |j| {
                self.activate(w, j.id);
                w.jumpAddress(j.address);
            },
            .close => |id| self.close(w, id),
            .add => |id| {
                self.activate(w, id);
                self.add(w);
            },
            .toggle => self.toggleSplit(w),
            .links => |id| links.open(w, id),
            .drop => |d| {
                const drag = source orelse return;
                var from = drag.tab;
                if (drag.kind != null) {
                    const before = self.len;
                    self.add(w);
                    if (self.len == before) return;
                    from = self.active;
                }
                const same = self.tree.group(from) == self.tree.group(d.target);
                if (same and d.zone == .center and drag.kind == null) {
                    if (!d.reorder or from == d.target) return;
                } else {
                    if (drag.kind != null) self.tree.focus(drag.tab);
                    self.tree.place(from, d.target, d.zone);
                    if (d.zone == .center) self.activate(w, from);
                }
                if (d.reorder and from != d.target) {
                    self.move(from, d.target);
                    w.block_history.move(from, d.target);
                }
                self.clearViewports();
                // 落点确定后再判定要为哪一组加载页面。
                if (drag.kind) |kind| w.switchTo(kind);
                if (d.zone != .center and c.input.shift) links.open(w, from);
                w.saved = false;
            },
        }
    }
};
