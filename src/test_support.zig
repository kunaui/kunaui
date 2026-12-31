const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;

// 对话框覆盖工具栏，两处可能有同名按钮。
pub fn clickTop(t: *ui.Tester, text: []const u8) !void {
    var nodes = std.mem.reverseIterator(t.ctx.nodes.items);
    while (nodes.next()) |node| {
        if (node.content != .text or !std.mem.eql(u8, node.content.text.str, text)) continue;
        const r = node.rect;
        t.click(r.x + r.w / 2, r.y + r.h / 2);
        t.settle(0.12);
        return;
    }
    return error.TextNotFound;
}

pub fn waitForJobs(state: *State, t: *ui.Tester) !void {
    const w = &state.workspace;
    for (0..500) |_| {
        if (w.loading == null and w.database == null) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake);
        t.frame();
    }
    try std.testing.expect(w.loading == null and w.database == null);
    t.settle(0.3);
}

pub fn finish(state: *State, t: *ui.Tester) !void {
    try waitForJobs(state, t);
    const w = &state.workspace;
    if (w.error_message.text().len > 0) {
        std.debug.print("Kuna: {s}\n", .{w.error_message.text()});
        return error.KunaFailed;
    }
}
