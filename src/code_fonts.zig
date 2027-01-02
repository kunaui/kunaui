const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const Kind = @import("kuna.zig").Kind;
const v = @import("style.zig");
const Dir = std.Io.Dir;
const min_size = 11;
const max_size = 22;
const limit = 128;

const max_tracking = 3;
const source_tracking = 1;
const Saved = struct { family: []const u8, size: u8, tracking: ?f32 = null };
const Prefs = struct { assembly: Saved, source: Saved };

// 字体名随设置保存，绘制时不借用输入框内存。
const Face = struct {
    name: [limit]u8 = @splat(0),
    len: u8 = 0,
    size: u8 = 14,
    tracking: f32 = 0,

    fn from(s: Saved, default_tracking: f32) !Face {
        const family = std.mem.trim(u8, s.family, " ");
        if (s.size < min_size or s.size > max_size or family.len > limit or std.mem.findAny(u8, family, "\x00\r\n\t") != null) return error.InvalidFont;
        const tracking = s.tracking orelse default_tracking;
        if (tracking < 0 or tracking > max_tracking or @floor(tracking * 2) != tracking * 2) return error.InvalidFont;
        var result: Face = .{ .len = @intCast(family.len), .size = s.size, .tracking = tracking };
        @memcpy(result.name[0..family.len], family);
        return result;
    }

    fn saved(self: *const Face) Saved {
        return .{ .family = self.name[0..self.len], .size = self.size, .tracking = self.tracking };
    }

    pub fn style(self: *const Face) ui.TextStyle {
        return .{ .mono = true, .family = if (self.len == 0) null else self.name[0..self.len], .size = @floatFromInt(self.size), .tracking = self.tracking, .color = v.ink };
    }

    pub fn height(self: *const Face) f32 {
        return @max(26, @ceil(@as(f32, @floatFromInt(self.size)) * 1.5) + 5);
    }
};

const Pair = struct {
    assembly: Face = .{},
    source: Face = .{ .tracking = source_tracking },

    pub fn height(self: *const Pair, kind: Kind) f32 {
        return switch (kind) {
            .assembly => self.assembly.height(),
            .pseudocode => self.source.height(),
            else => 26,
        };
    }
};

const Editor = struct {
    name: ui.TextBuffer = .{},
    size: u8 = 14,
    tracking: f32 = 0,

    fn set(e: *Editor, face: *const Face) void {
        e.name.set(face.saved().family);
        e.size = face.size;
        e.tracking = face.tracking;
    }

    fn faceValue(e: *const Editor) !Face {
        return Face.from(.{ .size = e.size, .family = e.name.text(), .tracking = e.tracking }, 0);
    }

    fn step(e: *Editor, c: *ui.Context, comptime spacing: bool, comptime increase: bool) void {
        const value = if (spacing) &e.tracking else &e.size;
        const delta = if (spacing) 0.5 else 1;
        const enabled = if (increase) value.* < (if (spacing) max_tracking else max_size) else value.* > (if (spacing) 0 else min_size);
        const label = (if (increase) "增大" else "减小") ++ (if (spacing) "字间距" else "字号");
        ui.key(c, label);
        const cell = ui.div(c).size(30, 29).center().rounded(5).bg(v.elevated).hover(if (enabled) v.hover else v.elevated).control();
        c.addA11y(cell.index, .button, label, "", false, enabled);
        defer cell.end();
        v.text(c, if (increase) "+" else "−", 17, if (enabled) v.ink else v.faint);
        if (cell.clicked() and enabled) value.* = if (increase) value.* + delta else value.* - delta;
    }

    fn card(e: *Editor, c: *ui.Context, source: bool, w: *const W, submitted: *bool) bool {
        ui.key(c, if (source) "source" else "assembly");
        const box = ui.div(c).column().wFull().gap(8);
        defer box.end();
        {
            const compact = c.size.w < 480;
            const header = ui.div(c).row().wFull().itemsCenter().gap(7);
            ui.text(c, if (source) "伪代码正文" else "反汇编指令", .{ .size = 14, .weight = .semibold, .color = v.ink });
            v.space(c);
            e.step(c, false, false);
            v.mono(c, c.print("{d} pt", .{e.size}), 13, v.ink);
            e.step(c, false, true);
            if (compact) header.end();
            const row = if (compact) ui.div(c).row().wFull().itemsCenter().gap(7) else header;
            defer row.end();
            v.text(c, "字间距", 13, v.muted);
            if (compact) v.space(c);
            e.step(c, true, false);
            v.mono(c, c.print("{d:.1} pt", .{e.tracking}), 13, v.ink);
            e.step(c, true, true);
        }
        const input = ui.textField(c, &e.name, .{ .placeholder = "系统等宽字体 · 可输入本机字体名", .width = .fill, .size = 13, .select_all_on_focus = true });
        if (input.submitted) submitted.* = true;
        {
            const choices = ui.div(c).row().wFull().rounded(6).bg(v.elevated).p(2).gap(2);
            defer choices.end();
            for ([_][]const u8{ "默认", "JetBrains", "Liberation", "Adwaita" }, [_][]const u8{ "", "JetBrainsMono Nerd Font, JetBrains Mono", "Liberation Mono", "Adwaita Mono" }) |label, family| {
                if (v.segment(c, label, std.mem.eql(u8, e.name.text(), family))) {
                    c.focusId(0);
                    e.name.set(family);
                }
            }
        }
        const sample = ui.div(c).row().wFull().h(43).px(10).itemsCenter().rounded(5).bg(v.bg).border(v.border).clip();
        defer sample.end();
        const family = std.mem.trim(u8, e.name.text(), " ");
        if (family.len > limit or std.mem.findAny(u8, family, "\x00\r\n\t") != null) {
            v.text(c, "请输入有效字体名，最多 128 字节。", 12, v.red);
            return false;
        }
        const colors = w.theme.colors(false);
        const text = if (source) "return item->id + 1;" else "MOV EAX,[RDI + 0x10]";
        const spans = if (source) [_]ui.Span{
            .{ .start = 0, .end = 6, .color = colors.keyword }, .{ .start = 13, .end = 15, .color = colors.field }, .{ .start = 18, .end = 19, .color = colors.literal },
        } else [_]ui.Span{
            .{ .start = 0, .end = 3, .color = v.blue }, .{ .start = 4, .end = 7, .color = v.mint }, .{ .start = 15, .end = 19, .color = v.gold },
        };
        const sample_text = @import("pseudo_glyphs.zig").shape(c.alloc(), text, &spans, family);
        ui.richText(c, sample_text.str, sample_text.spans, .{ .size = @floatFromInt(e.size), .tracking = e.tracking, .mono = true, .family = if (family.len == 0) null else family, .color = v.ink });
        return true;
    }
};

pub const Settings = struct {
    active: Pair = .{},
    assembly: Editor = .{},
    source: Editor = .{},
    warning: bool = false,

    pub fn deinit(s: *Settings) void {
        s.assembly.name.deinit();
        s.source.name.deinit();
    }

    fn path(w: *const W) ![]const u8 {
        const file = w.keys.file orelse return error.MissingSettingsDirectory;
        return std.fs.path.join(w.engine.gpa, &.{ std.fs.path.dirname(file) orelse ".", "code-fonts.json" });
    }

    fn read(w: *const W) !Pair {
        const file = try path(w);
        defer w.engine.gpa.free(file);
        const raw = try Dir.cwd().readFileAlloc(w.engine.io, file, w.engine.gpa, .limited(2048));
        defer w.engine.gpa.free(raw);
        const doc = try std.json.parseFromSlice(Prefs, w.engine.gpa, raw, .{});
        defer doc.deinit();
        return .{ .assembly = try Face.from(doc.value.assembly, 0), .source = try Face.from(doc.value.source, source_tracking) };
    }

    pub fn load(s: *Settings, w: *const W) void {
        s.warning = false;
        s.active = read(w) catch |err| blk: {
            s.warning = err != error.FileNotFound;
            break :blk .{};
        };
    }

    fn save(s: *const Settings, w: *const W) !void {
        const file = try path(w);
        defer w.engine.gpa.free(file);
        const data: Prefs = .{ .assembly = s.active.assembly.saved(), .source = s.active.source.saved() };
        const bytes = try std.json.Stringify.valueAlloc(w.engine.gpa, data, .{});
        defer w.engine.gpa.free(bytes);
        const io = w.engine.io;
        var out = try Dir.cwd().createFileAtomic(io, file, .{ .make_path = true, .replace = true, .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600) });
        defer out.deinit(io);
        try out.file.writeStreamingAll(io, bytes);
        try out.replace(io);
    }

    pub fn apply(s: *Settings, w: *W, pair: Pair) void {
        s.active = pair;
        w.panels.scroll = .{};
        w.reveal_instruction = true;
        w.source.reveal = w.panels.code_line;
    }

    pub fn open(s: *Settings) void {
        s.assembly.set(&s.active.assembly);
        s.source.set(&s.active.source);
    }

    pub fn view(s: *Settings, w: *W, c: *ui.Context) bool {
        const content = ui.div(c).column().wFull().grow().gap(10).scrollY();
        var submitted = false;
        const ok1 = s.assembly.card(c, false, w, &submitted);
        v.rule(c);
        const ok2 = s.source.card(c, true, w, &submitted);
        ui.text(c, if (s.warning) "无法读取字体配置，已恢复默认值。" else "建议使用等宽字体。找不到指定字体时使用系统默认字体。", .{ .size = 12, .color = if (s.warning) v.gold else v.muted, .wrap = true });
        content.end();
        const bar = ui.div(c).row().wFull().itemsCenter().gap(6);
        defer bar.end();
        if (v.button(c, "", "恢复默认", "", false)) {
            c.focusId(0);
            const defaults: Pair = .{};
            s.assembly.set(&defaults.assembly);
            s.source.set(&defaults.source);
        }
        v.space(c);
        if (v.button(c, "", "取消", "", false)) return true;
        const apply_now = v.button(c, "", "应用字体", if (c.size.w < 540) "" else "Enter", true) or submitted or c.input.key == .enter or c.shortcut(.{ .key = ui.Shortcut.enter });
        if (!apply_now or !ok1 or !ok2) return false;
        s.apply(w, .{ .assembly = s.assembly.faceValue() catch return false, .source = s.source.faceValue() catch return false });
        if (w.windows) |windows| windows.update(w, .fonts);
        s.warning = false;
        s.save(w) catch w.error_message.set("字体仅在本次运行生效，无法写入设置目录。");
        return true;
    }
};
