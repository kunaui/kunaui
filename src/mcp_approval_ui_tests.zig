const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const Transaction = @import("mcp_history.zig").Transaction;
const expect = std.testing.expect;
const a = std.testing.allocator;

fn view(w: *W, c: *ui.Context) void {
    const root = ui.div(c).column().sizeFull();
    defer root.end();
    @import("style.zig").space(c);
    @import("mcp_approval_ui.zig").view(w, c);
}

test "MCP 审批 · 长注释可滚动，换批后松开鼠标不会误批准" {
    var w = W.init(a, std.testing.io);
    defer w.deinit();
    const body: [300]u8 = @splat('a');
    const text = "首行\n" ++ &body ++ "\n末行";
    var note = w.book.at(0x1000);
    note.comment = text;
    const tx = (try Transaction.create(&w, &.{note}, &.{}, w.types.text)).?;
    defer tx.abort();
    w.mcp.approval = .{
        .staged = .{ .tx = tx },
        .serial = 1,
        .rows = &.{.{ .kind = .comment, .address = note.address, .before = "", .after = text }},
        .undo = false,
        .owner = null,
        .sequence = w.types.sequence,
    };
    defer w.mcp.approval = null;
    var t: ui.Tester = undefined;
    try t.init(a, ui.View.init(&w, view), .{ .width = 320, .height = 390, .scale = 1 });
    defer t.deinit();
    t.settle(0.2);
    const first = t.findText(text) orelse return error.MissingComment;
    try expect(first.y + first.h > t.size.h);
    t.scroll(160, t.size.h - 15, -1000);
    t.settle(0.2);
    const last = t.findText(text) orelse return error.MissingComment;
    try expect(last.y + last.h <= t.size.h and last.y + last.h > t.size.h - 40);
    try t.clickText("复制差异");
    try std.testing.expectEqualStrings("地址注释 0x1000\n- \n+ " ++ text ++ "\n", t.clipboard.items);
    const allow = t.findText("允许编辑") orelse return error.MissingControl;
    t.down(allow.x + allow.w / 2, allow.y + allow.h / 2);
    w.mcp.approval.?.serial += 1;
    t.frame();
    t.up();
    t.settle(0.2);
    try expect(w.mcp.approval.?.decision == .waiting);
    try expect(t.hasText("复制差异") and t.findText(text).?.y == first.y);
    w.dialog = .help;
    t.frame();
    try t.clickText("允许编辑");
    try expect(w.mcp.approval.?.decision == .waiting);
    w.dialog = null;
    t.frame();
    try t.clickText("允许编辑");
    try expect(w.mcp.approval.?.decision == .accept);
}
