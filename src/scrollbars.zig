const std = @import("std");
const ui = @import("nanoui").ui;
const C = ui.Context;

fn underPointer(c: *const C) ?u64 {
    return @import("scroll_input.zig").underPointer(c, false);
}

fn primaryPress(c: *const C) bool {
    return c.input.pressed and c.input.button == .left and !c.right_press;
}

fn capture(c: *C, id: u64) void {
    c.active = id;
    c.hot = 0;
    c.input.pressed = false;
    c.selection.pressed = false;
}

/// 在虚拟列表和联动定位读取偏移前补上被整行按钮拦截的纵向拖动。
/// nanoui 已记录实际绘制的滑块，后续移动和松手仍由它处理。
pub fn begin(c: *C) void {
    if (!primaryPress(c)) return;
    if (c.scrollbar_drag != null) return capture(c, 0);
    const id = underPointer(c) orelse return;
    const g = c.scrollbars.get(id) orelse return;
    const m = c.input.mouse;
    if (m.x < g.track_x or m.x > g.track_x + 10 or g.track_h <= g.thumb_h) return;
    const dy = m.y - g.thumb_y;
    const on_thumb = dy >= 0 and dy <= g.thumb_h;
    const grab = if (on_thumb) dy else g.thumb_h / 2;
    c.scrollbar_drag = .{ .id = id, .grab_dy = grab };
    if (!on_thumb) {
        const t = (m.y - g.track_y - grab) / (g.track_h - g.thumb_h);
        ui.setScrollOffset(c, id, .y, std.math.clamp(t, 0, 1) * g.max_scroll);
    }
    capture(c, 0);
}

/// 列表占满视口，只有行使用内容宽度，纵向滚动条始终留在右边缘。
pub fn wideList(c: *C, row_width: f32, options: ui.ListOptions) ui.ListRows {
    if (options.count != 0) horizontal(c, c.peekId(null), row_width + options.padding.horizontal());
    const rows = ui.list(c, options);
    c.node(c.stack.items[c.stack.items.len - 1]).style.scroll_x = true;
    return rows;
}

// nanoui 只绘制横条。按 paintScrollbarX 的尺寸换算，按住后可拖出视口。
fn horizontal(c: *C, id: u64, width: f32) void {
    const pressed = primaryPress(c);
    if (!pressed and c.active != id) return;
    if (c.input.pointer_cancelled) return;
    const r = c.rects.get(id) orelse return;
    if (width <= r.w + 0.5 or r.w <= 24) return;
    const m = c.input.mouse;
    if (pressed and (m.y < r.y + r.h - 10 or underPointer(c) != id)) return;
    const thumb = @max(24, r.w * r.w / width);
    const travel = r.w - thumb;
    const limit = width - r.w;
    const drag = c.state(struct { grab: f32 = 0 }, "scroll-x");
    if (pressed) {
        const dx = m.x - r.x - travel * ui.scrollOffset(c, id, .x) / limit;
        const on_thumb = dx >= 0 and dx <= thumb;
        drag.grab = if (on_thumb) dx else thumb / 2;
        capture(c, id);
        if (on_thumb) return;
    }
    const t = (m.x - r.x - drag.grab) / travel;
    ui.setScrollOffset(c, id, .x, std.math.clamp(t, 0, 1) * limit);
}
