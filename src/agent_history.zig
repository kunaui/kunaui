const std = @import("std");
const core = @import("mcp_history.zig");
const W = @import("workspace.zig").Workspace;
const A = std.mem.Allocator;
const limit = 8;

// 普通撤销栈中已有的步骤只存下标。
pub const Link = union(enum) { past: usize, future: usize, detached: core.Saved };
const Ref = struct { step: Link, prior_type: []const u8 = "" };
pub const Saved = []const []const Ref;
const Round = struct {
    id: u64,
    journal: core.Journal = .{},

    fn deinit(r: *Round) void {
        if (r.journal.entries.items.len > 0) r.journal.deinit(r.journal.entries.items[0].arena.child_allocator);
    }
};

pub const Archive = struct {
    rounds: [limit]Round = undefined,
    len: usize = 0,
    dirty: bool = false,
    failed: bool = false,

    pub fn deinit(self: *Archive) void {
        for (self.rounds[0..self.len]) |*r| r.deinit();
        self.* = .{};
    }

    pub fn index(self: *const Archive, id: u64) ?usize {
        for (self.rounds[0..self.len], 0..) |r, i| if (r.id == id) return i;
        return null;
    }

    fn drop(self: *Archive, i: usize) void {
        self.rounds[i].deinit();
        self.len -= 1;
        std.mem.copyForwards(Round, self.rounds[i..self.len], self.rounds[i + 1 .. self.len + 1]);
    }

    pub fn add(self: *Archive, a: A, id: u64, tx: core.Transaction) void {
        // 旧对话也可稍后采纳建议，按最后修改时间排序。
        const round: Round = if (self.index(id)) |i| blk: {
            const existing = self.rounds[i];
            self.len -= 1;
            std.mem.copyForwards(Round, self.rounds[i..self.len], self.rounds[i + 1 .. self.len + 1]);
            break :blk existing;
        } else .{ .id = id };
        if (self.len == limit) self.drop(0);
        self.rounds[self.len] = round;
        self.rounds[self.len].journal.add(a, tx);
        self.len += 1;
        self.dirty = true;
    }

    pub fn remove(self: *Archive, id: u64) void {
        const i = self.index(id) orelse return;
        self.drop(i);
        self.dirty = true;
    }

    pub fn snapshot(self: *const Archive, a: A, past: *const core.History, future: *const core.History) !Saved {
        const out = try a.alloc([]const Ref, self.len);
        var n: usize = 0;
        for (self.rounds[0..self.len]) |r| {
            const steps = try a.alloc(Ref, r.journal.entries.items.len);
            var used: usize = 0;
            for (r.journal.entries.items) |entry| {
                const ref: Link = if (past.chatIndex(entry.chat_id)) |p|
                    .{ .past = past.len - 1 - p }
                else if (future.chatIndex(entry.chat_id)) |f|
                    .{ .future = future.len - 1 - f }
                else if (!entry.undone)
                    .{ .detached = .{ .annotations = entry.annotations, .functions = entry.functions } }
                else
                    continue;
                steps[used] = .{ .step = ref, .prior_type = entry.prior_type };
                used += 1;
            }
            if (used == 0) continue;
            out[n] = steps[0..used];
            n += 1;
        }
        return out[0..n];
    }

    pub fn restore(self: *Archive, gpa: A, scratch: A, pages: *const @import("project.zig").Cache, past: *core.History, future: *core.History, saved: Saved) !void {
        if (saved.len > limit) return error.InvalidDatabase;
        for (saved) |steps| {
            if (steps.len == 0 or steps.len > 24) return error.InvalidDatabase;
            const r = &self.rounds[self.len];
            r.* = .{ .id = past.serial + 1 };
            self.len += 1;
            var owners: @import("chat_targets.zig").Set = .{};
            for (steps) |ref| {
                past.serial += 1;
                const address = try r.journal.restoreStep(gpa, scratch, pages, past, future, ref.step, past.serial, ref.prior_type);
                owners.add(address) catch return error.InvalidDatabase;
            }
        }
    }
};

pub const Browser = struct {
    visible: bool = false,
    selected: u64 = 0,
    confirm: bool = false,
    pending: ?u64 = null,
    notice: ?[]const u8 = null,

    pub fn open(self: *Browser, w: *W) void {
        const archive = &w.edits.agent;
        self.* = .{ .visible = true, .pending = self.pending, .selected = if (archive.len == 0) 0 else archive.rounds[archive.len - 1].id };
        w.chat.write_owner = null;
    }

    pub fn rollback(self: *Browser, w: *W) void {
        if (self.pending != null or @import("chat_review.zig").busy(w)) return;
        const archive = &w.edits.agent;
        const i = archive.index(self.selected) orelse return;
        const journal = &archive.rounds[i].journal;
        self.confirm = false;
        if (journal.count() == 0) return;
        self.notice = null;
        const tx = journal.inverse(w) catch |err| {
            self.notice = failure(err);
            return;
        };
        self.pending = self.selected;
        var inverse = tx orelse return self.finish(w);
        inverse.origin = .archived;
        if (inverse.needsSource()) w.types.applyTransaction(w, inverse, &.{}) else inverse.commit(w);
    }

    pub fn finish(self: *Browser, w: *W) void {
        const archive = &w.edits.agent;
        const id = self.pending.?;
        const i = archive.index(id).?;
        const journal = &archive.rounds[i].journal;
        journal.unlink(&w.edits.past);
        journal.unlink(&w.edits.future);
        for (w.chat.turns[0..w.chat.count]) |*turn| {
            if (turn.round_id != id) continue;
            for (turn.review.items) |*item| {
                if (!journal.applied(item.id)) continue;
                item.status = .undone;
                item.failure = "";
                item.message = "";
            }
        }
        for (journal.entries.items) |e| e.undone = true;
        archive.remove(id);
        self.pending = null;
        self.selected = if (archive.len == 0) 0 else archive.rounds[@min(i, archive.len - 1)].id;
        self.notice = "已回滚本轮修改，对话已保留。";
        changed(w);
    }
};

pub fn changed(w: *W) void {
    w.edits.agent.dirty = true;
    w.book.dirty = true;
    w.saved = false;
    w.recovery.changed();
    if (w.database_path.text().len > 0) w.chat.persist = true;
}

pub fn failure(err: anyerror) []const u8 {
    return switch (err) {
        error.Offline => "回滚变量修改需要原文件，请先重新关联。",
        error.OutOfMemory => "内存不足，未回滚。",
        error.AliasChanged => "函数名称已被改动，请先处理后续改名。整轮修改已保留。",
        error.CommentChanged => "注释已被改动，请先处理后续注释。整轮修改已保留。",
        error.SourceChanged => "该函数还有后续伪代码编辑，请先撤销这些编辑。整轮修改已保留。",
        else => "修改发生冲突，整轮修改已保留。",
    };
}
