/// 按绘制顺序查找可见的最内层滚动区，弹窗和自管滚轮的控件会遮住底层。
pub fn underPointer(c: anytype, comptime horizontal_only: bool) ?u64 {
    var i = c.hits.items.len;
    while (i > 0) {
        i -= 1;
        const hit = &c.hits.items[i];
        if (!hit.rect.contains(c.input.mouse)) continue;
        if (hit.occlude or hit.wheel) return null;
        // 同一列表的两轴分别登记，纵向记录位于横向记录上层。
        if (hit.scroll_x or (!horizontal_only and hit.scroll)) return hit.id;
    }
    return null;
}

/// GTK 的正方向与内容位移相反，保留触摸板的小数增量。
pub fn smooth(surface: anytype, dx: f64, dy: f64) void {
    scroll(surface, @floatCast(-dx * 40), @floatCast(-dy * 40));
}

/// GTK 3 的离散滚轮方向依次为上、下、左、右。
pub fn discrete(surface: anytype, direction: c_int) void {
    switch (direction) {
        0 => scroll(surface, 0, 48),
        1 => scroll(surface, 0, -48),
        2 => scroll(surface, 48, 0),
        3 => scroll(surface, -48, 0),
        else => {},
    }
}

fn scroll(surface: anytype, dx: f32, dy: f32) void {
    if (dx == 0 and dy == 0) return;
    const c = &surface.ctx;
    const input = &c.input;
    var x = dx;
    var y = dy;
    if (x == 0 and input.shift and !input.ctrl and !input.cmd and underPointer(c, true) != null) {
        x = y;
        y = 0;
    }
    // 纵向列表先更新偏移，图等控件自行消费滚轮。横向交给 nanoui 帧首命中测试。
    const moved = y != 0 and c.applyScroll(y);
    if (!moved and x == 0 and !c.wants_wheel and !c.wheelAt()) return;
    input.scroll = .{ .x = x, .y = if (moved) 0 else y };
    // 仅平移上帧纵向场景会跳过横向输入，斜滚时必须走完整的一帧。
    if (x != 0) c.retain.scroll_delta = false;
    surface.frame();
    c.updateHot();
}
