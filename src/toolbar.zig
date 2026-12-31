const std = @import("std");
const ui = @import("nanoui").ui;
const C = ui.Context;
const W = @import("workspace.zig").Workspace;
const v = @import("style.zig");
const commands = @import("commands.zig");
const Dir = std.Io.Dir;

const Tool = enum {
    back,
    forward,
    new_tab,
    layouts,
    reset_split,
    sync_scroll,
    split,
    find,
    types,
    save,
    jump,
    open,
    help,
    new_window,
    frame,
    palette,
    recent,
    bookmarks,
    graph,
    pseudo,
    strings,
    hex,
    refs,
    tasks,
    output,
    variables,
    xref_dock,
    export_code,
    review,
    theme,
    toolbar,
    resume_session,
    overview,
    byte_search,
    inspect_bytes,
    function_filters,
    fonts,
    memory,
    il2cpp,
    vtables,
    arm_edit,
    objc,
    adrl,
    debugger,
    function_tree,
    tab_split,
    line_mark,

    fn action(self: Tool) ?commands.Action {
        return switch (self) {
            .reset_split => null,
            inline else => |t| @field(commands.Action, @tagName(t)),
        };
    }

    const Info = struct { icon: []const u8, title: []const u8 };

    fn info(self: Tool) Info {
        const pair: struct { []const u8, []const u8 } = switch (self) {
            .back => .{ "chevron.left", "返回" },
            .forward => .{ "chevron.right", "前进" },
            .new_tab => .{ "plus", "复制到新标签" },
            .layouts => .{ "square.grid.2x2", "工作区布局" },
            .reset_split => .{ "arrow.clockwise", "恢复默认分屏" },
            .sync_scroll => .{ "rectangle.split.2x1", "同步滚动" },
            .split => .{ "rectangle.split.2x1", "分屏" },
            .find => .{ "magnifyingglass", "全局搜索" },
            .overview => .{ "square.grid.2x2", "项目概览" },
            .byte_search => .{ "magnifyingglass", "字节搜索" },
            .inspect_bytes => .{ "square.grid.3x3", "数据解释器" },
            .function_filters => .{ "list.bullet", "函数筛选" },
            .memory => .{ "square.grid.3x3", "内存布局" },
            .il2cpp => .{ "doc.text", "IL2CPP 元数据" },
            .vtables => .{ "list.bullet", "C++ 虚函数表" },
            .objc => .{ "list.bullet", "Objective-C" },
            .arm_edit => .{ "pencil", "编辑 ARM64 汇编" },
            .adrl => .{ "rectangle.split.2x1", "合并 ADRL" },
            .debugger => .{ "terminal", "远程 LLDB 调试" },
            .function_tree => .{ "folder", "函数树" },
            .tab_split => .{ "square.grid.2x2", "标签分屏" },
            .line_mark => .{ "star", "行书签" },
            .fonts => .{ "textformat", "代码字体" },
            .types => .{ "textformat", "本地类型" },
            .save => .{ "internaldrive", "保存数据库" },
            .jump => .{ "arrow.right", "跳转" },
            .open => .{ "folder", "打开" },
            .help => .{ "list.bullet", "快捷键" },
            .new_window => .{ "doc.on.doc", "新建窗口" },
            .frame => .{ "square.grid.3x3", "栈帧" },
            .palette => .{ "terminal", "命令面板" },
            .recent => .{ "folder", "最近打开" },
            .bookmarks => .{ "bookmark", "书签管理" },
            .graph => .{ "network", "流程图" },
            .pseudo => .{ "code", "反编译" },
            .strings => .{ "textformat", "字符串" },
            .hex => .{ "square.grid.3x3", "十六进制" },
            .refs => .{ "arrow.triangle.branch", "交叉引用" },
            .tasks => .{ "play.fill", "任务中心" },
            .output => .{ "terminal", "输出窗口" },
            .variables => .{ "list.bullet", "函数变量" },
            .xref_dock => .{ "sidebar.left", "交叉引用面板" },
            .export_code => .{ "square.and.arrow.up", "导出伪代码" },
            .review => .{ "checkmark", "分析进度" },
            .theme => .{ "square.and.pencil", "伪代码配色" },
            .toolbar => .{ "pencil", "自定义工具栏" },
            .resume_session => .{ "arrow.clockwise", "恢复会话" },
        };
        return .{ .icon = pair[0], .title = pair[1] };
    }
};

const all = std.enums.values(Tool);
const defaults = [_]Tool{ .back, .forward, .new_tab, .layouts, .reset_split, .sync_scroll, .split, .find, .types, .save, .jump, .open, .help };
const Order = struct {
    items: [all.len]Tool = undefined,
    len: usize = 0,

    fn initial() Order {
        var order: Order = .{};
        @memcpy(order.items[0..defaults.len], &defaults);
        order.len = defaults.len;
        return order;
    }

    fn slice(self: *const Order) []const Tool {
        return self.items[0..self.len];
    }

    fn append(self: *Order, tool: Tool) void {
        self.items[self.len] = tool;
        self.len += 1;
    }

    fn hidden(self: *const Order) Order {
        var shown: std.EnumSet(Tool) = .empty;
        for (self.slice()) |t| shown.insert(t);
        var result: Order = .{};
        for (all) |t| if (!shown.contains(t)) {
            result.append(t);
        };
        return result;
    }
};

pub const State = struct {
    active: Order = .initial(),
    draft: Order = .initial(),
    warning: bool = false,
    adding: bool = false,
    cursor: usize = 0,
    reveal: bool = false,

    fn path(w: *const W) ![]const u8 {
        const recent = w.recent.file orelse return error.MissingSettingsDirectory;
        return std.fs.path.join(w.engine.gpa, &.{ std.fs.path.dirname(recent) orelse ".", "toolbar.json" });
    }

    pub fn load(self: *State, w: *const W) void {
        // 其他窗口应用设置时保留当前草稿。
        self.warning = false;
        self.active = read(w) catch |err| blk: {
            self.warning = err != error.FileNotFound;
            break :blk .initial();
        };
    }

    fn read(w: *const W) !Order {
        const a = w.engine.gpa;
        const file = try path(w);
        defer a.free(file);
        const bytes = try Dir.cwd().readFileAlloc(w.engine.io, file, a, .limited(4096));
        defer a.free(bytes);
        const names = try std.json.parseFromSlice([]const []const u8, a, bytes, .{});
        defer names.deinit();
        if (names.value.len > all.len) return error.InvalidToolbar;
        var order: Order = .{};
        var seen: std.EnumSet(Tool) = .empty;
        for (names.value) |name| {
            const t = std.meta.stringToEnum(Tool, name) orelse return error.InvalidToolbar;
            if (seen.contains(t)) return error.InvalidToolbar;
            seen.insert(t);
            order.append(t);
        }
        return order;
    }

    fn save(self: *const State, w: *const W) !void {
        const io = w.engine.io;
        const file = try path(w);
        defer w.engine.gpa.free(file);
        var out = try Dir.cwd().createFileAtomic(io, file, .{
            .replace = true,
            .make_path = true,
            .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600),
        });
        defer out.deinit(io);
        var buf: [512]u8 = undefined;
        var writer = out.file.writer(io, &buf);
        try std.json.Stringify.value(self.active.slice(), .{}, &writer.interface);
        try writer.interface.flush();
        try out.replace(io);
    }
};

const Layout = struct {
    compact: bool,
    split: bool,
    home: bool,
    roomy: bool,
    hints: bool,
    extras: bool = true,
    icons: bool = false,

    fn visible(l: Layout, w: *W, c: *C, t: Tool) bool {
        if (l.home) return switch (t) {
            .help, .new_window, .theme, .fonts, .recent, .palette, .toolbar => true,
            .resume_session => @import("resume.zig").count(w) != 0,
            else => false,
        };
        return switch (t) {
            .back, .forward, .help => !l.compact,
            .new_tab => !l.compact and w.tabs.len == 1,
            .tab_split => w.tabs.len > 1,
            .line_mark => @import("gutter_marks.zig").available(w),
            .resume_session => @import("resume.zig").count(w) != 0,
            .layouts => w.panels.wide and c.size.w >= 1100,
            .reset_split => l.split,
            .sync_scroll => l.split or w.tabs.tree.count > 1,
            .arm_edit => @import("arm_edit.zig").eligible(w),
            .split => w.panels.wide,
            else => true,
        };
    }

    fn labeled(l: Layout, t: Tool) bool {
        if (l.icons) return false;
        return switch (t) {
            .back, .forward, .new_tab, .layouts, .reset_split => false,
            .split, .sync_scroll, .help => true,
            .find, .types, .save => l.roomy,
            .jump, .open => !l.compact,
            else => l.extras and !l.compact,
        };
    }

    fn hint(l: Layout, w: *W, t: Tool) []const u8 {
        return switch (t) {
            .help, .jump, .open, .save => if (l.hints or l.home) w.keys.hint(t.action().?) else "",
            else => "",
        };
    }

    fn width(l: Layout, w: *W, tools: []const Tool) f32 {
        var total: f32 = 0;
        for (tools) |t| {
            total += 9;
            if (!l.labeled(t)) {
                total += 30;
            } else if (t == .sync_scroll) {
                total += 46;
            } else {
                // 标题均为中文，按全角字宽预留按钮和快捷键空间。
                total += 24 + @as(f32, @floatFromInt(t.info().title.len / 3 * 14));
                if (t != .help and t != .types) total += 24;
                const hotkey = l.hint(w, t);
                if (hotkey.len > 0) total += 8 + @as(f32, @floatFromInt(hotkey.len * 7));
            }
        }
        return total;
    }
};

pub fn header(w: *W, c: *C, bar: *@import("menubar.zig").Bar) void {
    const s = &w.toolbar;
    const compact = c.size.w < 740;
    const split = w.panels.split(w.current);
    var layout: Layout = .{
        .compact = compact,
        .split = split,
        .home = w.inventory == null,
        .roomy = c.size.w >= (if (split) @as(f32, 1180) else 1120),
        .hints = c.size.w >= (if (split) @as(f32, 1370) else 1240),
    };
    const top = ui.div(c).row().h(44).wFull().px(if (compact) 10 else 16).itemsCenter().gap(7).bg(v.panel);
    defer top.end();
    if (!layout.home) {
        const projects = ui.div(c).row().h(34).itemsCenter().gap(7).rounded(7).hover(v.hover).control().tooltip(w.keys.tip(c, "项目管理", .home), .{});
        c.addA11y(projects.index, .button, "项目管理", "", false, w.database == null);
        defer projects.end();
        v.brand(c);
        if (projects.clicked() and w.database == null) w.openDialog(.home);
    } else v.brand(c);

    var visible: Order = .{};
    for (s.active.slice()) |t| if (layout.visible(w, c, t)) {
        visible.append(t);
    };
    var tools = visible.slice();
    const reserved: f32 = if (compact) (if (layout.home) @as(f32, 80) else 116) else if (layout.home) 204 else 254;
    const space = c.size.w - reserved - @as(f32, if (!layout.home and compact) 46 else 0);
    // 收起文字后仍放不下的命令保留配置顺序。
    if (layout.width(w, tools) > space) {
        layout.extras = false;
        if (layout.width(w, tools) > space) {
            layout.hints = false;
            if (layout.width(w, tools) > space) {
                layout.roomy = false;
                if (layout.width(w, tools) > space) layout.icons = true;
            }
        }
    }
    const more = compact or layout.width(w, tools) > space;
    var extra: [all.len + 2]commands.Action = undefined;
    var count: usize = 0;
    if (more) {
        const limit: usize = @intFromFloat(@max(1, @floor((space - 61) / 39)));
        if (tools.len > limit) layout.icons = true;
        var shown: Order = .{};
        // 恢复默认分屏没有独立命令，给它保留一个位置。
        var capacity = limit - @as(usize, @intFromBool(std.mem.findScalar(Tool, tools, .reset_split) != null));
        for (s.active.slice()) |t| {
            if (layout.visible(w, c, t)) {
                if (t == .reset_split) capacity += 1;
                if (shown.len < capacity) {
                    shown.append(t);
                    continue;
                }
            } else if (layout.home or !compact or (t != .back and t != .forward and t != .help and t != .new_tab)) continue;
            extra[count] = t.action().?;
            count += 1;
        }
        for ([_]commands.Action{ .palette, .toolbar }) |action| {
            if (std.mem.findScalar(commands.Action, extra[0..count], action) == null) {
                extra[count] = action;
                count += 1;
            }
        }
        visible = shown;
        tools = visible.slice();
    }

    if (w.inventory) |inv| {
        if (!compact) {
            ui.div(c).w(1).h(22).bg(v.border).end();
            while (tools.len > 0 and (tools[0] == .back or tools[0] == .forward)) : (tools = tools[1..]) {
                draw(w, c, layout, tools[0]);
            }
            if (v.tool(c, "sidebar.left", w.keys.tip(c, if (w.layouts.hidden) "显示函数侧栏" else "收起函数侧栏", .sidebar), true)) w.layouts.toggle(w, c);
            const label = ui.div(c).row().w(0).grow().h(32).itemsCenter().clip().rounded(6).hover(v.hover).control().tooltip(c.print("{s}\n项目概览  {s}", .{ inv.request.path, w.keys.hint(.overview) }), .{});
            ui.text(c, std.fs.path.basename(inv.request.path), .{ .size = 14, .weight = .semibold, .color = v.ink, .truncate = .ellipsis });
            if (label.clicked()) w.openDialog(.overview);
            label.end();
        } else {
            v.space(c);
            if (v.tool(c, "sidebar.left", w.keys.tip(c, "函数列表", .sidebar), true)) w.layouts.toggle(w, c);
        }
    } else {
        v.space(c);
    }
    for (tools, 0..) |t, i| {
        if (!compact and !layout.icons and i > 0 and (t == .find or t == .save)) ui.div(c).w(1).h(18).bg(v.border).end();
        draw(w, c, layout, t);
    }
    if (!layout.home) @import("chat_ui.zig").badge(w, c);
    bar.more(w, c, extra[0..count]);
}

fn draw(w: *W, c: *C, l: Layout, t: Tool) void {
    const info = t.info();
    const enabled = w.database == null and switch (t) {
        .back => w.cursor > 0,
        .forward => w.cursor + 1 < w.length,
        else => true,
    };
    const title = if (t == .split and l.split) "单屏" else info.title;
    const hint = l.hint(w, t);
    const tip = if (t.action()) |a| w.keys.tip(c, if (t == .sync_scroll) "同步分屏地址与滚动" else title, a) else title;
    const clicked = if (!l.labeled(t)) v.tool(c, info.icon, tip, enabled) else if (t == .sync_scroll) blk: {
        const linked = w.panels.linked;
        const link = ui.div(c).row().size(46, 30).center().rounded(5).hover(v.hover).control().tooltip(tip, .{});
        defer link.end();
        c.addA11y(link.index, .button, "同步分屏地址与滚动", "", linked, enabled);
        v.text(c, if (linked) "同步" else "独立", 13, if (linked) v.accent else v.muted);
        break :blk link.clicked();
    } else blk: {
        ui.key(c, title);
        const highlighted = t == .split and l.split;
        const area = ui.div(c).row().h(32).px(8).gap(6).itemsCenter().rounded(5).hover(v.hover).control().tooltip(tip, .{});
        defer area.end();
        const color = if (!enabled) v.faint else v.ink;
        if (t != .help and t != .types) ui.icon(c, info.icon, .{ .size = 16, .color = color });
        v.text(c, title, 13, color);
        if (hint.len > 0) v.mono(c, hint, 11, v.faint);
        c.addA11y(area.index, .button, title, hint, highlighted, enabled);
        break :blk area.clicked();
    };
    if (!clicked or !enabled) return;
    switch (t) {
        .reset_split => {
            w.panels = .{ .wide = true, .enabled = true, .byte = w.panels.byte };
            w.reveal_instruction = true;
            w.saved = false;
            w.load();
        },
        else => commands.execute(w, c, t.action().?),
    }
}

pub fn open(w: *W) void {
    const s = &w.toolbar;
    s.draft = s.active;
    s.adding = false;
    s.cursor = 0;
    s.reveal = true;
}

fn tab(c: *C, caption: []const u8, count: usize, active: bool) bool {
    ui.key(c, caption);
    const box = ui.div(c).row().h(30).w(0).grow().center().gap(8).rounded(4).bg(if (active) v.bg else v.elevated).hover(if (active) v.bg else v.hover).control();
    defer box.end();
    if (active) _ = box.shadowSm();
    c.addA11y(box.index, .button, caption, if (active) "已选择" else "", false, true);
    v.text(c, caption, 13, if (active) v.accent else v.muted);
    v.mono(c, c.print("{d}", .{count}), 12, v.faint);
    return box.clicked();
}

fn editButton(c: *C, label: []const u8, enabled: bool, color: ui.Color) bool {
    ui.key(c, label);
    const box = ui.div(c).row().h(28).px(7).center().rounded(5).hover(if (enabled) v.hover else v.panel).control();
    defer box.end();
    v.text(c, label, 12, if (enabled) color else v.border);
    return box.clicked() and enabled;
}

const Edit = enum { up, down, toggle };

fn edit(s: *State, tools: []const Tool, op: Edit) void {
    const i = s.cursor;
    switch (op) {
        .toggle => {
            if (s.adding) {
                s.draft.append(tools[i]);
                if (i > 0 and i + 1 == tools.len) s.cursor -= 1;
            } else {
                const items = s.draft.items[0..s.draft.len];
                std.mem.copyForwards(Tool, items[i .. items.len - 1], items[i + 1 ..]);
                s.draft.len -= 1;
                if (i > 0 and i == s.draft.len) s.cursor -= 1;
            }
        },
        .up, .down => {
            if (s.adding or (op == .up and i == 0) or (op == .down and i + 1 == tools.len)) return;
            s.cursor = if (op == .up) i - 1 else i + 1;
            std.mem.swap(Tool, &s.draft.items[i], &s.draft.items[s.cursor]);
        },
    }
}

fn pressed(c: *C, comptime key: anytype) bool {
    if (c.shortcut(.{ .key = @field(ui.Shortcut, @tagName(key)) })) return true;
    if (c.input.key != key) return false;
    c.input.key = null;
    c.changed = true;
    return true;
}

fn list(w: *W, c: *C, tools: []const Tool, narrow: bool) void {
    const s = &w.toolbar;
    const body = ui.div(c).column().wFull().grow().clip().bg(v.bg).border(v.border).rounded(5);
    defer body.end();
    if (tools.len == 0) {
        const empty = ui.div(c).column().wFull().grow().center().gap(7);
        defer empty.end();
        ui.icon(c, if (s.adding) "checkmark" else "plus", .{ .size = 24, .color = v.mint });
        v.text(c, if (s.adding) "所有工具均已添加" else "从「可添加」中选择工具", 14, v.muted);
        return;
    }
    var op: ?Edit = null;
    if (pressed(c, .up)) {
        s.cursor -|= 1;
        s.reveal = true;
    } else if (pressed(c, .down)) {
        s.cursor = @min(tools.len - 1, s.cursor + 1);
        s.reveal = true;
    } else if (pressed(c, .left)) op = .up else if (pressed(c, .right)) op = .down else if (c.shortcut(.{ .key = ' ' })) op = .toggle;
    const target = @as(f32, @floatFromInt(s.cursor)) * 44;
    const offset = @max(0, target - @max(0, @min(c.size.h, 584) - 268) / 2);
    var rows = ui.list(c, .{ .count = tools.len, .row_height = 44, .scroll_to = if (s.reveal) offset else null });
    defer rows.end();
    s.reveal = false;
    var pointer = false;
    while (rows.next()) |i| {
        const t = tools[i];
        const info = t.info();
        const selected = s.cursor == i;
        ui.key(c, @tagName(t));
        const row = ui.div(c).row().wFull().h(44).px(if (narrow) 5 else 10).gap(if (narrow) 2 else 6).itemsCenter().bg(if (selected) v.selected else v.bg);
        defer row.end();
        const name = ui.div(c).row().w(0).grow().h(36).itemsCenter().gap(9).rounded(5).hover(v.hover).control().clip();
        if (!narrow and !s.adding) v.mono(c, c.print("{d:0>2}", .{i + 1}), 11, v.faint);
        ui.icon(c, info.icon, .{ .size = 16, .color = if (selected) v.accent else v.muted });
        v.text(c, info.title, 13, v.ink);
        v.space(c);
        if (!narrow) if (t.action()) |a| v.mono(c, w.keys.hint(a), 11, v.faint);
        if (name.clicked()) s.cursor = i;
        name.end();
        var change: ?Edit = null;
        if (s.adding) {
            if (editButton(c, "添加", true, v.accent)) change = .toggle;
        } else {
            if (editButton(c, "上移", i > 0, v.muted)) change = .up;
            if (editButton(c, "下移", i + 1 < tools.len, v.muted)) change = .down;
            if (editButton(c, "隐藏", true, v.muted)) change = .toggle;
        }
        if (change) |value| {
            op = value;
            s.cursor = i;
            pointer = true;
        }
    }
    if (op) |value| {
        edit(s, tools, value);
        s.reveal = !pointer;
        c.changed = true;
    }
}

pub fn view(w: *W, c: *C) bool {
    const s = &w.toolbar;
    const narrow = c.size.w < 545;
    const tabs = ui.div(c).row().wFull().p(2).gap(2).bg(v.elevated).rounded(6);
    const shown = tab(c, "已显示", s.draft.len, !s.adding);
    const hidden = tab(c, "可添加", all.len - s.draft.len, s.adding);
    tabs.end();
    if (shown or hidden or pressed(c, .tab)) {
        s.adding = if (shown or hidden) hidden else !s.adding;
        s.cursor = 0;
        s.reveal = true;
    }
    if (s.warning) {
        v.text(c, "无法读取工具栏设置，已使用默认排列。", 12, v.gold);
    } else if (s.adding) {
        v.text(c, "添加到工具栏末尾，可在「已显示」中排序。", 12, v.muted);
    } else {
        v.text(c, if (narrow) "从上到下排列，窄屏自动收起文字。" else "按从左到右的顺序排列。部分工具仅在打开文件或分屏时显示。", 12, v.muted);
    }
    if (s.adding) {
        const available = s.draft.hidden();
        list(w, c, available.slice(), narrow);
    } else list(w, c, s.draft.slice(), narrow);
    if (!narrow and c.size.h > 500) v.text(c, "Tab 切换列表    ↑ ↓ 选择    ← → 排序    空格 添加或隐藏", 12, v.faint);
    const footer = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer footer.end();
    if (v.button(c, if (narrow) "" else "arrow.clockwise", "恢复默认", "", false)) {
        s.draft = .initial();
        s.adding = false;
        s.cursor = 0;
        s.reveal = true;
    }
    v.space(c);
    if (v.button(c, "", "取消", "", false)) return true;
    if (v.button(c, "", "应用", if (narrow) "" else "Enter", true) or pressed(c, .enter)) {
        s.active = s.draft;
        s.warning = false;
        if (s.save(w)) |_| {
            if (w.windows) |windows| windows.update(w, .toolbar);
        } else |_| w.error_message.set("工具栏仅在当前窗口生效，无法写入设置目录。");
        return true;
    }
    return false;
}
