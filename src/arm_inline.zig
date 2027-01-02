const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const Page = @import("kuna.zig").Snapshot;
const edit = @import("arm_edit.zig");
const adrl = @import("adrl.zig");
const v = @import("style.zig");

const Target = struct {
    page: *const Page,
    owner: u64,
    address: u64,
    index: usize,
    tab: usize,
    generation: usize,

    fn current(t: Target, w: *const W) bool {
        if (w.current.address != t.owner or w.tabs.active != t.tab or w.page() != t.page or t.page.generation != t.generation or
            w.selected_address != t.address or w.dialog != null or w.menu != null or !eligible(w)) return false;
        return if (w.current.kind == .pseudocode) w.panels.code_line == t.index else w.selected_line == t.index;
    }
};

pub const State = struct {
    target: ?Target = null,
    input: ui.TextBuffer = .{},
    submitted: bool = false,
};

fn selection(w: *const W) ?@import("kuna.zig").Instruction {
    if (w.current.kind != .assembly or w.show_list) return null;
    const ins = edit.selected(w) orelse return null;
    if (@import("data_listing.zig").isData(w, ins)) return null;
    return ins;
}

pub fn eligible(w: *const W) bool {
    if (w.current.kind != .pseudocode) return selection(w) != null;
    const i = w.panels.code_line orelse return false;
    const page = w.cached(.pseudocode) orelse return false;
    if (page != w.originalPage(.pseudocode) and page.patch_origin == null) return false;
    return i < page.lines.len and @import("pseudo_line.zig").original(page, i).len != 0 and @import("pseudo_patch.zig").available(w);
}

pub fn begin(w: *W) void {
    if (w.dialog != null or w.menu != null or !eligible(w)) return;
    const page = w.page().?;
    const line = &w.arm_edit.line;
    w.listing.clear();
    const i = if (w.current.kind == .pseudocode) blk: {
        const idx = w.panels.code_line.?;
        w.source.reveal = idx;
        line.input.set(@import("pseudo_line.zig").original(page, idx));
        break :blk idx;
    } else blk: {
        const ins = selection(w) orelse return;
        w.selected_line = page.instructionAt(ins.address).?;
        w.reveal_instruction = true;
        line.input.set(w.arm_edit.instructionText(ins));
        break :blk w.selected_line;
    };
    line.target = .{ .page = page, .generation = page.generation, .owner = w.current.address, .address = w.selected_address, .index = i, .tab = w.tabs.active };
    line.submitted = false;
    line.input.focus();
    const caret = if (w.current.kind == .pseudocode) @import("pseudo_line.zig").editCaret(w, page, i) else null;
    if (caret) |at| {
        line.input.want_selection = null;
        line.input.want_caret = at;
    } else line.input.want_selection = .{ 0, line.input.text().len };
}

pub fn cancel(w: *W, c: *ui.Context) void {
    const line = &w.arm_edit.line;
    if (line.target == null) return;
    if (c.focus == line.input.last_id) c.focus = 0;
    line.target = null;
    line.input.want_focus = false;
    line.input.clear();
    line.submitted = false;
    c.changed = true;
}

pub fn handle(w: *W, c: *ui.Context) bool {
    const line = &w.arm_edit.line;
    const target = line.target orelse return false;
    const revealing = if (w.current.kind == .pseudocode) w.source.reveal == target.index else w.reveal_instruction;
    const focused = if (line.input.want_focus) revealing else c.focus == line.input.last_id;
    if (!c.window_focused or !focused or !target.current(w)) {
        cancel(w, c);
        return false;
    }
    if (c.shortcut(.{ .key = ui.Shortcut.escape }) or c.input.key == .escape) {
        c.input.key = null;
        cancel(w, c);
        return true;
    }
    // 输入法提交候选词时，让输入框先处理整批操作。
    const editing = c.edits.getPtr(line.input.last_id);
    if (editing) |e| if (e.marked != null) return true;
    if (line.submitted or (c.input.ops.len == 0 and c.input.chars.len == 0 and (c.shortcut(.{ .key = ui.Shortcut.enter }) or c.input.key == .enter))) {
        const caret = if (editing) |e| e.caret else line.input.text().len;
        c.focusId(0);
        if (w.current.kind == .pseudocode) {
            @import("pseudo_line.zig").beginPreview(w, target.index, line.input.text(), caret);
        } else edit.previewLine(w, c, line.input.text());
        cancel(w, c);
        return true;
    }
    if (c.input.shortcut) |key| {
        const s = key.native();
        if (s.key >= ui.Shortcut.f(1) and s.key <= ui.Shortcut.f(12)) return false;
        if (s.ctrl and s.key < 128) return !s.alt and std.mem.findScalar(u8, "acvxzy", @intCast(s.key)) != null;
    }
    if (c.input.key) |key| return switch (key) {
        .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => false,
        else => true,
    };
    return true;
}

pub fn draw(w: *W, c: *ui.Context, page: *const Page, i: usize, active: bool, style: ui.TextStyle, list_id: u64) bool {
    const line = &w.arm_edit.line;
    const target = line.target orelse return false;
    if (!active or page != target.page or w.dialog != null or w.menu != null) return false;
    // ADRL 合并显示时仍然只预览选中的那条原始指令。
    const source = page.request.kind == .pseudocode;
    const second = target.index != i;
    if (second and (source or target.index != i + 1 or adrl.index(w, page).pair(i) == null)) return false;
    const viewport = c.rects.get(list_id) orelse {
        if (source) w.source.reveal = i else w.reveal_instruction = true;
        c.frameIn(0);
        return true;
    };
    const width = if (source) @max(0, viewport.w - 24) else @min(480, @max(0, viewport.w - 16), @max(210, viewport.w * 0.58));
    const x = ui.scrollOffset(c, list_id, .x) + @max(0, viewport.w - width - 12);
    ui.key(c, "arm-inline");
    const box = ui.div(c).absolute().offset(x, 1).row().size(width, w.fonts.active.height(page.request.kind) - 2).itemsCenter().px(6).gap(6).rounded(4).bg(v.panel).border(v.mint).clip();
    defer box.end();
    v.mono(c, if (source) c.print("{d}", .{i + 1}) else if (second) "+4 →" else "→", 12, v.mint);
    const field = ui.div(c).w(0).grow().itemsCenter().clip();
    const input = ui.textField(c, &line.input, .{
        .label = if (source) c.print("编辑第 {d} 行伪代码", .{i + 1}) else c.print("编辑 0x{x} 的 ARM64 指令", .{target.address}),
        .placeholder = if (source) "输入一条伪代码语句" else "输入一条 ARM64 指令",
        .width = .fill,
        .bare = true,
        .size = style.size,
        .mono = true,
        .color = v.mint,
        .caret_color = v.mint,
    });
    field.end();
    if (width >= 288) v.text(c, "回车预览", 11, v.faint);
    if (!input.focused) {
        cancel(w, c);
    } else if (input.submitted) {
        line.submitted = true;
        c.frameIn(0);
    }
    return true;
}
