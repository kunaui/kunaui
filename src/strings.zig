const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const kuna = @import("kuna.zig");
const v = @import("style.zig");

fn byAddress(addr: u64, item: kuna.StringEntry) std.math.Order {
    return std.math.order(addr, item.address);
}

// 引擎按地址、编码排列，重复地址优先取第一个窄字符条目。
pub fn lookup(page: *const kuna.Snapshot, addr: u64) ?kuna.StringEntry {
    const i = std.sort.lowerBound(kuna.StringEntry, page.strings, addr, byAddress);
    return if (i < page.strings.len and page.strings[i].address == addr) page.strings[i] else null;
}

pub fn known(w: *const W, addr: u64) bool {
    return lookup(w.cached(.strings) orelse return false, addr) != null;
}

// 各视图各借用一份快照头。引用切片随字符串页释放，无须逐地址写入数据库。
pub fn indexed(w: *const W, addr: u64, slot: enum { foreground, dock, peer }) ?*kuna.Snapshot {
    const page = w.pages.get(.{ .kind = .strings, .address = 0 }) orelse return null;
    const item = blk: {
        if (w.string_cursor < w.results.items.len) {
            const selected = page.strings[w.results.items[w.string_cursor]];
            if (selected.address == addr) break :blk selected;
        }
        break :blk lookup(page, addr) orelse return null;
    };
    const refs = item.xrefs orelse return null;
    const view_ptr = &page.string_views[@backingInt(slot)];
    const request: kuna.Request = .{ .path = page.request.path, .kind = .references, .address = addr, .stamp = page.request.stamp, .slice = page.request.slice };
    const result = if (view_ptr.*) |snap| blk: {
        snap.request = request;
        if (snap.references.ptr == refs.ptr and snap.references.len == refs.len) return snap;
        break :blk snap;
    } else blk: {
        const snap = page.arena.allocator().create(kuna.Snapshot) catch @panic("OOM");
        snap.* = .{ .arena = .init(w.engine.gpa), .request = request };
        view_ptr.* = snap;
        break :blk snap;
    };
    // 只有独立引用页需要测量横向滚动范围。
    if (slot == .foreground) result.setReferences(refs) else result.references = refs;
    return result;
}

// 合并视图按原生地址排序。数据库只写入原始字符串页，托管文本随类型库保存。
pub fn syncManaged(w: *W) void {
    const lib = &w.types.managed;
    if (w.inventory == null or w.database != null) return;
    const page = w.cached(.strings) orelse return;
    if (lib.strings_generation == page.generation) return;
    lib.strings_generation = page.generation;
    var count: usize = 0;
    for (lib.data.usages) |usage| if (usage.literal != null) {
        count += 1;
    };
    if (count == 0 and page.native_strings == null) return;
    const native = page.native_strings orelse page.strings;
    page.native_strings = native;
    const a = w.engine.gpa;
    a.free(lib.merged);
    lib.merged = a.alloc(kuna.StringEntry, native.len + count) catch @panic("OOM");
    var i: usize = 0;
    var n: usize = 0;
    for (lib.data.usages) |usage| {
        if (usage.literal == null) continue;
        while (i < native.len and native[i].address < usage.address) : (i += 1) {
            lib.merged[n] = native[i];
            n += 1;
        }
        lib.merged[n] = .{ .address = usage.address, .encoding = "IL2CPP", .section = "global-metadata.dat", .text = usage.text };
        n += 1;
    }
    @memcpy(lib.merged[n..], native[i..]);
    page.strings = lib.merged;
    const cursor = w.string_cursor;
    filter(w);
    w.string_cursor = @min(cursor, w.results.items.len -| 1);
    w.find.pages = null;
    w.find.hits.clearRetainingCapacity();
}

pub fn literalLinks(w: *W, c: *ui.Context, index: usize) void {
    if (!w.il2cpp.typed or w.il2cpp.structures.job != null or w.il2cpp.structures.message.len != 0) return;
    const lib = &w.types.managed;
    const address = lib.literals.get(@intCast(index)) orelse return;
    const row = ui.div(c).row().wFull().gap(8).itemsCenter();
    defer row.end();
    v.text(c, "原生槽", 12, v.muted);
    if (v.button(c, "", c.print("0x{x}", .{address}), "", false)) {
        if (w.offline and !w.pages.contains(.{ .kind = .hex, .address = address })) {
            w.il2cpp.links.message = "离线 · 目标未缓存";
            return;
        }
        w.dismiss(c);
        @import("globals.zig").bytes(w, address);
    } else if (v.button(c, "", "引用", "", false)) w.il2cpp.links.visit(w, c, .references, address);
}

pub fn filter(w: *W) void {
    w.results.clearRetainingCapacity();
    w.string_cursor = 0;
    w.reveal_string = true;
    const snap = w.cached(.strings) orelse return;
    const q = w.search.text();
    for (snap.strings, 0..) |item, i| {
        if (q.len > 0 and std.ascii.findIgnoreCase(item.text, q) == null) continue;
        w.results.append(w.engine.gpa, i) catch @panic("OOM");
    }
}

pub fn view(w: *W, c: *ui.Context, page: *const kuna.Snapshot) void {
    const compact = c.size.w < 740;
    const box = ui.div(c).column().wFull().grow().clip();
    defer box.end();
    {
        const bar = ui.div(c).row().wFull().h(60).px(14).itemsCenter().gap(10);
        defer bar.end();
        ui.icon(c, "magnifyingglass", .{ .color = v.muted });
        const field = ui.div(c).row().grow();
        const event = ui.textField(c, &w.search, .{ .placeholder = "搜索字符串", .width = .fill, .select_all_on_focus = true });
        field.end();
        if (event.changed) filter(w);
        if (w.search.text().len > 0 and v.tool(c, "xmark", "清除搜索", true)) {
            w.search.clear();
            filter(w);
            w.search.focus();
        }
        v.mono(c, c.print("{d} / {d}", .{ w.results.items.len, page.strings.len }), 12, v.mint);
        if (!compact) v.keycap(c, w.keys.hint(.filter));
        if (event.submitted and w.results.items.len != 0) {
            c.focusId(0);
            w.reveal_string = true;
        }
    }
    v.rule(c);
    if (w.results.items.len == 0) {
        const empty = ui.div(c).column().grow().wFull().center();
        defer empty.end();
        v.text(c, if (page.strings.len == 0) "未提取到字符串" else "没有匹配的字符串", 14, v.muted);
        return;
    }
    const selected = page.strings[w.results.items[w.string_cursor]];
    {
        const detail = ui.div(c).column().wFull().bg(v.panel).p(13).gap(8);
        defer detail.end();
        {
            const actions = ui.div(c).row().wFull().itemsCenter().gap(9);
            defer actions.end();
            v.mono(c, c.print("0x{x}", .{selected.address}), 13, v.mint);
            if (!compact) {
                v.mono(c, selected.encoding, 12, v.purple);
                if (selected.section) |section| v.text(c, section, 12, v.muted);
            }
            v.space(c);
            if (v.tool(c, "doc.on.doc", "复制字符串", true)) c.clipboard.write(c.clipboard.ctx, selected.text);
            if (v.button(c, "arrow.triangle.branch", "引用", w.keys.hint(.refs), false)) {
                c.focusId(0);
                w.stringRefs();
                return;
            }
        }
        const content = ui.div(c).column().wFull().maxH(76).scrollY();
        ui.text(c, selected.text, .{ .mono = true, .size = 14, .color = v.ink, .wrap = true });
        content.end();
        if (selected.functions.len > 0) {
            ui.keyInt(c, selected.address);
            const callers = ui.div(c).column().wFull().h(@min(68, @as(f32, @floatFromInt(selected.functions.len)) * 26)).clip();
            defer callers.end();
            var list = ui.list(c, .{ .count = selected.functions.len, .row_height = 26 });
            defer list.end();
            while (list.next()) |index| {
                const f = selected.functions[index];
                ui.keyInt(c, f.address);
                const line = ui.div(c).row().wFull().h(26).gap(8).itemsCenter().rounded(5).hover(v.hover).control();
                defer line.end();
                ui.icon(c, "arrow.right", .{ .size = 13, .color = v.blue });
                v.text(c, w.book.name(f), 13, v.blue);
                v.mono(c, c.print("0x{x}", .{f.address}), 12, v.muted);
                if (line.clicked()) {
                    c.focusId(0);
                    w.jumpAddress(f.address);
                    return;
                }
            }
        }
    }
    v.rule(c);
    const body = ui.div(c).column().grow().wFull().clip();
    defer body.end();
    const target = @as(f32, @floatFromInt(w.string_cursor)) * 34;
    const height = if (body.interaction().rect) |rect| rect.h else 0;
    var rows = ui.list(c, .{ .count = w.results.items.len, .row_height = 34, .scroll_to = if (w.reveal_string) @max(0, target - height * 0.45) else null });
    defer rows.end();
    w.reveal_string = false;
    while (rows.next()) |i| {
        const item = page.strings[w.results.items[i]];
        const active = i == w.string_cursor;
        ui.keyInt(c, w.results.items[i]);
        const row = ui.div(c).row().wFull().h(34).px(13).itemsCenter().gap(10).bg(if (active) v.selected else v.bg).hover(if (active) v.selected else v.hover).control();
        defer row.end();
        const addr = ui.div(c).row().w(if (compact) 96 else 148).clip();
        v.mono(c, c.print("0x{x}", .{item.address}), 12, if (active) v.mint else v.muted);
        addr.end();
        if (!compact) {
            const encoding = ui.div(c).row().w(61);
            v.mono(c, item.encoding, 11, v.purple);
            encoding.end();
        }
        const cell = ui.div(c).row().grow().clip();
        const text = singleLine(c, item.text);
        const q = w.search.text();
        var highlight: [1]ui.Span = undefined;
        var spans: []const ui.Span = &.{};
        if (q.len != 0) {
            if (std.ascii.findIgnoreCase(text, q)) |start| {
                highlight[0] = .{ .start = @intCast(start), .end = @intCast(start + q.len), .color = v.gold, .background = v.gold.alpha(0.14) };
                spans = &highlight;
            }
        }
        ui.richText(c, text, spans, .{ .mono = true, .size = 13, .color = v.ink, .truncate = .ellipsis });
        cell.end();
        if (item.xrefs_count != 0) v.text(c, c.print("{d} 处引用", .{item.xrefs_count}), 12, v.blue);
        const secondary = @import("context_menu.zig").open(w, c, row, .strings, i);
        if (row.clicked() or secondary) {
            c.focusId(0);
            w.string_cursor = i;
            if (!secondary and c.input.click_count == 2) w.stringRefs();
        }
    }
}

fn singleLine(c: *ui.Context, text: []const u8) []const u8 {
    if (std.mem.findAny(u8, text, "\r\n\t") == null) return text;
    const clean = c.alloc().dupe(u8, text) catch return text;
    for (clean) |*ch| {
        if (std.ascii.isWhitespace(ch.*)) ch.* = ' ';
    }
    return clean;
}
