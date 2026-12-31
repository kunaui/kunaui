const ui = @import("nanoui").ui;
const C = ui.Context;
const hex = ui.Color.hex;

const Palette = struct {
    bg: ui.Color,
    panel: ui.Color,
    elevated: ui.Color,
    border: ui.Color,
    hover: ui.Color,
    selected: ui.Color,
    ink: ui.Color,
    muted: ui.Color,
    faint: ui.Color,
    accent: ui.Color,
    mint: ui.Color,
    blue: ui.Color,
    purple: ui.Color,
    gold: ui.Color,
    red: ui.Color,
};

pub const night = Palette{
    .bg = hex(0x1b1b1d),
    .panel = hex(0x232325),
    .elevated = hex(0x2b2b2e),
    .border = hex(0x3f4044),
    .hover = hex(0x313236),
    .selected = hex(0x29384c),
    .ink = hex(0xf4f4f5),
    .muted = hex(0xc7c8cd),
    .faint = hex(0xaaadb6),
    .accent = hex(0x82baff),
    .mint = hex(0x7ddbbf),
    .blue = hex(0x98c5ff),
    .purple = hex(0xcbb0fa),
    .gold = hex(0xf4c582),
    .red = hex(0xff9d99),
};

pub const day = Palette{
    .bg = hex(0xffffff),
    .panel = hex(0xf5f5f6),
    .elevated = hex(0xececef),
    .border = hex(0xd6d6da),
    .hover = hex(0xe4e5e9),
    .selected = hex(0xdbeafa),
    .ink = hex(0x202124),
    .muted = hex(0x41444a),
    .faint = hex(0x565e69),
    .accent = hex(0x0053ad),
    .mint = hex(0x026350),
    .blue = hex(0x175aa0),
    .purple = hex(0x72409c),
    .gold = hex(0x794600),
    .red = hex(0xa02939),
};

// 每个窗口绘制前，从本帧的系统外观取色。
pub threadlocal var bg = night.bg;
pub threadlocal var panel = night.panel;
pub threadlocal var elevated = night.elevated;
pub threadlocal var border = night.border;
pub threadlocal var hover = night.hover;
pub threadlocal var selected = night.selected;
pub threadlocal var ink = night.ink;
pub threadlocal var muted = night.muted;
pub threadlocal var faint = night.faint;
pub threadlocal var accent = night.accent;
pub threadlocal var mint = night.mint;
pub threadlocal var blue = night.blue;
pub threadlocal var purple = night.purple;
pub threadlocal var gold = night.gold;
pub threadlocal var red = night.red;
pub threadlocal var dark = true;

pub fn apply(c: *C) void {
    dark = c.theme.dark;
    const p = if (dark) night else day;
    inline for (@typeInfo(Palette).@"struct".field_names) |name| @field(@This(), name) = @field(p, name);
    if (c.access.increase_contrast) {
        border = border.mix(ink, 0.52);
        muted = muted.mix(ink, 0.58);
        faint = faint.mix(ink, 0.60);
    }
    c.focus_ring = .{ .color = accent, .width = 2 };
    c.theme.background = bg;
    c.theme.surface = elevated;
    c.theme.surface_hover = hover;
    c.theme.text = ink;
    c.theme.muted = muted;
    c.theme.accent = accent;
    c.theme.accent_hover = accent.mix(ink, 0.16);
    c.theme.accent_text = bg;
    c.theme.border = border;
    c.theme.info = blue;
    c.theme.warning = gold;
    c.theme.danger = red;
    c.theme.danger_text = bg;
    c.theme.success = mint;
}

pub fn scrim(c: *const C, opacity: f32) ui.Color {
    if (c.access.reduce_transparency) return panel;
    return if (dark) bg.alpha(opacity) else ink.alpha(opacity * 0.42);
}

pub fn text(c: *C, s: []const u8, size: f32, color: ui.Color) void {
    ui.text(c, s, .{ .size = size, .color = color, .weight = .medium, .truncate = .ellipsis });
}

pub fn mono(c: *C, s: []const u8, size: f32, color: ui.Color) void {
    ui.text(c, s, .{ .size = size, .color = color, .mono = true });
}

pub fn space(c: *C) void {
    ui.div(c).grow().end();
}

pub fn rule(c: *C) void {
    ui.div(c).wFull().h(1).bg(border).end();
}

pub fn keycap(c: *C, value: []const u8) void {
    const key = ui.div(c).row().px(5).h(21).itemsCenter().rounded(4).bg(elevated);
    defer key.end();
    mono(c, value, 12, muted);
}

pub fn button(c: *C, icon: []const u8, label: []const u8, hint: []const u8, primary: bool) bool {
    return action(c, icon, label, hint, primary, false);
}

pub fn action(c: *C, icon: []const u8, label: []const u8, hint: []const u8, primary: bool, focusable: bool) bool {
    ui.key(c, label);
    const box = ui.div(c).row().h(if (primary or focusable) 36 else 32).px(12).gap(8).itemsCenter().rounded(6).bg(if (primary) accent else elevated).hover(if (primary) c.theme.accent_hover else hover).control();
    defer box.end();
    const fg = if (primary) bg else ink;
    if (icon.len > 0) ui.icon(c, icon, .{ .size = 16, .color = fg });
    ui.text(c, label, .{ .color = fg, .size = 13, .weight = .semibold });
    if (hint.len > 0) mono(c, hint, 11, if (primary) fg else muted);
    c.addA11y(box.index, .button, label, hint, false, true);
    return c.interact(box.index, .{ .focusable = focusable }).clicked;
}

pub fn tool(c: *C, icon: []const u8, label: []const u8, enabled: bool) bool {
    ui.key(c, label);
    const box = ui.div(c).size(30, 30).center().rounded(7).hover(if (enabled) hover else panel).control().tooltip(label, .{});
    defer box.end();
    ui.icon(c, icon, .{ .size = 16, .color = if (enabled) ink else faint.alpha(0.58) });
    c.addA11y(box.index, .button, label, "", false, enabled);
    return box.clicked() and enabled;
}

pub fn segment(c: *C, label: []const u8, active: bool) bool {
    ui.key(c, label);
    const item = ui.div(c).row().w(0).grow().h(27).center().rounded(4).bg(if (active) bg else elevated).hover(if (active) bg else hover).control();
    defer item.end();
    if (active) _ = item.shadowSm();
    text(c, label, 12, if (active) accent else muted);
    c.addA11y(item.index, .button, label, if (active) "已选择" else "", false, true);
    return item.clicked();
}

pub fn discardButton(c: *C, label: []const u8) bool {
    ui.key(c, label);
    const box = ui.div(c).row().h(32).px(10).itemsCenter().rounded(6).hover(red.alpha(0.12)).control();
    defer box.end();
    text(c, label, 13, red);
    c.addA11y(box.index, .button, label, "", false, true);
    return box.clicked();
}

const brand_icon = @embedFile("icons/kunaui.png");
pub const app_icon = if (@import("builtin").os.tag == .windows) @embedFile("icons/kunaui.ico") else brand_icon;

pub fn brand(c: *C) void {
    const mark = ui.div(c).row().itemsCenter().gap(6);
    defer mark.end();
    _ = ui.image(c, .{ .key = "kunaui-symbol", .source = .{ .encoded = brand_icon }, .box = .{ .w = 28, .h = 28 }, .radius = 0 });
    if (c.size.w >= 740) ui.text(c, "Kuna", .{ .size = 16, .weight = .bold, .color = ink });
}
