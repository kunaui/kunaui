const std = @import("std");
const W = @import("workspace.zig").Workspace;
const graph = @import("graph.zig");
const Allocator = std.mem.Allocator;
const limit = 128;

const Visit = struct { start: u64, address: u64 };

pub const Trail = struct {
    entries: std.ArrayList(Visit) = .empty,
    cursor: usize = 0,
    open: bool = false,
    reveal: bool = false,

    fn record(self: *Trail, a: Allocator, visit: Visit) void {
        const entries = &self.entries;
        if (entries.items.len != 0) {
            // 块内步进只更新落点，保留前进路径。
            if (entries.items[self.cursor].start == visit.start) {
                entries.items[self.cursor] = visit;
                return;
            }
            entries.shrinkRetainingCapacity(self.cursor + 1);
            if (entries.items.len == limit) _ = entries.orderedRemove(0);
        }
        entries.append(a, visit) catch @panic("OOM");
        self.cursor = entries.items.len - 1;
        self.reveal = true;
    }

    fn next(self: *const Trail, forward: bool) ?usize {
        if (forward) return if (self.cursor + 1 < self.entries.items.len) self.cursor + 1 else null;
        return if (self.cursor > 0) self.cursor - 1 else null;
    }
};

const Functions = std.AutoHashMapUnmanaged(u64, Trail);

pub const State = struct {
    tabs: [@import("tab_layout.zig").limit]Functions = @splat(.empty),

    fn release(a: Allocator, functions: *Functions) void {
        var it = functions.valueIterator();
        while (it.next()) |trail| trail.entries.deinit(a);
        functions.deinit(a);
    }

    pub fn deinit(self: *State, a: Allocator) void {
        for (&self.tabs) |*functions| release(a, functions);
        self.* = .{};
    }

    pub fn close(self: *State, a: Allocator, index: usize) void {
        release(a, &self.tabs[index]);
        std.mem.copyForwards(Functions, self.tabs[index .. self.tabs.len - 1], self.tabs[index + 1 ..]);
        self.tabs[self.tabs.len - 1] = .empty;
    }

    pub fn move(self: *State, from: usize, to: usize) void {
        const tab = self.tabs[from];
        if (from < to) {
            std.mem.copyForwards(Functions, self.tabs[from..to], self.tabs[from + 1 .. to + 1]);
        } else {
            std.mem.copyBackwards(Functions, self.tabs[to + 1 .. from + 1], self.tabs[to..from]);
        }
        self.tabs[to] = tab;
    }
};

/// 图中点选和异步加载完成时已有块地址。
pub fn record(w: *W, start: u64, address: u64) void {
    const a = w.engine.gpa;
    const tab = &w.block_history.tabs[w.tabs.active];
    const result = tab.getOrPut(a, w.current.address) catch @panic("OOM");
    if (!result.found_existing) result.value_ptr.* = .{};
    result.value_ptr.record(a, .{ .start = start, .address = address });
}

/// 跳转到已缓存的图时立即记录，连续导航无需等待绘制。
pub fn observe(w: *W) void {
    if (w.current.kind != .graph) return;
    const page = w.page() orelse return;
    if (page.blocks.len < 2) return;
    const focus = graph.Focus.find(page.blocks, w.selected_address) orelse return;
    record(w, page.blocks[focus.block].start, w.selected_address);
}

pub fn current(w: *const W) ?*Trail {
    if (w.current.kind != .graph or w.page() == null) return null;
    return w.block_history.tabs[w.tabs.active].getPtr(w.current.address);
}

pub fn available(w: *const W, forward: bool) bool {
    const trail = current(w) orelse return false;
    return trail.next(forward) != null;
}

pub fn travel(w: *W, forward: bool) void {
    const trail = current(w) orelse return;
    jump(w, trail, trail.next(forward) orelse return);
}

/// 仅移动指令选择，保留工作区的返回栈。
pub fn jump(w: *W, trail: *Trail, index: usize) void {
    trail.cursor = index;
    trail.reveal = true;
    w.operand = null;
    w.panels.pick(w, .graph, trail.entries.items[index].address);
    w.diagram.locateSelection();
}
