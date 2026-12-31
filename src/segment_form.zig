const std = @import("std");
const ui = @import("nanoui").ui;
const v = @import("style.zig");
const Spec = @import("segment.zig").Spec;

pub const Form = struct {
    enabled: bool = false,
    name: ui.TextBuffer = .{},
    size: ui.TextBuffer = .{},
    writable: bool = true,

    pub fn deinit(f: *Form) void {
        f.name.deinit();
        f.size.deinit();
    }

    pub fn editing(f: *const Form, c: *const ui.Context) bool {
        return f.enabled and c.focus != 0 and (c.focus == f.name.last_id or c.focus == f.size.last_id);
    }

    pub fn spec(f: *const Form) !?Spec {
        if (!f.enabled) return null;
        const value = std.mem.trim(u8, f.size.text(), " \t");
        const hex = std.ascii.startsWithIgnoreCase(value, "0x");
        const size = std.fmt.parseInt(u64, if (hex) value[2..] else value, if (hex) 16 else 10) catch return error.InvalidSegmentSize;
        const result: Spec = .{ .name = std.mem.trim(u8, f.name.text(), " \t"), .size = size, .writable = f.writable };
        try result.validate();
        return result;
    }

    pub fn view(f: *Form, c: *ui.Context, narrow: bool) bool {
        const box = ui.div(c).column().wFull().rounded(8).border(v.border).bg(v.bg).p(10).gap(8);
        defer box.end();
        var changed = false;
        {
            const top = ui.div(c).row().wFull().itemsCenter().gap(8);
            defer top.end();
            if (v.button(c, if (f.enabled) "checkmark" else "plus", "创建新段", "", false)) {
                f.enabled = !f.enabled;
                if (f.name.text().len == 0) f.name.set(".kdata");
                if (f.size.text().len == 0) f.size.set("0x1000");
                c.focusId(0);
                changed = true;
            }
            if (!narrow) v.text(c, if (f.enabled) "自动对齐地址 · 内容填零" else "可单独创建，也可与指令补丁一起写出", 12, v.muted);
            v.space(c);
            if (f.enabled) {
                const mode = ui.div(c).row().w(if (narrow) 130 else 172).p(3).rounded(6).bg(v.elevated);
                const before = f.writable;
                if (v.segment(c, "只读", !before)) f.writable = false;
                if (v.segment(c, "读写", before)) f.writable = true;
                changed = changed or before != f.writable;
                mode.end();
            } else if (narrow) v.text(c, "可选 · Segment", 12, v.muted);
        }
        if (!f.enabled) return changed;
        const row = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer row.end();
        v.text(c, "段名", 12, v.muted);
        const left = ui.div(c).row().grow().w(0);
        const name = ui.textField(c, &f.name, .{ .width = .fill, .mono = true, .select_all_on_focus = true, .placeholder = ".kdata" });
        left.end();
        v.text(c, "字节", 12, v.muted);
        const right = ui.div(c).row().grow().w(0);
        const size = ui.textField(c, &f.size, .{ .width = .fill, .mono = true, .select_all_on_focus = true, .placeholder = "0x1000" });
        right.end();
        return changed or name.changed or size.changed;
    }
};
