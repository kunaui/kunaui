const std = @import("std");
const source = @import("mcp_source.zig");
const tools = @import("mcp_tools.zig");
const Row = @import("mcp_changes.zig").Row;
const W = @import("workspace.zig").Workspace;

// 请求内存保留到应答。撤销借用历史栈顶，其他提案独占事务。
pub const Proposal = struct {
    staged: source.Staged,
    serial: u64,
    rows: []const Row,
    undo: bool,
    owner: ?u64,
    sequence: u64,
    decision: enum { waiting, accept, reject } = .waiting,

    pub fn apply(self: Proposal, w: *W) !source.Outcome {
        if (self.decision != .accept or (self.staged.tx.needsSource() and self.sequence != w.types.sequence)) {
            self.staged.tx.abort();
            return if (self.decision == .reject) error.UserRejected else error.EditConflict;
        }
        return self.staged.apply(w);
    }
};

pub fn prepare(a: std.mem.Allocator, w: *W, name: []const u8, args: std.json.Value, allow_source: bool) !?u64 {
    if (w.mcp.approval != null) return error.Busy;
    var owner: ?u64 = null;
    const candidate = if (std.meta.stringToEnum(source.Tool, name)) |tool|
        try source.prepare(a, w, tool, args, allow_source)
    else blk: {
        const note = try tools.prepareChange(a, w, if (std.mem.eql(u8, name, "rename")) .rename else .set_comment, args);
        owner = note.owner;
        break :blk note.staged;
    };
    const staged = candidate orelse return owner;
    errdefer staged.tx.abort();
    var rows = staged.tx.preview();
    if (rows.len == 0) return error.EmptyPreview;
    if (staged.tx.reverse) {
        const inverse = try a.dupe(Row, rows);
        for (inverse) |*row| std.mem.swap([]const u8, &row.before, &row.after);
        rows = inverse;
    }
    w.mcp.serial += 1;
    w.mcp.approval = .{ .staged = staged, .serial = w.mcp.serial, .rows = rows, .undo = staged.tx.reverse, .owner = owner, .sequence = w.types.sequence };
    return owner;
}
