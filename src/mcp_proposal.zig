const std = @import("std");
const W = @import("workspace.zig").Workspace;
const A = std.mem.Allocator;
const Evidence = struct { caller: []const u8, site: []const u8, type_name: []const u8 };
const Row = struct {
    position: ?usize,
    name: []const u8,
    current: []const u8,
    inferred: ?[]const u8,
    conflict: bool,
    evidence_count: usize,
    evidence: []const Evidence,
};

fn hex(a: A, address: u64) ![]const u8 {
    return std.fmt.allocPrint(a, "0x{x}", .{address});
}

pub fn read(a: A, w: *const W, address: u64) ![]const u8 {
    const page = w.pages.get(.{ .kind = .pseudocode, .address = address }) orelse return error.NotCached;
    const proposal = try @import("recover_proto.zig").propose(a, page, &w.pages);
    // 保留完整结论，只对逐项证据限量。
    const rows = try a.alloc(Row, @min(32, proposal.rows.len));
    var truncated = rows.len < proposal.rows.len;
    for (rows, proposal.rows[0..rows.len]) |*dest, row| {
        const evidence = try a.alloc(Evidence, @min(4, row.evidence.len));
        if (evidence.len < row.evidence.len) truncated = true;
        for (evidence, row.evidence[0..evidence.len]) |*site, item| {
            site.* = .{ .caller = try hex(a, item.caller), .site = try hex(a, item.site), .type_name = item.type_name };
        }
        dest.* = .{ .position = row.position, .name = row.name, .current = row.current, .inferred = row.inferred, .conflict = row.conflict, .evidence_count = row.evidence.len, .evidence = evidence };
    }
    const entry = try hex(a, address);
    var count = rows.len;
    while (true) {
        const json = try std.json.Stringify.valueAlloc(a, .{
            .address = entry,
            .original = if (proposal.original.len > 2048) null else proposal.original,
            .proposed = proposal.proposed,
            .reason = proposal.reason,
            .calls = proposal.calls,
            .skipped = proposal.skipped,
            .conflicts = proposal.conflicts,
            .rows = rows[0..count],
            .truncated = truncated or proposal.original.len > 2048,
        }, .{});
        if (json.len <= 37 * 1024) return json;
        truncated = true;
        count /= 2;
    }
}
