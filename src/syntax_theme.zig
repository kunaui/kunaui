const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const Token = @import("source.zig").Token;
const v = @import("style.zig");
const Color = ui.Color;
const hex = Color.hex;
const Dir = std.Io.Dir;

pub const Palette = struct {
    name: []const u8,
    keyword: Color,
    typename: Color,
    function: Color,
    parameter: Color,
    field: Color,
    literal: Color,
    string: Color,
    comment: Color,
    focus: Color,

    pub fn color(p: *const Palette, t: Token) Color {
        if (t.is("keyword")) return p.keyword;
        if (t.is("type")) return p.typename;
        if (t.is("function")) return p.function;
        if (t.is("parameter")) return p.parameter;
        if (t.is("field") or t.data() != null) return p.field;
        if (t.is("constant") or t.is("number")) return p.literal;
        if (t.is("string")) return p.string;
        if (t.is("comment")) return p.comment;
        return v.ink;
    }
};

const Theme = enum { classic, lagoon, dusk, contrast };
const Schemes = std.EnumArray(Theme, Palette);
const night = Schemes.init(.{
    .classic = .{
        .name = "经典",
        .keyword = v.night.purple,
        .typename = v.night.purple,
        .function = v.night.blue,
        .parameter = v.night.mint,
        .field = v.night.blue,
        .literal = v.night.gold,
        .string = v.night.mint,
        .comment = v.night.faint,
        .focus = v.night.gold,
    },
    .lagoon = .{
        .name = "海湾",
        .keyword = hex(0x79baff),
        .typename = hex(0x49e2d9),
        .function = hex(0xb2defe),
        .parameter = hex(0xc6ccff),
        .field = hex(0x7edbdc),
        .literal = hex(0xf5bdce),
        .string = hex(0xb4e991),
        .comment = hex(0x92acab),
        .focus = hex(0xffdf89),
    },
    .dusk = .{
        .name = "暮色",
        .keyword = hex(0xff9baf),
        .typename = hex(0xffbb8b),
        .function = hex(0xf6dc94),
        .parameter = hex(0xd7b5ff),
        .field = hex(0xfcaed4),
        .literal = hex(0xc2acff),
        .string = hex(0xf3c5a4),
        .comment = hex(0xb2a3ba),
        .focus = hex(0x8bffdc),
    },
    .contrast = .{
        .name = "高对比",
        .keyword = hex(0xffeb57),
        .typename = hex(0x95ffae),
        .function = hex(0x63edff),
        .parameter = hex(0xffbce5),
        .field = hex(0x8bdcff),
        .literal = hex(0xffbf70),
        .string = hex(0xbdffa4),
        .comment = hex(0xc6d3e2),
        .focus = hex(0xffffff),
    },
});

const day = Schemes.init(.{
    .classic = .{
        .name = "经典",
        .keyword = v.day.purple,
        .typename = v.day.purple,
        .function = v.day.blue,
        .parameter = v.day.mint,
        .field = v.day.blue,
        .literal = v.day.gold,
        .string = v.day.mint,
        .comment = v.day.faint,
        .focus = v.day.gold,
    },
    .lagoon = .{
        .name = "海湾",
        .keyword = hex(0x154d97),
        .typename = hex(0x00605e),
        .function = hex(0x125579),
        .parameter = hex(0x444489),
        .field = hex(0x106062),
        .literal = hex(0x8b3458),
        .string = hex(0x386123),
        .comment = hex(0x435f63),
        .focus = hex(0x724000),
    },
    .dusk = .{
        .name = "暮色",
        .keyword = hex(0x9c2853),
        .typename = hex(0x913d18),
        .function = hex(0x784804),
        .parameter = hex(0x6d3997),
        .field = hex(0x912b68),
        .literal = hex(0x514299),
        .string = hex(0x8b411c),
        .comment = hex(0x67556b),
        .focus = hex(0x005442),
    },
    .contrast = .{
        .name = "高对比",
        .keyword = hex(0x582d00),
        .typename = hex(0x003b22),
        .function = hex(0x00256c),
        .parameter = hex(0x620036),
        .field = hex(0x003759),
        .literal = hex(0x642500),
        .string = hex(0x1d4210),
        .comment = hex(0x303c4a),
        .focus = hex(0x101622),
    },
});

fn scheme(theme: Theme) *const Palette {
    return (if (v.dark) &night else &day).getPtrConst(theme);
}

pub const Settings = struct {
    active: Theme = .classic,
    preview: Theme = .classic,
    warning: bool = false,

    pub fn colors(self: *const Settings, preview: bool) *const Palette {
        return scheme(if (preview) self.preview else self.active);
    }

    fn path(w: *const W) ![]const u8 {
        const keys = w.keys.file orelse return error.MissingSettingsDirectory;
        return std.fs.path.join(w.engine.gpa, &.{ std.fs.path.dirname(keys) orelse ".", "pseudocode-theme.json" });
    }

    pub fn load(self: *Settings, w: *const W) void {
        self.* = .{};
        self.active = read(w) catch |err| {
            self.warning = err != error.FileNotFound;
            return;
        };
    }

    fn read(w: *const W) !Theme {
        const file = try path(w);
        defer w.engine.gpa.free(file);
        const bytes = try Dir.cwd().readFileAlloc(w.engine.io, file, w.engine.gpa, .limited(128));
        defer w.engine.gpa.free(bytes);
        const result = try std.json.parseFromSlice(Theme, w.engine.gpa, bytes, .{});
        defer result.deinit();
        return result.value;
    }

    fn save(self: *Settings, w: *const W) !void {
        const io = w.engine.io;
        const file = try path(w);
        defer w.engine.gpa.free(file);
        var out = try Dir.cwd().createFileAtomic(io, file, .{
            .replace = true,
            .make_path = true,
            .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600),
        });
        defer out.deinit(io);
        var buf: [32]u8 = undefined;
        try out.file.writeStreamingAll(io, try std.fmt.bufPrint(&buf, "\"{s}\"\n", .{@tagName(self.preview)}));
        try out.replace(io);
    }

    pub fn view(self: *Settings, w: *W, c: *ui.Context) bool {
        const narrow = c.size.w < 560;
        const options = [_]Theme{ .classic, .lagoon, .dusk, .contrast };
        const previous = c.shortcut(.{ .key = ui.Shortcut.left }) or c.input.key == .left;
        const next = c.shortcut(.{ .key = ui.Shortcut.right }) or c.input.key == .right;
        if (previous or next) {
            const index = std.mem.findScalar(Theme, &options, self.preview).?;
            self.preview = options[(index + (if (next) @as(usize, 1) else options.len - 1)) % options.len];
            c.input.key = null;
            c.changed = true;
        }
        {
            const row = ui.div(c).row().wFull().gap(7);
            defer row.end();
            for (options) |theme| {
                const p = scheme(theme);
                const selected = theme == self.preview;
                ui.key(c, p.name);
                const button = ui.div(c).column().w(0).grow().h(54).gap(7).center().rounded(6).border(if (selected) v.accent else v.border).bg(if (selected) v.selected else v.bg).hover(if (selected) v.selected else v.hover).control();
                defer button.end();
                c.addA11y(button.index, .button, p.name, if (selected) "已选择" else "", false, true);
                v.text(c, p.name, 13, if (selected) v.accent else v.ink);
                const swatches = ui.div(c).row().gap(3);
                for ([_]Color{ p.keyword, p.typename, p.function, p.parameter, p.literal }) |tint| ui.div(c).size(if (narrow) 8 else 12, 6).rounded(2).bg(tint).end();
                swatches.end();
                if (button.clicked()) self.preview = theme;
            }
        }
        const p = self.colors(true);
        {
            const sample = ui.div(c).column().wFull().grow().rounded(6).bg(v.bg).border(v.border).p(if (narrow) 10 else 16).gap(8).clip();
            defer sample.end();
            const header = ui.div(c).row().wFull().itemsCenter();
            v.text(c, "语法预览", 12, v.muted);
            v.space(c);
            v.text(c, p.name, 12, v.faint);
            header.end();
            v.rule(c);
            const lines = ui.div(c).column().wFull().grow().gap(6).scrollY();
            defer lines.end();
            const size: f32 = if (narrow) 12 else 15;
            code(c, size, 1, &.{ .{ "int", p.typename }, .{ " read", p.function }, .{ "(", v.ink }, .{ "Item *", p.typename }, .{ "item", p.parameter }, .{ ") {", v.ink } });
            code(c, size, 2, &.{.{ "  // 读取可用项", p.comment }});
            code(c, size, 3, &.{ .{ "  if", p.keyword }, .{ " (", v.ink }, .{ "item", p.parameter }, .{ "→", v.ink }, .{ "ready", p.field }, .{ ")", v.ink } });
            code(c, size, 4, &.{ .{ "    return", p.keyword }, .{ " lookup", p.function }, .{ "(", v.ink }, .{ "\"id\"", p.string }, .{ ");", v.ink } });
            code(c, size, 5, &.{ .{ "  return ", p.keyword }, .{ "0", p.literal }, .{ ";", v.ink } });
            code(c, size, 6, &.{.{ "}", v.ink }});
        }
        if (self.warning) ui.text(c, "配色文件无法读取，已使用经典配色。", .{ .size = 12, .color = v.gold, .wrap = true });
        const bar = ui.div(c).row().wFull().gap(8).itemsCenter();
        defer bar.end();
        if (!narrow) v.text(c, "方向键预览  ·  Esc 取消", 12, v.muted);
        v.space(c);
        if (v.button(c, "", "取消", "", false)) return true;
        if (v.button(c, "", "应用配色", "Enter", true) or c.input.key == .enter or c.shortcut(.{ .key = ui.Shortcut.enter })) {
            self.active = self.preview;
            if (w.windows) |windows| windows.update(w, .theme);
            self.warning = false;
            self.save(w) catch w.error_message.set("配色仅在本次运行生效，无法写入设置目录。");
            return true;
        }
        return false;
    }
};

fn code(c: *ui.Context, size: f32, n: usize, parts: []const struct { []const u8, Color }) void {
    const row = ui.div(c).row().wFull().itemsCenter();
    defer row.end();
    const gutter = ui.div(c).row().w(25);
    v.mono(c, c.print("{d}", .{n}), 11, v.faint);
    gutter.end();
    for (parts) |part| v.mono(c, part[0], size, part[1]);
}
