const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const Page = @import("kuna.zig").Snapshot;
const notes = @import("notes.zig");
const inline_notes = @import("inline_notes.zig");
const adrl = @import("adrl.zig");
const v = @import("style.zig");

const Target = struct {
    page: *const Page,
    generation: usize,
    owner: u64,
    address: u64,
    index: usize,
    tab: usize,
    original: u64,

    fn current(t: Target, w: *const W) bool {
        if (w.current.address != t.owner or w.tabs.active != t.tab or w.dialog != null or w.menu != null or
            w.show_list or !w.canAnnotate() or w.page() != t.page or t.page.generation != t.generation or
            w.selected_address != t.address) return false;
        return switch (w.current.kind) {
            .assembly => w.selected_line == t.index,
            .pseudocode => w.panels.code_line == t.index and t.page.sourceSlot(t.index, t.address) != null,
            else => false,
        };
    }
};

pub const State = struct {
    target: ?Target = null,
    input: ui.TextBuffer = .{},
    invalid: bool = false,
    submitted: bool = false,

    pub fn deinit(self: *State) void {
        self.input.deinit();
        self.* = .{};
    }
};

pub fn begin(w: *W) void {
    if (w.dialog != null or w.menu != null or w.show_list or !w.canAnnotate()) return;
    const page = w.page().?;
    const i = switch (w.current.kind) {
        .assembly => blk: {
            const index = page.instructionAt(w.selected_address) orelse return;
            if (page.instructions[index].address != w.selected_address) return;
            w.selected_line = index;
            w.reveal_instruction = true;
            break :blk index;
        },
        .pseudocode => blk: {
            const mapped = inline_notes.target(w) orelse return;
            if (mapped.address != w.selected_address) @import("pseudocode.zig").selectLine(w, page, mapped.line, mapped.address);
            w.source.reveal = mapped.line;
            break :blk mapped.line;
        },
        else => return,
    };
    w.listing.clear();
    const address = w.selected_address;
    const text = w.book.at(address).comment;
    const state = &w.listing.comment;
    state.target = .{
        .page = page,
        .generation = page.generation,
        .owner = w.current.address,
        .address = address,
        .index = i,
        .tab = w.tabs.active,
        .original = std.hash.Wyhash.hash(0, text),
    };
    state.input.set(text);
    state.input.focus();
    state.invalid = false;
    state.submitted = false;
}

pub fn cancel(w: *W, c: *ui.Context) void {
    const state = &w.listing.comment;
    if (state.target == null) return;
    // 切换焦点时保留本帧要交给新控件的输入。
    if (c.focus == state.input.last_id) c.focus = 0;
    state.target = null;
    state.input.want_focus = false;
    state.input.clear();
    c.changed = true;
}

fn save(w: *W, c: *ui.Context, target: Target) void {
    const state = &w.listing.comment;
    state.submitted = false;
    const n = inline_notes.at(w, target.address);
    if (std.hash.Wyhash.hash(0, n.comment) != target.original) {
        w.error_message.set("注释已在其他位置修改，请重新编辑。");
        return cancel(w, c);
    }
    const text = std.mem.trim(u8, state.input.text(), " \t\r\n");
    _ = notes.setComment(w, n, text) catch {
        state.invalid = true;
        c.changed = true;
        return;
    };
    cancel(w, c);
}

pub fn handle(w: *W, c: *ui.Context) bool {
    const state = &w.listing.comment;
    const target = state.target orelse return false;
    const revealing = if (w.current.kind == .pseudocode) w.source.reveal == target.index else w.reveal_instruction;
    const focused = if (state.input.want_focus) revealing else c.focus == state.input.last_id;
    if (!c.window_focused or !focused or !target.current(w)) {
        cancel(w, c);
        return false;
    }
    if (c.shortcut(.{ .key = ui.Shortcut.escape }) or c.input.key == .escape) {
        c.input.key = null;
        cancel(w, c);
        return true;
    }
    // 输入法确认候选词时也会按回车。先等输入框提交，再从下一帧写入标注。
    if (state.submitted) {
        save(w, c, target);
        return state.target != null;
    }
    if (c.edits.getPtr(state.input.last_id)) |e| if (e.marked != null) return true;
    if (c.input.ops.len == 0 and c.input.chars.len == 0 and (c.shortcut(.{ .key = ui.Shortcut.enter }) or c.input.key == .enter)) {
        c.input.key = null;
        save(w, c, target);
        return true;
    }
    // 编辑时保留文本快捷键及方向键，仍可用功能键或 Ctrl 命令切换视图。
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

fn editor(w: *W, c: *ui.Context, style: ui.TextStyle, list_id: u64, second: bool) void {
    const state = &w.listing.comment;
    const viewport = c.rects.get(list_id) orelse {
        c.frameIn(0);
        return;
    };
    // 相对可见区域右端定位，长操作数和窄分屏都不会把输入框挤出视口。
    const width = @min(316, @max(0, viewport.w - 14), @max(154, viewport.w * 0.45));
    const x = ui.scrollOffset(c, list_id, .x) + @max(0, viewport.w - width - 12);
    const height = w.fonts.active.height(w.current.kind) - 2;
    const color = if (state.invalid) v.red else v.gold;
    ui.key(c, "asm-comment");
    const box = ui.div(c).absolute().offset(x, 1).row().size(width, height).itemsCenter().px(6).gap(5).rounded(4).bg(v.panel).border(color).clip();
    defer box.end();
    const source = w.current.kind == .pseudocode;
    v.mono(c, if (source) "//" else if (second) "+4 ;" else ";", 12, color);
    const field = ui.div(c).w(0).grow().itemsCenter().clip();
    const input = ui.textField(c, &state.input, .{
        .label = c.print("指令 0x{x} 的行内注释", .{state.target.?.address}),
        .placeholder = "输入注释",
        .width = .fill,
        .bare = true,
        .size = style.size,
        .mono = true,
        .color = v.gold,
        .caret_color = v.gold,
    });
    field.end();
    if (state.invalid) {
        v.text(c, if (state.input.text().len > 4096) "超出 4096 字节" else "含空字符", 11, v.red);
    } else if (source) {
        const address = c.print("0x{x}", .{state.target.?.address});
        if (width >= 116 + @as(f32, @floatFromInt(address.len)) * 8) v.mono(c, address, 11, v.faint);
    } else if (width >= 288) v.text(c, "回车保存", 11, v.faint);
    if (!input.focused) return cancel(w, c);
    if (input.changed) state.invalid = false;
    if (input.submitted) {
        state.submitted = true;
        c.frameIn(0);
    }
}

fn button(w: *W, c: *ui.Context, page: *const Page, i: usize, active: bool, style: ui.TextStyle, second: bool) void {
    const address = page.instructions[i].address;
    const n = w.book.at(address);
    const marked = second and n.marked;
    if (!active and !marked and n.comment.len == 0) return;
    const has_text = n.comment.len > 0;
    const label = if (second) c.print("  +4 · {s}", .{if (has_text) n.comment else if (marked) "书签" else "注释"}) else if (has_text) c.print("; {s}", .{n.comment}) else "; 注释";
    const hint = if (has_text) n.comment else c.print("编辑行内注释 · {s}", .{w.keys.hint(.inline_comment)});
    ui.key(c, if (second) "comment+4" else "comment");
    const box = ui.div(c).row().pl(if (second) 0 else 12).pr(4).itemsCenter().maxW(if (second) 180 else 316).clip().rounded(4).hover(v.hover).control().tooltip(hint, .{});
    defer box.end();
    var annotation = style;
    annotation.color = if (has_text or marked) v.gold else v.faint;
    annotation.truncate = .ellipsis;
    if (second or !has_text) annotation.size = 12;
    ui.text(c, label, annotation);
    c.addA11y(box.index, .button, c.print("编辑 0x{x} 的行内注释", .{address}), n.comment, false, true);
    if (!box.clicked() or w.dialog != null or w.menu != null or w.database != null or w.busy()) return;
    w.panels.pick(w, .assembly, address);
    w.operand = null;
    w.register_name = "";
    begin(w);
    c.changed = true;
}

pub fn draw(w: *W, c: *ui.Context, page: *const Page, i: usize, active: bool, style: ui.TextStyle, list_id: u64) void {
    const source = page.request.kind == .pseudocode;
    if (source and !active) return;
    const pair = !source and adrl.index(w, page).pair(i) != null;
    if (w.listing.comment.target) |target| {
        if (target.page == page and (target.index == i or (pair and target.index == i + 1)) and target.current(w)) {
            return editor(w, c, style, list_id, target.index != i);
        }
    }
    if (source) return;
    if (pair) button(w, c, page, i + 1, active, style, true);
    button(w, c, page, i, active, style, false);
}
