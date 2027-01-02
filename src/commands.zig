const std = @import("std");
const ui = @import("nanoui").ui;
const Workspace = @import("workspace.zig").Workspace;
const Key = @FieldType(@FieldType(ui.Context, "input"), "key");
const S = ui.Shortcut;
const pseudo = @import("pseudocode.zig");
const ps = @import("pseudo_search.zig");

pub const Action = enum { open, filter, jump, pseudo, toggle, refs, back, forward, help, graph, strings, save, save_as, rename, comment, mark, notes, next, prev, taken, fallthrough, copy, hex, split, imports, exports, sections, symbols, calls, retype, undo, previous_mapping, next_mapping, follow, find, types, tasks, quit, recent, relink, tree, menubar, signatures, backup, new_tab, close_tab, next_tab, prev_tab, listing_search, find_next, find_previous, fields, groups, layouts, palette, review, export_code, recovery, globals, paths, output, export_output, usages, compare, db_diff, theme, fold, colors, sync_scroll, home, expand_source, bookmarks, previous_bookmark, next_bookmark, xref_dock, variables, new_window, toolbar, frame, resume_session, byte_search, overview, byte_next, inspect_bytes, function_filters, fonts, memory, il2cpp, il2cpp_diagnostics, il2cpp_diff, function_tree, line_mark, tab_split, vtables, debugger, debug_resume, debug_pause, debug_into, debug_over, debug_out, debug_break, debug_detach, sidebar, adrl, arm_edit, pseudo_patch, patches, objc, mcp, redo, source_diff, block_back, block_forward, inline_comment, structures, arguments, edit_history, continuous, bounds, define_data, make_function, make_code, undefine, offset_view, names, pointer_guess, remove_function, reanalyze, split_local, merge_local, local_label, union_choice, expr_cast, recover_proto, arm_inline, data_lines, switches, abi_evidence, lifetime, data_flow, indirect, xref_graph, simplify, pcode, settings, chat, evidence, selection_explain, new_project_tab, close_project_tab, next_project_tab, prev_project_tab };
pub const Binding = struct {
    action: Action,
    title: []const u8,
    hint: []const u8,
    key: S,
    physical: Key = null,
};

// 快捷键与帮助面板共用一张表。
pub const bindings = [_]Binding{
    .{ .action = .open, .title = "打开文件", .hint = "Ctrl+O", .key = .{ .key = 'o', .ctrl = true } },
    .{ .action = .filter, .title = "搜索伪代码或筛选当前列表", .hint = "Ctrl+F", .key = .{ .key = 'f', .ctrl = true } },
    .{ .action = .jump, .title = "跳转到地址或符号", .hint = "G", .key = .{ .key = 'g' } },
    .{ .action = .pseudo, .title = "反编译当前函数", .hint = "F5", .key = .{ .key = S.f(5) }, .physical = .f5 },
    .{ .action = .toggle, .title = "切换汇编与伪代码", .hint = "Tab", .key = .{ .key = S.tab }, .physical = .tab },
    .{ .action = .refs, .title = "查看交叉引用", .hint = "X", .key = .{ .key = 'x' } },
    .{ .action = .back, .title = "返回或关闭", .hint = "Esc", .key = .{ .key = S.escape }, .physical = .escape },
    .{ .action = .forward, .title = "前进", .hint = "Ctrl+Enter", .key = .{ .key = S.enter, .ctrl = true }, .physical = .enter },
    .{ .action = .graph, .title = "切换图形与反汇编", .hint = "Space", .key = .{ .key = ' ' } },
    .{ .action = .strings, .title = "搜索字符串", .hint = "Shift+F12", .key = .{ .key = S.f(12), .shift = true }, .physical = .f12 },
    .{ .action = .save, .title = "保存数据库", .hint = "Ctrl+S", .key = .{ .key = 's', .ctrl = true } },
    .{ .action = .save_as, .title = "数据库另存为", .hint = "Ctrl+Shift+S", .key = .{ .key = 's', .ctrl = true, .shift = true } },
    .{ .action = .rename, .title = "重命名函数、调用目标、全局变量、局部变量或字段", .hint = "N", .key = .{ .key = 'n' } },
    .{ .action = .comment, .title = "编辑地址注释", .hint = ";", .key = .{ .key = ';' } },
    .{ .action = .inline_comment, .title = "原位编辑行尾注释", .hint = "Shift+;", .key = .{ .key = ';', .shift = true } },
    .{ .action = .mark, .title = "添加或移除书签", .hint = "Alt+M", .key = .{ .key = 'm', .alt = true } },
    .{ .action = .notes, .title = "切换标注列表", .hint = "Ctrl+M", .key = .{ .key = 'm', .ctrl = true } },
    .{ .action = .next, .title = "下一条指令", .hint = "J", .key = .{ .key = 'j' } },
    .{ .action = .prev, .title = "上一条指令", .hint = "K", .key = .{ .key = 'k' } },
    .{ .action = .continuous, .title = "连续反汇编", .hint = "Ctrl+Alt+1", .key = .{ .key = '1', .ctrl = true, .alt = true } },
    .{ .action = .data_lines, .title = "数据引用连线", .hint = "Ctrl+Alt+3", .key = .{ .key = '3', .ctrl = true, .alt = true } },
    .{ .action = .bounds, .title = "调整函数边界", .hint = "Alt+P", .key = .{ .key = 'p', .alt = true } },
    .{ .action = .names, .title = "名称 · Names", .hint = "Shift+F5", .key = .{ .key = S.f(5), .shift = true }, .physical = .f5 },
    .{ .action = .remove_function, .title = "删除函数定义", .hint = "Ctrl+Alt+Shift+P", .key = .{ .key = 'p', .ctrl = true, .alt = true, .shift = true } },
    .{ .action = .reanalyze, .title = "重新分析函数", .hint = "Alt+F5", .key = .{ .key = S.f(5), .alt = true }, .physical = .f5 },
    .{ .action = .pointer_guess, .title = "推断结构体指针", .hint = "Ctrl+Alt+Shift+Y", .key = .{ .key = 'y', .ctrl = true, .alt = true, .shift = true } },
    .{ .action = .split_local, .title = "拆分局部变量", .hint = "Shift+S", .key = .{ .key = 's', .shift = true } },
    .{ .action = .merge_local, .title = "合并局部变量", .hint = "Shift+M", .key = .{ .key = 'm', .shift = true } },
    .{ .action = .define_data, .title = "定义数据", .hint = "D", .key = .{ .key = 'd' } },
    .{ .action = .make_function, .title = "创建函数", .hint = "P", .key = .{ .key = 'p' } },
    .{ .action = .make_code, .title = "定义代码", .hint = "C", .key = .{ .key = 'c' } },
    .{ .action = .undefine, .title = "取消定义", .hint = "U", .key = .{ .key = 'u' } },
    .{ .action = .offset_view, .title = "结构体偏移", .hint = "Shift+T", .key = .{ .key = 't', .shift = true } },
    .{ .action = .taken, .title = "图中跟随真分支或直接跳转", .hint = "T", .key = .{ .key = 't' } },
    .{ .action = .fallthrough, .title = "图中跟随假分支或直接跳转", .hint = "F", .key = .{ .key = 'f' } },
    .{ .action = .copy, .title = "复制视图、图中指令或字符串", .hint = "Ctrl+C", .key = .{ .key = 'c', .ctrl = true } },
    .{ .action = .hex, .title = "查看十六进制", .hint = "H", .key = .{ .key = 'h' } },
    .{ .action = .split, .title = "切换联动分屏", .hint = "Ctrl+\\", .key = .{ .key = '\\', .ctrl = true } },
    .{ .action = .imports, .title = "导入表", .hint = "Ctrl+I", .key = .{ .key = 'i', .ctrl = true } },
    .{ .action = .exports, .title = "导出表", .hint = "Ctrl+E", .key = .{ .key = 'e', .ctrl = true } },
    .{ .action = .sections, .title = "节区", .hint = "Shift+F7", .key = .{ .key = S.f(7), .shift = true }, .physical = .f7 },
    .{ .action = .symbols, .title = "符号表", .hint = "Shift+F4", .key = .{ .key = S.f(4), .shift = true }, .physical = .f4 },
    .{ .action = .calls, .title = "函数调用图", .hint = "Ctrl+F12", .key = .{ .key = S.f(12), .ctrl = true }, .physical = .f12 },
    .{ .action = .retype, .title = "局部、全局变量类型或函数签名", .hint = "Y", .key = .{ .key = 'y' } },
    .{ .action = .expr_cast, .title = "表达式类型转换", .hint = "Shift+C", .key = .{ .key = 'c', .shift = true } },
    .{ .action = .recover_proto, .title = "推断函数签名", .hint = "Ctrl+Alt+Shift+F", .key = .{ .key = 'f', .ctrl = true, .alt = true, .shift = true } },
    .{ .action = .arm_inline, .title = "行内编辑汇编或伪代码", .hint = "Alt+E", .key = .{ .key = 'e', .alt = true } },
    .{ .action = .undo, .title = "撤销上次编辑", .hint = "Ctrl+Z", .key = .{ .key = 'z', .ctrl = true } },
    .{ .action = .redo, .title = "重做上次编辑", .hint = "Ctrl+Shift+Z", .key = .{ .key = 'z', .ctrl = true, .shift = true } },
    .{ .action = .edit_history, .title = "编辑历史", .hint = "Ctrl+Alt+Z", .key = .{ .key = 'z', .ctrl = true, .alt = true } },
    .{ .action = .source_diff, .title = "伪代码差异", .hint = "Ctrl+Alt+Shift+D", .key = .{ .key = 'd', .ctrl = true, .alt = true, .shift = true } },
    .{ .action = .block_back, .title = "返回上一个基本块", .hint = "Alt+[", .key = .{ .key = '[', .alt = true } },
    .{ .action = .block_forward, .title = "前往下一个基本块", .hint = "Alt+]", .key = .{ .key = ']', .alt = true } },
    .{ .action = .previous_mapping, .title = "同一行的上一条指令", .hint = "[", .key = .{ .key = '[' } },
    .{ .action = .next_mapping, .title = "同一行的下一条指令", .hint = "]", .key = .{ .key = ']' } },
    .{ .action = .follow, .title = "跟随汇编目标或伪代码符号", .hint = "Enter", .key = .{ .key = S.enter }, .physical = .enter },
    .{ .action = .find, .title = "全局搜索", .hint = "Ctrl+Shift+F", .key = .{ .key = 'f', .ctrl = true, .shift = true } },
    .{ .action = .types, .title = "本地类型", .hint = "Shift+F1", .key = .{ .key = S.f(1), .shift = true }, .physical = .f1 },
    .{ .action = .tasks, .title = "任务中心", .hint = "Ctrl+Shift+A", .key = .{ .key = 'a', .ctrl = true, .shift = true } },
    .{ .action = .recent, .title = "最近打开", .hint = "Ctrl+Shift+O", .key = .{ .key = 'o', .ctrl = true, .shift = true } },
    .{ .action = .relink, .title = "重新关联原文件", .hint = "Ctrl+Shift+L", .key = .{ .key = 'l', .ctrl = true, .shift = true } },
    .{ .action = .quit, .title = "退出", .hint = "Ctrl+Q", .key = .{ .key = 'q', .ctrl = true } },
    .{ .action = .tree, .title = "跨函数引用树", .hint = "Ctrl+Shift+X", .key = .{ .key = 'x', .ctrl = true, .shift = true } },
    .{ .action = .menubar, .title = "激活菜单栏", .hint = "F10", .key = .{ .key = S.f(10) }, .physical = .f10 },
    .{ .action = .signatures, .title = "批量函数签名", .hint = "Ctrl+Shift+Y", .key = .{ .key = 'y', .ctrl = true, .shift = true } },
    .{ .action = .structures, .title = "结构体浏览器", .hint = "Shift+F6", .key = .{ .key = S.f(6), .shift = true }, .physical = .f6 },
    .{ .action = .arguments, .title = "传播实参与返回值类型", .hint = "Ctrl+Alt+Y", .key = .{ .key = 'y', .ctrl = true, .alt = true } },
    .{ .action = .local_label, .title = "编辑局部标签", .hint = "Alt+N", .key = .{ .key = 'n', .alt = true } },
    .{ .action = .union_choice, .title = "选择联合体成员", .hint = "Alt+Y", .key = .{ .key = 'y', .alt = true } },
    .{ .action = .backup, .title = "打开数据库备份", .hint = "Ctrl+Alt+O", .key = .{ .key = 'o', .ctrl = true, .alt = true } },
    .{ .action = .new_tab, .title = "复制到新标签", .hint = "Ctrl+T", .key = .{ .key = 't', .ctrl = true } },
    .{ .action = .close_tab, .title = "关闭当前标签", .hint = "Ctrl+W", .key = .{ .key = 'w', .ctrl = true } },
    .{ .action = .next_tab, .title = "下一个标签", .hint = "Ctrl+Tab", .key = .{ .key = S.tab, .ctrl = true }, .physical = .tab },
    .{ .action = .prev_tab, .title = "上一个标签", .hint = "Ctrl+Shift+Tab", .key = .{ .key = S.tab, .ctrl = true, .shift = true }, .physical = .tab },
    .{ .action = .listing_search, .title = "反汇编或伪代码文本搜索", .hint = "Alt+T", .key = .{ .key = 't', .alt = true } },
    .{ .action = .find_next, .title = "下一个匹配项", .hint = "F3", .key = .{ .key = S.f(3) }, .physical = .f3 },
    .{ .action = .find_previous, .title = "上一个匹配项", .hint = "Shift+F3", .key = .{ .key = S.f(3), .shift = true }, .physical = .f3 },
    .{ .action = .fields, .title = "字段引用", .hint = "Ctrl+Shift+R", .key = .{ .key = 'r', .ctrl = true, .shift = true } },
    .{ .action = .groups, .title = "函数分组", .hint = "Ctrl+Shift+G", .key = .{ .key = 'g', .ctrl = true, .shift = true } },
    .{ .action = .layouts, .title = "工作区布局", .hint = "Ctrl+Alt+L", .key = .{ .key = 'l', .ctrl = true, .alt = true } },
    .{ .action = .settings, .title = "打开选项", .hint = "Ctrl+,", .key = .{ .key = ',', .ctrl = true } },
    .{ .action = .palette, .title = "命令面板", .hint = "Ctrl+Shift+P", .key = .{ .key = 'p', .ctrl = true, .shift = true } },
    .{ .action = .export_code, .title = "导出伪代码", .hint = "Ctrl+Alt+E", .key = .{ .key = 'e', .ctrl = true, .alt = true } },
    .{ .action = .review, .title = "函数分析进度", .hint = "Ctrl+Alt+M", .key = .{ .key = 'm', .ctrl = true, .alt = true } },
    .{ .action = .recovery, .title = "恢复工作区", .hint = "Ctrl+Alt+R", .key = .{ .key = 'r', .ctrl = true, .alt = true } },
    .{ .action = .globals, .title = "全局变量", .hint = "Ctrl+Alt+G", .key = .{ .key = 'g', .ctrl = true, .alt = true } },
    .{ .action = .paths, .title = "函数调用路径", .hint = "Ctrl+Alt+P", .key = .{ .key = 'p', .ctrl = true, .alt = true } },
    .{ .action = .switches, .title = "Switch 跳转表", .hint = "Shift+F11", .key = .{ .key = S.f(11), .shift = true }, .physical = .f11 },
    .{ .action = .abi_evidence, .title = "调用约定分析", .hint = "Ctrl+Alt+Shift+A", .key = .{ .key = 'a', .ctrl = true, .alt = true, .shift = true } },
    .{ .action = .xref_graph, .title = "交叉引用图", .hint = "Shift+X", .key = .{ .key = 'x', .shift = true } },
    .{ .action = .indirect, .title = "间接调用目标", .hint = "Ctrl+Shift+I", .key = .{ .key = 'i', .ctrl = true, .shift = true } },
    .{ .action = .pcode, .title = "中间表示 · P-code", .hint = "F6", .key = .{ .key = S.f(6) }, .physical = .f6 },
    .{ .action = .simplify, .title = "切换表达式简化", .hint = "Alt+Q", .key = .{ .key = 'q', .alt = true } },
    .{ .action = .lifetime, .title = "变量生命周期", .hint = "Ctrl+Alt+Shift+V", .key = .{ .key = 'v', .ctrl = true, .alt = true, .shift = true } },
    .{ .action = .data_flow, .title = "数据流追踪", .hint = "Ctrl+Alt+Shift+U", .key = .{ .key = 'u', .ctrl = true, .alt = true, .shift = true } },
    .{ .action = .output, .title = "切换输出窗口", .hint = "Ctrl+Alt+W", .key = .{ .key = 'w', .ctrl = true, .alt = true } },
    .{ .action = .export_output, .title = "导出可见日志", .hint = "Ctrl+Alt+Shift+W", .key = .{ .key = 'w', .ctrl = true, .alt = true, .shift = true } },
    .{ .action = .usages, .title = "变量使用位置", .hint = "Ctrl+Shift+U", .key = .{ .key = 'u', .ctrl = true, .shift = true } },
    .{ .action = .compare, .title = "比较函数", .hint = "Ctrl+Alt+C", .key = .{ .key = 'c', .ctrl = true, .alt = true } },
    .{ .action = .db_diff, .title = "数据库差异", .hint = "Ctrl+Alt+D", .key = .{ .key = 'd', .ctrl = true, .alt = true } },
    .{ .action = .theme, .title = "伪代码配色", .hint = "Ctrl+Alt+T", .key = .{ .key = 't', .ctrl = true, .alt = true } },
    .{ .action = .fonts, .title = "代码字体", .hint = "Ctrl+Alt+U", .key = .{ .key = 'u', .ctrl = true, .alt = true } },
    .{ .action = .function_filters, .title = "函数筛选", .hint = "Ctrl+Alt+Q", .key = .{ .key = 'q', .ctrl = true, .alt = true } },
    .{ .action = .inspect_bytes, .title = "数据解释器", .hint = "Ctrl+Alt+J", .key = .{ .key = 'j', .ctrl = true, .alt = true } },
    .{ .action = .fold, .title = "折叠或展开当前代码块", .hint = "Ctrl+Alt+B", .key = .{ .key = 'b', .ctrl = true, .alt = true } },
    .{ .action = .expand_source, .title = "展开全部伪代码", .hint = "Ctrl+Shift+B", .key = .{ .key = 'b', .ctrl = true, .shift = true } },
    .{ .action = .bookmarks, .title = "书签管理", .hint = "Ctrl+Shift+M", .key = .{ .key = 'm', .ctrl = true, .shift = true } },
    .{ .action = .previous_bookmark, .title = "上一个书签", .hint = "Alt+Up", .key = .{ .key = S.up, .alt = true }, .physical = .up },
    .{ .action = .next_bookmark, .title = "下一个书签", .hint = "Alt+Down", .key = .{ .key = S.down, .alt = true }, .physical = .down },
    .{ .action = .xref_dock, .title = "交叉引用面板", .hint = "Ctrl+Alt+X", .key = .{ .key = 'x', .ctrl = true, .alt = true } },
    .{ .action = .variables, .title = "函数变量面板", .hint = "Ctrl+Alt+V", .key = .{ .key = 'v', .ctrl = true, .alt = true } },
    .{ .action = .frame, .title = "函数栈帧", .hint = "Ctrl+Alt+F", .key = .{ .key = 'f', .ctrl = true, .alt = true } },
    .{ .action = .new_window, .title = "新建工作窗口", .hint = "Ctrl+N", .key = .{ .key = 'n', .ctrl = true } },
    .{ .action = .new_project_tab, .title = "新建项目标签", .hint = "Ctrl+Shift+N", .key = .{ .key = 'n', .ctrl = true, .shift = true } },
    .{ .action = .close_project_tab, .title = "关闭项目标签", .hint = "Ctrl+Shift+W", .key = .{ .key = 'w', .ctrl = true, .shift = true } },
    .{ .action = .next_project_tab, .title = "下一个项目标签", .hint = "Ctrl+Alt+Tab", .key = .{ .key = S.tab, .ctrl = true, .alt = true }, .physical = .tab },
    .{ .action = .prev_project_tab, .title = "上一个项目标签", .hint = "Ctrl+Alt+Shift+Tab", .key = .{ .key = S.tab, .ctrl = true, .alt = true, .shift = true }, .physical = .tab },
    .{ .action = .resume_session, .title = "恢复上次会话", .hint = "Ctrl+Shift+T", .key = .{ .key = 't', .ctrl = true, .shift = true } },
    .{ .action = .toolbar, .title = "自定义工具栏", .hint = "Ctrl+Alt+Shift+T", .key = .{ .key = 't', .ctrl = true, .alt = true, .shift = true } },
    .{ .action = .colors, .title = "函数颜色标签", .hint = "Ctrl+Alt+K", .key = .{ .key = 'k', .ctrl = true, .alt = true } },
    .{ .action = .sync_scroll, .title = "同步分屏地址与滚动", .hint = "Ctrl+Alt+S", .key = .{ .key = 's', .ctrl = true, .alt = true } },
    .{ .action = .sidebar, .title = "显示或隐藏函数侧栏", .hint = "Ctrl+1", .key = .{ .key = '1', .ctrl = true } },
    .{ .action = .adrl, .title = "合并 ADRP + ADD 为 ADRL", .hint = "Ctrl+Alt+A", .key = .{ .key = 'a', .ctrl = true, .alt = true } },
    .{ .action = .pseudo_patch, .title = "编辑伪代码", .hint = "Alt+Shift+E", .key = .{ .key = 'e', .alt = true, .shift = true } },
    .{ .action = .arm_edit, .title = "编辑 ARM64 汇编", .hint = "Ctrl+Shift+E", .key = .{ .key = 'e', .ctrl = true, .shift = true } },
    .{ .action = .patches, .title = "补丁写入二进制", .hint = "Ctrl+P", .key = .{ .key = 'p', .ctrl = true } },
    .{ .action = .mcp, .title = "MCP 服务", .hint = "Ctrl+Alt+Shift+M", .key = .{ .key = 'm', .ctrl = true, .alt = true, .shift = true } },
    .{ .action = .chat, .title = "AI 对话", .hint = "Ctrl+Shift+K", .key = .{ .key = 'k', .ctrl = true, .shift = true } },
    .{ .action = .selection_explain, .title = "解释当前选区", .hint = "Ctrl+Alt+Shift+E", .key = .{ .key = 'e', .ctrl = true, .alt = true, .shift = true } },
    .{ .action = .evidence, .title = "AI 证据面板", .hint = "Ctrl+Alt+Shift+I", .key = .{ .key = 'i', .ctrl = true, .alt = true, .shift = true } },
    .{ .action = .objc, .title = "Objective-C 类与方法", .hint = "Shift+F9", .key = .{ .key = S.f(9), .shift = true }, .physical = .f9 },
    .{ .action = .home, .title = "项目管理", .hint = "Ctrl+Shift+H", .key = .{ .key = 'h', .ctrl = true, .shift = true } },
    .{ .action = .overview, .title = "项目概览", .hint = "Ctrl+Alt+I", .key = .{ .key = 'i', .ctrl = true, .alt = true } },
    .{ .action = .memory, .title = "内存布局", .hint = "Ctrl+Alt+H", .key = .{ .key = 'h', .ctrl = true, .alt = true } },
    .{ .action = .il2cpp, .title = "IL2CPP 元数据", .hint = "Ctrl+Alt+6", .key = .{ .key = '6', .ctrl = true, .alt = true } },
    .{ .action = .il2cpp_diagnostics, .title = "IL2CPP 一致性诊断", .hint = "Ctrl+Alt+Shift+6", .key = .{ .key = '6', .ctrl = true, .alt = true, .shift = true } },
    .{ .action = .il2cpp_diff, .title = "IL2CPP 版本差异", .hint = "Ctrl+Alt+Shift+7", .key = .{ .key = '7', .ctrl = true, .alt = true, .shift = true } },
    .{ .action = .vtables, .title = "C++ 虚函数表 · VTables", .hint = "Shift+F8", .key = .{ .key = S.f(8), .shift = true }, .physical = .f8 },
    .{ .action = .debugger, .title = "远程 LLDB 调试", .hint = "Ctrl+Shift+D", .key = .{ .key = 'd', .ctrl = true, .shift = true } },
    .{ .action = .debug_resume, .title = "继续运行", .hint = "F9", .key = .{ .key = S.f(9) }, .physical = .f9 },
    .{ .action = .debug_pause, .title = "暂停进程", .hint = "F12", .key = .{ .key = S.f(12) }, .physical = .f12 },
    .{ .action = .debug_into, .title = "单步进入", .hint = "F7", .key = .{ .key = S.f(7) }, .physical = .f7 },
    .{ .action = .debug_over, .title = "单步越过", .hint = "F8", .key = .{ .key = S.f(8) }, .physical = .f8 },
    .{ .action = .debug_out, .title = "步出当前函数", .hint = "Ctrl+F7", .key = .{ .key = S.f(7), .ctrl = true }, .physical = .f7 },
    .{ .action = .debug_break, .title = "切换指令断点", .hint = "Shift+F2", .key = .{ .key = S.f(2), .shift = true }, .physical = .f2 },
    .{ .action = .debug_detach, .title = "分离调试进程", .hint = "Ctrl+F2", .key = .{ .key = S.f(2), .ctrl = true }, .physical = .f2 },
    .{ .action = .function_tree, .title = "切换函数树", .hint = "Ctrl+Alt+N", .key = .{ .key = 'n', .ctrl = true, .alt = true } },
    .{ .action = .line_mark, .title = "切换伪代码行书签", .hint = "F2", .key = .{ .key = S.f(2) }, .physical = .f2 },
    .{ .action = .tab_split, .title = "切换标签分屏", .hint = "Ctrl+Alt+2", .key = .{ .key = '2', .ctrl = true, .alt = true } },
    .{ .action = .byte_search, .title = "搜索字节序列", .hint = "Alt+B", .key = .{ .key = 'b', .alt = true } },
    .{ .action = .byte_next, .title = "下一个字节匹配", .hint = "Ctrl+B", .key = .{ .key = 'b', .ctrl = true } },
    .{ .action = .help, .title = "快捷键帮助", .hint = "F1", .key = .{ .key = S.f(1) }, .physical = .f1 },
};

const by_action = blk: {
    var table = std.EnumArray(Action, Binding).initUndefined();
    @setEvalBranchQuota(5000);
    var seen: std.EnumSet(Action) = .empty;
    for (bindings) |b| {
        if (seen.contains(b.action)) @compileError("重复命令");
        table.set(b.action, b);
        seen.insert(b.action);
    }
    if (seen.count() != @typeInfo(Action).@"enum".field_names.len) @compileError("命令缺少快捷键");
    break :blk table;
};

pub fn binding(action: Action) Binding {
    return by_action.get(action);
}

pub fn pressed(c: *ui.Context, b: Binding) bool {
    if (c.shortcut(b.key)) return true;
    if (c.input.cmd != b.key.cmd or c.input.ctrl != b.key.ctrl or c.input.alt != b.key.alt or c.input.shift != b.key.shift) return false;
    if (b.physical != null and c.input.key == b.physical) {
        c.input.key = null;
    } else if (c.input.chars.len == 1 and (std.ascii.toLower(c.input.chars[0]) == b.key.key or (b.key.shift and b.key.key == ';' and c.input.chars[0] == ':'))) {
        c.input.chars = "";
    } else return false;
    c.changed = true;
    return true;
}

fn stepInstruction(w: *Workspace, forward: bool) void {
    const p = w.page() orelse return;
    var target: ?u64 = null;
    if (w.current.kind == .hex) {
        const addr = w.panels.byte orelse w.selected_address;
        const dest = if (forward) addr +| 1 else addr -| 1;
        if (dest >= p.start and dest - p.start < p.count()) {
            w.hex_selection.clear();
            w.panels.pick(w, .hex, dest);
        }
        return;
    }
    if (w.current.kind == .assembly) {
        const pairs = @import("adrl.zig").index(w, p);
        const row = pairs.visual(w.selected_line);
        if (w.linear.enabled and (if (forward) row + 1 >= p.instructions.len - pairs.pairs.len else row == 0)) return @import("linear.zig").cross(w, forward);
        const i = pairs.original(if (forward) row + 1 else row -| 1);
        if (i < p.instructions.len) target = p.instructions[i].address;
    } else if (w.current.kind == .graph) {
        for (p.blocks, 0..) |block, i| {
            for (block.instructions, 0..) |ins, j| {
                if (ins.address != w.selected_address) continue;
                if (forward) {
                    if (j + 1 < block.instructions.len) {
                        target = block.instructions[j + 1].address;
                    } else if (i + 1 < p.blocks.len) target = p.blocks[i + 1].start;
                } else if (j > 0) {
                    target = block.instructions[j - 1].address;
                } else if (i > 0) {
                    const prev = p.blocks[i - 1].instructions;
                    target = prev[prev.len - 1].address;
                }
                break;
            }
            if (target != null) break;
        }
    }
    w.selected_address = target orelse return;
    w.panels.byte = null;
    w.reveal_instruction = true;
}
pub fn handle(w: *Workspace, c: *ui.Context) void {
    if (w.tabs.cancelDrag(c) or w.layouts.cancelMove(c) or w.layouts.aux.cancelMove(c)) return;
    if (c.input.shortcut == null and c.input.key == null and c.input.chars.len == 0) return;
    const strings = w.current.kind == .strings and !w.show_list;
    const object = w.current.kind == .object and !w.show_list;
    const task_key = w.keys.get(.tasks);
    if ((c.focused_text == null or whileEditing(task_key)) and pressed(c, task_key)) {
        if (c.input.repeat) return;
        if (w.dialog == .tasks) return w.dismiss(c);
        return execute(w, c, .tasks);
    }
    if (w.database != null) {
        if (w.dialog == .tasks and pressed(c, w.keys.get(.back))) w.dismiss(c);
        return;
    }
    if (w.dialog == null and w.chat.editing(c)) {
        if (pressed(c, w.keys.get(.chat))) return execute(w, c, .chat);
        if (pressed(c, w.keys.get(.back))) c.focusId(0);
        return;
    }
    if (w.dialog == null and w.output.keyboard(w, c)) return;
    if (w.dialog == null and @import("function_nav.zig").handle(w, c)) return;
    if (w.dialog == null and ps.handle(w, c)) return;
    const editing_pseudo = ps.editing(w, c);
    const editing_output = c.focus != 0 and w.layouts.output.visible and c.focus == w.output.query.last_id;
    const editing_vars = w.variables.editing(w, c);
    const editing_calls = w.current.kind == .calls and !w.show_list and w.calls.editing(c);
    const editing = editing_pseudo or editing_calls or editing_output or editing_vars or (c.focus != 0 and (c.focus == w.query.last_id or c.focus == w.search.last_id or c.focus == w.explorer.query.last_id or c.focus == w.recent.query.last_id));
    if (!editing and !w.show_list and w.dialog == null and w.current.kind == .hex and @import("hex.zig").handle(w, c)) return;
    if (!editing and !w.show_list and w.dialog == null and (w.current.kind == .assembly or w.current.kind == .pseudocode) and @import("listing_selection.zig").handle(w, c)) return;
    for (bindings) |base| {
        if (base.action == .quit or base.action == .menubar or base.action == .tasks) continue;
        if (w.inventory == null and switch (base.action) {
            .follow, .next, .prev, .toggle => true,
            else => false,
        }) continue;
        const b = w.keys.get(base.action);
        const report = w.dialog == .il2cpp and w.il2cpp.metadata != null and w.il2cpp.exporting == null and (b.action == .il2cpp_diagnostics or b.action == .il2cpp_diff);
        if (w.dialog != null and b.action != .back and !report and !(w.dialog == .debugger and b.action != .debugger and @import("debug_ui.zig").available(w, b.action))) continue;
        if (report and c.focused_text != null and !whileEditing(b)) continue;
        if (editing and (b.action == .copy or b.action == .undo or b.action == .redo)) continue;
        if (b.action == .follow and (w.show_list or (w.current.kind != .assembly and w.current.kind != .graph and w.current.kind != .pseudocode))) continue;
        if ((b.action == .previous_mapping or b.action == .next_mapping) and (w.current.kind != .pseudocode or w.show_list)) continue;
        if (editing and !whileEditing(b)) continue;
        if (!pressed(c, b)) continue;
        if (b.action == .back) {
            if (w.dialog == .vtables and w.vtables.cancelEdit(c)) return;
            if (w.dialog == .names and w.names.cancelEdit(c)) return;
            if (w.dialog != null) return w.dismiss(c);
            if (editing) return c.focusId(0);
            if (w.multi.escape()) return;
            if (w.current.kind == .calls and w.calls.picker != null) {
                w.calls.picker = null;
                return;
            }
            if (w.error_message.text().len != 0) return w.error_message.clear();
            if (w.loading == .functions) return w.cancel();
            if (w.show_list) {
                w.show_list = false;
                return;
            }
        }
        return execute(w, c, b.action);
    }
    if (w.dialog != null or w.inventory == null or editing_pseudo or editing_calls or editing_output or editing_vars) return;
    navigateList(w, c, editing, object, strings);
}

pub fn whileEditing(b: Binding) bool {
    if (b.key.key == S.escape or b.key.key >= S.f(1)) return true;
    if ((b.key.cmd or b.key.ctrl) and !b.key.shift and !b.key.alt and b.key.key < 128 and std.mem.findScalar(u8, "acvxzy", @intCast(b.key.key)) != null) return false;
    return b.key.cmd or b.key.ctrl;
}

pub fn execute(w: *Workspace, c: *ui.Context, action: Action) void {
    const strings = w.current.kind == .strings and !w.show_list;
    const object = w.current.kind == .object and !w.show_list;
    const b = w.keys.get(action);
    const source = w.current.kind == .pseudocode and !w.show_list;
    c.focusId(0);
    c.changed = true;
    if (@import("preferences.zig").present(w, action, c.input.repeat)) return;
    if (b.action == .tasks) return w.openDialog(.tasks);
    if (b.action == .palette) return w.openDialog(.palette);
    if (b.action == .recovery) return w.openDialog(.recovery);
    if (b.action == .open) return w.openDialog(.open);
    if (b.action == .recent) return w.openDialog(.recent);
    if (b.action == .resume_session) return w.openDialog(.resume_session);
    if (b.action == .home) return w.openDialog(.home);
    if (b.action == .filter and w.inventory == null and w.recent.len > 0) return w.recent.query.focus();
    if (b.action == .backup) return w.openDialog(.backup);
    if (b.action == .help) return w.openDialog(.help);
    if (b.action == .theme) return w.openDialog(.theme);
    if (b.action == .fonts) return w.openDialog(.fonts);
    if (b.action == .toolbar) return w.openDialog(.toolbar);
    switch (action) {
        .new_project_tab, .close_project_tab, .prev_project_tab, .next_project_tab => {
            if (!c.input.repeat) if (w.host) |host| host.command(c, action);
            return;
        },
        else => {},
    }
    if (b.action == .new_window) {
        if (!c.input.repeat) {
            const windows = w.windows orelse return;
            _ = windows.open(null) catch |err| {
                w.error_message.set(c.print("无法创建窗口 · {s}", .{@errorName(err)}));
            };
        }
        return;
    }
    if (b.action == .il2cpp) return w.openDialog(.il2cpp);
    if (b.action == .il2cpp_diagnostics) return w.openDialog(.il2cpp_diagnostics);
    if (b.action == .il2cpp_diff) return w.openDialog(.il2cpp_diff);
    if (w.inventory == null) return;
    switch (b.action) {
        .filter => {
            if (source) return ps.open(w);
            if (w.current.kind == .calls and !w.show_list and w.calls.picker == null) {
                w.calls.focusFilter();
            } else if (object) {
                w.explorer.query.focus();
            } else if (strings) {
                w.search.focus();
            } else {
                w.show_notes = false;
                w.layouts.hidden = false;
                w.show_list = @import("side_panel.zig").available(w, c) < 740;
                w.query.focus();
            }
        },
        .graph => if (!c.input.repeat) w.switchTo(if (w.current.kind == .graph) .assembly else .graph),
        .fold => if (!c.input.repeat and w.page() != null) switch (w.current.kind) {
            .graph => w.diagram.toggleSelected(),
            .pseudocode => @import("source_folds.zig").toggle(w),
            else => {},
        },
        .expand_source => if (w.current.kind == .pseudocode and w.page() != null) @import("source_folds.zig").expandAll(w),
        .bookmarks => w.openDialog(.bookmarks),
        .previous_bookmark, .next_bookmark => @import("bookmarks.zig").cycle(w, action == .next_bookmark),
        .xref_dock => if (!c.input.repeat) w.xrefs.toggle(w),
        .variables => if (!c.input.repeat) w.variables.toggle(w),
        .frame => w.openDialog(.frame),
        .debugger, .debug_resume, .debug_pause, .debug_into, .debug_over, .debug_out, .debug_break, .debug_detach => @import("debug_ui.zig").execute(w, c, b.action),
        .strings => {
            w.switchTo(.strings);
            w.search.focus();
        },
        .save, .save_as => {
            if (b.action == .save_as or w.recovered) return w.openDialog(.save);
            var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            w.save(@import("recent.zig").suggest(w, &buf));
        },
        .copy => @import("analysis.zig").copy(w, c),
        .rename, .retype => pseudo.begin(w, b.action == .rename),
        .expr_cast => @import("expr_cast.zig").open(w),
        .recover_proto => w.openDialog(.recover_proto),
        .arm_inline => @import("arm_inline.zig").begin(w),
        .undo, .redo => if (!c.input.repeat) @import("edit_history.zig").run(w, b.action == .redo),
        .edit_history => w.openDialog(.edit_history),
        .source_diff => w.openDialog(.source_diff),
        .previous_mapping, .next_mapping => pseudo.cycle(w, b.action == .next_mapping),
        .follow => if (w.current.kind == .pseudocode) pseudo.follow(w) else @import("assembly.zig").follow(w),
        .comment => w.openDialog(.comment),
        .inline_comment => @import("asm_comment.zig").begin(w),
        .mark => if (!c.input.repeat) w.bookmark(),
        .notes => {
            w.layouts.hidden = false;
            w.show_notes = !w.show_notes or (c.size.w < 740 and !w.show_list);
            w.show_list = c.size.w < 740 and w.show_notes;
        },
        .next, .prev => stepInstruction(w, b.action == .next),
        .continuous => if (!c.input.repeat) @import("linear.zig").toggle(w),
        .data_lines => if (!c.input.repeat) {
            w.listing.data_lines = !w.listing.data_lines;
            w.saved = false;
        },
        .bounds => w.openDialog(.bounds),
        .names => w.openDialog(.names),
        .remove_function => w.openDialog(.remove_function),
        .reanalyze => w.openDialog(.reanalyze),
        .pointer_guess => w.openDialog(.pointer_guess),
        .split_local => w.openDialog(.split_local),
        .merge_local => w.openDialog(.merge_local),
        .define_data => w.openDialog(.define_data),
        .make_function => w.openDialog(.make_function),
        .make_code => w.openDialog(.make_code),
        .undefine => w.openDialog(.undefine),
        .offset_view => w.openDialog(.offset_view),
        .taken, .fallthrough => w.followBranch(b.action == .taken),
        .jump => w.openDialog(.jump),
        .find => w.openDialog(.find),
        .inspect_bytes => @import("hex.zig").toggle(w),
        .function_filters => w.openDialog(.function_filters),
        .byte_search => w.openDialog(.byte_search),
        .byte_next => @import("byte_search.zig").repeat(w),
        .overview => w.openDialog(.overview),
        .memory => w.openDialog(.memory),
        .il2cpp, .il2cpp_diagnostics, .il2cpp_diff => unreachable,
        .vtables => w.openDialog(.vtables),
        .objc => w.openDialog(.objc),
        .pseudo_patch => w.openDialog(.pseudo_patch),
        .arm_edit => w.openDialog(.arm_edit),
        .patches => w.openDialog(.patches),
        .mcp => w.openDialog(.mcp),
        .chat => if (!c.input.repeat) w.chat.toggle(c),
        .selection_explain => w.openDialog(.selection_explain),
        .evidence => w.openDialog(.evidence),
        .sidebar => if (!c.input.repeat) w.layouts.toggle(w, c),
        .adrl => if (!c.input.repeat) @import("adrl.zig").toggle(w),
        .function_tree => if (!c.input.repeat) @import("function_tree.zig").toggle(w),
        .line_mark => if (!c.input.repeat and @import("gutter_marks.zig").available(w)) @import("gutter_marks.zig").toggle(w),
        .tab_split => if (!c.input.repeat) w.tabs.toggleSplit(w),
        .listing_search => if (source) ps.open(w) else w.openDialog(.listing_search),
        .find_next, .find_previous => if (source) ps.repeat(w, b.action == .find_next) else @import("listing_search.zig").repeat(w, b.action == .find_next),
        .fields => w.openDialog(.fields),
        .groups => w.openDialog(.groups),
        .layouts => w.openDialog(.layouts),
        .types => w.openDialog(.types),
        .signatures => w.openDialog(.signatures),
        .structures => w.openDialog(.structures),
        .arguments => w.openDialog(.arguments),
        .local_label => w.openDialog(.local_label),
        .union_choice => @import("union_choice.zig").open(w),
        .new_tab => if (!c.input.repeat) w.tabs.add(w),
        .close_tab => if (!c.input.repeat) w.tabs.close(w, w.tabs.active),
        .next_tab, .prev_tab => w.tabs.cycle(w, b.action == .next_tab),
        .tasks => unreachable,
        .pseudo => w.switchTo(.pseudocode),
        .imports => w.explorer.choose(w, .imports),
        .exports => w.explorer.choose(w, .exports),
        .sections => w.explorer.choose(w, .sections),
        .symbols => w.explorer.choose(w, .symbols),
        .globals => w.explorer.choose(w, .globals),
        .paths => w.openDialog(.paths),
        .switches => w.openDialog(.switches),
        .abi_evidence => w.openDialog(.abi_evidence),
        .indirect => w.openDialog(.indirect),
        .pcode => w.openDialog(.pcode),
        .xref_graph => w.openDialog(.xref_graph),
        .simplify => if (!c.input.repeat) @import("simplify.zig").toggle(w),
        .lifetime => w.openDialog(.lifetime),
        .data_flow => w.openDialog(.data_flow),
        .usages => w.openDialog(.usages),
        .compare => w.openDialog(.compare),
        .db_diff => w.openDialog(.db_diff),
        .output => if (!c.input.repeat) w.output.toggle(w),
        .export_output => w.openDialog(.export_output),
        .calls => @import("calls.zig").showGraph(w),
        .tree => @import("calls.zig").showTree(w),
        .hex => if (object) w.explorer.visit(w, .hex) else if (@import("globals.zig").addressOf(w)) |addr| @import("globals.zig").bytes(w, addr) else w.switchTo(.hex),
        .split => w.panels.toggle(w),
        .sync_scroll => if (!c.input.repeat) w.panels.toggleLink(w),
        .colors => w.openDialog(.colors),
        .toggle => w.switchTo(if (w.current.kind == .pseudocode) .assembly else .pseudocode),
        .refs => if (object) w.explorer.visit(w, .references) else if (strings) w.stringRefs() else if (w.current.kind == .pseudocode) pseudo.refs(w) else if (@import("globals.zig").addressOf(w)) |addr| w.openAt(addr, .references) else w.switchTo(.references),
        .block_back, .block_forward => @import("block_history.zig").travel(w, b.action == .block_forward),
        .back => w.travel(false),
        .forward => w.travel(true),
        .new_project_tab, .close_project_tab, .prev_project_tab, .next_project_tab => unreachable,
        .open, .settings, .help, .theme, .fonts, .toolbar, .new_window, .quit, .recent, .resume_session, .home, .menubar, .backup, .palette, .recovery => unreachable,
        .export_code => w.openDialog(.export_code),
        .review => w.openDialog(.review),
        .relink => if ((w.database_path.text().len != 0 or w.offline) and !w.busy()) w.openDialog(.relink),
    }
}

fn navigateList(w: *Workspace, c: *ui.Context, editing: bool, object: bool, strings: bool) void {
    const in_object = object and (c.focus == 0 or c.focus == w.explorer.query.last_id);
    if (in_object and !editing and c.input.key == .enter) {
        c.input.key = null;
        w.explorer.visit(w, null);
        c.changed = true;
        return;
    }
    const in_strings = strings and (c.focus == 0 or c.focus == w.search.last_id);
    if (!in_object and !in_strings) return;
    if (in_strings and !editing and c.input.key == .enter) {
        c.input.key = null;
        w.stringRefs();
        c.changed = true;
        return;
    }
    const down = c.shortcut(.{ .key = S.down }) or c.input.key == .down;
    const up = c.shortcut(.{ .key = S.up }) or c.input.key == .up;
    if (up or down) {
        c.input.key = null;
        c.changed = true;
        if (in_object) return w.explorer.move(down);
        if (w.results.items.len == 0) return;
        w.string_cursor = if (down) @min(w.string_cursor + 1, w.results.items.len - 1) else w.string_cursor -| 1;
        w.reveal_string = true;
    }
}
