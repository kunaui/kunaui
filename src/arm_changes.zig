const std = @import("std");
const Allocator = std.mem.Allocator;
const Entry = @import("arm_patch.zig").Entry;
const regions = @import("arm_region.zig");
const W = @import("workspace.zig").Workspace;

const Transaction = @import("mcp_history.zig").Transaction;

pub fn validateEntry(item: Entry, size: u64) !void {
    if (item.region) |r| {
        r.validate(item.address) catch return error.InvalidDatabase;
        if (!std.mem.eql(u8, &item.before, &regions.bytes(r.original[0]))) return error.InvalidDatabase;
    } else if (std.mem.eql(u8, &item.before, &item.after)) return error.InvalidDatabase;
    if (item.address % 4 != 0 or size -| item.offset < item.size() or item.listing.len > 128 * 1024 or
        item.text.len == 0 or item.text.len > @import("arm_assemble.zig").max_input) return error.InvalidDatabase;
    for (item.text) |ch| if (!std.ascii.isPrint(ch) and ch != '\t') return error.InvalidDatabase;
}

const Change = struct {
    tx: Transaction,
    index: usize,
    remove: ?usize,
    replacement: ?Entry,
};

pub const Store = struct {
    rows: std.ArrayList(Entry) = .empty,
    pending: ?Change = null,
    revision: u64 = 0,

    pub fn deinit(s: *Store, a: Allocator) void {
        if (s.pending) |change| change.tx.abort();
        for (s.rows.items) |p| p.deinit(a);
        s.rows.deinit(a);
        s.* = .{};
    }

    fn position(s: *const Store, address: u64) usize {
        var lo: usize = 0;
        var hi = s.rows.items.len;
        while (lo < hi) {
            const i = lo + (hi - lo) / 2;
            if (s.rows.items[i].address < address) lo = i + 1 else hi = i;
        }
        return lo;
    }

    pub fn find(s: *const Store, address: u64) ?Entry {
        const i = s.position(address);
        if (i < s.rows.items.len and s.rows.items[i].address == address) return s.rows.items[i];
        if (i == 0) return null;
        const previous = s.rows.items[i - 1];
        return if (address - previous.address < previous.size()) previous else null;
    }

    pub fn method(s: *const Store, owner: u64) ?Entry {
        for (s.rows.items) |e| {
            const r = e.region orelse continue;
            if (r.method) |m| if (m.owner == owner) return e;
        }
        return null;
    }

    pub fn sameMethod(x: Entry, y: Entry) bool {
        const a = (x.region orelse return false).method orelse return false;
        const b = (y.region orelse return false).method orelse return false;
        return a.owner == b.owner;
    }

    pub fn restore(s: *Store, a: Allocator, rows: []const Entry, size: u64) !void {
        try s.rows.ensureTotalCapacity(a, rows.len);
        for (rows, 0..) |item, i| {
            try validateEntry(item, size);
            if (i != 0 and item.address -| rows[i - 1].address < rows[i - 1].size()) return error.InvalidDatabase;
            s.rows.appendAssumeCapacity(try item.clone(a));
        }
        regions.checkSlots(a, rows) catch return error.InvalidDatabase;
        _ = regions.addition(rows) catch return error.InvalidDatabase;
        s.revision +%= 1;
    }

    // 保存任务借用已提交的记录。编辑框内容单独复制到任务内。
    pub fn snapshot(s: *const Store, a: Allocator) ![]const Entry {
        const rows = s.rows.items;
        const change = s.pending orelse return rows;
        const i = change.index;
        const out = try a.alloc(Entry, rows.len - @as(usize, @intFromBool(change.remove != null)) + @as(usize, @intFromBool(change.replacement != null)));
        var next: usize = 0;
        for (rows, 0..) |entry, j| {
            if (change.remove == j) continue;
            if (next == i and change.replacement != null) next += 1;
            out[next] = entry;
            next += 1;
        }
        if (change.replacement) |p| out[i] = try p.clone(a);
        return out;
    }

    pub fn save(s: *Store, w: *W, address: u64, replacement: ?Entry) void {
        s.stage(w, address, replacement, null);
    }

    pub fn replay(s: *Store, w: *W, tx: Transaction) void {
        const p = tx.patchChange().?;
        const key = p.after orelse p.before.?;
        if (p.after) |after| validateEntry(after, w.inventory.?.request.stamp.?.size) catch return w.error_message.set("补丁与当前文件范围不匹配。");
        s.stage(w, key.address, p.after, tx);
        if (s.pending == null) w.error_message.set(w.dialog_error orelse "补丁已变更，保留当前内容。");
    }

    fn stage(s: *Store, w: *W, address: u64, replacement: ?Entry, replay_tx: ?Transaction) void {
        if (s.pending != null or w.database != null) return;
        var i = s.position(address);
        var remove: ?usize = null;
        if (replacement) |p| {
            for (s.rows.items, 0..) |other, j| {
                if ((other.address == address and other.region == null and p.region == null) or sameMethod(other, p)) {
                    if (remove != null) {
                        w.dialog_error = "同一方法有多组补丁，请先在 Ctrl+P 中移除。";
                        return;
                    }
                    remove = j;
                    if (j < i) i -= 1;
                    continue;
                }
                if (regions.overlaps(p, other)) {
                    w.dialog_error = "与已有补丁的文件位置重叠。";
                    return;
                }
            }
        } else {
            if (i == s.rows.items.len or s.rows.items[i].address != address) return;
            remove = i;
        }
        w.dialog_error = null;
        const before = if (remove) |j| s.rows.items[j] else null;
        const a = w.engine.gpa;
        if (replay_tx) |tx| {
            const expected = tx.patchChange().?.before;
            if ((before == null) != (expected == null)) return;
            if (before != null) {
                var arena = std.heap.ArenaAllocator.init(a);
                defer arena.deinit();
                const current = std.json.Stringify.valueAlloc(arena.allocator(), before, .{}) catch @panic("OOM");
                const previous = std.json.Stringify.valueAlloc(arena.allocator(), expected, .{}) catch @panic("OOM");
                if (!std.mem.eql(u8, current, previous)) return;
            }
        }
        const tx = replay_tx orelse Transaction.forPatch(a, .{ .before = before, .after = replacement }) catch @panic("OOM");
        s.pending = .{ .index = i, .remove = remove, .replacement = tx.patchChange().?.after, .tx = tx };
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        w.save(@import("recent.zig").suggest(w, &buf));
        if (w.database == null) s.failed(w);
    }

    pub fn failed(s: *Store, w: *W) void {
        const change = s.pending orelse return;
        change.tx.abort();
        s.pending = null;
        w.dialog_error = "补丁未保存，原记录未变。请检查当前库或使用「数据库另存为」。";
    }

    // 仅在数据库原子替换成功后更新界面。
    pub fn committed(s: *Store, w: *W, saved: []const Entry) void {
        const change = s.pending orelse return;
        s.pending = null;
        const a = w.engine.gpa;
        const i = change.index;
        if (change.remove) |j| s.rows.orderedRemove(j).deinit(a);
        if (change.replacement != null) {
            const p = saved[i].clone(a) catch @panic("OOM");
            s.rows.insert(a, i, p) catch @panic("OOM");
        }
        if (change.tx.origin == .desktop) change.tx.commit(w) else change.tx.remember(w);
        s.revision +%= 1;
        w.source = .{};
        w.listing.clear();
        w.panels.last_code = null;
        w.operand = null;
        w.register_name = "";
        if (w.cached(.pseudocode)) |page| if (w.panels.code_line) |line| {
            w.panels.code_line = if (line < page.lines.len) line else null;
        };
        w.arm_edit.cursor = @min(i, s.rows.items.len -| 1);
        w.arm_edit.written.clear();
        if (w.dialog == .pseudo_patch) w.arm_edit.expression.cancel();
        if (w.dialog == .arm_edit or w.dialog == .pseudo_patch) w.dialog = null;
    }
};
