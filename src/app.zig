const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const C = ui.Context;
const W = @import("workspace.zig").Workspace;
const home = @import("home.zig");
const v = @import("style.zig");
const commands = @import("commands.zig");
const side_panel = @import("side_panel.zig");
pub const State = struct {
    workspace: W,
    window: ?*nanoui.Window = null,
    bar: @import("menubar.zig").Bar = .{},
    preferences: @import("preferences.zig").Window = .{},
    exit: @import("exit.zig").Exit = .{},

    pub fn init(gpa: std.mem.Allocator, io: std.Io) State {
        return .{ .workspace = W.init(gpa, io) };
    }

    pub fn deinit(s: *State) void {
        s.preferences.deinit();
        s.exit.deinit();
        s.workspace.deinit();
    }

    pub fn content(s: *State) ui.View {
        if (s.workspace.host) |host| return styled(ui.View.init(host, @import("project_tabs.zig").Host.view));
        return styled(ui.View.init(s, State.view));
    }

    pub fn styled(page: ui.View) ui.View {
        if (@import("builtin").os.tag != .linux) return page;
        // 中文优先使用带常规字重的字体。
        return page.withFontDefaults(.{ .proportional = "system-ui, Source Han Sans SC, Noto Sans SC, Maple Mono NF CN, Noto Sans CJK SC" });
    }
    pub fn view(s: *State, c: *C) void {
        @import("scrollbars.zig").begin(c);
        const w = &s.workspace;
        defer s.preferences.refresh(w);
        defer if (w.host) |host| host.finish(s, c) else s.exit.finishFrame(w, c, s.window);
        v.apply(c);
        const wide = c.size.w >= 900 and c.size.h >= 500;
        if (w.panels.wide != wide) {
            w.panels.wide = wide;
            w.panels.state = .{};
            w.panels.last_code = null;
            w.panels.last_hex = null;
            w.reveal_instruction = true;
            if (wide and w.panels.enabled) w.load();
        }
        w.sync();
        if (w.pages.store) |store| store.spill.tick(w, c);
        @import("view_cache.zig").trim(w);
        w.il2cpp.sync(w);
        w.il2cpp_reports.sync(w, c);
        if (w.il2cpp_reports.job == null and w.il2cpp.structures.job == null) @import("il2cpp_names.zig").sync(w);
        w.il2cpp.structures.sync(w, c);
        @import("strings.zig").syncManaged(w);
        if (s.exit.phase == .idle) w.mcp.poll(w, c);
        w.chat.poll(w, c);
        w.tasks.tick(w, c);
        w.db_diff.sync(w, c);
        w.debugger.sync(w, c, s.exit.phase != .idle);
        if (s.preferences.native == null and w.dialog != .help) w.keys.cancelRecording();
        if (s.exit.phase != .idle or w.menu != null or w.dialog != null or w.database != null) s.bar.current = null;
        const recording = w.dialog == .help and w.keys.recording != null and s.exit.phase == .idle;
        const inline_note = @import("asm_comment.zig");
        const arm_inline = @import("arm_inline.zig");
        if (s.exit.phase != .idle or s.bar.current != null) {
            inline_note.cancel(w, c);
            arm_inline.cancel(w, c);
        }
        @import("listing_selection.zig").sync(w, c);
        const editing_inline = arm_inline.handle(w, c) or inline_note.handle(w, c);
        if (recording) {
            w.keys.capture(w, c);
        } else {
            const quit = w.keys.get(.quit);
            if ((c.focused_text == null or commands.whileEditing(quit)) and commands.pressed(c, quit)) s.exit.quit(w);
        }
        const closing = s.exit.phase != .idle;
        if (!closing and !recording and !editing_inline and w.menu == null and (w.database != null or w.dialog != null or !s.bar.handle(w, c))) {
            commands.handle(w, c);
        }
        if (c.input.drop) |drop| {
            if (!closing and drop.urls.len != 0 and w.dialog == null) {
                if (@import("desktop_paths.zig").dropped(c.alloc(), drop.urls[0])) |path| {
                    w.open(path);
                } else |_| w.error_message.set("请拖入本地文件。");
            }
        }
        {
            if (w.host != null) ui.keyInt(c, @intFromPtr(s));
            const root = ui.div(c).column().sizeFull().bg(v.bg);
            defer root.end();
            if (!closing and w.dialog == null) c.acceptDrop(root.index);
            s.bar.view(w, c);
            if (w.host) |host| host.strip(c);
            w.recent.block_keys = s.bar.current != null or closing;
            @import("toolbar.zig").header(w, c, &s.bar);
            v.rule(c);
            if (w.error_message.text().len != 0) errorBar(w, c);
            if (w.inventory != null) @import("debug_ui.zig").strip(w, c);
            if (w.inventory != null and w.tabs.len > 1) w.tabs.view(w, c);
            if (w.inventory == null) {
                if (w.dialog != .home) home.view(w, c) else v.space(c);
            } else {
                const dock = w.layouts.output;
                if (dock.visible and dock.top) w.output.view(w, c);
                @import("chat_ui.zig").workspace(w, c, side_panel.view);
                if (dock.visible and !dock.top) w.output.view(w, c);
                @import("mcp_live.zig").view(w, c);
            }
            v.rule(c);
            status(w, c);
        }
        if (!closing and w.menu == null and w.dialog == null) {
            if (s.bar.popup(w, c)) |action| s.runCommand(c, action);
        }
        if (w.menu != null and w.dialog == null) @import("context_menu.zig").view(w, c);
        if (closing) {
            s.exit.view(w, c);
        } else {
            if (w.dialog == .palette) {
                if (@import("menubar.zig").palette(w, c)) |action| s.runCommand(c, action);
            } else if (w.dialog != null) overlay(w, c);
            w.recovery.tick(w, c);
        }
        if (w.il2cpp.job != null or w.il2cpp_reports.job != null or w.loading != null or w.linear.loader != null or w.database != null or w.exporter.job != null or w.output.exporter.job != null or s.exit.phase == .waiting or s.exit.phase == .requested) c.frameIn(0.05);
    }

    fn runCommand(s: *State, c: *C, action: commands.Action) void {
        if (action == .quit) {
            s.exit.quit(&s.workspace);
        } else commands.execute(&s.workspace, c, action);
    }
};
fn status(w: *W, c: *C) void {
    const bar = ui.div(c).row().wFull().h(34).px(17).gap(9).itemsCenter().bg(v.panel);
    defer bar.end();
    @import("mcp_ui.zig").badge(w, c);
    const loading = w.loading != null or w.database != null or w.il2cpp.job != null;
    if (loading) {
        const alpha: f32 = if (c.reduced_motion or c.access.reduce_transparency) 1 else @floatCast(0.75 + 0.25 * @sin(c.time * 8));
        ui.div(c).size(8, 8).roundedFull().bg(v.gold.alpha(alpha)).end();
    } else if (w.inventory == null) ui.icon(c, "checkmark", .{ .size = 14, .color = v.mint });
    @import("task_center.zig").badge(w, c);
    if (w.inventory != null and w.loading != .functions and w.database == null) {
        if (w.arm_edit.patches.rows.items.len > 0) {
            const patches = ui.div(c).row().itemsCenter().px(5).h(28).rounded(5).hover(v.hover).control().tooltip(w.keys.tip(c, "补丁写入二进制", .patches), .{});
            v.text(c, c.print("补丁 {d}", .{w.arm_edit.patches.rows.items.len}), 12, v.accent);
            if (patches.clicked()) w.openDialog(.patches);
            patches.end();
        }
    }
    const message: []const u8 = if (w.il2cpp.job orelse w.il2cpp_reports.job) |job| c.print("IL2CPP {d}% · {s}", .{ job.percent(), @import("il2cpp_load.zig").stageLabel(job) }) else if (w.database) |job| switch (job.mode) {
        .load => "正在打开数据库…",
        .save => "正在保存数据库…",
        .autosave => "正在自动保存…",
        .relink => "正在核对原文件…",
    } else if (w.loading) |kind| switch (kind) {
        .functions => "正在索引函数…",
        .assembly => "正在反汇编…",
        .pseudocode => "正在反编译…",
        .references => "正在查找引用…",
        .strings => "正在提取字符串…",
        .graph => "正在构建控制流图…",
        .hex => "正在读取字节…",
        .object => "正在读取文件结构…",
        .calls => "正在分析函数调用…",
    } else if (w.inventory == null) "就绪" else if (w.recovery.problem != null) "恢复文件异常" else if (w.recovered) "已恢复副本 · 另存为" else if (w.book.dirty and w.recovery.saved) "已保存草稿 · 保存数据库" else if (w.book.dirty) "有未保存的修改" else if (w.saved) "数据库已保存" else if (w.database_path.text().len > 0) "有新结果未保存" else "尚未保存数据库";
    if (!loading and w.inventory != null and (!w.saved or w.book.dirty)) {
        const save = ui.div(c).row().itemsCenter().h(28).px(6).rounded(5).hover(v.hover).control().tooltip(w.keys.tip(c, "保存数据库", .save), .{});
        v.text(c, message, 12, if (w.book.dirty) v.gold else v.muted);
        if (save.clicked()) commands.execute(w, c, .save);
        save.end();
    } else v.text(c, message, 12, v.muted);
    if ((w.database_path.text().len > 0 or w.offline) and !loading) {
        const link = ui.div(c).row().itemsCenter().h(28).px(6).rounded(5).hover(v.hover).control().tooltip(w.keys.tip(c, "重新关联原文件", .relink), .{});
        v.text(c, if (w.offline) "离线 · 关联原文件" else "原文件", 12, if (w.offline) v.gold else v.muted);
        if (link.clicked()) w.openDialog(.relink);
        link.end();
    }
    if (w.database_path.text().len > 0 and c.size.w > 900) {
        const tag = ui.div(c).row().maxW(@min(250, c.size.w - 850)).clip().tooltip(w.database_path.text(), .{});
        v.text(c, std.fs.path.basename(w.database_path.text()), 12, v.muted);
        tag.end();
    }
    if (w.loading != null and w.database == null) {
        const stop = ui.div(c).row().px(8).h(28).itemsCenter().rounded(5).hover(v.hover).control();
        v.text(c, if (w.auto.running) "暂停" else "取消", 12, v.gold);
        if (stop.clicked()) {
            if (w.auto.running) w.auto.pause(w) else w.cancel();
        }
        stop.end();
    }
    v.space(c);
    if (w.inventory != null and c.size.w > 550) {
        const address = switch (w.current.kind) {
            .assembly, .graph, .pseudocode => w.selected_address,
            .hex => w.panels.byte orelse w.selected_address,
            .object => if (w.explorer.selected(w)) |item| item.address else null,
            .strings => if (w.results.items.len > 0) w.page().?.strings[w.results.items[w.string_cursor]].address else null,
            else => w.current.address,
        };
        if (address) |addr| v.mono(c, c.print("0x{x}", .{addr}), 12, v.muted);
        if (w.page()) |page| {
            const unit: []const u8 = switch (page.request.kind) {
                .graph => "基本块",
                .strings => "字符串",
                .hex => "字节",
                .object => "条目",
                .calls => "调用点",
                else => "行",
            };
            v.text(c, c.print("{d} {s}{s}", .{ page.count(), unit, if (page.truncated) " · 不完整" else "" }), 12, v.muted);
        }
    }
    if (w.inventory != null and c.size.w >= 1030 and v.tool(c, "list.bullet", w.keys.tip(c, "函数变量面板", .variables), true)) w.variables.toggle(w);
    if (w.inventory != null and c.size.w >= 980 and v.tool(c, "arrow.triangle.branch", w.keys.tip(c, "交叉引用面板", .xref_dock), true)) w.xrefs.toggle(w);
    if (w.inventory != null and c.size.w >= 900 and v.tool(c, "terminal", w.keys.tip(c, "输出窗口", .output), true)) w.output.toggle(w);
}
fn errorBar(w: *W, c: *C) void {
    const bar = ui.div(c).row().px(16).py(6).gap(10).wFull().itemsCenter().bg(v.red.alpha(0.09));
    defer bar.end();
    const msg = w.error_message.text();
    const label = ui.div(c).row().grow().clip().tooltip(msg, .{});
    v.text(c, std.mem.sliceTo(msg, '\n'), 13, v.red);
    label.end();
    if (v.tool(c, "doc.on.doc", "复制错误", true)) c.clipboard.write(c.clipboard.ctx, msg);
    if (v.tool(c, "xmark", "关闭提示", true)) w.error_message.clear();
}
fn browse(w: *W, c: *C) void {
    const gpa = w.engine.gpa;
    if (w.dialog == .save or w.dialog == .discard) {
        const path = nanoui.dialog.save(gpa, .{ .title = "保存数据库", .name = std.fs.path.basename(w.input.text()), .extensions = &.{"kdb"} }) catch {
            w.dialog_error = "无法打开文件选择器，请输入路径。";
            return;
        } orelse return;
        defer gpa.free(path);
        if (w.dialog == .discard) {
            w.input.set(path);
            w.dialog_error = null;
            return;
        }
        w.save(path);
        return w.dismiss(c);
    }
    const paths = nanoui.dialog.open(gpa, .{ .title = if (w.dialog == .relink) "选择原始二进制文件" else "选择二进制文件或数据库" }) catch {
        w.dialog_error = "无法打开文件选择器，请输入路径。";
        return;
    } orelse return;
    defer nanoui.dialog.freePaths(gpa, paths);
    if (paths.len == 0) return;
    if (w.dialog == .relink) {
        w.input.set(paths[0]);
        w.dialog_error = null;
        return;
    }
    w.dismiss(c);
    w.open(paths[0]);
}

fn overlay(w: *W, c: *C) void {
    const mode = w.dialog.?;
    if (mode == .home) {
        const page = ui.div(c).fixed().offset(0, 0).sizeFull().layer(10).column().bg(v.scrim(c, 0.86)).occlude();
        defer page.end();
        if (page.clicked()) return w.dismiss(c);
        return home.view(w, c);
    }
    const help = mode == .help;
    const opening = mode == .open or mode == .backup;
    const saving = mode == .save;
    const editing_source = mode == .variable or mode == .retype or mode == .signature;
    const medium = mode == .global_type or mode == .expr_cast or mode == .remove_function or mode == .reanalyze or mode == .merge_local or mode == .split_local or mode == .make_code or mode == .make_function or mode == .offset_view or mode == .define_data or mode == .bounds or mode == .enum_display or mode == .union_choice or mode == .pane_links or mode == .arm_edit or mode == .fonts or mode == .function_filters or mode == .resume_session or mode == .toolbar or mode == .colors or mode == .groups or mode == .layouts or mode == .tasks or mode == .review or mode == .export_code or mode == .export_output or mode == .recovery or mode == .theme;
    const comparison = mode == .compare or mode == .db_diff or mode == .source_diff;
    const editor = mode == .bookmarks or mode == .signature or mode == .pseudo_patch or mode == .patches or mode == .edit_history;
    const browser = mode == .pcode or mode == .xref_graph or mode == .indirect or mode == .switches or mode == .abi_evidence or mode == .lifetime or mode == .data_flow or mode == .recover_proto or mode == .names or mode == .pointer_guess or mode == .memory or mode == .il2cpp or mode == .il2cpp_diagnostics or mode == .il2cpp_diff or mode == .vtables or mode == .objc or mode == .structures or mode == .arguments;
    const ai_panel = mode == .evidence or mode == .selection_explain;
    const metadata_input = mode == .il2cpp and w.il2cpp.metadata == null and !w.il2cpp.symbols.visible;
    const wide = mode == .retype or browser or ai_panel or mode == .debugger or mode == .byte_search or mode == .overview or mode == .frame or editor or comparison or medium or mode == .paths or mode == .find or mode == .listing_search or mode == .fields or mode == .usages or mode == .types or mode == .signatures or help;
    const width = @min(if (metadata_input) @as(f32, 580) else if (mode == .pointer_guess) @as(f32, 820) else if (browser) @as(f32, 900) else if (editor) @as(f32, 730) else if (comparison) @as(f32, 980) else if (medium or mode == .recent) @as(f32, 570) else if (editing_source) @as(f32, 620) else if (wide) @as(f32, 760) else if (mode == .rename_field) @as(f32, 550) else 500, @max(0, c.size.w - 30));
    const preferred: f32 = switch (mode) {
        .fonts, .function_filters, .toolbar, .tasks, .recent, .layouts, .groups, .review, .export_code, .recovery => 560,
        .evidence, .selection_explain => 620,
        .frame, .paths, .find, .types, .signatures, .listing_search, .fields, .debugger => 580,
        .help => 604,
        .byte_search => 540,
        .overview => 600,
        .names, .memory, .il2cpp, .il2cpp_diagnostics, .il2cpp_diff, .vtables, .objc, .structures, .arguments, .recover_proto, .switches, .abi_evidence, .lifetime, .data_flow, .indirect, .xref_graph, .pcode => 620,
        .expr_cast => 480,
        .global_type => 352,
        .pointer_guess => 560,
        .split_local, .merge_local => 410,
        .remove_function, .reanalyze => 310,
        .arm_edit => if (c.size.w < 540) 356 else 314,
        .bounds => 382,
        .define_data, .offset_view => 480,
        .make_function, .make_code => 384,
        .undefine => 236,
        .patches => 576,
        .pseudo_patch => 660,
        .pane_links => 470,
        .mcp => if (c.size.w < 540) 540 else 508,
        .theme => 514,
        .resume_session => @min(540, 218 + @as(f32, @floatFromInt(@import("resume.zig").count(w))) * 66),
        .bookmarks, .signature => 545,
        .colors, .enum_display, .union_choice => 522,
        .rename_field => 290,
        .retype => 486,
        .db_diff => if (w.db_diff.job == null) 400 else 610,
        .usages, .compare, .source_diff, .edit_history => 610,
        .discard, .existing => 278,
        .relink => 300,
        .open => 192 + @as(f32, if (w.recent.len > 0) 48 else 0) + @as(f32, if (w.dialog_error != null) 30 else 0),
        .export_output => 388,
        else => if (editing_source) 244 else 222,
    };
    const height = @min(if (metadata_input) @as(f32, if (width < 500) 310 else 266) else preferred, @max(0, c.size.h - 24));
    const dim = ui.div(c).fixed().offset(0, 0).sizeFull().layer(10).bg(v.scrim(c, 0.57)).occlude();
    defer dim.end();
    if (dim.clicked() and (w.database == null or mode == .tasks)) return w.dismiss(c);
    const panel = ui.div(c).fixed().offset((c.size.w - width) / 2, (c.size.h - height) / 2).size(width, height).layer(11).column().bg(v.panel).border(v.border).rounded(10).shadowLg().p(if (width < 420) 14 else if (wide) 18 else 20).gap(12).occlude();
    const card = if (wide and height >= 400) panel.clip() else panel.scrollY();
    defer card.end();
    {
        const title = ui.div(c).row().wFull().itemsCenter();
        defer title.end();
        const text: []const u8 = switch (mode) {
            .palette, .home => unreachable,
            .colors => "函数颜色标签",
            .enum_display => "选择枚举常量",
            .rename_field => "重命名字段",
            .export_code => "导出伪代码",
            .export_output => "导出可见日志",
            .review => "函数分析进度",
            .recovery => "恢复工作区",
            .help => "快捷键",
            .theme => "伪代码配色",
            .fonts => "代码字体",
            .function_filters => "函数筛选",
            .toolbar => "自定义工具栏",
            .frame => "函数栈帧",
            .debugger => "远程 LLDB 调试",
            .find => "全局搜索",
            .listing_search => "反汇编文本搜索",
            .fields => "字段引用",
            .groups => "函数分组",
            .layouts => "工作区布局",
            .types => "本地类型",
            .signatures => "批量函数签名",
            .structures => "结构体浏览器",
            .arguments => "传播实参与返回值类型",
            .recover_proto => "推断函数签名",
            .expr_cast => "表达式类型转换",
            .global_type => "全局变量类型",
            .union_choice => "选择联合体成员",
            .local_label => "编辑局部标签",
            .bounds => "调整函数边界",
            .names => "名称 · Names",
            .pointer_guess => "推断结构体指针",
            .remove_function => "删除函数定义",
            .reanalyze => "重新分析函数",
            .split_local => "拆分局部变量",
            .merge_local => "合并局部变量",
            .define_data => "定义数据",
            .make_code => "定义代码",
            .make_function => "创建函数",
            .undefine => "取消定义",
            .offset_view => "结构体偏移",
            .backup => "打开数据库备份",
            .tasks => "任务中心",
            .open => "打开文件",
            .existing => "发现已有数据库",
            .recent => "最近打开",
            .resume_session => "恢复上次会话",
            .relink => "重新关联原文件",
            .save => "数据库另存为",
            .rename => @import("alias.zig").title(w),
            .overview => "项目概览",
            .memory => "内存布局",
            .il2cpp => if (w.il2cpp.symbols.visible) "IL2CPP 符号" else "IL2CPP 元数据",
            .il2cpp_diagnostics => "IL2CPP 一致性诊断",
            .il2cpp_diff => "IL2CPP 版本差异",
            .vtables => "C++ 虚函数表",
            .objc => "Objective-C 类与方法",
            .pseudo_patch => "编辑伪代码",
            .arm_edit => "编辑 ARM64 汇编",
            .patches => "补丁写入二进制",
            .pane_links => "窗格同步",
            .mcp => "MCP 服务",
            .byte_search => "搜索字节序列",
            .paths => "函数调用路径",
            .switches => "Switch 跳转表",
            .abi_evidence => "调用约定分析",
            .xref_graph => "交叉引用图",
            .indirect => "间接调用目标",
            .pcode => "中间表示 · P-code",
            .evidence => "AI 证据面板",
            .selection_explain => "解释当前选区",
            .lifetime => "变量生命周期",
            .data_flow => "数据流追踪",
            .usages => "变量使用位置",
            .compare => "比较函数",
            .edit_history => "编辑历史",
            .source_diff => "伪代码差异",
            .db_diff => "数据库差异",
            .variable => "重命名变量",
            .retype => "修改变量类型",
            .signature => "编辑函数签名",
            .bookmarks => "书签管理",
            .comment => "编辑注释",
            .discard => "有未保存的修改",
            .jump => "跳转",
        };
        ui.text(c, text, .{ .size = 17, .weight = .semibold, .color = v.ink, .truncate = .ellipsis });
        v.space(c);
        if (mode == .il2cpp or mode == .il2cpp_diff or mode == .il2cpp_diagnostics or (w.database != null and (mode == .relink or mode == .discard))) {
            if (v.tool(c, "list.bullet", w.keys.tip(c, "任务中心", .tasks), true)) return w.openDialog(.tasks);
        }
        if (v.tool(c, "xmark", "关闭  Esc", w.database == null or mode == .tasks)) return w.dismiss(c);
    }
    if (mode == .edit_history) return @import("history_view.zig").view(w, c);
    if (mode == .selection_explain) {
        if (!w.selection_explain.available()) _ = w.selection_explain.open(w, c);
        return w.selection_explain.view(w, c);
    }
    if (mode == .evidence) return w.evidence.view(w, c);
    if (mode == .bounds) return @import("bounds.zig").view(w, c);
    if (mode == .names) return @import("names.zig").view(w, c);
    if (mode == .pointer_guess) return @import("pointer_guess.zig").view(w, c);
    if (mode == .remove_function) return @import("function_remove.zig").view(w, c);
    if (mode == .reanalyze) return @import("bounds.zig").refresh(w, c);
    if (mode == .merge_local or mode == .split_local) return @import("local_edit.zig").view(w, c);
    if (mode == .define_data) return @import("data_defs.zig").view(w, c);
    if (mode == .make_code or mode == .make_function or mode == .undefine) return @import("definitions.zig").view(w, c);
    if (mode == .offset_view) return @import("offset_view.zig").view(w, c);
    if (mode == .export_code) return @import("export_source.zig").view(w, c);
    if (mode == .export_output) return @import("export_output.zig").view(w, c);
    if (mode == .review) return @import("review.zig").view(w, c);
    if (mode == .colors) return @import("colors.zig").view(w, c);
    if (mode == .enum_display) return @import("enum_display.zig").view(w, c);
    if (mode == .union_choice) return @import("union_choice.zig").view(w, c);
    if (mode == .structures) return @import("structures.zig").view(w, c);
    if (mode == .arguments) return @import("argument_types.zig").view(w, c);
    if (mode == .recover_proto) return @import("recover_proto.zig").view(w, c);
    if (mode == .expr_cast) return @import("expr_cast.zig").view(w, c);
    if (mode == .global_type) return @import("global_types.zig").view(w, c);
    if (mode == .rename_field) return @import("rename_field.zig").view(w, c);
    if (mode == .recovery) return @import("autosave.zig").view(w, c);
    if (mode == .existing) return @import("recent.zig").choice(w, c);
    if (mode == .recent) return @import("recent.zig").view(w, c, false);
    if (mode == .resume_session) return @import("resume.zig").view(w, c);
    if (mode == .relink) return relink(w, c);
    if (mode == .tasks) return @import("task_center.zig").view(w, c);
    if (mode == .find) return @import("find.zig").view(w, c);
    if (mode == .byte_search) return @import("byte_search.zig").view(w, c);
    if (mode == .overview) return @import("overview.zig").view(w, c);
    if (mode == .pane_links) return @import("pane_links.zig").view(w, c);
    if (mode == .mcp) return @import("mcp_ui.zig").view(w, c);
    if (mode == .memory) return @import("memory_layout.zig").view(w, c);
    if (mode == .il2cpp) return w.il2cpp.view(w, c);
    if (mode == .il2cpp_diagnostics or mode == .il2cpp_diff) return w.il2cpp_reports.view(w, c);
    if (mode == .vtables) return @import("vtables.zig").view(w, c);
    if (mode == .objc) return @import("objc.zig").view(w, c);
    if (mode == .pseudo_patch) return @import("pseudo_patch.zig").view(w, c);
    if (mode == .arm_edit) return @import("arm_edit.zig").view(w, c);
    if (mode == .patches) return @import("arm_edit.zig").list(w, c);
    if (mode == .debugger) return @import("debug_ui.zig").view(w, c);
    if (mode == .paths) return @import("call_paths.zig").view(w, c);
    if (mode == .switches) return @import("switches.zig").view(w, c);
    if (mode == .abi_evidence) return @import("abi_evidence.zig").view(w, c);
    if (mode == .xref_graph) return @import("xref_graph.zig").view(w, c);
    if (mode == .indirect) return @import("indirect.zig").view(w, c);
    if (mode == .pcode) return @import("pcode.zig").view(w, c);
    if (mode == .lifetime) return @import("lifetime.zig").view(w, c);
    if (mode == .data_flow) return @import("data_flow.zig").view(w, c);
    if (mode == .usages) return @import("usages.zig").view(w, c);
    if (mode == .compare) return @import("compare.zig").view(w, c);
    if (mode == .source_diff) return @import("source_diff.zig").view(w, c);
    if (mode == .db_diff) return @import("db_diff.zig").view(w, c);
    if (mode == .listing_search) return @import("listing_search.zig").view(w, c);
    if (mode == .fields) return @import("fields.zig").view(w, c);
    if (mode == .groups) return @import("groups.zig").view(w, c);
    if (mode == .bookmarks) return @import("bookmarks.zig").view(w, c);
    if (mode == .layouts) return @import("layouts.zig").view(w, c);
    if (mode == .toolbar) return if (@import("toolbar.zig").view(w, c)) w.dismiss(c);
    if (mode == .frame) return @import("frame.zig").view(w, c);
    if (mode == .types) return @import("types.zig").view(w, c);
    if (mode == .signatures) return @import("signatures.zig").view(w, c);
    if (editing_source) return @import("pseudocode.zig").dialog(w, c);
    if (mode == .rename or mode == .local_label or mode == .comment) return @import("inspector.zig").edit(w, c);
    if (mode == .discard) {
        if (w.database != null) {
            v.text(c, "保存成功后将打开所选文件…", 14, v.muted);
            return;
        }
        const compact = width < 455;
        ui.text(c, "打开新文件前要保存当前数据库吗？放弃将丢失未保存的修改。", .{ .size = 13, .color = v.muted, .wrap = true });
        const line = ui.div(c).row().wFull().itemsCenter().gap(8);
        const input = ui.div(c).row().w(0).grow();
        const field = ui.textField(c, &w.input, .{ .width = .fill, .mono = true, .size = 13, .placeholder = "保存路径 (.kdb)" });
        input.end();
        const choose = v.tool(c, "folder", "选择保存位置", true);
        line.end();
        if (choose) return browse(w, c);
        if (field.changed) w.dialog_error = null;
        const name = std.fs.path.basename(w.pending_open.text());
        ui.text(c, w.dialog_error orelse c.print("即将打开  {s}", .{name}), .{ .size = 12, .color = if (w.dialog_error != null) v.red else v.muted, .truncate = .ellipsis });
        const row = ui.div(c).row().wFull().itemsCenter().gap(if (compact) 5 else 10);
        defer row.end();
        if (v.discardButton(c, "放弃并打开")) {
            w.dismiss(c);
            w.openConfirmed(w.pending_open.text());
        }
        v.space(c);
        if (v.button(c, "", "取消", if (compact) "" else "Esc", false)) return w.dismiss(c);
        if (v.button(c, "", "保存并打开", "", true) or field.submitted) {
            w.dialog_error = null;
            w.save(w.input.text());
            if (w.database == null and w.dialog_error == null) w.dialog_error = "未能保存，请检查路径和当前分析状态。";
        }
        return;
    }
    if (mode == .fonts) return if (w.fonts.view(w, c)) w.dismiss(c);
    if (mode == .function_filters) return @import("function_filters.zig").view(w, c);
    if (mode == .theme) return if (w.theme.view(w, c)) w.dismiss(c);
    if (help) return w.keys.view(w, c, &w.input);
    const field = ui.textField(c, &w.input, .{ .width = .fill, .mono = true, .placeholder = if (mode == .backup) "数据库备份路径 (.kdb.bak)" else if (opening) "二进制文件或 .kdb 路径" else if (saving) "数据库路径 (.kdb)" else "0x401000 / main" });
    if (field.changed) w.dialog_error = null;
    if (w.dialog_error) |err| {
        v.text(c, err, 13, v.red);
    } else if (mode != .open) {
        v.text(c, if (mode == .backup) "可打开旧备份，恢复后请另存为新库。" else if (saving) "同名数据库将直接覆盖，不生成备份。" else "输入十六进制地址或完整函数名。", 13, v.muted);
    }
    if (mode == .open and w.recent.len > 0 and v.button(c, "", "最近打开", w.keys.hint(.recent), false)) {
        c.focusId(0);
        return w.openDialog(.recent);
    }
    const buttons = ui.div(c).row().wFull().gap(10).itemsCenter().pt(8);
    defer buttons.end();
    if ((opening or saving) and v.button(c, "folder", "浏览…", "", false)) return browse(w, c);
    v.space(c);
    if (v.button(c, "", if (mode == .backup) "打开备份" else if (opening) "开始分析" else if (saving) "保存" else "跳转到此处", "Enter", true) or field.submitted) {
        if (opening or saving) {
            if (w.input.text().len == 0) {
                w.dialog_error = "请输入文件路径。";
                return;
            }
            if (saving) {
                w.save(w.input.text());
            } else {
                w.dismiss(c);
                return w.open(w.input.text());
            }
        } else if (!w.jump(w.input.text())) {
            w.dialog_error = "找不到地址或名称。同名标签请用 函数名::标签。";
            w.input.focus();
            return;
        }
        w.dismiss(c);
    }
}

fn relink(w: *W, c: *C) void {
    const inv = w.inventory.?;
    if (inv.digest == null) {
        ui.text(c, "此数据库没有原文件指纹，无法核对其他文件。请将原文件放回原路径，或重新分析。", .{ .size = 14, .color = v.muted, .wrap = true });
        ui.text(c, inv.request.path, .{ .size = 13, .mono = true, .color = v.mint, .wrap = true });
        return;
    }
    ui.text(c, std.fs.path.basename(inv.request.path), .{ .size = 14, .mono = true, .color = v.mint, .truncate = .ellipsis });
    ui.text(c, c.print("选择移动或改名后的原文件。内容一致时保留标注并补齐分析，按 {s} 保存新路径。", .{w.keys.hint(.save)}), .{ .size = 13, .color = v.muted, .wrap = true });
    if (w.database != null) return v.text(c, "正在核对文件内容…", 14, v.gold);
    const input = ui.textField(c, &w.input, .{ .width = .fill, .mono = true, .size = 13, .placeholder = "原文件的新路径" });
    if (input.changed) w.dialog_error = null;
    if (w.dialog_error) |msg| v.text(c, msg, 12, v.red);
    const buttons = ui.div(c).row().wFull().gap(10).itemsCenter();
    defer buttons.end();
    if (v.button(c, "folder", "浏览…", "", false)) return browse(w, c);
    v.space(c);
    if (v.button(c, "", "校验并关联", if (c.size.w < 500) "" else "Enter", true) or input.submitted) {
        const path = w.input.text();
        if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) {
            w.dialog_error = "请输入有效的文件路径。";
            return;
        }
        w.cancel();
        w.database = @import("project.zig").Job.start(w, path, .relink) catch {
            w.dialog_error = "无法启动校验，请重试。";
            return;
        };
        c.focusId(0);
    }
}
