const std = @import("std");
const ui = @import("nanoui").ui;
const C = ui.Context;
const W = @import("workspace.zig").Workspace;
const kuna = @import("kuna.zig");
const v = @import("style.zig");
const inspector = @import("inspector.zig");
const panels = @import("panels.zig");
const hex = @import("hex.zig");
const pseudo = @import("pseudocode.zig");
const folds = @import("source_folds.zig");
const menu = @import("context_menu.zig");
const assembly = @import("assembly.zig");
const adrl = @import("adrl.zig");
const selection = @import("listing_selection.zig");
const asm_text = @import("asm_text.zig");
const data_listing = @import("data_listing.zig");
const review = @import("review.zig");
pub fn view(w: *W, c: *C) void {
    w.operand = assembly.selected(w);
    const width = @import("side_panel.zig").available(w, c);
    const compact = width < 740;
    ui.key(c, "analysis");
    const body = ui.div(c).row().wFull().grow().clip();
    defer body.end();
    if (compact) {
        w.layouts.moving = null;
        w.layouts.drag = null;
        if (w.show_list) return sidebar(w, c, width, true);
        return content(w, c, width, true);
    }
    // 同一帧内固定顺序，换边不重建列表和主视图的滚动状态。
    if (w.layouts.hidden) {
        const right = w.layouts.sidebar_right;
        if (right) content(w, c, width - 32, false);
        const rail = ui.div(c).column().w(32).hFull().bg(v.panel).itemsCenter().py(5);
        if (v.tool(c, if (right) "chevron.left" else "chevron.right", "展开函数列表", true)) w.layouts.toggle(w, c);
        rail.end();
        if (!right) content(w, c, width - 32, false);
        return;
    }
    const right = w.layouts.sidebar_right;
    const side = w.layouts.width(width);
    const available = width - side - 1;
    if (right) content(w, c, available, false) else sidebar(w, c, side - 4, false);
    w.layouts.divider(w, c, side);
    if (right) sidebar(w, c, side - 4, false) else content(w, c, available, false);
    w.layouts.preview(w, c, body.id(), side);
}

fn content(w: *W, c: *C, available: f32, compact: bool) void {
    ui.key(c, "views");
    const shell = ui.div(c).column().hFull().grow().clip();
    defer shell.end();
    tabs(w, c, available);
    v.rule(c);
    // 标尺和工具栏固定在分屏上方，焦点只改变内容。
    @import("address_bar.zig").view(w, c);
    v.rule(c);
    if (!w.current.kind.global() or w.tabs.tree.count > 1) toolbar(w, c, available, compact);
    @import("tab_split.zig").view(w, c, available, primary);
}

fn toolbar(w: *W, c: *C, available: f32, compact: bool) void {
    ui.key(c, "function-toolbar");
    const info = ui.div(c).row().wFull().h(42).px(if (compact) 9 else 16).itemsCenter().gap(if (compact) 4 else 10);
    defer info.end();
    if (w.current.kind.global()) {
        const title = @import("tab_strip.zig").titleFor(w, w.tabs.active, w.current.kind);
        const label = ui.div(c).row().w(0).grow().clip();
        v.text(c, c.print("{s} · {s}", .{ title, std.fs.path.basename(w.inventory.?.request.path) }), 14, v.muted);
        label.end();
        if (v.tool(c, "doc.on.doc", "复制当前视图", w.page() != null)) copy(w, c);
    } else {
        v.mono(c, c.print("0x{x}", .{w.current.address}), 13, v.faint);
        ui.icon(c, "chevron.right", .{ .size = 11, .color = v.faint });
        const label = ui.div(c).row().w(0).grow().clip();
        const name = if (w.symbol()) |f| w.book.name(f) else w.book.name(.{ .address = w.current.address, .name = if (w.definitions.at(w.current.address) != null) "独立代码" else "自定义地址" });
        ui.text(c, name, .{ .size = if (compact) 14 else 16, .color = v.ink, .weight = .semibold, .mono = true, .truncate = .ellipsis });
        label.end();
        @import("il2cpp_names.zig").badge(w, c, available);
        if (available > 620 and c.size.w > 930) {
            if (w.current.symbol) |idx| review.current(w, c, idx);
            if (w.symbol()) |f| {
                const size = ui.div(c).row().h(26).px(3).itemsCenter().control().hover(v.hover).tooltip(w.keys.tip(c, "调整函数边界", .bounds), .{});
                v.mono(c, c.print("{s}{d} bytes", .{ if (f.manual) "手动 · " else "", f.size }), 12, if (f.original_size != null or f.manual) v.accent else v.muted);
                if (size.clicked()) w.openDialog(.bounds);
                size.end();
            }
        }
        if (available > 400) @import("variables.zig").badge(w, c, available);
        if (!compact and w.register_name.len != 0 and (w.current.kind == .assembly or w.current.kind == .graph)) {
            const reg = ui.div(c).row().h(24).px(8).gap(6).itemsCenter().bg(v.gold.alpha(0.13)).rounded(5).control().tooltip("清除寄存器高亮", .{});
            v.mono(c, w.register_name, 12, v.gold);
            ui.icon(c, "xmark", .{ .size = 11, .color = v.gold });
            if (reg.clicked()) w.register_name = "";
            reg.end();
        }
        if (w.current.kind == .assembly and w.current.symbol != null and available > 480) {
            if (v.button(c, "", if (w.linear.enabled) "连续" else "单函数", "", false)) @import("linear.zig").toggle(w);
        }
        if (w.current.kind == .references and v.button(c, "arrow.triangle.branch", "引用图", "", false)) w.openDialog(.xref_graph);
        if (w.current.kind == .pseudocode and @import("simplify.zig").enabled(w)) {
            if (v.button(c, "", "已简化", "", false)) @import("simplify.zig").toggle(w);
        }
        inspector.actions(w, c);
        if (w.current.kind != .graph and v.tool(c, "doc.on.doc", "复制当前视图", w.page() != null)) copyPage(w, w.page().?, c);
    }
}

fn primary(w: *W, c: *C, available: f32) void {
    ui.key(c, "main");
    const main = ui.div(c).column().hFull().grow().clip();
    defer main.end();
    if (w.page()) |page| switch (w.current.kind) {
        .object => return @import("explorer.zig").view(w, c, page.object.?),
        .calls => return @import("calls.zig").view(w, c, page),
        .strings => return @import("strings.zig").view(w, c, page),
        else => {},
    };
    inspector.caption(w, c);
    // 所有窗格用完当前页后再跳转，避免行号和目标页错配。
    defer if (w.pending_target) |target| {
        w.pending_target = null;
        target.visit(w);
    } else if (w.source.pending_follow) {
        w.source.pending_follow = false;
        pseudo.follow(w);
    };
    if (panels.id(w.current.kind) != null or w.current.kind == .graph) w.panels.syncCode(w);
    if (w.panels.split(w.current)) return dockView(w, c);
    if (w.page()) |page| {
        const width = available;
        if (w.current.kind == .hex) return hex.view(w, c, page, width, c.size.h - 200);
        if (w.current.kind == .graph) {
            if (w.diagram.view(c, page.blocks, w)) |address| {
                c.focusId(0);
                w.panels.pick(w, .graph, address);
            }
            assembly.footer(w, c, width);
            return;
        }
        if (page.count() != 0) return listing(w, c, page, width);
        return centered(c, if (w.current.kind == .references) "没有找到指向此地址的引用" else "此处没有指令");
    }
    if (w.busy()) return centered(c, "正在分析…");
    const empty = ui.div(c).column().grow().wFull().center().gap(12);
    defer empty.end();
    v.text(c, "暂无分析结果", 15, v.muted);
    if (v.button(c, "", "重试", "", false)) {
        w.panels.failed.set(w.current.kind, false);
        w.load();
    }
}

fn dockView(w: *W, c: *C) void {
    const p = &w.panels;
    p.scroll.begin(w, c);
    const moved = p.state.moved;
    const resized = p.state.resized;
    const shown = p.shown();
    const clicked = if (!c.input.down and !p.state.dragging) p.state.press_panel else null;
    ui.dock.view(c, &p.tree, &p.state, .{
        .panel = v.bg,
        .header = v.panel,
        .border = v.border,
        .background = v.elevated,
        .radius = 0,
        .divider_hot = v.accent.alpha(0.6),
        .drop = v.accent.alpha(0.15),
        .drop_border = v.accent,
    }, w, Hooks);
    if (p.state.moved != moved or p.state.resized != resized) w.saved = false;
    if (clicked) |id| {
        if (p.tree.isShown(id)) {
            c.focusId(0);
            w.current.kind = panels.kinds[id];
        }
    }
    if (!p.tree.isShown(panels.id(w.current.kind).?)) {
        const group = p.tree.groupOf(panels.id(w.current.kind).?).?;
        w.current.kind = panels.kinds[p.tree.nodes[group].activePanel().?];
    }
    if (w.length != 0) w.history[w.cursor].kind = w.current.kind;
    if (p.shown() != shown) w.load();
}

const Hooks = struct {
    pub fn tab(w: *W, c: *C, id: u8, state: ui.dock.TabState) void {
        const focused = w.current.kind == panels.kinds[id] and state.active;
        const item = ui.div(c).row().h(28).px(9).gap(6).itemsCenter().rounded(4).bg(if (state.hovered) v.hover else v.panel);
        defer item.end();
        ui.div(c).size(3, 13).rounded(1).bg(if (focused) v.accent else ui.Color.transparent).end();
        v.text(c, panels.catalog[id].title, 12, if (state.active) v.ink else v.muted);
    }

    pub fn header(w: *W, c: *C, id: u8, rect: ui.Rect) void {
        if (rect.w < 310) return;
        if (w.cached(panels.kinds[id])) |p| {
            if (id != 2 and rect.w >= 370) {
                if (linkedCode(w)) |code| {
                    const count = if (id == 0) code.sourceAddresses(w.panels.code_line.?).len else code.sourceLinks(w.selected_address).len;
                    if (count > 1) v.mono(c, c.print("关联 {d} 行   ", .{count}), 11, v.blue);
                }
            }
            v.mono(c, c.print("{d} {s}  ", .{ p.count(), if (id == 2) "B" else "行" }), 11, v.faint);
        }
    }

    pub fn content(w: *W, c: *C, id: u8, rect: ui.Rect) void {
        const kind = panels.kinds[id];
        if (w.cached(kind)) |page| {
            if (kind == .hex) return hex.view(w, c, page, rect.w, rect.h);
            if (page.count() == 0) return centered(c, "暂无内容");
            return listing(w, c, page, rect.w);
        }
        if (w.loading != null and !w.panels.failed.get(kind)) return centered(c, if (w.loading == kind) "正在分析…" else "等待分析…");
        const empty = ui.div(c).grow().wFull().center().gap(10);
        defer empty.end();
        v.text(c, "暂无分析结果", 13, v.muted);
        if (v.button(c, "", "重试", "", false)) {
            w.panels.failed.set(kind, false);
            w.load();
        }
    }
};

fn centered(c: *C, msg: []const u8) void {
    const box = ui.div(c).grow().wFull().center();
    defer box.end();
    v.text(c, msg, 14, v.muted);
}

const sidebar = @import("function_sidebar.zig").sidebar;

const Tab = struct { title: []const u8, icon: []const u8, kind: kuna.Kind, key: @import("commands.zig").Action };
const views = [_]Tab{
    .{ .title = "反汇编", .icon = "terminal", .kind = .assembly, .key = .toggle },
    .{ .title = "控制流图", .icon = "network", .kind = .graph, .key = .graph },
    .{ .title = "伪代码", .icon = "code", .kind = .pseudocode, .key = .pseudo },
    .{ .title = "十六进制", .icon = "square.grid.3x3", .kind = .hex, .key = .hex },
    .{ .title = "交叉引用", .icon = "arrow.triangle.branch", .kind = .references, .key = .refs },
    .{ .title = "字符串", .icon = "textformat", .kind = .strings, .key = .strings },
    .{ .title = "文件结构", .icon = "list.bullet", .kind = .object, .key = .imports },
    .{ .title = "调用图", .icon = "arrow.triangle.branch", .kind = .calls, .key = .calls },
};

fn tabs(w: *W, c: *C, available: f32) void {
    const single = w.tabs.len == 1;
    const width = if (single) @max(1, available - 34) else available;
    const narrow = width < 560;
    const bar = ui.div(c).row().wFull().h(if (narrow) 66 else 39).itemsCenter().bg(v.panel);
    defer bar.end();
    const rows = ui.div(c).column().w(width).hFull();
    if (narrow) {
        tabRow(w, c, views[0..4], width, 33);
        tabRow(w, c, views[4..], width, 33);
    } else tabRow(w, c, &views, width, 39);
    rows.end();
    if (single and v.tool(c, "plus", w.keys.tip(c, "复制到新标签 · 拖动视图可分屏", .new_tab), w.length != 0)) w.tabs.add(w);
}

fn tabRow(w: *W, c: *C, items: []const Tab, available: f32, height: f32) void {
    const strip = ui.div(c).row().wFull().h(height);
    defer strip.end();
    const width = available / @as(f32, @floatFromInt(items.len));
    for (items) |tab| {
        const active = w.current.kind == tab.kind;
        const color = if (active) v.accent else v.muted;
        ui.key(c, tab.title);
        const strip_tabs = @import("tab_strip.zig");
        const box = ui.div(c).column().w(width).hFull().center().px(2).control().tooltip(w.keys.tip(c, "拖到边缘分屏，拖到中间新建标签", tab.key), .{});
        defer box.end();
        c.addA11y(box.index, .tab, tab.title, "", active, true);
        const hit = box.interaction();
        if (hit.pressed) strip_tabs.press(w, c, w.tabs.active, tab.kind);
        if (hit.hovered and !strip_tabs.moving(w)) c.cursor = .open_hand;
        const row = ui.div(c).row().h(height - 7).wFull().center().gap(6).rounded(7).bg(if (active) v.bg else if (hit.hovered) v.hover else v.panel);
        if (active) _ = row.shadowSm();
        if (width > 94 and height > 36) ui.icon(c, tab.icon, .{ .size = 15, .color = color });
        v.text(c, tab.title, if (width < 73) 12 else 13, color);
        if (width >= 156 and w.keys.hint(tab.key).len <= 9) v.mono(c, w.keys.hint(tab.key), 11, v.faint);
        row.end();
        if (hit.clicked and !strip_tabs.moving(w)) {
            c.focusId(0);
            c.changed = true;
            w.switchTo(tab.kind);
            if (tab.kind == .strings) w.search.focus();
        }
    }
}

pub fn copy(w: *const W, c: *C) void {
    const page = w.page() orelse return;
    if (selection.range(w, page) != null) return copyPage(w, page, c);
    if (assembly.selected(w)) |n| return c.clipboard.write(c.clipboard.ctx, n.formatValue(c, n.hex));
    if (w.current.kind == .object) return w.explorer.copy(w, c);
    if (w.current.kind == .calls) {
        var output: std.Io.Writer.Allocating = .init(c.alloc());
        for (page.calls) |call| {
            if (call.from == w.current.address or call.to == w.current.address) output.writer.print("0x{x}\t0x{x}\t0x{x}\n", .{ call.from, call.site, call.to }) catch return;
        }
        return c.clipboard.write(c.clipboard.ctx, output.written());
    }
    if (w.current.kind == .strings) {
        if (w.results.items.len != 0) c.clipboard.write(c.clipboard.ctx, page.strings[w.results.items[w.string_cursor]].text);
        return;
    }
    if (w.current.kind == .graph) {
        for (page.blocks) |block| {
            for (block.instructions) |ins| {
                if (ins.address != w.selected_address) continue;
                const comment = w.note().comment;
                return c.clipboard.write(c.clipboard.ctx, c.print("0x{x}\t{s} {s}{s}{s}", .{ ins.address, ins.mnemonic, ins.operands, if (comment.len == 0) "" else "  ; ", comment }));
            }
        }
        return;
    }
    copyPage(w, page, c);
}

fn copyPage(w: *const W, page: *const kuna.Snapshot, c: *C) void {
    if (page.request.kind == .hex) return hex.copy(w, c, page);
    if (page.request.kind == .pseudocode) return pseudo.copy(w, c, page);
    var output: std.Io.Writer.Allocating = .init(c.alloc());
    const pairs = adrl.index(w, page);
    const chosen = selection.range(w, page);
    if (selection.partial(w, page)) |slice| {
        const displayed = data_listing.row(w, c, pairs.instruction(page, chosen.?.first));
        return c.clipboard.write(c.clipboard.ctx, slice.text(c, displayed.ins));
    }
    const first = if (chosen) |r| pairs.visual(r.first) else 0;
    const end = if (chosen) |r| pairs.visual(r.end - 1) + 1 else page.instructions.len - pairs.pairs.len;
    for (first..end) |row| {
        const i = pairs.original(row);
        const displayed = data_listing.row(w, c, pairs.instruction(page, i));
        const ins = displayed.ins;
        const note = w.book.at(ins.address);
        if (note.local()) output.writer.print("{s}:\n", .{note.alias}) catch return;
        const comment = note.comment;
        const second = if (pairs.pair(i) != null) w.book.at(ins.address + 4).comment else "";
        output.writer.print("0x{x}\t{s}\t{s}{s}{s}", .{ ins.address, ins.bytes, ins.mnemonic, if (ins.operands.len == 0) "" else " ", ins.operands }) catch return;
        if (displayed.note.len > 0) output.writer.print("  ; {s}", .{displayed.note}) catch return;
        if (comment.len > 0) output.writer.print("  ; {s}", .{comment}) catch return;
        if (second.len > 0) output.writer.print("  ; +4 · {s}", .{second}) catch return;
        output.writer.writeByte('\n') catch return;
    }
    for (page.references) |ref| output.writer.print("0x{x}\t{s}\t{s}\t{s}\n", .{ ref.address, ref.kind, if (ref.from_function) |f| w.book.name(f) else "", ref.instruction }) catch return;
    c.clipboard.write(c.clipboard.ctx, output.written());
}
fn linkedCode(w: *const W) ?*const kuna.Snapshot {
    const row = w.panels.code_line orelse return null;
    const code = w.cached(.pseudocode) orelse return null;
    return if (code.sourceSlot(row, w.selected_address) != null) code else null;
}
fn listing(w: *W, c: *C, page: *kuna.Snapshot, pane_width: f32) void {
    const kind = page.request.kind;
    const bytes = pane_width > 660;
    const offset: f32 = if (kind == .pseudocode) 64 else if (kind == .references) 260 else if (bytes) 388 else 164;
    if (kind == .assembly and w.linear.enabled and w.current.symbol != null) ui.key(c, "continuous") else ui.key(c, c.print("{x}-{s}", .{ w.current.address, @tagName(kind) }));
    const pane = ui.div(c).column().wFull().grow().clip();
    defer pane.end();
    if (kind == .pseudocode) {
        @import("il2cpp_type_ui.zig").source(w, c, page.request.address);
        @import("pseudo_search.zig").view(w, c, page, pane_width);
    }
    const follow = listingBody(w, c, page, offset, bytes);
    if (selection.footer(w, c, page, pane_width)) return;
    if (kind == .assembly and w.current.kind == kind) assembly.footer(w, c, pane_width);
    if (kind == .pseudocode) {
        pseudo.footer(w, c, page, pane_width);
        if (follow) w.source.pending_follow = true;
    }
}
fn listingBody(w: *W, c: *C, page: *kuna.Snapshot, offset: f32, bytes: bool) bool {
    const kind = page.request.kind;
    const area = ui.div(c).column().wFull().grow().clip();
    defer area.end();
    const extra: f32 = if (kind == .assembly) (if (w.book.hasLabels()) @as(f32, 500) else 180) else if (kind == .pseudocode) @as(f32, @floatFromInt(@max(w.book.managed.longest, w.book.at(w.current.address).alias.len))) * 9 + (if (w.book.rows.items.len != 0) @as(f32, @import("inline_notes.zig").width) else 0) else 0;
    const viewport = area.interaction().rect;
    const code = linkedCode(w);
    const source_row = w.panels.code_line;
    const address = w.selected_address;
    const detached = source_row != null and code == null;
    const pairs = adrl.index(w, page);
    var reveal: ?usize = null;
    if (kind == .assembly and w.reveal_instruction) {
        w.selected_line = page.instructionAt(address) orelse page.instructions.len;
        if (!detached and w.selected_line < page.instructions.len and (code == null or page.instructions[w.selected_line].address == address)) reveal = pairs.visual(w.selected_line);
        w.reveal_instruction = reveal != null and viewport == null;
    } else if (kind == .pseudocode) {
        if (w.source.reveal) |i| {
            @import("expr_folds.zig").reveal(w, page, i);
            reveal = page.folds.reveal(i);
        }
        if (viewport != null) w.source.reveal = null;
    }
    // 新窗格首帧尚未测量，下一帧用实际列表高度定位。
    const list_id = c.peekId(null);
    const fonts = &w.fonts.active;
    const row_height = fonts.height(kind);
    const linear = kind == .assembly and w.linear.enabled and w.current.symbol != null;
    var scroll_to: ?f32 = if (kind == .assembly) w.linear.prepare(w, c, list_id, row_height) else null;
    const base = if (linear) w.linear.origin else 0;
    const style = if (kind == .pseudocode) fonts.source.style() else fonts.assembly.style();
    const advance = if (kind == .references) 9 else @max(1, ui.measureText(c, "00000000", style, null).w / 8);
    // 只保住缩小前可见的选中行，避免打断手动滚动或展开折叠块。
    if (viewport) |rect| {
        if (kind == .assembly or kind == .pseudocode) {
            const previous = if (kind == .assembly) &w.panels.assembly_height else &w.panels.source_height;
            if (rect.h < previous.* and reveal == null) {
                const selected_row: ?usize = if (kind == .assembly)
                    (if (!detached and w.selected_line < page.instructions.len) pairs.visual(w.selected_line) else null)
                else if (source_row) |line| page.folds.visual(line) else null;
                if (selected_row) |i| {
                    const bottom = @as(f32, @floatFromInt(base + i + 1)) * row_height - ui.scrollOffset(c, list_id, .y);
                    if (bottom > rect.h and bottom <= previous.*) reveal = i;
                }
            }
            previous.* = rect.h;
        }
    }
    if (reveal) |idx| {
        if (viewport) |rect| {
            // 关联行已经可见时保持视口，避免连续点选导致跳动。
            const y = @as(f32, @floatFromInt(base + idx)) * row_height;
            const top = scroll_to orelse ui.scrollOffset(c, list_id, .y);
            if (y < top or y + row_height > top + rect.h)
                scroll_to = @max(0, y - @max(0, rect.h - row_height) * 0.4);
        } else c.frameIn(0);
    }
    const selected = if (kind == .assembly and detached) page.instructions.len else w.selected_line;
    var follow = false;
    const count = if (kind == .pseudocode) page.folds.count else page.count() - pairs.pairs.len;
    const badge: f32 = if (pairs.pairs.len != 0) 380 else if (count < page.lines.len) 158 else 0;
    const annotations = w.indirect.annotations(w, page);
    const virtual_width: f32 = if (annotations != null) 288 else 0;
    const data_columns: usize = if (kind == .assembly and w.data_defs.entries.items.len > 0) 96 else 0;
    const columns = @max(data_columns, pseudo.columns(w, page));
    const width = @max(if (viewport) |rect| rect.w else 0, offset + @as(f32, @floatFromInt(columns)) * @max(9, advance) + extra * @max(1, advance / 9) + badge + virtual_width + (if (kind == .assembly) w.offset_view.extraWidth(advance) else 0));
    if (viewport) |rect| if (selection.drag(w, c, page, rect, list_id, row_height)) |top| {
        scroll_to = top;
    };
    const chosen = selection.range(w, page);
    const part = selection.partial(w, page);
    var fold: ?usize = null;
    defer if (fold) |i| folds.click(w, page, i);
    if (kind == .pseudocode) @import("pseudo_search.zig").scroll(w, c, page, list_id, viewport);
    var rows = @import("scrollbars.zig").wideList(c, width, .{ .count = if (linear) w.linear.count(count) else count, .row_height = row_height, .scroll_to = scroll_to });
    defer rows.end();
    if (w.panels.split(w.current)) w.panels.scroll.remember(c, kind, list_id);
    @import("tab_sync.zig").remember(w, c, w.tabs.active, kind, list_id, row_height, 1);
    var jump: ?u64 = null;
    var other: ?@import("workspace.zig").Location = null;
    var arrows = page.arrows.visible(pairs.original(@min(count, rows.next_index -| base)), pairs.original(@min(count, rows.last -| base)));
    if (linear) arrows.lanes = 5;
    const data_lines = @import("data_lines.zig");
    const refs = data_lines.visible(w, c, page, pairs, rows.next_index -| base, rows.last -| base, selected);
    var neighbor_lines: data_lines.Neighbors = .{ .last = rows.last, .active = refs.active };
    const variables = @import("variables.zig");
    const source_page = if (kind == .assembly and w.source.token != null) w.cached(.pseudocode) else null;
    const variable = if (source_page) |p| variables.selected(w, p) else null;
    while (rows.next()) |absolute| {
        if (linear and (absolute < base or absolute >= base + count)) {
            if (w.linear.neighbor(w, c, absolute, row_height, width, bytes, advance, &neighbor_lines)) |loc| other = loc;
            continue;
        }
        const row = absolute - base;
        const i = if (kind == .pseudocode) page.folds.original(row) else pairs.original(row);
        const pair = pairs.pair(i);
        if (kind == .pseudocode) ui.keyInt(c, i);
        const active = switch (kind) {
            .assembly => pairs.visual(selected) == row and (code == null or page.instructions[selected].address == address),
            .pseudocode => source_row != null and page.folds.visual(source_row.?) == row,
            else => selected == i,
        };
        const related = !active and code != null and switch (kind) {
            .assembly => code.?.sourceSlot(source_row.?, page.instructions[i].address) != null or (pair != null and code.?.sourceSlot(source_row.?, page.instructions[i + 1].address) != null),
            .pseudocode => page.sourceRelated(i, address),
            else => false,
        };
        const occurrence = if (variable) |local| variables.marks(local, page.instructions[i].address) or (pair != null and variables.marks(local, page.instructions[i + 1].address)) else false;
        const at_pc = kind == .assembly and (w.debugger.pc() == page.instructions[i].address or (pair != null and w.debugger.pc() == page.instructions[i + 1].address));
        const breakpoint = kind == .assembly and (w.debugger.marked(page.instructions[i].address) or (pair != null and w.debugger.marked(page.instructions[i + 1].address)));
        const highlighted = active or (chosen != null and chosen.?.contains(i));
        const bg = if (highlighted) v.selected else if (at_pc) v.gold.alpha(0.15) else if (occurrence) v.gold.alpha(0.10) else if (related) v.elevated else v.bg;
        const line = ui.div(c).row().h(row_height).w(width).itemsCenter().bg(bg).hover(if (highlighted) v.selected else if (related) v.hover else v.panel);
        defer line.end();
        @import("mcp_live.zig").gutter(w, c, page, i, pair != null, if (related) 14 else row_height, if (breakpoint) v.red else if (at_pc) v.gold else null, if (active) v.accent else if (occurrence) v.gold else if (related) v.blue else v.bg.alpha(0));
        if (kind == .pseudocode and @import("arm_inline.zig").draw(w, c, page, i, active, style, list_id)) continue;
        const secondary = (kind == .assembly or kind == .pseudocode) and menu.open(w, c, line, kind, i);
        const clicked = selection.click(w, c, page, row, line, secondary);
        if (clicked) {
            c.focusId(0);
            c.frameIn(0);
            if (kind != .pseudocode) {
                w.selected_line = i;
                if (kind == .assembly) w.panels.pick(w, kind, page.instructions[i].address);
                if (kind == .references) jump = page.references[i].address;
            }
        }
        switch (kind) {
            .assembly => {
                const displayed = data_listing.row(w, c, if (pair) |p| p.ins else page.instructions[i]);
                const ins = displayed.ins;
                const n = w.book.at(ins.address);
                const dest = refs.row(w, c, row, i, displayed, !bytes, row_height, secondary);
                arrows.row(c, i, selected, !bytes, row_height);
                const drag = selection.capture(w, c, page, row, bytes);
                const slice = if (part != null and chosen.?.first == i) part else null;
                const patches = &w.arm_edit.patches;
                const modified = patches.find(ins.address) != null or (pair != null and patches.find(ins.address + 4) != null);
                const tint = if (breakpoint) v.red else if (n.marked or at_pc) v.gold else if (active) v.accent else if (related) v.blue else v.muted;
                instructionLabel(c, ins, bytes, advance, style, tint, if (modified) v.gold else v.faint, drag, slice);
                const operand = ui.div(c).row().itemsCenter();
                if (drag) |d| d.record(c, .operands, operand.id());
                const mark = if (slice) |s| s.span(.operands, ins.operands.len) else null;
                if (displayed.data) {
                    if (clicked) {
                        w.operand = null;
                        w.register_name = "";
                    }
                    displayed.operands(c, style, mark);
                } else {
                    if (clicked) {
                        const x = if (c.rects.get(c.node(operand.index).id)) |r| c.input.mouse.x - r.x else -1;
                        assembly.pick(w, c, ins, style, x);
                    }
                    assembly.draw(w, c, ins, style, mark);
                }
                if (dest) |target| assembly.preview(w, c, ins, style, operand, target);
                operand.end();
                @import("local_label.zig").caption(c, n);
                if (pair != null) @import("local_label.zig").caption(c, w.book.at(ins.address + 4));
                if (modified) v.text(c, "  已修改", 12, v.gold);
                if (dest) |target| {
                    const action = assembly.link(w, c, target, i, secondary);
                    if (action != .none or (clicked and !secondary and c.input.click_count == 2 and target.matches(w.operand))) {
                        w.selected_line = i;
                        w.panels.pick(w, kind, ins.address);
                        if (action == .select) target.pick(w, ins) else w.pending_target = target;
                    }
                }
                if (pair) |p| adrl.caption(w, c, p);
                if (!displayed.data) if (annotations) |notes| {
                    if (notes.at(w, i)) |note| @import("virtual_call.zig").caption(w, c, note);
                };
                if (!displayed.data) @import("switches.zig").caption(w, c, ins.address);
                displayed.caption(c);
                if (!@import("arm_inline.zig").draw(w, c, page, i, active, style, list_id)) @import("asm_comment.zig").draw(w, c, page, i, active, style, list_id);
            },
            .pseudocode => {
                const gutter = folds.gutter(w, c, page, i, if (active) v.accent else if (related) v.blue else v.faint, row_height, advance);
                if (gutter != .none) {
                    if (gutter == .fold) fold = i;
                    c.focusId(0);
                    c.frameIn(0);
                }
                const note = if (annotations) |notes| notes.at(w, i) else null;
                const content_box = if (note != null) ui.div(c).row().itemsCenter() else null;
                if (pseudo.line(w, c, page, i, clicked and gutter == .none) and !secondary) follow = true;
                if (content_box) |box| {
                    box.end();
                    @import("virtual_call.zig").caption(w, c, note.?);
                }
                @import("asm_comment.zig").draw(w, c, page, i, active, style, list_id);
            },
            .references => {
                const ref = page.references[i];
                cell(c, c.print("0x{x}", .{ref.address}), 13, v.accent, 152);
                cell(c, ref.kind, 12, v.purple, 92);
                if (ref.from_function) |f| v.mono(c, c.print("{s}    ", .{w.book.name(f)}), 13, v.blue);
                v.mono(c, ref.instruction, 13, v.ink);
            },
            .functions, .graph, .strings, .hex, .object, .calls => unreachable,
        }
    }
    if (other) |loc| w.navigate(loc);
    if (jump) |target| w.jumpAddress(target);
    return follow;
}

pub fn instructionLabel(c: *C, ins: kuna.Instruction, bytes: bool, advance: f32, style: ui.TextStyle, tint: ui.Color, byte_color: ui.Color, drag: ?*asm_text.Drag, slice: ?asm_text.Slice) void {
    const addr_width: f32 = if (ins.address > 0xffffffff) 148 else if (bytes) 109 else 78;
    asmCell(c, c.print("{x:0>8}", .{ins.address}), tint, addr_width, .address, drag, slice);
    if (bytes) asmCell(c, ins.bytes, byte_color, 174, .bytes, drag, slice);
    const op_width = @max(if (bytes) @as(f32, 94) else 64, advance * @as(f32, @floatFromInt(@max(6, ins.mnemonic.len))) + 15);
    const opcode = ui.div(c).row().w(op_width).pl(12).clip();
    defer opcode.end();
    var mnemonic = style;
    mnemonic.color = assembly.opcode(ins.mnemonic);
    if (drag) |d| d.record(c, .mnemonic, opcode.id());
    asm_text.label(c, ins.mnemonic, mnemonic, if (slice) |s| s.span(.mnemonic, ins.mnemonic.len) else null);
}

fn asmCell(c: *C, label: []const u8, color: ui.Color, width: f32, field: asm_text.Column, drag: ?*asm_text.Drag, slice: ?asm_text.Slice) void {
    const col = ui.div(c).row().w(width).pl(12).clip();
    defer col.end();
    if (drag) |d| d.record(c, field, col.id());
    asm_text.label(c, label, .{ .size = 12, .color = color, .mono = true, .truncate = .ellipsis }, if (slice) |s| s.span(field, label.len) else null);
}
fn cell(c: *C, label: []const u8, size: f32, color: ui.Color, width: f32) void {
    const col = ui.div(c).row().w(width).pl(12).clip();
    defer col.end();
    ui.text(c, label, .{ .size = size, .color = color, .mono = true, .truncate = .ellipsis });
}
