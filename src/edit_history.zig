const std = @import("std");
const core = @import("mcp_history.zig");
const W = @import("workspace.zig").Workspace;
const Note = @import("notes.zig").Note;
const kuna = @import("kuna.zig");

pub const State = struct {
    past: core.History = .{},
    future: core.History = .{},
    browser: @import("history_view.zig").State = .{},

    agent: @import("agent_history.zig").Archive = .{},
    const Saved = struct { past: []const core.Saved, future: []const core.Saved, agent: @import("agent_history.zig").Saved = &.{} };

    // 保存任务不能借用可能被下一次编辑释放的记录。
    pub fn encode(self: *const State, a: std.mem.Allocator) !?[]const u8 {
        return self.encodePending(a, null);
    }

    pub fn encodePending(self: *const State, a: std.mem.Allocator, pending: ?core.Transaction) !?[]const u8 {
        var past = self.past;
        var future = self.future;
        if (pending) |tx| tx.projectPatch(&past, &future);
        if (past.len + future.len + self.agent.len == 0) return null;
        const data = Saved{
            .past = try past.snapshot(a),
            .future = try future.snapshot(a),
            .agent = try self.agent.snapshot(a, &past, &future),
        };
        return try std.json.Stringify.valueAlloc(a, data, .{});
    }

    pub fn restore(self: *State, gpa: std.mem.Allocator, scratch: std.mem.Allocator, pages: *const @import("project.zig").Cache, bytes: []const u8) !void {
        const data = try std.json.parseFromSliceLeaky(Saved, scratch, bytes, .{});
        errdefer self.deinit();
        try self.past.restore(gpa, scratch, pages, data.past);
        try self.future.restore(gpa, scratch, pages, data.future);
        try self.agent.restore(gpa, scratch, pages, &self.past, &self.future, data.agent);
    }

    pub fn deinit(self: *State) void {
        self.past.deinit();
        self.future.deinit();
        self.agent.deinit();
    }
};

fn remember(w: *W, notes: []const Note, changes: []const core.Code, text: []const u8) void {
    const tx = core.Transaction.create(w, notes, changes, text) catch @panic("OOM");
    if (tx) |entry| entry.remember(w);
}

pub fn note(w: *W, value: Note) void {
    remember(w, &.{value}, &.{}, w.types.text);
}

pub fn source(w: *W, before: *const kuna.Snapshot, after: *const kuna.Snapshot) void {
    remember(w, &.{}, &.{.{ .address = after.request.address, .edits = .{ .before = before.request.edits, .after = after.request.edits } }}, w.types.text);
}

pub fn declarations(w: *W, text: []const u8) void {
    remember(w, &.{}, &.{}, text);
}

pub fn signatures(w: *W, a: std.mem.Allocator, requests: []const kuna.Request) void {
    const changes = a.alloc(core.Code, requests.len) catch @panic("OOM");
    for (requests, changes) |req, *dest| {
        const page = w.pages.get(.{ .kind = .pseudocode, .address = req.address });
        dest.* = .{ .address = req.address, .edits = .{ .before = if (page) |p| p.request.edits else &.{}, .after = req.edits } };
    }
    remember(w, &.{}, changes, w.types.text);
}

fn restoredPage(w: *const W) ?*const kuna.Snapshot {
    if (w.current.kind != .pseudocode) return null;
    const page = w.page() orelse return null;
    const count = page.request.edits.len;
    return if (count > 0 and count <= page.restored_edits) page else null;
}

pub fn available(w: *const W, redo: bool) bool {
    if (w.inventory == null or w.busy() or w.database != null) return false;
    if (redo) return w.edits.future.len != 0;
    return w.edits.past.len != 0 or restoredPage(w) != null;
}

pub fn run(w: *W, redo: bool) void {
    if (!available(w, redo)) return;
    const stack = if (redo) &w.edits.future else &w.edits.past;
    const tx = if (stack.len > 0) stack.replay(redo) else blk: {
        // 旧数据库只保存函数内的断言，按末项逐条撤销。
        const page = restoredPage(w) orelse return;
        const all = page.request.edits;
        const item = core.Code{ .address = page.request.address, .edits = .{ .before = all[0 .. all.len - 1], .after = all } };
        var step = (core.Transaction.create(w, &.{}, &.{item}, w.types.text) catch @panic("OOM")).?;
        step.origin = .restored;
        step.reverse = true;
        break :blk step;
    };
    tx.check(w) catch {
        tx.abort();
        return w.error_message.set("目标已被其他操作修改，保留当前内容。");
    };
    w.error_message.clear();
    if (tx.patchChange() != null) return w.arm_edit.patches.replay(w, tx);
    if (!tx.needsSource()) return tx.commit(w);
    if (w.offline) {
        tx.abort();
        return w.error_message.set("原文件不可用，请重新关联后再修改伪代码。");
    }
    w.types.applyTransaction(w, tx, &.{});
}
