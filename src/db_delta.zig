const std = @import("std");
const db = @import("database.zig");
const Io = std.Io;
const A = std.mem.Allocator;

pub const Publication = struct {
    base: ?db.Revision = null,
    next: ?db.Source = null,
    entries: []const db.Entry = &.{},
    refs: []db.Ref = &.{},
    reused: usize = 0,
};

// 同目录复制基础库，支持写时复制的系统可复用未改动的块。
pub fn stage(io: Io, path: []const u8, file: Io.File, size: u64, progress: ?*db.Progress) !void {
    const original = try Io.Dir.cwd().openFile(io, path, .{ .follow_symlinks = false });
    defer original.close(io);
    var buf: [64 * 1024]u8 = undefined;
    var reader = original.reader(io, &.{});
    var writer = file.writer(io, &buf);
    var left = size;
    while (left > 0) {
        if (progress) |p| try p.check();
        const amount: usize = @intCast(@min(left, 8 * 1024 * 1024));
        if (try writer.interface.sendFileAll(&reader, .limited(amount)) != amount) return error.DatabaseChanged;
        left -= amount;
    }
    try writer.interface.flush();
    try file.sync(io);
}

// 只扫描主键索引。删除已替换或移除的行，保留页不读取 BLOB。
pub fn prune(a: A, base: anytype, result: *Publication, progress: ?*db.Progress) !void {
    var kept: std.AutoHashMapUnmanaged(i64, usize) = .empty;
    defer kept.deinit(a);
    try kept.ensureTotalCapacity(a, @intCast(result.entries.len));
    for (result.entries, 0..) |entry, i| {
        const ref = entry.ref orelse continue;
        if (ref.temporary) continue;
        if (kept.contains(ref.row)) return error.DuplicateEntry;
        kept.putAssumeCapacityNoClobber(ref.row, i);
        result.refs[i] = ref;
    }
    result.reused = kept.count();
    var obsolete: std.ArrayList(i64) = .empty;
    defer obsolete.deinit(a);
    {
        const rows = try base.prepare("SELECT rowid,kind,address FROM entries INDEXED BY sqlite_autoindex_entries_1");
        defer rows.close();
        while (try rows.next()) {
            if (progress) |p| try p.check();
            const row = try rows.integer(0);
            if (kept.fetchRemove(row)) |pair| {
                const entry = result.entries[pair.value];
                if (!std.mem.eql(u8, entry.kind, try rows.kind(1)) or entry.address != @as(u64, @bitCast(try rows.integer(2)))) return error.DatabaseChanged;
            } else try obsolete.append(a, row);
        }
    }
    if (kept.count() != 0) return error.DatabaseChanged;
    if (obsolete.items.len == 0) return;
    const del = try base.prepare("DELETE FROM entries WHERE rowid=?");
    defer del.close();
    for (obsolete.items) |row| {
        if (progress) |p| try p.check();
        try del.removeRow(row);
    }
}
