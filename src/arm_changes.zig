const std = @import("std");
const Allocator = std.mem.Allocator;
const Entry = @import("arm_patch.zig").Entry;
const W = @import("workspace.zig").Workspace;

const Change = struct {
    index: usize,
    exists: bool,
    replacement: ?Entry,
};

pub const Store = struct {
    rows: std.ArrayList(Entry) = .empty,
    pending: ?Change = null,

    pub fn deinit(s: *Store, a: Allocator) void {
        for (s.rows.items) |p| a.free(p.text);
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
        return if (i < s.rows.items.len and s.rows.items[i].address == address) s.rows.items[i] else null;
    }

    pub fn restore(s: *Store, a: Allocator, rows: []const Entry, size: u64) !void {
        try s.rows.ensureTotalCapacity(a, rows.len);
        for (rows, 0..) |item, i| {
            if (item.address % 4 != 0 or size -| item.offset < 4 or (i != 0 and rows[i - 1].address >= item.address) or
                std.mem.eql(u8, &item.before, &item.after) or item.text.len == 0 or item.text.len > @import("arm_assemble.zig").max_input) return error.InvalidDatabase;
            for (item.text) |ch| if (!std.ascii.isPrint(ch) and ch != '\t') return error.InvalidDatabase;
            var p = item;
            p.text = try a.dupe(u8, item.text);
            s.rows.appendAssumeCapacity(p);
        }
    }

    // 保存任务借用已提交的记录。编辑框内容单独复制到任务内。
    pub fn snapshot(s: *const Store, a: Allocator) ![]const Entry {
        const rows = s.rows.items;
        const change = s.pending orelse return rows;
        const i = change.index;
        const tail = rows[i + @as(usize, @intFromBool(change.exists)) ..];
        const out = try a.alloc(Entry, i + @as(usize, @intFromBool(change.replacement != null)) + tail.len);
        @memcpy(out[0..i], rows[0..i]);
        if (change.replacement) |p| {
            out[i] = p;
            out[i].text = try a.dupe(u8, p.text);
        }
        @memcpy(out[out.len - tail.len ..], tail);
        return out;
    }

    pub fn save(s: *Store, w: *W, address: u64, replacement: ?Entry) void {
        const i = s.position(address);
        const exists = i < s.rows.items.len and s.rows.items[i].address == address;
        if (replacement) |p| {
            for (s.rows.items) |other| {
                if (other.address == address) continue;
                if (@max(p.offset, other.offset) - @min(p.offset, other.offset) < 4) {
                    w.dialog_error = "与已有补丁的文件位置重叠。";
                    return;
                }
            }
        } else if (!exists) return;
        w.dialog_error = null;
        s.pending = .{ .index = i, .exists = exists, .replacement = replacement };
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        w.save(@import("recent.zig").suggest(w, &buf));
        if (w.database == null) s.failed(w);
    }

    pub fn failed(s: *Store, w: *W) void {
        if (s.pending == null) return;
        s.pending = null;
        w.dialog_error = "补丁未保存，原记录未变。请检查当前库或使用「数据库另存为」。";
    }

    // 仅在数据库原子替换成功后更新界面。
    pub fn committed(s: *Store, w: *W, saved: []const Entry) void {
        const change = s.pending orelse return;
        s.pending = null;
        const a = w.engine.gpa;
        const i = change.index;
        if (change.exists) a.free(s.rows.orderedRemove(i).text);
        if (change.replacement != null) {
            var p = saved[i];
            p.text = a.dupe(u8, p.text) catch @panic("OOM");
            s.rows.insert(a, i, p) catch @panic("OOM");
        }
        w.arm_edit.cursor = @min(i, s.rows.items.len -| 1);
        w.arm_edit.written.clear();
        if (w.dialog == .arm_edit) w.dialog = null;
    }
};
