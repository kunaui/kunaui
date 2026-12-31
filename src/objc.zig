const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const C = ui.Context;
const kuna = @import("kuna.zig");
const commands = @import("commands.zig");
const v = @import("style.zig");
const Class = kuna.ObjcClass;
const Method = kuna.ObjcMethod;
const Key = std.meta.Child(@FieldType(@FieldType(C, "input"), "key"));
const signature = "{s}[{s} {s}]";

fn sign(m: Method) []const u8 {
    return if (m.class_method) "+" else "-";
}

// 标签和映射由快照持有。共用 IMP 的方法只在函数列表中采用第一个名称。
pub fn index(a: std.mem.Allocator, labels: *std.AutoHashMapUnmanaged(u64, []const u8), classes: []const Class) !void {
    var total: usize = 0;
    for (classes) |class| total += class.methods.len;
    try labels.ensureTotalCapacity(a, @intCast(total));
    for (classes) |class| {
        for (class.methods) |m| {
            const entry = labels.getOrPutAssumeCapacity(m.imp);
            if (!entry.found_existing) entry.value_ptr.* = try std.fmt.allocPrint(a, signature, .{ sign(m), class.name, m.selector });
        }
    }
}

const Query = struct {
    owner: []const u8 = "",
    text: []const u8,
    kind: ?bool = null,
    address: ?u64 = null,

    fn parse(raw: []const u8) Query {
        var q = Query{ .text = std.mem.trim(u8, raw, " \t") };
        if (q.text.len != 0 and (q.text[0] == '+' or q.text[0] == '-')) {
            q.kind = q.text[0] == '+';
            q.text = q.text[1..];
        }
        q.text = std.mem.trim(u8, q.text, " \t[]");
        if (std.mem.findAny(u8, q.text, " \t")) |sep| {
            q.owner = q.text[0..sep];
            q.text = std.mem.trimStart(u8, q.text[sep..], " \t");
        }
        const digits = if (std.ascii.startsWithIgnoreCase(q.text, "0x")) q.text[2..] else q.text;
        q.address = std.fmt.parseInt(u64, digits, 16) catch null;
        return q;
    }

    fn contains(value: []const u8, term: []const u8) bool {
        return term.len == 0 or std.ascii.findIgnoreCase(value, term) != null;
    }
};

// 整个类匹配时直接索引原列表，仅为筛选后的方法保存行号。
const Group = struct {
    class: u32,
    start: ?u32,
    count: u32,
};

const Scroll = struct {
    height: f32 = 0,
    reveal: bool = true,

    fn target(s: *Scroll, h: f32, row: usize) ?f32 {
        if (!s.reveal and s.height == h) return null;
        s.height = h;
        s.reveal = h == 0;
        return @max(0, @as(f32, @floatFromInt(row)) * 48 - (h - 48) / 2);
    }
};

pub const State = struct {
    groups: std.ArrayList(Group) = .empty,
    matches: std.ArrayList(u32) = .empty,
    cursor: usize = 0,
    method: usize = 0,
    total: usize = 0,
    left: Scroll = .{},
    right: Scroll = .{},
    ready: bool = false,
    pending: ?u64 = null,
    message: ?[]const u8 = null,

    pub fn deinit(s: *State, a: std.mem.Allocator) void {
        s.groups.deinit(a);
        s.matches.deinit(a);
    }

    fn select(s: *State, row: usize) void {
        s.cursor = row;
        s.method = 0;
        s.left.reveal = true;
        s.right.reveal = true;
        s.message = null;
    }

    fn group(s: *const State) Group {
        return s.groups.items[s.cursor];
    }

    fn at(s: *const State, classes: []const Class, row: usize) Method {
        const g = s.group();
        const i = if (g.start) |start| s.matches.items[start + row] else row;
        return classes[g.class].methods[i];
    }

    fn locate(s: *State, classes: []const Class, address: u64) bool {
        if (address == 0) return false;
        for (classes, 0..) |class, i| {
            if (class.address == address) {
                s.select(i);
                return true;
            }
            for (class.methods, 0..) |m, j| {
                if (m.imp != address and m.selector_va != address) continue;
                s.select(i);
                s.method = j;
                return true;
            }
        }
        return false;
    }

    fn filter(s: *State, w: *W, classes: []const Class) void {
        const a = w.engine.gpa;
        const q = Query.parse(w.input.text());
        s.select(0);
        s.total = 0;
        s.groups.clearRetainingCapacity();
        s.matches.clearRetainingCapacity();
        s.groups.ensureTotalCapacity(a, classes.len) catch @panic("OOM");
        for (classes, 0..) |class, i| {
            if (!Query.contains(class.name, q.owner)) continue;
            const all = q.address == class.address or (q.owner.len == 0 and Query.contains(class.name, q.text));
            var g = Group{ .class = @intCast(i), .start = null, .count = @intCast(class.methods.len) };
            if (!all or q.kind != null) {
                const start = s.matches.items.len;
                for (class.methods, 0..) |m, j| {
                    if (q.kind != null and q.kind != m.class_method) continue;
                    if (!all and q.address != m.imp and q.address != m.selector_va and !Query.contains(m.selector, q.text)) continue;
                    s.matches.append(a, @intCast(j)) catch @panic("OOM");
                }
                if (s.matches.items.len == start) continue;
                g.start = @intCast(start);
                g.count = @intCast(s.matches.items.len - start);
            }
            s.total += g.count;
            s.groups.appendAssumeCapacity(g);
        }
        if (!s.ready and w.input.text().len == 0) {
            if (!s.locate(classes, s.pending orelse 0) and s.pending != w.current.address) _ = s.locate(classes, w.current.address);
        }
        s.ready = true;
    }
};

pub fn open(w: *W) void {
    const s = &w.objc;
    s.* = .{ .groups = s.groups, .matches = s.matches };
    if (w.current.kind == .object) {
        if (w.page() == null) return;
        if (w.explorer.selected(w)) |item| s.pending = item.address;
    } else if (@import("assembly.zig").selected(w)) |operand| {
        if (!operand.negative) s.pending = operand.value;
    } else s.pending = w.panels.byte orelse w.selected_address;
}

fn visit(w: *W, c: *C, kind: kuna.Kind, address: u64) void {
    if (w.offline and !w.pages.contains(.{ .kind = kind, .address = address }) and
        !(kind == .references and @import("strings.zig").indexed(w, address, .foreground) != null))
    {
        w.objc.message = "离线 · 目标未缓存";
        c.changed = true;
        return;
    }
    w.dismiss(c);
    // IMP 本身就是函数入口，不能按剥离符号后推测的函数范围回退到前一个入口。
    var symbol: ?usize = null;
    if (kind != .references) {
        for (w.functions(), 0..) |f, i| {
            if (f.address != address) continue;
            symbol = i;
            break;
        }
    }
    w.navigate(.{ .address = address, .kind = kind, .symbol = symbol });
}

fn copy(w: *W, c: *C, class: Class, m: Method) void {
    c.clipboard.write(c.clipboard.ctx, c.print(signature, .{ sign(m), class.name, m.selector }));
    w.objc.message = "已复制方法名";
    c.changed = true;
}

fn key(c: *C, comptime k: Key) bool {
    if (!c.shortcut(.{ .key = @field(ui.Shortcut, @tagName(k)) }) and c.input.key != k) return false;
    c.input.key = null;
    c.changed = true;
    return true;
}

fn keyboard(w: *W, c: *C, classes: []const Class, submitted: bool) void {
    const s = &w.objc;
    const typing = c.focus != 0 and c.focus == w.input.last_id;
    if (!typing) {
        if (key(c, .left) and s.cursor > 0) s.select(s.cursor - 1);
        if (key(c, .right) and s.cursor + 1 < s.groups.items.len) s.select(s.cursor + 1);
        if (commands.pressed(c, w.keys.get(.filter))) w.input.focus();
    }
    const g = s.group();
    if (g.count == 0) return;
    const last = g.count - 1;
    const old = s.method;
    if (key(c, .up)) s.method -|= 1;
    if (key(c, .down)) s.method = @min(last, s.method + 1);
    if (!typing) {
        if (key(c, .home)) s.method = 0;
        if (key(c, .end)) s.method = last;
    }
    if (old != s.method) {
        s.message = null;
        s.right.reveal = true;
    }
    const m = s.at(classes, s.method);
    if (submitted or key(c, .enter)) return visit(w, c, .assembly, m.imp);
    if (commands.pressed(c, w.keys.get(.pseudo))) return visit(w, c, .pseudocode, m.imp);
    if (typing) return;
    if (commands.pressed(c, w.keys.get(.refs))) return visit(w, c, .references, m.imp);
    if (commands.pressed(c, w.keys.get(.copy))) copy(w, c, classes[g.class], m);
}

fn text(c: *C, value: []const u8, color: ui.Color, size: f32) void {
    ui.text(c, value, .{ .mono = true, .size = size, .color = color, .truncate = .ellipsis });
}

fn button(c: *C, title: []const u8, tip: []const u8, color: ui.Color) bool {
    ui.key(c, title);
    const box = ui.div(c).row().h(28).px(8).center().rounded(6).bg(v.elevated).hover(v.hover).control().tooltip(tip, .{});
    defer box.end();
    v.text(c, title, 12, color);
    return box.clicked();
}

fn classList(w: *W, c: *C, classes: []const Class, small: bool) void {
    const s = &w.objc;
    const pane = ui.div(c).column().bg(v.bg).rounded(8).clip();
    const body = if (small) pane.wFull().h(if (c.size.h < 560) 48 else 96) else pane.w(240).hFull();
    defer body.end();
    const h = if (body.interaction().rect) |r| r.h else 0;
    var rows = ui.list(c, .{ .row_height = 48, .count = s.groups.items.len, .scroll_to = s.left.target(h, s.cursor) });
    defer rows.end();
    while (rows.next()) |i| {
        const g = s.groups.items[i];
        const class = classes[g.class];
        const active = i == s.cursor;
        ui.keyInt(c, g.class);
        const row = ui.div(c).column().wFull().h(48).px(10).py(5).gap(2).bg(if (active) v.selected else v.bg).hover(v.hover).control().tooltip(class.name, .{});
        defer row.end();
        text(c, class.name, if (active) v.mint else v.ink, 14);
        const meta = ui.div(c).row().wFull().gap(6).itemsCenter();
        defer meta.end();
        v.mono(c, c.print("0x{x}", .{class.address}), 12, v.muted);
        if (std.mem.endsWith(u8, class.name, ")")) v.text(c, "分类", 11, v.gold);
        v.space(c);
        v.text(c, c.print("{d} 方法", .{g.count}), 12, v.muted);
        if (row.clicked()) {
            c.focusId(0);
            s.select(i);
            s.left.reveal = false;
            c.changed = true;
        }
    }
}

fn methodList(w: *W, c: *C, classes: []const Class, small: bool) void {
    const s = &w.objc;
    const g = s.group();
    const class = classes[g.class];
    const header = ui.div(c).row().wFull().h(30).gap(6).itemsCenter().clip();
    const title = ui.div(c).row().grow().w(0).clip();
    text(c, class.name, v.mint, 13);
    title.end();
    const refs = button(c, "类引用", c.print("查看元数据引用 · 0x{x}", .{class.address}), v.purple);
    if (g.count != 0 and v.tool(c, "doc.on.doc", w.keys.tip(c, "复制方法名", .copy), true)) copy(w, c, class, s.at(classes, s.method));
    header.end();
    if (refs) return visit(w, c, .references, class.address);
    if (g.count == 0) return empty(c, "此类没有本地方法");
    const body = ui.div(c).column().wFull().grow().h(48).clip().rounded(8).bg(v.bg);
    defer body.end();
    const h = if (body.interaction().rect) |r| r.h else 0;
    var rows = ui.list(c, .{ .row_height = 48, .count = g.count, .scroll_to = s.right.target(h, s.method) });
    defer rows.end();
    while (rows.next()) |i| {
        const m = s.at(classes, i);
        const active = i == s.method;
        const full = c.print(signature, .{ sign(m), class.name, m.selector });
        ui.keyInt(c, i);
        const row = ui.div(c).row().wFull().h(48).gap(8).px(10).itemsCenter().bg(if (active) v.selected else v.bg).hover(v.hover).control().tooltip(full, .{});
        defer row.end();
        text(c, sign(m), if (m.class_method) v.gold else v.blue, 17);
        const col = ui.div(c).column().grow().w(0).gap(2).clip();
        text(c, m.selector, if (active) v.mint else v.ink, 14);
        text(c, c.print("IMP  0x{x}", .{m.imp}), v.muted, 12);
        col.end();
        if (!small) v.text(c, if (m.class_method) "类方法" else "实例方法", 12, if (m.class_method) v.gold else v.blue);
        if (row.clicked()) {
            c.focusId(0);
            s.method = i;
            s.message = null;
            c.changed = true;
            if (c.input.click_count == 2) return visit(w, c, .assembly, m.imp);
        }
    }
}

fn empty(c: *C, title: []const u8) void {
    const box = ui.div(c).column().wFull().grow().center().gap(10).rounded(8).bg(v.bg);
    defer box.end();
    ui.icon(c, "list.bullet", .{ .size = 22, .color = v.mint });
    v.text(c, title, 13, v.muted);
}

pub fn view(w: *W, c: *C) void {
    const s = &w.objc;
    const found = if (w.cached(.object)) |page| page.object.?.objc else null;
    const classes = found orelse {
        if (w.offline) return empty(c, "离线 · 未缓存 Objective-C 索引");
        if (w.loading != null) return empty(c, "正在读取 Objective-C 元数据…");
        return empty(c, "无法读取文件结构");
    };
    if (classes.len == 0) return empty(c, "未识别到 Objective-C 类或分类");
    const small = c.size.w < 720;
    const top = ui.div(c).row().wFull().gap(8).itemsCenter();
    const field = ui.div(c).row().grow().w(0);
    const input = ui.textField(c, &w.input, .{ .width = .fill, .placeholder = "筛选类名、选择子或地址", .size = 13 });
    field.end();
    if (!s.ready or input.changed) s.filter(w, classes);
    if (w.input.text().len != 0 and v.tool(c, "xmark", "清除筛选", true)) {
        w.input.clear();
        s.filter(w, classes);
        c.focusId(0);
    }
    const count = c.print("{d} 类 · {d} 方法", .{ s.groups.items.len, s.total });
    v.text(c, if (small) s.message orelse count else count, 12, v.mint);
    top.end();
    if (s.groups.items.len == 0) return empty(c, "没有匹配的类或方法");
    keyboard(w, c, classes, input.submitted);
    if (w.dialog != .objc) return;
    const wrap = ui.div(c).wFull().grow().gap(10).clip();
    const panes = if (small) wrap.column() else wrap.row();
    classList(w, c, classes, small);
    const right = ui.div(c).column().grow().gap(6).clip();
    const detail = if (small) right.wFull() else right.w(0).hFull();
    methodList(w, c, classes, small);
    detail.end();
    panes.end();
    if (w.dialog != .objc or s.group().count == 0) return;
    const m = s.at(classes, s.method);
    const bottom = ui.div(c).row().wFull().itemsCenter().gap(6).clip();
    defer bottom.end();
    if (!small) {
        const info = ui.div(c).row().grow().w(0).clip();
        v.text(c, s.message orelse "← → 切换类    ↑ ↓ 选择方法    + / - 筛选方法类型", 12, v.muted);
        info.end();
    }
    if (m.selector_va != 0 and button(c, if (small) "SEL" else "选择子引用", c.print("查看选择子字符串引用 · 0x{x}", .{m.selector_va}), v.blue)) return visit(w, c, .references, m.selector_va);
    if (button(c, if (small) "引用" else "实现引用", w.keys.tip(c, "查看实现的交叉引用", .refs), v.purple)) return visit(w, c, .references, m.imp);
    if (button(c, "伪代码", w.keys.tip(c, "反编译实现", .pseudo), v.blue)) return visit(w, c, .pseudocode, m.imp);
    if (button(c, if (small) "反汇编" else "反汇编  Enter", "打开实现", v.mint)) return visit(w, c, .assembly, m.imp);
}
