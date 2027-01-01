const std = @import("std");
const ui = @import("nanoui").ui;
const commands = @import("commands.zig");
const Action = commands.Action;
const S = ui.Shortcut;
const W = @import("workspace.zig").Workspace;
const v = @import("style.zig");
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;
const Physical = @FieldType(@FieldType(ui.Context, "input"), "key");
const Override = struct { action: Action, key: S };
const Custom = struct {
    key: S,
    label: [32]u8 = undefined,
    len: usize,

    fn init(key: S) ?Custom {
        if (key.key == S.escape) return null;
        var result: Custom = .{ .key = key, .len = 0 };
        var tmp: [5]u8 = undefined;
        const name: []const u8 = switch (key.key) {
            S.enter => "Enter",
            S.up => if (key.cmd or key.ctrl or key.alt) "Up" else return null,
            S.down => if (key.cmd or key.ctrl or key.alt) "Down" else return null,
            S.tab => "Tab",
            ' ' => "Space",
            S.f(1)...S.f(12) => std.fmt.bufPrint(&tmp, "F{d}", .{key.key - S.f(1) + 1}) catch unreachable,
            'a'...'z', '0'...'9', ';', '[', ']', '/', '\\', ',', '.', '-', '=', '`', '\'' => blk: {
                tmp[0] = std.ascii.toUpper(@intCast(key.key));
                break :blk tmp[0..1];
            },
            else => return null,
        };
        const apple = @import("builtin").os.tag == .macos or @import("builtin").os.tag == .ios;
        const text = std.fmt.bufPrint(&result.label, "{s}{s}{s}{s}{s}", .{
            if (apple and key.cmd) "Cmd+" else "",
            if (key.ctrl or (!apple and key.cmd)) "Ctrl+" else "",
            if (key.alt) "Alt+" else "",
            if (key.shift) "Shift+" else "",
            name,
        }) catch unreachable;
        result.len = text.len;
        return result;
    }
};

fn physical(key: S) Physical {
    return switch (key.key) {
        S.tab => .tab,
        S.enter => .enter,
        S.up => .up,
        S.down => .down,
        S.f(1)...S.f(12) => @fromBackingInt(@intCast(@backingInt(@as(@typeInfo(Physical).optional.child, .f1)) + (key.key - S.f(1)))),
        else => null,
    };
}

pub const Map = struct {
    custom: std.EnumArray(Action, ?Custom) = .initFill(null),
    file: ?[]const u8 = null,
    recording: ?Action = null,
    custom_only: bool = false,
    message: ui.TextBuffer = .{},
    warning: bool = false,

    pub fn deinit(self: *Map, a: Allocator) void {
        self.cancelRecording();
        if (self.file) |path| a.free(path);
        self.message.deinit();
        self.* = .{};
    }

    pub fn beginRecording(self: *Map, action: Action) void {
        self.recording = action;
        ui.suspendMenuKeyEquivalents(true);
    }

    pub fn cancelRecording(self: *Map) void {
        self.recording = null;
        ui.suspendMenuKeyEquivalents(false);
    }

    pub fn get(self: *const Map, action: Action) commands.Binding {
        var b = commands.binding(action);
        if (self.custom.getPtrConst(action).*) |*item| {
            b.key = item.key;
            b.hint = item.label[0..item.len];
            b.physical = physical(b.key);
        }
        return b;
    }

    pub fn hint(self: *const Map, action: Action) []const u8 {
        return self.get(action).hint;
    }

    pub fn tip(self: *const Map, c: *ui.Context, label: []const u8, action: Action) []const u8 {
        return c.print("{s}  {s}", .{ label, self.hint(action) });
    }

    fn conflict(self: *const Map, action: Action, key: S) ?Action {
        const native = key.native();
        for (commands.bindings) |b| {
            if (action != b.action and std.meta.eql(native, self.get(b.action).key.native())) return b.action;
        }
        return null;
    }

    pub fn load(self: *Map, a: Allocator, io: std.Io, path: []const u8) void {
        self.file = a.dupe(u8, path) catch @panic("OOM");
        self.read(a, io, path) catch {
            self.custom = .initFill(null);
            self.warning = true;
            self.message.set("快捷键配置读取失败，已使用默认键位。");
        };
    }

    fn read(self: *Map, a: Allocator, io: std.Io, path: []const u8) !void {
        const bytes = Dir.cwd().readFileAlloc(io, path, a, .limited(32768)) catch |err| {
            if (err == error.FileNotFound) return;
            return err;
        };
        defer a.free(bytes);
        const data = try std.json.parseFromSlice([]const Override, a, bytes, .{});
        defer data.deinit();
        for (data.value) |item| {
            if (item.action == .back or self.custom.get(item.action) != null) return error.InvalidKey;
            self.custom.set(item.action, Custom.init(item.key) orelse return error.InvalidKey);
        }
        for (data.value) |item| if (self.conflict(item.action, item.key) != null) return error.Conflict;
    }

    fn persist(self: *const Map, w: *const W) !void {
        const file = self.file orelse return error.MissingSettingsDirectory;
        const a = w.engine.gpa;
        const io = w.engine.io;
        var list: [commands.bindings.len]Override = undefined;
        var len: usize = 0;
        for (commands.bindings) |b| {
            const value = self.custom.get(b.action) orelse continue;
            list[len] = .{ .action = b.action, .key = value.key };
            len += 1;
        }
        const bytes = try std.json.Stringify.valueAlloc(a, list[0..len], .{});
        defer a.free(bytes);
        var out = try Dir.cwd().createFileAtomic(io, file, .{
            .replace = true,
            .make_path = true,
            .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600),
        });
        defer out.deinit(io);
        try out.file.writeStreamingAll(io, bytes);
        try out.replace(io);
    }

    fn update(self: *Map, w: *W, c: *ui.Context, action: ?Action, key: ?S) void {
        self.warning = true;
        const previous = self.custom;
        if (action) |act| {
            const value = Custom.init(key.?) orelse {
                self.message.set("请使用字母、数字、常用标点、F1–F12、Tab、Space 或 Enter。");
                return;
            };
            if (self.conflict(act, value.key)) |other| {
                self.message.set(c.print("与「{s}」冲突，请改用其他按键。", .{commands.binding(other).title}));
                return;
            }
            self.custom.set(act, if (std.meta.eql(value.key, commands.binding(act).key)) null else value);
        } else self.custom = .initFill(null);
        self.persist(w) catch |err| {
            self.custom = previous;
            self.message.set(c.print("保存失败，原快捷键未更改 · {s}", .{@errorName(err)}));
            return;
        };
        if (w.windows) |windows| windows.update(w, .keys);
        self.warning = false;
        self.cancelRecording();
        self.message.set(if (action != null) "快捷键已保存。" else "已恢复默认快捷键。");
    }

    // 录制时先消费组合键，避免触发正在设置的命令。
    pub fn capture(self: *Map, w: *W, c: *ui.Context) void {
        const action = self.recording orelse return;
        const input = &c.input;
        if (commands.pressed(c, commands.binding(.back))) {
            self.cancelRecording();
            self.message.clear();
            return;
        }
        var key: S = .{ .key = 0, .cmd = input.cmd, .ctrl = input.ctrl, .alt = input.alt, .shift = input.shift };
        if (input.shortcut) |chord| {
            _ = c.shortcut(chord);
            key = chord.native();
        } else if (input.key) |k| {
            key.key = switch (k) {
                .enter => S.enter,
                .up => S.up,
                .down => S.down,
                .tab => S.tab,
                .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => S.f(@backingInt(k) - @backingInt(@as(@TypeOf(k), .f1)) + 1),
                else => 0,
            };
        } else if (input.chars.len == 1) {
            key.key = S.keyOf(input.chars[0]);
        } else return;
        input.key = null;
        input.chars = "";
        c.changed = true;
        if (!input.repeat) self.update(w, c, action, key);
    }

    pub fn view(self: *Map, w: *W, c: *ui.Context, query: *ui.TextBuffer) void {
        const compact = c.size.w < 620;
        const controls = ui.div(c).row().wFull().itemsCenter().gap(8);
        const search = ui.div(c).row().w(0).grow();
        if (self.recording == null) {
            _ = ui.textField(c, query, .{ .width = .fill, .placeholder = "搜索命令或按键", .size = 13 });
        } else v.text(c, "按下新组合键，Esc 取消", 13, v.gold);
        search.end();
        if (self.recording != null) {
            if (v.button(c, "", "取消", "", false)) {
                self.cancelRecording();
                self.message.clear();
            }
        } else if (v.button(c, "", "全部还原", "", false)) self.update(w, c, null, null);
        controls.end();
        if (self.recording == null) {
            const filters = ui.div(c).row().wFull().p(2).gap(2).rounded(6).bg(v.elevated);
            defer filters.end();
            if (v.segment(c, "全部命令", !self.custom_only)) self.custom_only = false;
            if (v.segment(c, "仅自定义", self.custom_only)) self.custom_only = true;
        }
        if (self.message.text().len > 0) {
            ui.text(c, self.message.text(), .{ .size = 13, .wrap = true, .color = if (self.warning) v.red else v.mint });
        } else if (self.recording == null) v.text(c, "点击命令录制快捷键，Esc 固定用于返回。", 12, v.muted);
        ui.key(c, if (self.custom_only) "custom" else "all");
        const rows = ui.div(c).column().wFull().h(150).grow().bg(v.bg).border(v.border).rounded(5).scrollY();
        defer rows.end();
        var found = false;
        const q = query.text();
        for (commands.bindings) |base| {
            const custom = self.custom.get(base.action) != null;
            if (self.custom_only and !custom) continue;
            const b = self.get(base.action);
            if (q.len > 0 and std.ascii.findIgnoreCase(b.title, q) == null and std.ascii.findIgnoreCase(b.hint, q) == null) continue;
            found = true;
            const active = self.recording == b.action;
            ui.key(c, @tagName(b.action));
            const row = ui.div(c).row().h(36).wFull().px(10).itemsCenter().gap(8).bg(if (active) v.selected else v.bg).hover(if (b.action == .back) v.bg else v.hover).control();
            c.addA11y(row.index, .button, b.title, b.hint, false, b.action != .back);
            if (compact and b.title.len > 30) _ = row.tooltip(b.title, .{});
            defer row.end();
            const label = ui.div(c).row().w(0).grow().clip();
            v.text(c, b.title, 13, if (active) v.accent else v.ink);
            label.end();
            if (custom and v.tool(c, "arrow.clockwise", "还原此项", true)) {
                self.update(w, c, b.action, base.key);
            }
            if (!compact and custom) v.mono(c, base.hint, 11, v.faint);
            v.keycap(c, if (active) "…" else b.hint);
            if (row.clicked() and b.action != .back) {
                c.focusId(0);
                if (active) self.cancelRecording() else self.beginRecording(b.action);
                self.message.clear();
            }
        }
        if (!found) {
            const empty = ui.div(c).wFull().grow().center();
            defer empty.end();
            v.text(c, if (self.custom_only and q.len == 0) "还没有自定义快捷键" else "没有匹配的命令", 13, v.muted);
        }
    }
};
