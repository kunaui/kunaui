const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const W = @import("workspace.zig").Workspace;
const v = @import("style.zig");

pub const Exit = struct {
    phase: enum { idle, requested, prompt, waiting, saving, ready, allowed } = .idle,
    path: ui.TextBuffer = .{},
    failure: ui.TextBuffer = .{},

    pub fn deinit(self: *Exit) void {
        self.path.deinit();
        self.failure.deinit();
    }

    // 系统关闭请求只设置状态，实际关闭推迟到绘制结束。
    pub fn request(self: *Exit, w: *W) bool {
        if (self.phase == .allowed) return true;
        if (w.inventory == null and w.database == null and w.loading == null and w.startup_path == null) return true;
        if (self.phase == .idle) {
            w.menu = null;
            self.phase = .requested;
            self.failure.clear();
        }
        return false;
    }

    pub fn quit(self: *Exit, w: *W) void {
        if (self.phase == .idle and self.request(w)) self.phase = .ready;
    }

    // GTK 不消费 Context 的关闭标记。窗口销毁会自动取消尚未执行的回调。
    pub fn finishFrame(self: *Exit, w: *W, c: *ui.Context, window: ?*nanoui.Window) void {
        if (self.phase != .ready) return;
        if (window) |win| {
            _ = win.after(0, win, closeWindow) catch {
                self.phase = .idle;
                w.error_message.set("无法安排关闭窗口，请重试。");
                c.changed = true;
                return;
            };
        } else c.requestClose();
        self.phase = .allowed;
    }

    fn closeWindow(ctx: ?*anyopaque) callconv(.c) void {
        const window: *nanoui.Window = @ptrCast(@alignCast(ctx.?));
        window.close();
    }

    fn startSave(self: *Exit, w: *W) void {
        self.failure.clear();
        w.save(self.path.text());
        if (w.database != null) {
            if (w.dialog == .discard) w.dialog = null;
            self.phase = .saving;
        } else {
            self.phase = .prompt;
            self.failure.set(w.error_message.text());
        }
    }

    fn browse(self: *Exit, w: *W) void {
        const a = w.engine.gpa;
        const name = nanoui.dialog.save(a, .{ .title = "保存数据库", .name = std.fs.path.basename(self.path.text()), .extensions = &.{"kdb"} }) catch {
            self.failure.set("无法打开文件选择器，请输入路径。");
            return;
        } orelse return;
        defer a.free(name);
        self.path.set(name);
        self.failure.clear();
    }

    fn advance(self: *Exit, w: *W, c: *ui.Context) void {
        switch (self.phase) {
            .idle, .prompt, .ready, .allowed => {},
            .requested => {
                if (w.database != null or w.loading == .functions) return;
                if (w.inventory == null) {
                    self.phase = .ready;
                    return;
                }
                c.focusId(0);
                if (w.dialog == .save or w.dialog == .discard) {
                    self.path.set(w.input.text());
                } else {
                    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
                    self.path.set(@import("recent.zig").suggest(w, &buf));
                }
                self.phase = .prompt;
            },
            .waiting => if (w.loading == null) self.startSave(w),
            .saving => {
                if (w.database != null) return;
                if (w.saved and w.error_message.text().len == 0) {
                    self.phase = .ready;
                } else {
                    self.phase = .prompt;
                    self.failure.set(w.error_message.text());
                }
            },
        }
    }

    pub fn view(self: *Exit, w: *W, c: *ui.Context) void {
        self.advance(w, c);
        if (self.phase == .idle or self.phase == .ready or self.phase == .allowed) return;
        const saving = self.phase == .saving;
        const cancel = c.shortcut(.{ .key = ui.Shortcut.escape }) or c.input.key == .escape;
        const width = @min(534, c.size.w - 24);
        const compact = width < 460;
        const height = @min(if (compact) @as(f32, 260) else 252, c.size.h - 20);
        const dim = ui.div(c).fixed().offset(0, 0).sizeFull().layer(15).bg(v.scrim(c, 0.57)).occlude();
        defer dim.end();
        const box = ui.div(c).fixed().offset((c.size.w - width) / 2, (c.size.h - height) / 2).size(width, height).layer(16).column().rounded(10).shadowLg().bg(v.panel).border(v.border).occlude().p(if (compact) 16 else 20).gap(13).scrollY();
        defer box.end();
        const tab = if (w.host) |host| host.close_one else false;
        ui.text(c, if (tab) "关闭标签前保存数据库？" else "退出前保存数据库？", .{ .size = 17, .weight = .semibold, .color = v.ink });
        if (self.phase == .prompt) {
            const draft = if (w.dialog) |dialog| switch (dialog) {
                .rename, .comment, .variable, .retype, .signature, .types, .signatures => true,
                .groups, .layouts => w.input.text().len != 0,
                .review => w.review.pending != null,
                else => false,
            } else false;
            ui.text(c, if (draft) "未提交的编辑不会写入数据库。如需保留，请取消退出并先应用修改。" else if (w.loading != null) "保存时会等待分析完成。也可以取消退出，继续浏览。" else if (w.recovery.current != null) "保存将覆盖同名数据库。选择“不保存”将删除本次自动恢复副本。" else "保存分析结果、标注、类型和导航历史。同名数据库将直接覆盖。", .{ .size = 13, .color = if (draft) v.gold else v.muted, .wrap = true });
            const line = ui.div(c).row().wFull().gap(8).itemsCenter();
            const field = ui.div(c).row().w(0).grow();
            const input = ui.textField(c, &self.path, .{ .width = .fill, .mono = true, .size = 13, .placeholder = "数据库路径 (.kdb)", .select_all_on_focus = true });
            if (input.changed) self.failure.clear();
            field.end();
            if (v.tool(c, "folder", "选择保存位置", true)) self.browse(w);
            line.end();
            if (self.failure.text().len > 0) {
                ui.text(c, self.failure.text(), .{ .size = 12, .color = v.red, .wrap = true });
            } else if (w.auto.failed() != 0 or w.auto.paused) {
                v.text(c, "部分分析未完成，仅保存已有结果。", 12, v.gold);
            } else {
                const name = std.fs.path.basename(self.path.text());
                const target = if (name.len == 0 or std.ascii.endsWithIgnoreCase(name, ".kdb")) name else c.print("{s}.kdb", .{name});
                const tag = ui.div(c).row().wFull().gap(8).itemsCenter().clip().tooltip(self.path.text(), .{});
                defer tag.end();
                v.text(c, "保存为", 12, v.muted);
                v.mono(c, target, 12, v.ink);
            }
            const row = ui.div(c).row().wFull().itemsCenter().gap(8);
            defer row.end();
            if (v.discardButton(c, "不保存")) {
                w.recovery.discard(w);
                self.phase = .ready;
                return;
            }
            v.space(c);
            if (v.button(c, "", "取消", if (compact) "" else "Esc", false) or cancel) {
                self.phase = .idle;
                c.focusId(0);
                c.input.key = null;
                c.changed = true;
                return;
            }
            if (v.button(c, "", if (tab) "保存并关闭" else "保存并退出", "", true) or input.submitted) {
                if (self.path.text().len == 0) {
                    self.failure.set("请输入数据库路径。");
                    return;
                }
                if (w.loading != null) self.phase = .waiting else self.startSave(w);
            }
        } else {
            v.text(c, if (saving) "正在写入数据库，保存成功后自动退出…" else if (w.auto.running) w.auto.progress(c) else "正在等待当前任务完成…", 14, v.muted);
            if (!saving) {
                const row = ui.div(c).row().wFull().gap(8);
                defer row.end();
                if (v.button(c, "", "取消退出", "Esc", false) or cancel) {
                    self.phase = .idle;
                    c.input.key = null;
                    c.changed = true;
                    return;
                }
                if (w.auto.running and v.button(c, "", "保存已有结果", "", false)) {
                    w.auto.pause(w);
                    self.startSave(w);
                }
            }
        }
    }
};
