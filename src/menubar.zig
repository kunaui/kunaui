const std = @import("std");
const ui = @import("nanoui").ui;
const cmds = @import("commands.zig");
const W = @import("workspace.zig").Workspace;
const v = @import("style.zig");
const A = cmds.Action;
const C = ui.Context;
const Group = struct { title: []const u8, items: []const A, direct: ?A = null };
const groups = [_]Group{
    .{ .title = "文件", .items = &.{ .open, .recent, .home, .overview, .resume_session, .save, .save_as, .export_code, .export_output, .db_diff, .backup, .recovery, .relink, .quit } },
    .{ .title = "编辑", .items = &.{ .undo, .redo, .edit_history, .copy, .rename, .local_label, .retype, .expr_cast, .union_choice, .arm_inline, .arm_edit, .pseudo_patch, .patches, .make_function, .bounds, .remove_function, .make_code, .define_data, .undefine, .offset_view, .comment, .inline_comment, .mark, .line_mark, .bookmarks, .types, .structures } },
    .{ .title = "搜索", .items = &.{ .find, .byte_search, .byte_next, .listing_search, .find_next, .find_previous, .fields, .usages, .filter, .function_filters, .strings } },
    .{ .title = "跳转", .items = &.{ .jump, .back, .forward, .follow, .refs, .xref_graph, .previous_bookmark, .next_bookmark, .next, .prev, .taken, .fallthrough, .block_back, .block_forward, .previous_mapping, .next_mapping } },
    .{ .title = "视图", .items = &.{ .graph, .fold, .expand_source, .simplify, .pseudo, .pcode, .toggle, .continuous, .hex, .inspect_bytes, .split, .sync_scroll, .notes, .imports, .exports, .sections, .symbols, .names, .globals } },
    .{ .title = "分析", .items = &.{ .tasks, .review, .colors, .calls, .tree, .paths, .switches, .indirect, .abi_evidence, .lifetime, .data_flow, .compare, .source_diff, .signatures, .recover_proto, .arguments, .reanalyze, .pointer_guess, .split_local, .merge_local, .groups, .function_tree, .memory, .il2cpp, .il2cpp_diagnostics, .il2cpp_diff, .vtables, .objc } },
    .{ .title = "调试", .items = &.{ .debugger, .debug_resume, .debug_pause, .debug_into, .debug_over, .debug_out, .debug_break, .debug_detach } },
    .{ .title = "窗口", .items = &.{ .new_project_tab, .close_project_tab, .next_project_tab, .prev_project_tab, .new_tab, .close_tab, .next_tab, .prev_tab, .tab_split, .sidebar, .layouts, .variables, .frame, .xref_dock, .output, .chat, .evidence, .selection_explain, .new_window } },
    .{ .title = "选项", .direct = .settings, .items = &.{ .settings, .help, .theme, .fonts, .adrl, .data_lines, .toolbar, .mcp, .palette } },
};
const height = 30;

const Match = struct { group: []const u8, action: A, available: bool, exact: bool };

fn matches(b: cmds.Binding, category: []const u8, text: []const u8) bool {
    var parts = std.mem.tokenizeAny(u8, text, " \t");
    while (parts.next()) |part| {
        if (std.ascii.findIgnoreCase(b.title, part) == null and std.ascii.findIgnoreCase(@tagName(b.action), part) == null and std.ascii.findIgnoreCase(category, part) == null and std.ascii.findIgnoreCase(b.hint, part) == null) return false;
    }
    return true;
}

pub fn palette(w: *W, c: *C) ?A {
    const width = @min(640, c.size.w - 24);
    const h = @min(486, c.size.h - 24);
    const dim = ui.div(c).fixed().offset(0, 0).sizeFull().layer(10).bg(v.scrim(c, 0.76)).occlude();
    defer dim.end();
    if (dim.clicked()) {
        w.dismiss(c);
        return null;
    }
    const card = ui.div(c).fixed().offset((c.size.w - width) / 2, (c.size.h - h) * 0.32).size(width, h).layer(11).column().rounded(14).bg(v.panel).border(v.border).occlude().clip();
    defer card.end();
    const down = pressed(c, .down);
    const up = pressed(c, .up);
    const prev = pressed(c, .page_up);
    const next = pressed(c, .page_down);
    const narrow = width < 450;
    const bar = ui.div(c).row().wFull().itemsCenter().px(14).h(64).gap(10);
    ui.icon(c, "magnifyingglass", .{ .size = 17, .color = v.muted });
    const input = ui.div(c).row().w(0).grow();
    const field = ui.textField(c, &w.input, .{ .width = .fill, .placeholder = if (narrow) "命令或快捷键" else "搜索命令、菜单或快捷键" });
    input.end();
    const clear = w.input.text().len > 0 and v.tool(c, "xmark", "清空搜索", true);
    if (clear) {
        w.input.clear();
        w.input.focus();
    }
    if (!narrow) v.keycap(c, "Esc");
    bar.end();
    v.rule(c);
    var results: [cmds.bindings.len]Match = undefined;
    var len: usize = 0;
    var n: usize = 0;
    var exact_count: usize = 0;
    const query = std.mem.trim(u8, w.input.text(), " \t");
    for (groups) |group| {
        for (group.items) |action| {
            const binding = w.keys.get(action);
            if (action == .palette or !matches(binding, group.title, query)) continue;
            const active = enabled(w, action);
            const exact = query.len != 0 and (std.ascii.eqlIgnoreCase(query, binding.hint) or std.ascii.eqlIgnoreCase(query, @tagName(action)) or std.mem.eql(u8, query, binding.title));
            results[len] = .{ .group = group.title, .action = action, .available = active, .exact = exact };
            exact_count += @intFromBool(active and exact);
            len += 1;
            n += @intFromBool(active);
        }
    }
    // 精确命中、其他可用、不可用，组内沿用菜单顺序。
    var ordered: [cmds.bindings.len]Match = undefined;
    var starts = [_]usize{ 0, exact_count, n };
    for (results[0..len]) |m| {
        const bucket: usize = if (!m.available) 2 else if (m.exact) 0 else 1;
        ordered[starts[bucket]] = m;
        starts[bucket] += 1;
    }
    const reset = field.changed or clear or (w.command_cursor != 0 and w.command_cursor >= n);
    if (reset) w.command_cursor = 0;
    if (n > 0) {
        if (down) w.command_cursor = (w.command_cursor + 1) % n;
        if (up) w.command_cursor = (w.command_cursor + n - 1) % n;
        const page: usize = @intFromFloat(@max(1, @floor((h - 104) / 38) - 1));
        if (next) w.command_cursor = @min(n - 1, w.command_cursor + page);
        if (prev) w.command_cursor -|= page;
        if (field.submitted) {
            w.dismiss(c);
            return ordered[w.command_cursor].action;
        }
    }
    {
        const body = ui.div(c).column().wFull().grow().clip();
        defer body.end();
        if (len == 0) {
            const empty = ui.div(c).column().wFull().grow().center();
            v.text(c, "没有匹配的命令", 14, v.muted);
            empty.end();
        } else {
            const offset = @max(0, @as(f32, @floatFromInt(w.command_cursor)) * 38 - (h - 150) / 2);
            var rows = ui.list(c, .{ .count = len, .row_height = 38, .scroll_to = if (down or up or next or prev or reset) offset else null });
            defer rows.end();
            while (rows.next()) |idx| {
                const item = ordered[idx];
                const b = w.keys.get(item.action);
                const selected = item.available and idx == w.command_cursor;
                ui.key(c, @tagName(item.action));
                const row = ui.div(c).row().wFull().h(38).px(if (narrow) 9 else 15).itemsCenter().gap(if (narrow) 6 else 12).bg(if (selected) v.selected else v.panel).hover(if (item.available) v.hover else v.panel).control().tooltip(b.title, .{});
                defer row.end();
                c.addA11y(row.index, .button, b.title, b.hint, selected, item.available);
                ui.div(c).size(2, 18).bg(if (selected) v.accent else ui.Color.transparent).end();
                if (!narrow) v.text(c, item.group, 12, if (selected) v.accent else v.faint);
                const cell = ui.div(c).row().w(0).grow().clip();
                ui.text(c, b.title, .{ .size = 14, .color = if (item.available) v.ink else v.faint, .truncate = .ellipsis });
                cell.end();
                if (!item.available) v.text(c, "不可用", 11, v.faint);
                v.mono(c, b.hint, if (narrow) 11 else 12, if (selected) v.accent else v.muted);
                if (item.available and row.clicked()) {
                    w.dismiss(c);
                    return item.action;
                }
            }
        }
    }
    v.rule(c);
    const footer = ui.div(c).row().wFull().px(15).itemsCenter().h(38).gap(9);
    defer footer.end();
    v.text(c, c.print("{d} / {d} 可用", .{ n, len }), 12, v.muted);
    v.space(c);
    if (!narrow) v.text(c, "↑ ↓ 选择    PgUp / PgDn 翻页", 12, v.muted);
    v.keycap(c, "Enter");
    v.text(c, "执行", 12, v.muted);
    return null;
}

fn enabled(w: *W, a: A) bool {
    if (w.database != null) return false;
    switch (a) {
        .open, .recent, .home, .quit, .help, .theme, .fonts, .toolbar, .backup, .recovery, .palette, .il2cpp, .tasks => return true,
        .il2cpp_diagnostics, .il2cpp_diff => return w.il2cpp.metadata != null and w.loading != .functions,
        .settings => return w.windows != null and w.windows.?.app != null,
        .new_window => return w.windows != null,
        .new_project_tab => return w.host != null,
        .close_project_tab, .prev_project_tab, .next_project_tab => return if (w.host) |host| host.items.items.len > 1 else false,
        .resume_session => return @import("resume.zig").count(w) > 0,
        else => if (w.inventory == null or w.loading == .functions) return false,
    }
    const kind = w.current.kind;
    return switch (a) {
        .back => w.cursor > 0,
        .forward => w.cursor + 1 < w.length,
        .rename => w.canAnnotate() and (kind == .pseudocode or @import("alias.zig").available(w)),
        .comment, .mark => w.canAnnotate(),
        .inline_comment => (kind == .assembly or @import("inline_notes.zig").target(w) != null) and w.canAnnotate(),
        .relink => (w.database_path.text().len > 0 or w.offline) and !w.busy(),
        .undo, .redo => @import("edit_history.zig").available(w, a == .redo),
        .edit_history => !w.busy(),
        .source_diff => !w.busy() and w.source_diff.available(w.current.address),
        .arguments => @import("dialogs.zig").canPropagate(w),
        .abi_evidence => @import("abi_evidence.zig").available(w),
        .simplify => @import("simplify.zig").available(w),
        .indirect => @import("indirect.zig").available(w),
        .pcode => @import("pcode.zig").available(w),
        .xref_graph => @import("xref_graph.zig").selection(w) != null,
        .lifetime => @import("lifetime.zig").available(w),
        .data_flow => @import("data_flow.zig").available(w),
        .local_label => @import("local_label.zig").target(w) != null,
        .union_choice => @import("union_choice.zig").available(w),
        .remove_function => @import("function_remove.zig").available(w),
        .reanalyze => @import("bounds.zig").available(w),
        .pointer_guess => @import("pointer_guess.zig").available(w),
        .split_local, .merge_local => @import("local_edit.zig").available(w),
        .bounds => @import("bounds.zig").available(w),
        .define_data => @import("data_defs.zig").canOpen(w),
        .make_function, .make_code => @import("definitions.zig").available(w),
        .undefine => @import("definitions.zig").canClear(w),
        .offset_view => @import("offset_view.zig").available(w),
        .continuous => kind == .assembly and w.current.symbol != null,
        .retype => (kind == .pseudocode and w.page() != null) or (!w.busy() and @import("globals.zig").selected(w) != null),
        .usages => (kind == .pseudocode and w.page() != null) or @import("globals.zig").addressOf(w) != null,
        .previous_mapping, .next_mapping => kind == .pseudocode and w.page() != null,
        .expr_cast => @import("expr_cast.zig").available(w),
        .recover_proto => @import("recover_proto.zig").available(w),
        .arm_inline => @import("arm_inline.zig").eligible(w),
        .taken, .fallthrough => kind == .graph,
        .block_back, .block_forward => @import("block_history.zig").available(w, a == .block_forward),
        .fold => (kind == .graph or kind == .pseudocode) and w.page() != null,
        .expand_source => kind == .pseudocode and w.page() != null,
        .next, .prev => kind == .graph or kind == .assembly or kind == .hex,
        .follow => kind == .graph or kind == .assembly or kind == .pseudocode,
        .copy => w.page() != null,
        .export_output => w.output.canExport(w),
        .split => w.panels.wide,
        .frame => @import("variables.zig").eligible(w),
        .pseudo_patch => @import("pseudo_patch.zig").available(w),
        .arm_edit => @import("arm_edit.zig").eligible(w),
        .debugger, .debug_resume, .debug_pause, .debug_into, .debug_over, .debug_out, .debug_break, .debug_detach => @import("debug_ui.zig").available(w, a),
        .line_mark => @import("gutter_marks.zig").available(w),
        .selection_explain => @import("mcp_selection.zig").selectedPage(w) != null,
        .evidence => w.evidence.len != 0 or w.evidence.loading or w.evidence.offline,
        .close_tab, .next_tab, .prev_tab, .tab_split => w.tabs.len > 1,
        else => true,
    };
}

fn pressed(c: *C, comptime k: anytype) bool {
    if (c.shortcut(.{ .key = @field(ui.Shortcut, @tagName(k)) })) return true;
    if (c.input.key != k) return false;
    c.input.key = null;
    c.changed = true;
    return true;
}

pub const Bar = struct {
    current: ?usize = null,
    cursor: ?usize = null,
    anchors: [groups.len]f32 = @splat(0),
    last_mouse: ui.Point = .{ .x = -1, .y = -1 },

    overflow: [cmds.bindings.len]A = undefined,
    count: usize = 0,
    reveal: bool = false,

    pub fn more(self: *Bar, w: *W, c: *C, actions: []const A) void {
        const active = self.current == groups.len;
        if (active and !std.mem.eql(A, self.overflow[0..self.count], actions)) self.current = null;
        if (actions.len == 0) return;
        const button = ui.div(c).row().h(30).px(6).itemsCenter().gap(4).rounded(5).bg(if (active) v.hover else v.panel).hover(v.hover).control();
        defer button.end();
        v.text(c, "更多", 13, v.ink);
        ui.icon(c, "chevron.down", .{ .size = 11, .color = v.muted });
        const ready = w.dialog == null and w.database == null and w.menu == null;
        c.addA11y(button.index, .menu_button, "更多工具", "", active, ready);
        if (!button.clicked() or !ready) return;
        c.focusId(0);
        self.current = if (active) null else groups.len;
        self.cursor = null;
        self.count = actions.len;
        @memcpy(self.overflow[0..actions.len], actions);
        if (!active) self.step(w, true);
    }

    fn list(self: *const Bar) []const A {
        const idx = self.current.?;
        return if (idx == groups.len) self.overflow[0..self.count] else groups[idx].items;
    }

    fn step(self: *Bar, w: *W, forward: bool) void {
        if (self.current.? < groups.len and groups[self.current.?].direct != null) return;
        const items = self.list();
        self.reveal = true;
        var pos = self.cursor orelse if (forward) items.len - 1 else 0;
        for (items) |_| {
            pos = (pos + if (forward) @as(usize, 1) else items.len - 1) % items.len;
            if (enabled(w, items[pos])) {
                self.cursor = pos;
                break;
            }
        }
    }

    pub fn handle(self: *Bar, w: *W, c: *C) bool {
        const toggle = w.keys.get(.menubar);
        if ((c.focused_text == null or cmds.whileEditing(toggle)) and cmds.pressed(c, toggle)) {
            if (c.input.repeat) return true;
            self.current = if (self.current == null) 0 else null;
            self.cursor = null;
            if (self.current != null) {
                c.focusId(0);
                self.step(w, true);
            }
            return true;
        }
        if (self.current) |idx| {
            const left = pressed(c, .left);
            if (pressed(c, .escape)) {
                self.current = null;
            } else if (left or pressed(c, .right)) {
                self.current = if (idx == groups.len) (if (left) groups.len - 1 else 0) else (idx + (if (left) @as(usize, groups.len - 1) else 1)) % groups.len;
                self.cursor = null;
                self.step(w, true);
            } else if (pressed(c, .down)) self.step(w, true) else if (pressed(c, .up)) self.step(w, false);
            return true;
        }
        return false;
    }

    pub fn view(self: *Bar, w: *W, c: *C) void {
        const compact = c.size.w < 740;
        const moved = !std.meta.eql(self.last_mouse, c.input.mouse);
        self.last_mouse = c.input.mouse;
        const bar = ui.div(c).row().h(height).wFull().itemsCenter().px(if (compact) 4 else 10).bg(v.panel);
        defer bar.end();
        const width = @min(56, (c.size.w - 8) / groups.len);
        for (groups, 0..) |g, i| {
            ui.key(c, g.title);
            const active = self.current == i;
            const ready = w.dialog == null and w.database == null and w.menu == null and (g.direct == null or enabled(w, g.direct.?));
            const item = ui.div(c).w(width).h(26).center().rounded(6).bg(if (active) v.selected else v.panel).hover(if (ready) v.hover else v.panel).control();
            const hint = if (g.direct) |a| w.keys.hint(a) else "";
            c.addA11y(item.index, if (g.direct != null) .button else .menu_button, g.title, hint, active, ready);
            if (g.direct) |a| _ = item.tooltip(w.keys.tip(c, "打开选项", a), .{});
            defer item.end();
            v.text(c, g.title, 13, if (active) v.accent else if (ready) v.ink else v.faint);
            if (item.interaction().rect) |r| self.anchors[i] = r.x;
            if (!ready) continue;
            if (item.clicked()) {
                c.focusId(0);
                self.current = if (active or g.direct != null) null else i;
                self.cursor = null;
                if (g.direct) |a| cmds.execute(w, c, a);
            } else if (self.current != null and !active and moved and !c.input.down and item.hovered()) {
                self.current = i;
                self.cursor = null;
                c.changed = true;
            }
        }
        if (!compact) {
            v.space(c);
            const search = ui.div(c).row().h(24).px(10).itemsCenter().gap(8).rounded(7).bg(v.elevated).hover(v.hover).control();
            ui.icon(c, "magnifyingglass", .{ .size = 12, .color = v.muted });
            v.text(c, "命令面板", 12, v.muted);
            v.mono(c, w.keys.hint(.palette), 11, v.faint);
            c.addA11y(search.index, .button, "命令面板", w.keys.hint(.palette), false, w.dialog == null and w.database == null);
            if (search.clicked() and w.dialog == null and w.database == null) w.openDialog(.palette);
            search.end();
        }
    }

    pub fn popup(self: *Bar, w: *W, c: *C) ?A {
        const idx = self.current orelse return null;
        if (idx < groups.len) if (groups[idx].direct) |a| {
            const enter = pressed(c, .enter);
            if (enter or c.input.pressed) self.current = null;
            return if (enter and enabled(w, a)) a else null;
        };
        const items = self.list();
        const overflow = idx == groups.len;
        const y: f32 = if (overflow) height + 44 else height;
        const layer = ui.div(c).fixed().offset(0, height).size(c.size.w, @max(0, c.size.h - height)).layer(8).occlude();
        defer layer.end();
        if (layer.clicked() or layer.interaction().right_clicked) {
            self.current = null;
            return null;
        }
        const width = @min(c.size.w - 8, 338);
        const h = @max(0, @min(c.size.h - y - 4, 12 + @as(f32, @floatFromInt(items.len)) * 34));
        const x = if (overflow) c.size.w - width - 4 else @min(self.anchors[idx], c.size.w - width - 4);
        ui.keyInt(c, idx);
        const panel = ui.div(c).fixed().offset(x, y).size(width, h).layer(9).column().rounded(9).bg(v.bg).border(v.border).occlude().p(6).scrollY();
        defer panel.end();
        if (self.reveal) {
            self.reveal = false;
            const top = @as(f32, @floatFromInt(self.cursor orelse 0)) * 34;
            const offset = ui.scrollOffset(c, panel.id(), .y);
            if (top < offset or top + 46 > offset + h) ui.setScrollOffset(c, panel.id(), .y, @max(0, top - (h - 46) / 2));
        }
        const enter = pressed(c, .enter);
        for (items, 0..) |action, i| {
            const b = w.keys.get(action);
            const available = enabled(w, action);
            const selected = self.cursor == i;
            ui.key(c, @tagName(action));
            const row = ui.div(c).row().wFull().h(34).px(10).itemsCenter().gap(8).rounded(5).bg(if (selected) v.selected else v.bg).hover(if (available) v.hover else v.bg).control();
            defer row.end();
            c.addA11y(row.index, .button, b.title, b.hint, selected, available);
            const label = ui.div(c).row().w(0).grow().clip();
            v.text(c, b.title, 13, if (!available) v.faint else if (selected) v.accent else v.ink);
            label.end();
            if (available and ((action == .adrl and w.layouts.adrl) or (action == .sync_scroll and w.panels.linked) or (action == .data_lines and w.listing.data_lines))) v.text(c, "已开启", 11, v.mint);
            if (!available) v.text(c, "不可用", 11, v.faint);
            v.mono(c, b.hint, 12, if (available) v.muted else v.faint);
            if (available and (row.clicked() or (enter and selected) or (!enter and cmds.pressed(c, b)))) {
                self.current = null;
                return action;
            }
        }
        return null;
    }
};
