const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const C = ui.Context;
const State = @import("app.zig").State;
const W = @import("workspace.zig").Workspace;
const commands = @import("commands.zig");
const v = @import("style.zig");

const Pane = enum { general, theme, fonts, toolbar, keys };
const Item = struct { pane: Pane, title: []const u8, label: []const u8, icon: []const u8 };
const items = [_]Item{
    .{ .pane = .general, .title = "通用", .label = "通用", .icon = "gearshape" },
    .{ .pane = .theme, .title = "伪代码配色", .label = "配色", .icon = "circle.lefthalf.filled" },
    .{ .pane = .fonts, .title = "代码字体", .label = "字体", .icon = "textformat" },
    .{ .pane = .toolbar, .title = "自定义工具栏", .label = "工具栏", .icon = "slider.horizontal.3" },
    .{ .pane = .keys, .title = "快捷键", .label = "快捷键", .icon = "command" },
};

// 每个工作区只保留一个选项窗口，关闭时随宿主释放。
pub const Window = struct {
    native: ?*nanoui.Window = null,
    pane: Pane = .general,
    query: ui.TextBuffer = .{},
    closing: bool = false,
    last: ?Status = null,

    pub fn deinit(self: *Window) void {
        const child = self.native orelse return self.query.deinit();
        // Windows 的 close 仅投递消息，须在释放宿主之前同步触发回调。
        if (@import("builtin").os.tag == .windows) child.destroyNow() else child.close();
    }

    pub fn refresh(self: *Window, w: *const W) void {
        const child = self.native orelse return;
        if (self.pane != .general) return;
        const current = Status.read(w);
        if (std.meta.eql(self.last, @as(?Status, current))) return;
        self.last = current;
        child.redraw();
    }

    fn closed(ctx: *anyopaque, _: *nanoui.Window) void {
        const owner: *State = @ptrCast(@alignCast(ctx));
        owner.workspace.keys.cancelRecording();
        owner.preferences.query.deinit();
        owner.preferences = .{};
    }

    fn closeLater(ctx: ?*anyopaque) callconv(.c) void {
        const child: *nanoui.Window = @ptrCast(@alignCast(ctx.?));
        child.close();
    }

    fn close(self: *Window, w: *W) void {
        const child = self.native orelse return;
        if (self.closing) return;
        _ = child.after(0, child, closeLater) catch {
            w.error_message.set("无法关闭选项窗口，请重试。");
            return;
        };
        self.closing = true;
    }

    fn select(self: *Window, w: *W, pane: Pane) void {
        if (self.pane == pane) return;
        w.keys.cancelRecording();
        self.pane = pane;
        switch (pane) {
            .general => {},
            .theme => w.theme.preview = w.theme.active,
            .fonts => w.fonts.open(),
            .toolbar => @import("toolbar.zig").open(w),
            .keys => w.keys.custom_only = false,
        }
        if (self.native) |child| {
            var buf: [96]u8 = undefined;
            child.setTitle(std.fmt.bufPrint(&buf, "{s} · Kuna 选项", .{items[@backingInt(pane)].title}) catch unreachable);
            child.redraw();
        }
    }
};

pub fn present(w: *W, action: commands.Action, repeat: bool) bool {
    const pane: ?Pane = switch (action) {
        .settings => null,
        .theme => .theme,
        .fonts => .fonts,
        .toolbar => .toolbar,
        .help => .keys,
        else => return false,
    };
    const group = w.windows orelse return action == .settings;
    const app = group.app orelse return action == .settings;
    if (repeat) return true;
    for (group.items.items) |state| {
        if (&state.workspace != w) continue;
        const prefs = &state.preferences;
        if (prefs.native == null) {
            prefs.native = app.newWindow(.{
                .title = "通用 · Kuna 选项",
                .icon = @import("style.zig").app_icon,
                .width = 712,
                .height = 586,
                .on_close = .{ .ctx = state, .func = Window.closed },
                .content = .{ .view = content(state) },
            }) catch |err| {
                var buf: [128]u8 = undefined;
                w.error_message.set(std.fmt.bufPrint(&buf, "无法打开选项 · {s}", .{@errorName(err)}) catch "无法打开选项");
                return true;
            };
        } else prefs.native.?.focus();
        if (pane) |p| prefs.select(w, p);
        return true;
    }
    return false;
}

pub fn content(owner: *State) ui.View {
    return State.styled(ui.View.init(owner, view));
}

fn view(owner: *State, c: *C) void {
    v.apply(c);
    @import("scrollbars.zig").begin(c);
    const prefs = &owner.preferences;
    const w = &owner.workspace;
    const compact = c.size.w < 535;
    const recording = w.keys.recording != null;
    if (recording) {
        w.keys.capture(w, c);
    } else if (commands.pressed(c, commands.binding(.back)) or c.shortcut(.{ .key = 'w', .ctrl = true })) {
        prefs.close(w);
    }
    const root = ui.div(c).column().sizeFull().bg(v.panel);
    defer root.end();
    const header = ui.div(c).row().wFull().h(if (compact) 64 else 76).px(8).gap(4).center().bg(v.bg);
    for (items, 0..) |item, i| {
        const selected = item.pane == prefs.pane;
        const hint = c.print("Ctrl+{d}", .{i + 1});
        ui.key(c, item.title);
        const tab = ui.div(c).column().w(@min(84, (c.size.w - 32) / 5)).h(if (compact) 52 else 58).center().gap(4).rounded(10).bg(if (selected) v.selected else v.bg).hover(if (selected) v.selected else v.hover).control().tooltip(hint, .{});
        defer tab.end();
        const hit = c.interact(tab.index, .{ .focusable = true });
        c.addA11y(tab.index, .button, item.title, hint, selected, true);
        ui.icon(c, item.icon, .{ .size = if (compact) 18 else 21, .color = if (selected) v.accent else v.muted });
        ui.text(c, item.label, .{ .size = if (compact) 12 else 13, .weight = if (selected) .semibold else .regular, .color = if (selected) v.accent else v.ink });
        if (hit.clicked or (!recording and c.shortcut(.{ .ctrl = true, .key = @intCast('1' + i) }))) {
            c.focusId(0);
            prefs.select(w, item.pane);
            c.changed = true;
        }
    }
    header.end();
    v.rule(c);
    ui.key(c, @tagName(prefs.pane));
    const body = ui.div(c).column().wFull().grow().p(if (compact) 14 else 24).gap(12).clip();
    defer body.end();
    const available = c.size.h - if (compact) @as(f32, 93) else 125;
    const inner = if (available < 320) ui.div(c).column().wFull().grow().scrollY() else ui.div(c).column().wFull().grow();
    defer inner.end();
    const page = ui.div(c).column().wFull().h(@max(320, available)).gap(12);
    defer page.end();
    const done = switch (prefs.pane) {
        .general => return general(owner, c, compact),
        .keys => {
            w.keys.view(w, c, &prefs.query);
            if (owner.window) |win| if (c.changed) win.redraw();
            return;
        },
        .theme => w.theme.view(w, c),
        .fonts => w.fonts.view(w, c),
        .toolbar => @import("toolbar.zig").view(w, c),
    };
    if (done) {
        if (owner.window) |win| win.redraw();
        prefs.close(w);
    }
}

fn heading(c: *C, title: []const u8, detail: []const u8) void {
    const row = ui.div(c).row().wFull().gap(12).itemsCenter();
    defer row.end();
    ui.text(c, title, .{ .size = 15, .weight = .semibold, .color = v.ink });
    const label = ui.div(c).row().w(0).grow().justifyEnd().clip();
    v.text(c, detail, 12, v.faint);
    label.end();
}

fn option(owner: *State, c: *C, action: commands.Action, title: []const u8, detail: []const u8, value: ?bool, enabled: bool, compact: bool) void {
    const w = &owner.workspace;
    ui.key(c, @tagName(action));
    const row = ui.div(c).row().wFull().h(if (compact) 78 else 66).px(if (compact) 12 else 16).itemsCenter().gap(12).hover(if (enabled) v.hover else v.bg).control();
    defer row.end();
    const hit = c.interact(row.index, .{ .focusable = enabled });
    c.addA11y(row.index, if (value != null) .switch_toggle else .button, title, detail, value orelse false, enabled);
    const label = ui.div(c).column().w(0).grow().gap(5).justifyCenter();
    v.text(c, title, 14, if (enabled) v.ink else v.faint);
    ui.text(c, detail, .{ .size = 12, .color = v.faint, .wrap = true });
    label.end();
    if (!compact) v.keycap(c, w.keys.hint(action));
    if (value) |on| {
        const track = ui.div(c).row().size(38, 22).p(2).rounded(11).bg(if (!enabled) v.elevated else if (on) v.accent else v.faint);
        if (on) v.space(c);
        ui.div(c).size(18, 18).rounded(9).bg(if (enabled) v.bg else v.faint).end();
        track.end();
    } else ui.icon(c, "chevron.right", .{ .size = 13, .color = v.faint });
    if (!enabled or !hit.clicked) return;
    commands.execute(w, c, action);
    if (owner.window) |win| {
        win.redraw();
        if (value == null) win.focus();
    }
}

const Status = struct {
    inventory: ?*const @import("kuna.zig").Snapshot,
    blocked: bool,
    adrl: bool,
    lines: bool,

    fn read(w: *const W) Status {
        return .{ .inventory = w.inventory, .blocked = w.dialog != null or w.database != null or w.loading == .functions, .adrl = w.layouts.adrl, .lines = w.listing.data_lines };
    }
};

fn general(owner: *State, c: *C, compact: bool) void {
    const w = &owner.workspace;
    const ready = owner.exit.phase == .idle and !Status.read(w).blocked;
    const project = ready and w.inventory != null;
    const scroll = ui.div(c).column().wFull().grow().gap(10).scrollY();
    defer scroll.end();
    heading(c, "反汇编", if (w.inventory) |p| std.fs.path.basename(p.request.path) else "打开项目后可调整");
    const display = ui.div(c).column().wFull().rounded(12).clip().bg(v.bg).border(v.border);
    option(owner, c, .adrl, "合并 ADRP + ADD", "将连续的 ARM64 地址计算显示为一条 ADRL。", w.layouts.adrl, project, compact);
    v.rule(c);
    option(owner, c, .data_lines, "数据引用连线", "连接引用同一数据地址的指令。", w.listing.data_lines, project, compact);
    display.end();
    v.text(c, "显示选项随当前数据库保存。", 12, v.faint);
    ui.div(c).h(6).end();
    heading(c, "工作区", "在主窗口中打开");
    const links = ui.div(c).column().wFull().rounded(12).clip().bg(v.bg).border(v.border);
    option(owner, c, .mcp, "MCP 服务", "管理当前项目的连接和访问权限。", null, project, compact);
    v.rule(c);
    option(owner, c, .palette, "命令面板", "按名称或快捷键查找并执行命令。", null, ready, compact);
    links.end();
}
