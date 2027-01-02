const submenu = @import("context_submenu.zig");
const history = @import("edit_history.zig");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const Kind = @import("kuna.zig").Kind;
const pseudo = @import("pseudocode.zig");
const literals = @import("literal_format.zig");
const assembly = @import("assembly.zig");
const hex = @import("hex.zig");
const alias = @import("alias.zig");
const keys = @import("commands.zig");
const sharing = @import("mcp_selection.zig");

pub const Menu = struct {
    kind: Kind,
    index: usize,
    point: ui.Point,
    cursor: usize = 0,
    child: ?usize = null,
    opening: bool = true,
    last_mouse: ui.Point = .{},
    literal: ?literals.Target = null,
    expression: ?@import("expr_folds.zig").Target = null,
};

pub fn open(w: *W, c: *ui.Context, row: anytype, kind: Kind, index: usize) bool {
    if (w.dialog != null or w.menu != null or w.database != null or w.busy()) return false;
    const it = row.interaction();
    if (!it.right_clicked and !(kind == .hex and it.secondary_clicked)) return false;
    w.menu = .{ .kind = kind, .index = index, .point = .{ .x = c.input.mouse.x, .y = c.input.mouse.y } };
    c.focusId(0);
    c.changed = true;
    return true;
}

const Action = enum { arm_edit, pseudo_patch, assembly, pseudo, graph, calls, tree, hex, refs, usages, copy, copy_line, literal, bytes, address, rename, retype, comment, mark, follow, undo, redo, source_diff, visit, groups, review, colors, listing_search, compare, previous_mapping, next_mapping, fold, pin_refs, copy_selection, share_selection, ask_chat, copy_ascii, inspect, views, formats, organize, plain_address, decimal_address, number_format, expression, arguments, structures, bounds, define_data, make_code, make_function, undefine, offset_view, remove_function, reanalyze, pointer_guess, split_local, merge_local, local_label, union_choice, expr_cast, recover_proto, arm_inline, inline_comment, switches, abi_evidence, lifetime, data_flow, indirect, xref_graph, simplify, pcode };
const Group = enum { display, navigate, inspect, edit, copy };

pub const Item = struct {
    action: Action,
    title: []const u8,
    key: ?keys.Action = null,
    value: ?[]const u8 = null,
    children: []const Item = &.{},
    format: ?literals.Format = null,
    checked: bool = false,

    pub fn group(self: Item) Group {
        return switch (self.action) {
            .number_format => .display,
            .assembly, .pseudo, .graph, .calls, .tree, .hex, .follow, .visit, .previous_mapping, .next_mapping, .views => .navigate,
            .refs, .pin_refs, .usages, .listing_search, .compare, .source_diff, .inspect, .fold, .expression, .arguments, .structures, .switches, .abi_evidence, .lifetime, .data_flow, .indirect, .xref_graph, .simplify, .pcode => .inspect,
            .rename, .retype, .comment, .inline_comment, .mark, .groups, .review, .colors, .undo, .redo, .arm_edit, .pseudo_patch, .organize, .bounds, .define_data, .make_code, .make_function, .undefine, .offset_view, .remove_function, .reanalyze, .pointer_guess, .merge_local, .split_local, .local_label, .union_choice, .expr_cast, .recover_proto, .arm_inline => .edit,
            .copy, .copy_line, .literal, .bytes, .address, .copy_selection, .share_selection, .copy_ascii, .formats, .plain_address, .decimal_address => .copy,
            .ask_chat => .inspect,
        };
    }
};

fn definitions(w: *W, actions: *Items) void {
    const defs = @import("definitions.zig");
    if (w.current.symbol == null and defs.available(w)) {
        actions.add(.make_function, "创建函数", .make_function);
        actions.add(.make_code, "定义代码", .make_code);
    }
    if (@import("data_defs.zig").canOpen(w)) actions.add(.define_data, "定义数据", .define_data);
    if (defs.canClear(w)) actions.add(.undefine, "取消定义", .undefine);
}

const Items = struct {
    values: []Item,
    n: usize = 0,

    fn insert(self: *Items, entry: Item) void {
        var i = self.n;
        while (i > 0) : (i -= 1) {
            const previous = self.values[i - 1];
            if (@backingInt(previous.group()) < @backingInt(entry.group())) break;
            // 复制子菜单放在常用复制项前，末项仍可用 End 直达。
            if (previous.group() == entry.group() and entry.action != .formats) break;
            self.values[i] = previous;
        }
        self.values[i] = entry;
        self.n += 1;
    }

    fn add(self: *Items, action: Action, title: []const u8, key: ?keys.Action) void {
        self.insert(.{ .action = action, .title = title, .key = key });
    }

    fn literal(self: *Items, title: []const u8, text: []const u8, primary: bool) void {
        self.insert(.{ .action = .literal, .title = title, .key = if (primary) .copy else null, .value = text });
    }
};

const NumberMenu = struct {
    items: [6]Item = undefined,
    buffers: [6]literals.Buffer = undefined,

    fn build(self: *NumberMenu, w: *const W, actions: *Items, n: literals.Number, target: literals.Target) []const u8 {
        const formats = [_]literals.Format{ .hex, .decimal, .binary, .character, .enum_display, .original };
        const labels = [_][]const u8{ "十六进制", "十进制", "二进制", "ASCII 字符", "枚举常量…", "恢复原样" };
        const current = w.listing.literals.get(target);
        var value = n.original;
        var count: usize = 0;
        for (formats, labels) |format, title| {
            const text: ?[]const u8 = if (format == .enum_display) blk: {
                if (w.types.text.len == 0) continue;
                break :blk w.listing.literals.enumName(target, n, &w.listing.enums);
            } else n.render(format, &self.buffers[count]) orelse continue;
            if (format == current) value = text orelse n.original;
            self.items[count] = .{ .action = .number_format, .title = title, .value = text, .format = format, .checked = format == current and text != null };
            count += 1;
        }
        actions.insert(.{ .action = .number_format, .title = "数值显示格式", .children = self.items[0..count] });
        return value;
    }
};

pub fn view(w: *W, c: *ui.Context) void {
    const menu = &w.menu.?;
    const target_literal = menu.literal;
    const expression = menu.expression;
    var number_menu: NumberMenu = undefined;
    var selected_number: ?literals.Number = null;
    if (menu.kind == .assembly or menu.kind == .pseudocode) {
        const p = w.cached(menu.kind) orelse {
            w.menu = null;
            return;
        };
        if (target_literal) |target| {
            selected_number = target.resolve(p) orelse {
                w.menu = null;
                c.changed = true;
                return;
            };
        }
        if (@import("listing_selection.zig").range(w, p)) |range| {
            if (range.contains(menu.index)) {
                const addr = if (menu.kind == .assembly) p.instructions[menu.index].address else pseudo.mapping(p, menu.index, w.selected_address);
                var items: [4]Item = undefined;
                var choices: Items = .{ .values = &items };
                choices.add(.copy_selection, if (@import("listing_selection.zig").partial(w, p) != null) "复制选中文本" else "复制选中行", .copy);
                if (addr != null) choices.add(.address, "复制地址", null);
                choices.add(.ask_chat, "用选区提问", null);
                if (sharing.connected(w)) choices.add(.share_selection, "向 AI 分享选区", null);
                const choice = submenu.popup(w, c, menu, items[0..choices.n], addr) orelse return;
                w.menu = null;
                c.changed = true;
                if (choice.action == .ask_chat) return w.chat.attach(w, c, false);
                if (choice.action == .share_selection) return sharing.share(w, c);
                if (choice.action == .address) return c.clipboard.write(c.clipboard.ctx, c.print("0x{x}", .{addr.?}));
                return @import("analysis.zig").copy(w, c);
            }
        }
    }
    // 数值可同时提供多种进制和字符表示。
    var primary: [@typeInfo(Action).@"enum".field_names.len + 3]Item = undefined;
    var views_buf: [6]Item = undefined;
    var formats_buf: [5]Item = undefined;
    var actions: Items = .{ .values = &primary };
    var views: Items = .{ .values = &views_buf };
    var formats: Items = .{ .values = &formats_buf };
    var address: ?u64 = null;
    var byte_range: ?[]const u8 = null;
    var value: []const u8 = "";
    var address_refs = true;
    const instruction = switch (menu.kind) {
        .assembly => blk: {
            const p = w.cached(.assembly).?;
            break :blk @import("adrl.zig").index(w, p).instruction(p, menu.index);
        },
        .graph => w.cached(.graph).?.blocks[w.diagram.focus.?.block].instructions[menu.index],
        else => null,
    };
    const data = if (instruction) |ins| @import("data_listing.zig").isData(w, ins) else false;
    const number = if (instruction != null and !data) assembly.selected(w) else null;
    switch (menu.kind) {
        .functions => {
            const f = w.functions()[menu.index];
            address = f.address;
            value = w.book.name(f);
            actions.add(.assembly, "打开反汇编", null);
            actions.add(.pseudo, "反编译函数", .pseudo);
            actions.add(.tree, "跨函数引用树", .tree);
            actions.add(.compare, "比较函数", .compare);
            actions.add(.groups, "函数分组", .groups);
            actions.insert(.{ .action = .organize, .title = "进度与标签", .children = &.{
                .{ .action = .review, .title = "函数分析进度", .key = .review },
                .{ .action = .colors, .title = "函数颜色标签", .key = .colors },
            } });
        },
        .pseudocode => {
            const p = w.cached(.pseudocode).?;
            if (@import("pseudo_patch.zig").available(w)) {
                actions.add(.pseudo_patch, "编辑伪代码", .pseudo_patch);
                if (@import("pseudo_line.zig").original(p, menu.index).len != 0) actions.add(.arm_inline, "行内编辑伪代码", .arm_inline);
            }
            actions.add(.listing_search, "搜索伪代码", .filter);
            const mapped = p.sourceSlot(menu.index, w.selected_address) != null;
            if (mapped) address = w.selected_address;
            const token = w.source.selected(p);
            if (selected_number) |n| {
                value = number_menu.build(w, &actions, n, target_literal.?);
            } else if (token) |t| {
                value = pseudo.displayAt(w, p, w.source.token.?);
                if (t.local()) {
                    address_refs = false;
                    actions.add(.usages, "变量使用位置", .refs);
                    if (@import("lifetime.zig").available(w)) actions.add(.lifetime, "变量生命周期", .lifetime);
                    if (@import("data_flow.zig").available(w)) actions.add(.data_flow, "数据流追踪", .data_flow);
                    if (t.decl == null and p.index.declaration(t) != null) actions.add(.follow, "跳转到声明", .follow);
                    actions.add(.rename, "重命名变量", .rename);
                    actions.add(.retype, "修改变量类型", .retype);
                    if (@import("pointer_guess.zig").available(w)) actions.add(.pointer_guess, "推断结构体指针", .pointer_guess);
                    if (@import("local_edit.zig").available(w)) {
                        actions.add(.split_local, "拆分局部变量", .split_local);
                        actions.add(.merge_local, "合并局部变量", .merge_local);
                    }
                } else if (t.is("global")) {
                    address = t.data();
                    if (address) |addr| {
                        const named = w.explorer.by_address.contains(addr);
                        actions.add(.follow, if (named) "定位全局变量" else "打开目标数据", .follow);
                        actions.add(.usages, "伪代码使用位置", .usages);
                        if (named) {
                            actions.add(.rename, "重命名全局变量", .rename);
                            actions.add(.retype, "全局变量类型", .retype);
                        }
                    }
                } else if (t.is("field")) {
                    address_refs = false;
                    actions.add(.refs, "字段引用", .refs);
                    actions.add(.structures, "结构体浏览器", .structures);
                    if (@import("union_choice.zig").available(w)) {
                        actions.add(.union_choice, "选择联合体成员", .union_choice);
                    } else actions.add(.rename, "重命名字段", .rename);
                } else if (t.function) |addr| {
                    address = addr;
                    actions.add(.follow, "跟随符号", .follow);
                    if (addr != w.current.address and alias.available(w)) actions.add(.rename, alias.title(w), .rename);
                }
            }
            if (selected_number == null and (token == null or token.?.function == w.current.address)) {
                if (w.symbol() != null) actions.add(.rename, "重命名函数", .rename);
                actions.add(.retype, "编辑函数签名", .retype);
                if (@import("dialogs.zig").canPropagate(w)) actions.add(.arguments, "传播实参与返回值类型", .arguments);
                if (@import("abi_evidence.zig").available(w)) actions.add(.abi_evidence, "调用约定分析", .abi_evidence);
                if (@import("recover_proto.zig").available(w)) actions.add(.recover_proto, "推断函数签名", .recover_proto);
            }
            if (@import("expr_cast.zig").available(w)) actions.add(.expr_cast, "表达式类型转换", .expr_cast);
            if (w.source_diff.available(w.current.address)) actions.add(.source_diff, "伪代码差异", .source_diff);
            actions.add(.comment, if (mapped) "编辑行内注释" else "编辑函数注释", .comment);
            if (mapped and w.canAnnotate()) actions.add(.inline_comment, "原位编辑行尾注释", .inline_comment);
            if (@import("simplify.zig").available(w)) actions.add(.simplify, if (@import("simplify.zig").enabled(w)) "还原表达式" else "简化表达式", .simplify);
            if (expression) |target| actions.add(.expression, if (w.listing.expressions.folded(target)) "展开表达式" else "折叠表达式", null);
            actions.add(.fold, "折叠或展开代码块", .fold);
            if (mapped) {
                actions.add(.assembly, "定位到反汇编", .toggle);
                if (p.sourceAddresses(menu.index).len > 1) {
                    actions.add(.previous_mapping, "上一条映射指令", .previous_mapping);
                    actions.add(.next_mapping, "下一条映射指令", .next_mapping);
                }
            }
            actions.add(.compare, "比较函数", .compare);
        },
        .assembly, .graph => {
            const ins = instruction.?;
            address = ins.address;
            if (!data and @import("indirect.zig").available(w)) views.add(.indirect, "间接调用目标", .indirect);
            if (!data and @import("switches.zig").at(w, ins.address) != null) actions.add(.switches, "Switch 跳转表", .switches);
            if (if (data) null else assembly.resolve(w, ins)) |target| {
                if (target.matches(number)) actions.add(.follow, if (target.data) "打开目标数据" else "跟随跳转目标", .follow);
                if (number != null and alias.available(w)) actions.add(.rename, alias.title(w), .rename);
                if (@import("globals.zig").addressOf(w)) |addr| {
                    address = addr;
                    actions.add(.usages, "伪代码使用位置", .usages);
                    actions.add(.retype, "全局变量类型", .retype);
                }
            }
            if (number) |n| {
                actions.literal("复制十六进制", n.formatValue(c, true), n.hex);
                actions.literal("复制十进制", n.formatValue(c, false), !n.hex);
                if (n.signed()) |s| actions.literal(c.print("复制有符号 {d} 位", .{n.width}), c.print("{d}", .{s}), false);
                if (n.ascii()) |ch| actions.literal("复制 ASCII", c.print("{c}", .{ch}), false);
            }
            const linked = if (w.cached(.pseudocode)) |p| p.sourceLine(ins.address) != null else false;
            actions.add(.pseudo, if (linked) "定位到伪代码" else "反编译函数", .pseudo);
            if (menu.kind == .graph) actions.add(.assembly, "定位到反汇编", .graph);
            actions.add(.compare, "比较函数", .compare);
            if (!data and @import("arm_edit.zig").eligible(w)) actions.add(.arm_edit, "编辑 ARM64 汇编", .arm_edit);
            if (!data and @import("arm_inline.zig").eligible(w)) actions.add(.arm_inline, "行内编辑汇编", .arm_inline);
            if (@import("bounds.zig").available(w)) actions.add(.bounds, "调整函数边界", .bounds);
            if (@import("bounds.zig").available(w)) actions.add(.reanalyze, "重新分析函数", .reanalyze);
            if (@import("function_remove.zig").available(w)) actions.add(.remove_function, "删除函数定义", .remove_function);
            if (!data and @import("offset_view.zig").available(w)) actions.add(.offset_view, "结构体偏移", .offset_view);
            if (!data and @import("local_label.zig").target(w) != null) actions.add(.local_label, if (number == null) "编辑局部标签" else "标记跳转目标", .local_label);
            definitions(w, &actions);
            if (number == null and w.symbol() != null) actions.add(.rename, "重命名函数", .rename);
            actions.add(.comment, "编辑注释", .comment);
            if (menu.kind == .assembly and w.canAnnotate()) actions.add(.inline_comment, "原位编辑行尾注释", .inline_comment);
            if (menu.kind == .assembly) actions.add(.listing_search, "反汇编文本搜索", .listing_search);
            actions.add(.mark, if (w.note().marked) "移除书签" else "添加书签", .mark);
        },
        .strings => {
            const entry = w.cached(.strings).?.strings[w.results.items[menu.index]];
            value = entry.text;
            address = entry.address;
        },
        .object => {
            const entry = w.explorer.selected(w).?;
            value = w.explorer.label(w, entry);
            address = entry.address;
            if (w.global() != null) {
                actions.add(.usages, "伪代码使用位置", .usages);
                actions.add(.rename, "重命名全局变量", .rename);
                actions.add(.retype, "全局变量类型", .retype);
                actions.add(.comment, "编辑注释", .comment);
                actions.add(.mark, if (w.note().marked) "移除书签" else "添加书签", .mark);
            }
            if (address != null) actions.add(.visit, if (entry.code) "打开反汇编" else "查看字节", .follow);
        },
        .hex => {
            definitions(w, &actions);
            const p = w.cached(.hex).?;
            value = p.hex[menu.index * 2 ..][0..2];
            address = p.start + menu.index;
            byte_range = hex.selected(w, p);
            if (byte_range != null) {
                actions.add(.copy_selection, "复制选区字节", .copy);
                actions.add(.copy_ascii, "复制选区 ASCII", null);
            }
            actions.add(.assembly, "定位到反汇编", null);
            actions.add(.inspect, if (w.hex_selection.inspect) "关闭数据解释器" else "打开数据解释器", .inspect_bytes);
        },
        else => unreachable,
    }
    if (history.available(w, false)) actions.add(.undo, "撤销修改", .undo);
    if (history.available(w, true)) actions.add(.redo, "重做修改", .redo);
    const code = menu.kind == .functions or menu.kind == .assembly or menu.kind == .graph or menu.kind == .pseudocode;
    if (code) {
        if (menu.kind != .graph) views.add(.graph, "查看控制流图", .graph);
        if (menu.kind != .functions and @import("pcode.zig").available(w)) views.add(.pcode, "中间表示 · P-code", .pcode);
        views.add(.calls, "查看调用图", .calls);
        if (menu.kind != .functions) views.add(.tree, "跨函数引用树", .tree);
    }
    if (address != null) {
        if (address_refs) actions.add(.refs, "查看交叉引用", .refs);
        if (address_refs) actions.add(.xref_graph, "交叉引用图", .xref_graph);
        if (address_refs) actions.add(.pin_refs, "在面板中固定引用", null);
        if (code) views.add(.hex, "查看十六进制", .hex) else if (menu.kind == .strings) actions.add(.hex, "查看十六进制", .hex);
        actions.add(.address, "复制地址", null);
        formats.add(.plain_address, "复制无前缀地址", null);
        formats.add(.decimal_address, "复制十进制地址", null);
    }
    if (views.n != 0) actions.insert(.{ .action = .views, .title = "更多视图", .children = views.values[0..views.n] });
    switch (menu.kind) {
        .assembly, .graph => {
            const ins = instruction.?;
            const target = if (number == null) &actions else &formats;
            target.add(.copy, "复制指令", if (number == null) .copy else null);
            if (ins.bytes.len != 0) target.add(.bytes, "复制字节", null);
            target.add(.copy_line, "复制整行", null);
        },
        .pseudocode => {
            const has_text = w.source.token != null or selected_number != null;
            if (has_text) actions.add(.copy, "复制文本", .copy);
            actions.add(.copy_line, "复制整行", if (has_text) null else .copy);
        },
        .functions, .object => actions.add(.copy, "复制名称", .copy),
        .strings => actions.add(.copy, "复制字符串", .copy),
        .hex => if (byte_range == null) actions.add(.copy, "复制字节", .copy) else formats.add(.copy, "复制字节", null),
        else => unreachable,
    }
    if (formats.n != 0) actions.insert(.{ .action = .formats, .title = "更多复制格式", .children = formats.values[0..formats.n] });
    const kind = menu.kind;
    const index = menu.index;
    const choice = submenu.popup(w, c, menu, actions.values[0..actions.n], address) orelse return;
    const action = choice.action;
    w.menu = null;
    c.changed = true;
    switch (action) {
        .expression => @import("expr_folds.zig").toggle(w, expression.?),
        .number_format => if (choice.format.? == .enum_display) {
            @import("enum_display.zig").open(w, target_literal.?);
        } else if (w.listing.literals.set(w.engine.gpa, target_literal.?, choice.format.?)) {
            w.book.dirty = true;
            @import("notes.zig").changed(w, false);
        },
        .literal => c.clipboard.write(c.clipboard.ctx, choice.value.?),
        .copy_selection => c.clipboard.write(c.clipboard.ctx, byte_range.?),
        .copy_ascii => hex.copyAscii(c, byte_range.?),
        .inspect => hex.toggle(w),
        .bounds => w.openDialog(.bounds),
        .define_data => w.openDialog(.define_data),
        .make_function => w.openDialog(.make_function),
        .make_code => w.openDialog(.make_code),
        .undefine => w.openDialog(.undefine),
        .offset_view => w.openDialog(.offset_view),
        .remove_function => w.openDialog(.remove_function),
        .reanalyze => w.openDialog(.reanalyze),
        .pointer_guess => w.openDialog(.pointer_guess),
        .split_local => w.openDialog(.split_local),
        .merge_local => w.openDialog(.merge_local),
        .copy, .bytes, .copy_line => {
            if (instruction) |ins| {
                const comment = w.book.at(ins.address).comment;
                value = switch (action) {
                    .bytes => ins.bytes,
                    .copy => if (ins.operands.len == 0) ins.mnemonic else c.print("{s} {s}", .{ ins.mnemonic, ins.operands }),
                    .copy_line => c.print("0x{x}\t{s}\t{s}{s}{s}{s}{s}", .{ ins.address, ins.bytes, ins.mnemonic, if (ins.operands.len == 0) "" else " ", ins.operands, if (comment.len == 0) "" else "  ; ", comment }),
                    else => unreachable,
                };
            } else if (action == .copy_line) value = @import("inline_notes.zig").copyLine(w, c, w.cached(.pseudocode).?, index);
            c.clipboard.write(c.clipboard.ctx, value);
        },
        .address => c.clipboard.write(c.clipboard.ctx, c.print("0x{x}", .{address.?})),
        .plain_address => c.clipboard.write(c.clipboard.ctx, c.print("{x}", .{address.?})),
        .decimal_address => c.clipboard.write(c.clipboard.ctx, c.print("{d}", .{address.?})),
        .formats, .views, .organize, .share_selection, .ask_chat => unreachable,
        .visit => w.explorer.visit(w, null),
        .pin_refs => w.xrefs.pin(w, address.?),
        .fold => @import("source_folds.zig").toggle(w),
        // 被调函数地址与当前行的指令地址可能不同。
        .assembly => if (kind == .pseudocode or kind == .graph) w.switchTo(.assembly) else w.openAt(address.?, .assembly),
        .previous_mapping, .next_mapping => pseudo.cycle(w, action == .next_mapping),
        .graph, .pseudo => {
            const target: Kind = if (action == .graph) .graph else .pseudocode;
            if (kind == .functions) w.openAt(address.?, target) else w.switchTo(target);
        },
        .calls, .tree => {
            w.calls.show_tree = action == .tree;
            w.openCalls(if (kind == .functions) address.? else w.current.address);
        },
        .hex => if (@import("globals.zig").addressOf(w) == address and kind != .functions) @import("globals.zig").bytes(w, address.?) else w.openAt(address.?, .hex),
        .refs => if (address_refs) w.openAt(address.?, .references) else pseudo.refs(w),
        .usages => w.openDialog(.usages),
        .switches => w.openDialog(.switches),
        .abi_evidence => w.openDialog(.abi_evidence),
        .indirect => w.openDialog(.indirect),
        .pcode => w.openDialog(.pcode),
        .xref_graph => @import("xref_graph.zig").show(w, address.?),
        .simplify => @import("simplify.zig").toggle(w),
        .lifetime => w.openDialog(.lifetime),
        .data_flow => w.openDialog(.data_flow),
        .compare => {
            w.openDialog(.compare);
            if (kind == .functions) @import("compare.zig").setBase(w, index);
        },
        .rename, .retype => pseudo.begin(w, action == .rename),
        .arm_inline => {
            if (kind == .pseudocode) pseudo.selectLine(w, w.cached(.pseudocode).?, index, w.selected_address);
            @import("arm_inline.zig").begin(w);
        },
        .recover_proto => w.openDialog(.recover_proto),
        .expr_cast => @import("expr_cast.zig").open(w),
        .undo, .redo => history.run(w, action == .redo),
        .source_diff => w.openDialog(.source_diff),
        .structures => w.openDialog(.structures),
        .arguments => w.openDialog(.arguments),
        .local_label => w.openDialog(.local_label),
        .union_choice => @import("union_choice.zig").open(w),
        .follow => if (instruction != null) assembly.follow(w) else pseudo.follow(w),
        .mark => w.bookmark(),
        .comment => w.openDialog(.comment),
        .inline_comment => @import("asm_comment.zig").begin(w),
        .pseudo_patch => w.openDialog(.pseudo_patch),
        .arm_edit => w.openDialog(.arm_edit),
        .listing_search => if (kind == .pseudocode) @import("pseudo_search.zig").open(w) else w.openDialog(.listing_search),
        .groups => {
            w.openDialog(.groups);
            w.groups.open(index);
        },
        .colors => {
            w.openDialog(.colors);
            if (w.dialog == .colors) w.colors.select(w, index);
        },
        .review => {
            w.openDialog(.review);
            w.review.target = index;
            w.review.batch = false;
        },
    }
}
