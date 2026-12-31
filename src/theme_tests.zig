const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const expect = std.testing.expect;
const a = std.testing.allocator;
const io = std.testing.io;

fn channel(x: f32) f32 {
    return if (x <= 0.04045) x / 12.92 else std.math.pow(f32, (x + 0.055) / 1.055, 2.4);
}

fn luminance(color: ui.Color) f32 {
    return 0.2126 * channel(color.r) + 0.7152 * channel(color.g) + 0.0722 * channel(color.b);
}

fn readable(text: ui.Color, surface: ui.Color) !void {
    const x = luminance(text);
    const y = luminance(surface);
    try expect((@max(x, y) + 0.05) / (@min(x, y) + 0.05) >= 4.5);
}

test "系统外观实时切换，正文、选中行与四套语法配色均可读" {
    const v = @import("style.zig");
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const settings = &state.workspace.theme;
    for ([_]ui.Theme{ .light, .dark_theme, .light }) |appearance| {
        t.theme = appearance;
        t.frame();
        try expect(t.ctx.theme.dark == appearance.dark);
        try expect((luminance(t.ctx.theme.background) < 0.5) == appearance.dark);
        try readable(t.ctx.theme.accent_text, t.ctx.theme.accent);
        for ([_]ui.Color{ v.bg, v.panel, v.elevated, v.hover, v.selected }) |surface| {
            for ([_]ui.Color{ v.ink, v.muted, v.faint, v.accent, v.mint, v.gold, v.red, v.blue, v.purple }) |color| try readable(color, surface);
        }
        for (std.enums.values(@TypeOf(settings.active))) |theme| {
            settings.active = theme;
            const p = settings.colors(false);
            for ([_]ui.Color{ p.keyword, p.typename, p.function, p.parameter, p.field, p.literal, p.string, p.comment, p.focus }) |color| {
                try readable(color, v.bg);
                try readable(color, v.selected);
            }
        }
    }
    const normal = luminance(v.faint);
    t.ctx.access.increase_contrast = true;
    t.frame();
    try expect(luminance(v.faint) < normal);
    t.ctx.access.reduce_transparency = true;
    try expect(v.scrim(&t.ctx, 0.78).a == 1);
}

test "伪代码配色预览可以取消，确认后跨工作区恢复" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const file = try std.fs.path.join(a, &.{ dir, "shortcuts.json" });
    defer a.free(file);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.keys.load(a, io, file);
    w.theme.load(w);
    w.open(@import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so");
    try @import("test_support.zig").finish(&state, &t);
    w.openAt(0x1000, .pseudocode);
    try @import("test_support.zig").finish(&state, &t);
    const p = w.page().?;
    const lineText = @import("pseudocode.zig").lineText;
    const spans = try a.alloc(ui.Span, p.index.row(0).len);
    defer a.free(spans);
    const idx = for (p.index.row(0), 0..) |token, i| {
        if (token.is("type")) break i;
    } else return error.NoType;
    _ = lineText(w, &t.ctx, p, 0, spans);
    const initial = spans[idx].color;
    try expect(t.shortcut(.{ .key = 't', .ctrl = true, .alt = true }));
    t.settle(0.15);
    try t.clickText("暮色");
    t.settle(0.1);
    _ = lineText(w, &t.ctx, p, 0, spans);
    try expect(!std.meta.eql(initial, spans[idx].color));
    t.key(.escape);
    t.settle(0.1);
    _ = lineText(w, &t.ctx, p, 0, spans);
    try expect(std.meta.eql(initial, spans[idx].color));
    t.resize(390, 680);
    w.openDialog(.theme);
    t.settle(0.2);
    t.key(.right);
    t.settle(0.12);
    try t.clickText("应用配色");
    t.settle(0.12);
    try expect(w.dialog == null and w.theme.active == .lagoon and !w.book.dirty);
    var other = State.init(a, io);
    defer other.deinit();
    other.workspace.keys.load(a, io, file);
    other.workspace.theme.load(&other.workspace);
    try expect(other.workspace.theme.active == .lagoon);
    try tmp.dir.writeFile(io, .{ .sub_path = "pseudocode-theme.json", .data = "invalid" });
    other.workspace.theme.load(&other.workspace);
    try expect(other.workspace.theme.active == .classic and other.workspace.theme.warning);
}
