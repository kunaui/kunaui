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

    fn current(t: Target, w: *const W) bool {
        return w.current.kind == .assembly and w.current.address == t.owner and w.tabs.active == t.tab and
            w.page() == t.page and w.selected_address == t.address and w.selected_line == t.index and
            w.dialog == null and w.menu == null and eligible(w);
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
    return selection(w) != null;
}

pub fn begin(w: *W) void {
    if (w.dialog != null or w.menu != null) return;
    const ins = selection(w) orelse return;
    const page = w.page().?;
    const i = page.instructionAt(ins.address).?;
    w.listing.clear();
    w.selected_line = i;
    w.reveal_instruction = true;
    const line = &w.arm_edit.line;
    line.target = .{ .page = page, .owner = w.current.address, .address = ins.address, .index = i, .tab = w.tabs.active };
    line.submitted = false;
    line.input.set(w.arm_edit.instructionText(ins));
    line.input.focus();
    line.input.want_selection = .{ 0, line.input.text().len };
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
    const focused = if (line.input.want_focus) w.reveal_instruction else c.focus == line.input.last_id;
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
    if (c.edits.getPtr(line.input.last_id)) |e| if (e.marked != null) return true;
    if (line.submitted or (c.input.ops.len == 0 and c.input.chars.len == 0 and (c.shortcut(.{ .key = ui.Shortcut.enter }) or c.input.key == .enter))) {
        c.focusId(0);
        edit.previewLine(w, c, line.input.text());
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
    const second = target.index != i;
    if (second and (target.index != i + 1 or adrl.index(w, page).pair(i) == null)) return false;
    const viewport = c.rects.get(list_id) orelse {
        w.reveal_instruction = true;
        c.frameIn(0);
        return true;
    };
    const width = @min(480, @max(0, viewport.w - 16), @max(210, viewport.w * 0.58));
    const x = ui.scrollOffset(c, list_id, .x) + @max(0, viewport.w - width - 12);
    ui.key(c, "arm-inline");
    const box = ui.div(c).absolute().offset(x, 1).row().size(width, w.fonts.active.height(.assembly) - 2).itemsCenter().px(6).gap(6).rounded(4).bg(v.panel).border(v.mint).clip();
    defer box.end();
    v.mono(c, if (second) "+4 →" else "→", 12, v.mint);
    const field = ui.div(c).w(0).grow().itemsCenter().clip();
    const input = ui.textField(c, &line.input, .{
        .label = c.print("编辑 0x{x} 的 ARM64 指令", .{target.address}),
        .placeholder = "输入一条 ARM64 指令",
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
