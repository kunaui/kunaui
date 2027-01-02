const std = @import("std");
const ui = @import("nanoui").ui;
const Group = @import("windows.zig").Group;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const finish = @import("test_support.zig").finish;
const a = std.testing.allocator;
const io = std.testing.io;

fn click(t: *ui.Tester, label: []const u8) !void {
    try t.clickText(label);
    t.settle(0.12);
}

test "代码字体独立预览、取消、跨窗同步及重载，实际字形定位操作数和参数" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const file = try std.fs.path.join(a, &.{ dir, "recent.json" });
    defer a.free(file);
    var windows: Group = .{ .gpa = a, .io = io, .file = file };
    defer windows.deinit();
    const state = try windows.open(null);
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, .init(state, @import("app.zig").State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    t.frame();
    try expect(t.shortcut(.{ .ctrl = true, .alt = true, .key = 'u' }));
    t.settle(0.2);
    const sample = "return item→id + 1;";
    const initial = t.findText(sample) orelse return error.MissingPreview;
    const spacing = t.findText("1.0 pt") orelse return error.MissingSpacing;
    t.click(spacing.x + spacing.w + 20, spacing.y + spacing.h / 2);
    t.settle(0.1);
    const wider = t.findText(sample) orelse return error.MissingPreview;
    try expect(t.hasText("1.5 pt") and wider.w > initial.w and w.fonts.active.source.tracking == 1);
    try click(&t, "Liberation");
    try click(&t, "+");
    try expect(t.hasText("15 pt") and t.hasText("14 pt"));
    t.key(.escape);
    t.settle(0.12);
    try expect(w.dialog == null and w.fonts.active.assembly.style().family == null);
    const other = try windows.open(null);
    other.workspace.openDialog(.fonts);
    other.workspace.fonts.source.name.set("draft");
    w.openDialog(.fonts);
    t.resize(390, 680);
    t.settle(0.2);
    try click(&t, "Liberation");
    w.fonts.assembly.size = 22;
    try expect(w.fonts.source.tracking == 1);
    w.fonts.assembly.tracking = 0.5;
    w.fonts.source.tracking = 3;
    w.fonts.source.name.set("Adwaita Mono");
    w.fonts.source.size = 19;
    t.settle(0.15);
    try click(&t, "应用字体");
    try expect(w.dialog == null and !w.book.dirty);
    try equal("draft", other.workspace.fonts.source.name.text());
    try expect(other.workspace.fonts.active.source.style().tracking == 3);
    try equal("Liberation Mono", other.workspace.fonts.active.assembly.style().family.?);
    const next = try windows.open(null);
    const restored = &next.workspace.fonts.active;
    try equal("Adwaita Mono", restored.source.style().family.?);
    try expect(restored.assembly.size == 22 and restored.source.size == 19);
    try expect(restored.assembly.style().tracking == 0.5 and restored.source.style().tracking == 3);
    t.resize(1200, 780);
    w.open(@import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so");
    try finish(state, &t);
    try expect(w.jump("joined"));
    try finish(state, &t);
    const n = t.findText("RDX,[0x2000]") orelse return error.MissingOperand;
    t.click(n.x + n.w * 0.79, n.y + n.h / 2);
    t.settle(0.15);
    try expect(w.operand != null and t.hasText("8192"));
    t.key(.f5);
    try finish(state, &t);
    const r = t.findText("  status = (a0) ? 1 : 0;") orelse return error.MissingCode;
    t.click(r.x + r.w * 13 / 24, r.y + r.h / 2);
    t.settle(0.1);
    try expect(w.selected_address == 0x1008 and w.source.selected(w.page().?).?.is("parameter"));
    w.openDialog(.fonts);
    t.settle(0.1);
    try click(&t, "恢复默认");
    try click(&t, "应用字体");
    try expect(other.workspace.fonts.active.source.size == 14 and restored.assembly.style().family == null);
    try expect(restored.source.tracking == 1 and restored.assembly.tracking == 0);
    try tmp.dir.writeFile(io, .{ .sub_path = "code-fonts.json", .data =
        \\{"assembly":{"family":"Mono","size":22},"source":{"family":"Adwaita Mono","size":15}}
    });
    const legacy = try windows.open(null);
    try expect(!legacy.workspace.fonts.warning and legacy.workspace.fonts.active.source.size == 15);
    try expect(legacy.workspace.fonts.active.source.tracking == 1 and legacy.workspace.fonts.active.assembly.tracking == 0);
    try tmp.dir.writeFile(io, .{ .sub_path = "code-fonts.json", .data =
        \\{"assembly":{"family":"Mono","size":22},"source":{"family":"bad","size":255}}
    });
    const invalid = try windows.open(null);
    try expect(invalid.workspace.fonts.warning and invalid.workspace.fonts.active.assembly.size == 14);
}
