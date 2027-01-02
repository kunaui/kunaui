const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const v = @import("style.zig");
const Index = @import("il2cpp_symbols.zig").Index;
const Method = @import("il2cpp_symbols.zig").Method;
const type_ui = @import("il2cpp_type_ui.zig");
const C = ui.Context;

// 在绘制前替换索引，旧名称不会在同一帧失效。
pub fn sync(w: *W) void {
    const s = &w.il2cpp;
    const index = &w.book.managed;
    if ((s.metadata == null and index.methods.len == 0) or w.database != null or w.inventory == null) return;
    const page = w.cached(.object) orelse return;
    const stale = index.methods.len != 0 and index.generation != page.generation;
    if (!stale and (s.metadata == null or s.links.generation == page.generation)) return;
    var next: Index = .{};
    if (s.metadata) |data| {
        s.links.sync(w, data);
        s.typed = if (page.object.?.il2cpp_runtime) |r| s.links.linked > 0 and r.matches(data) else false;
        if (!s.typed and @import("il2cpp_browser.zig").State.detected(w)) {
            s.structures.message = if (s.links.linked == 0) "未匹配方法，请更换同一构建的元数据。" else if (page.object.?.il2cpp_runtime == null) "缺少原生类型或字段偏移表，未添加结构体。" else "类型表不匹配，未添加结构体。";
            if (s.links.linked == 0 or (page.object.?.il2cpp_runtime != null and index.methods.len != 0)) return;
        }
        if (s.links.linked != 0) next = Index.collect(w.engine.gpa, data, s.links.linked, page.generation, s.context(w)) catch blk: {
            s.links.message = "符号名称无效或超出容量";
            break :blk .{};
        };
    } else if (stale) {
        // 旧库补建对象索引后保留已保存的方法名。
        next = Index.restore(w.engine.gpa, index.images, page.object.?.il2cpp orelse &.{}, page.generation) catch .{};
    }
    if (index.methods.len == 0 and next.methods.len == 0) return;
    if (!stale and same(index.images, next.images)) {
        next.deinit();
        return;
    }
    s.symbols.reset();
    index.deinit();
    index.* = next;
    if (w.pages.store) |store| store.symbols = null;
    w.book.revision +%= 1;
    w.book.dirty = true;
    w.recovery.changed();
    w.saved = false;
    w.find.pages = null;
    w.filter();
    if (w.current.symbol) |i| w.highlight = std.mem.findScalar(usize, w.matches.items, i) orelse 0;
    w.output.add(w, false, "IL2CPP · {d} 个方法 · {d} 个原生地址", .{ index.methods.len, index.ranges.count() });
}

fn same(lhs: []const @import("il2cpp_symbols.zig").Image, rhs: @TypeOf(lhs)) bool {
    if (lhs.len != rhs.len) return false;
    for (lhs, rhs) |x, y| {
        if (!std.mem.eql(u8, x.image, y.image) or x.names.len != y.names.len) return false;
        if (x.details != null or y.details != null) {
            if (x.details == null or y.details == null or !x.details.?.eql(y.details.?)) return false;
        }
        for (x.names, y.names) |l, r| if (!std.mem.eql(u8, l, r)) return false;
    }
    return true;
}

pub fn badge(w: *W, c: *C, available: f32) void {
    const address = w.current.address;
    const rows = w.book.managed.at(address);
    if (rows.len == 0) {
        if (available > 520) @import("vtables.zig").methodBadge(w, c);
        return;
    }
    const tag = ui.div(c).row().h(24).px(7).rounded(6).itemsCenter().control().bg(v.mint.alpha(0.1)).hover(v.hover).tooltip(rows[0].name, .{});
    defer tag.end();
    v.text(c, if (rows.len == 1) "IL2CPP" else c.print("共享 ×{d}", .{rows.len}), 12, v.mint);
    if (tag.clicked()) {
        w.openDialog(.il2cpp);
        if (w.dialog == .il2cpp) w.il2cpp.symbols.show(w, address);
    }
}

pub fn tooltip(w: *const W, c: *C, address: u64, original: []const u8) []const u8 {
    const rows = w.book.managed.at(address);
    if (rows.len == 0) return original;
    return c.print("{s}  ·  {s}  ·  {d} 个方法\n{s}", .{ rows[0].image, original, rows.len, rows[0].name });
}

pub const State = struct {
    visible: bool = false,
    field_view: bool = false,
    address: ?u64 = null,
    query: ui.TextBuffer = .{},
    hits: std.ArrayList(u32) = .empty,
    cursor: usize = 0,
    reveal: bool = false,

    pub fn deinit(s: *State, a: std.mem.Allocator) void {
        s.query.deinit();
        s.hits.deinit(a);
    }

    fn reset(s: *State) void {
        s.visible = false;
        s.field_view = false;
        s.query.clear();
        s.hits.clearRetainingCapacity();
        s.cursor = 0;
    }

    pub fn show(s: *State, w: *W, addr: ?u64) void {
        s.reset();
        s.visible = true;
        s.address = addr;
        s.query.focus();
        s.filter(w);
    }

    fn rows(s: *const State, w: *const W) []const Method {
        return if (s.address) |addr| w.book.managed.at(addr) else w.book.managed.methods;
    }

    fn filter(s: *State, w: *W) void {
        const query = std.mem.trim(u8, s.query.text(), " \t");
        const va = std.fmt.parseInt(u64, if (std.ascii.startsWithIgnoreCase(query, "0x")) query[2..] else query, 16) catch null;
        s.hits.clearRetainingCapacity();
        for (s.rows(w), 0..) |m, i| {
            if (query.len != 0 and m.address != va and m.token != va and std.ascii.findIgnoreCase(m.name, query) == null and std.ascii.findIgnoreCase(m.image, query) == null and std.ascii.findIgnoreCase(m.signature, query) == null) continue;
            s.hits.append(w.engine.gpa, @intCast(i)) catch @panic("OOM");
        }
        s.cursor = 0;
        s.reveal = true;
    }

    pub fn view(s: *State, w: *W, c: *C) void {
        const compact = c.size.w < 680;
        const index = &w.book.managed;
        const header = ui.div(c).row().wFull().itemsCenter().gap(6);
        if (s.address) |addr| {
            if (v.button(c, "", "全部符号", "", false)) s.show(w, null);
            v.mono(c, c.print("0x{x}", .{addr}), 13, v.mint);
        } else {
            v.text(c, c.print("{d} 方法 · {d} 地址", .{ index.methods.len, index.ranges.count() }), 13, v.mint);
        }
        v.space(c);
        if (v.button(c, "", if (w.il2cpp.metadata != null) "元数据" else "载入元数据", "", false)) {
            s.visible = false;
            if (w.il2cpp.metadata == null) w.input.focus() else w.il2cpp.query.focus();
        }
        header.end();
        if (s.field_view) {
            const method = s.rows(w)[s.hits.items[s.cursor]];
            const strip = ui.div(c).row().wFull().itemsCenter().gap(10);
            if (v.button(c, "", "返回方法", "", false)) {
                s.field_view = false;
                s.reveal = true;
            }
            v.text(c, method.name, 13, v.ink);
            strip.end();
            if (method.signature.len != 0) type_ui.signature(c, method.signature);
            type_ui.fields(c, method);
            v.text(c, "点击字段复制 · 静态与实例偏移分别计算", 12, v.muted);
            return;
        }
        const search = ui.div(c).row().wFull().itemsCenter().gap(8);
        const box = ui.div(c).row().w(0).grow();
        const input = ui.textField(c, &s.query, .{ .width = .fill, .placeholder = "方法、映像、地址或编号", .size = 13 });
        box.end();
        if (input.changed) s.filter(w);
        v.text(c, c.print("{d} 项", .{s.hits.items.len}), 12, v.muted);
        search.end();
        if (s.hits.items.len == 0) return v.text(c, "没有匹配的符号", 14, v.muted);
        const all = s.rows(w);
        const last = s.hits.items.len - 1;
        if (c.input.key) |key| switch (key) {
            .down, .up, .page_down, .page_up => {
                s.cursor = switch (key) {
                    .down => @min(last, s.cursor + 1),
                    .up => s.cursor -| 1,
                    .page_down => @min(last, s.cursor + 7),
                    else => s.cursor -| 7,
                };
                c.input.key = null;
                s.reveal = true;
                c.changed = true;
            },
            else => {},
        };
        const body = ui.div(c).column().wFull().grow().clip().rounded(8).bg(v.bg);
        const height: f32 = 54;
        const y = @as(f32, @floatFromInt(s.cursor)) * height;
        var items = ui.list(c, .{ .count = last + 1, .row_height = height, .scroll_to = if (s.reveal) @max(0, y - 108) else null });
        s.reveal = false;
        var jump = input.submitted;
        while (items.next()) |i| {
            const m = all[s.hits.items[i]];
            ui.keyInt(c, i);
            const row = ui.div(c).column().wFull().h(height).px(10).justifyCenter().gap(4).rounded(6).bg(if (i == s.cursor) v.selected else v.bg).hover(v.hover).control().tooltip(m.name, .{});
            defer row.end();
            ui.text(c, m.name, .{ .size = 13, .weight = .medium, .color = v.ink, .mono = true, .truncate = .ellipsis });
            const info = ui.div(c).row().wFull().gap(10).itemsCenter();
            v.mono(c, c.print("0x{x}", .{m.address}), 12, v.mint);
            if (!compact) v.mono(c, c.print("0x{x:0>8}", .{m.token}), 12, v.muted);
            ui.text(c, m.image, .{ .size = 12, .color = v.muted, .truncate = .ellipsis });
            info.end();
            if (row.clicked()) {
                s.cursor = i;
                c.focusId(0);
                jump = c.input.click_count == 2;
            }
        }
        items.end();
        body.end();
        const m = all[s.hits.items[s.cursor]];
        if (m.signature.len != 0) type_ui.signature(c, m.signature);
        if (w.il2cpp.links.message.len > 0) v.text(c, w.il2cpp.links.message, 12, v.gold);
        const footer = ui.div(c).row().wFull().gap(6).itemsCenter();
        defer footer.end();
        if (v.button(c, "", "跳转", if (compact) "" else "Enter", true) or jump or c.input.key == .enter) {
            c.input.key = null;
            return w.il2cpp.links.visit(w, c, .assembly, m.address);
        }
        if (v.button(c, "", "复制名称", "", false)) c.clipboard.write(c.clipboard.ctx, m.name);
        const count = index.at(m.address).len;
        if (count > 1 and s.address == null and v.button(c, "", c.print("同址 {d}", .{count}), "", false)) s.show(w, m.address);
        if (m.fields.len > 0 and v.button(c, "", if (compact) "字段" else c.print("字段 {d}", .{m.fields.len}), "", false)) {
            s.field_view = true;
            c.focusId(0);
        }
    }
};
