const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const keys = @import("commands.zig");
const context = @import("context_menu.zig");
const Menu = context.Menu;
const Item = context.Item;
const v = @import("style.zig");

const row_h: f32 = 30;
const chrome: f32 = 40;

fn pixels(count: usize) f32 {
    return @as(f32, @floatFromInt(count)) * row_h;
}

const Layout = struct {
    margin: f32,
    width: f32,
    max_height: f32,
    x: f32,
    child_x: f32,
    compact: bool,

    fn init(c: *ui.Context, point: ui.Point) Layout {
        const margin = @min(6, c.size.w / 2, c.size.h / 2);
        const available = c.size.w - 2 * margin;
        const compact = available < 460;
        const width = @min(264, if (compact) available else available / 2);
        const edge = c.size.w - margin - width;
        var x = std.math.clamp(point.x, margin, @max(margin, edge));
        // 提前为子菜单留位置，展开时主菜单不移动。
        if (!compact and x + width > edge and x - width < margin) {
            x = if (x + width / 2 <= c.size.w / 2) edge - width else margin + width;
        }
        return .{
            .margin = margin,
            .width = width,
            .max_height = c.size.h - 2 * margin,
            .x = x,
            .child_x = if (x + width <= edge) x + width else x - width,
            .compact = compact,
        };
    }

    fn panel(self: Layout, desired_y: f32, count: usize, child: bool) Panel {
        const height = @min(self.max_height, chrome + pixels(count));
        return .{
            .x = if (child and !self.compact) self.child_x else self.x,
            .y = self.margin + std.math.clamp(desired_y - self.margin, 0, self.max_height - height),
            .width = self.width,
            .height = height,
        };
    }
};

fn pressed(c: *ui.Context, comptime key: anytype) bool {
    if (!c.shortcut(.{ .key = @field(ui.Shortcut, @tagName(key)) }) and c.input.key != key) return false;
    c.input.key = null;
    c.changed = true;
    return true;
}

fn move(c: *ui.Context, cursor: *usize, count: usize, height: f32) bool {
    const page: usize = @intFromFloat(@max(1, @floor((height - chrome) / row_h) - 1));
    if (pressed(c, .down)) {
        cursor.* = (cursor.* + 1) % count;
    } else if (pressed(c, .up)) {
        cursor.* = if (cursor.* == 0) count - 1 else cursor.* - 1;
    } else if (pressed(c, .home)) {
        cursor.* = 0;
    } else if (pressed(c, .end)) {
        cursor.* = count - 1;
    } else if (pressed(c, .page_up)) {
        cursor.* -|= page;
    } else if (pressed(c, .page_down)) {
        cursor.* = @min(count - 1, cursor.* + page);
    } else return false;
    return true;
}

fn shortcut(w: *W, c: *ui.Context, item: Item) bool {
    if (item.key) |key| if (keys.pressed(c, w.keys.get(key))) return true;
    return item.action == .usages and keys.pressed(c, w.keys.get(.usages));
}

const Event = union(enum) { none, back, hover: usize, click: usize };

const Panel = struct {
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    scroll: f32 = 0,

    fn draw(self: *Panel, w: *W, c: *ui.Context, items: []const Item, cursor: usize, address: ?u64, title: ?[]const u8, reveal: bool, moved: bool, open_left: bool) Event {
        const child = title != null;
        ui.key(c, title orelse "context-menu");
        const card = ui.div(c).fixed().offset(self.x, self.y).size(self.width, self.height).layer(if (child) 10 else 9).column().rounded(8).bg(v.panel).border(v.border).shadowMd().occlude().p(5).clip();
        defer card.end();
        const caption = ui.div(c).row().h(28).wFull().px(9).itemsCenter().gap(6).clip();
        if (title) |name| {
            _ = caption.rounded(4).hover(v.hover).control();
            c.addA11y(caption.index, .button, "返回上级菜单", "Esc", false, true);
            ui.icon(c, "chevron.left", .{ .size = 11, .color = v.muted });
            v.text(c, "返回上级", 12, v.muted);
            v.space(c);
            v.text(c, name, 12, v.faint);
        } else if (address) |addr| {
            v.mono(c, c.print("0x{x}", .{addr}), 12, v.faint);
        } else v.text(c, "无映射地址", 12, v.faint);
        const back = child and caption.clicked();
        caption.end();
        if (back) return .back;

        const height = @max(0, self.height - chrome);
        const rows = ui.div(c).column().wFull().h(height).scrollY();
        defer rows.end();
        const limit = @max(0, pixels(items.len) - height);
        self.scroll = @min(limit, ui.scrollOffset(c, rows.id(), .y));
        if (reveal) {
            self.scroll = std.math.clamp(pixels(cursor) - (height - row_h) / 2, 0, limit);
            ui.setScrollOffset(c, rows.id(), .y, self.scroll);
        }
        var event: Event = .none;
        for (items, 0..) |entry, i| {
            const line = ui.div(c).column().wFull().h(row_h);
            defer line.end();
            if (i > 0 and items[i - 1].group() != entry.group()) v.rule(c);
            const active = cursor == i;
            const branch = entry.children.len != 0;
            const btn = ui.div(c).row().grow().wFull().px(9).itemsCenter().rounded(4).bg(if (active) v.selected else v.panel).control();
            defer btn.end();
            const hit = btn.interaction();
            if (hit.clicked) {
                event = .{ .click = i };
            } else if (moved and hit.hovered) event = .{ .hover = i };
            const hint = if (entry.key) |key| w.keys.hint(key) else "";
            c.addA11y(btn.index, if (branch) .menu_button else .button, entry.title, if (branch) "展开子菜单" else hint, active, true);
            const label = ui.div(c).row().w(0).grow().clip();
            v.text(c, entry.title, 13, if (active) v.accent else v.ink);
            label.end();
            if (branch) {
                ui.icon(c, if (open_left) "chevron.left" else "chevron.right", .{ .size = 11, .color = if (active) v.accent else v.muted });
            } else if (entry.value) |value| {
                if (entry.checked) ui.icon(c, "checkmark", .{ .size = 12, .color = v.accent });
                if (self.width >= 230) {
                    const compact = if (entry.format != null and value.len > 18) c.print("{s}…{s}", .{ value[0..9], value[value.len - 7 ..] }) else value;
                    v.mono(c, compact, 11, v.muted);
                }
            } else if (self.width >= 240 and hint.len != 0) v.mono(c, hint, 11, v.faint);
        }
        return event;
    }
};

pub fn popup(w: *W, c: *ui.Context, menu: *Menu, items: []const Item, address: ?u64) ?Item {
    const layer = ui.div(c).fixed().offset(0, 0).sizeFull().layer(8).occlude();
    defer layer.end();
    const outside = layer.clicked() or (!menu.opening and layer.interaction().right_clicked);
    const escape = keys.pressed(c, keys.binding(.back));
    if (outside or (escape and menu.child == null)) {
        w.menu = null;
        c.changed = true;
        return null;
    }
    const layout = Layout.init(c, menu.point);
    var root = layout.panel(menu.point.y, items.len, false);
    var reveal = menu.opening;
    const previous = menu.last_mouse;
    const mouse = c.input.mouse;
    const moved = !menu.opening and !std.meta.eql(previous, mouse);
    menu.last_mouse = mouse;
    menu.opening = false;
    menu.cursor = @min(menu.cursor, items.len - 1);
    if (items[menu.cursor].children.len == 0) menu.child = null;
    if (escape or pressed(c, .left)) {
        menu.child = null;
        reveal = true;
    } else {
        const active = if (menu.child != null) items[menu.cursor].children else items;
        const cursor = if (menu.child != null) &menu.child.? else &menu.cursor;
        cursor.* = @min(cursor.*, active.len - 1);
        if (move(c, cursor, active.len, layout.max_height)) reveal = true;
        const enter = pressed(c, .enter);
        if (enter or pressed(c, .right)) {
            const selected = active[cursor.*];
            if (selected.children.len != 0) {
                menu.child = 0;
                reveal = true;
            } else if (enter) return selected;
        }
        // 快捷键在子菜单收起时也有效。
        for (items) |entry| {
            if (shortcut(w, c, entry)) return entry;
            for (entry.children) |child| if (shortcut(w, c, child)) return child;
        }
    }

    const left = !layout.compact and layout.child_x < layout.x;
    if (!layout.compact or menu.child == null) {
        const event = root.draw(w, c, items, menu.cursor, address, null, reveal and menu.child == null, moved and !reveal, left);
        switch (event) {
            .click => |i| {
                if (items[i].children.len == 0) return items[i];
                menu.cursor = i;
                menu.child = 0;
                reveal = true;
                c.changed = true;
            },
            .hover => |i| {
                // 横穿相邻行进入子菜单时，保持原分支。
                const toward = if (left) mouse.x < previous.x else mouse.x > previous.x;
                const crossing = menu.child != null and toward and @abs(mouse.x - previous.x) > @abs(mouse.y - previous.y);
                if (!crossing and (menu.cursor != i or menu.child == null and items[i].children.len != 0 and !layout.compact)) {
                    menu.cursor = i;
                    menu.child = if (!layout.compact and items[i].children.len != 0) 0 else null;
                    reveal = menu.child != null;
                    c.changed = true;
                }
            },
            .back, .none => {},
        }
    }
    if (menu.child) |cursor| {
        const parent = items[menu.cursor];
        const y = if (layout.compact) root.y else root.y + pixels(menu.cursor) - root.scroll;
        var child = layout.panel(y, parent.children.len, true);
        switch (child.draw(w, c, parent.children, cursor, null, parent.title, reveal, moved and !reveal, false)) {
            .click => |i| return parent.children[i],
            .hover => |i| if (cursor != i) {
                menu.child = i;
                c.changed = true;
            },
            .back => {
                menu.child = null;
                c.changed = true;
            },
            .none => {},
        }
    }
    return null;
}
