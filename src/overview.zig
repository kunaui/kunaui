const std = @import("std");
const ui = @import("nanoui").ui;
const v = @import("style.zig");
const kuna = @import("kuna.zig");
const commands = @import("commands.zig");
const Status = @import("review.zig").Status;
const W = @import("workspace.zig").Workspace;
const C = ui.Context;

const kinds = [_]kuna.Kind{ .assembly, .pseudocode, .graph, .references, .hex };
const labels = [_][]const u8{ "反汇编", "伪代码", "控制流图", "交叉引用", "十六进制" };
const Field = enum { source, database, digest };

pub const State = struct {
    pages: usize = 0,
    coverage: [kinds.len]usize = @splat(0),
    partial: usize = 0,
    review: std.EnumArray(Status, usize) = .initFill(0),
    aliases: usize = 0,
    comments: usize = 0,
    bookmarks: usize = 0,
    colored: usize = 0,
    copied: ?Field = null,
};

const Address = struct {
    functions: []const kuna.Function,
    value: u64,

    fn order(self: Address, idx: usize) std.math.Order {
        return std.math.order(self.value, self.functions[idx].address);
    }
};

// 只计函数入口，任意地址的字节页和引用页不增加覆盖率。
fn coverage(w: *W) void {
    const s = &w.overview;
    s.pages = w.pages.count();
    s.coverage = @splat(0);
    s.partial = 0;
    w.map.prepare(w);
    var it = w.pages.map.keyIterator();
    while (it.next()) |entry| {
        if (w.pages.resident(entry.*)) |p| s.partial += @intFromBool(p.truncated);
        const slot = std.mem.findScalar(kuna.Kind, &kinds, entry.kind) orelse continue;
        const key = Address{ .functions = w.functions(), .value = entry.address };
        const lo, const hi = std.sort.equalRange(usize, w.map.indices, key, Address.order);
        s.coverage[slot] += hi - lo;
    }
}

/// 按整个项目统计，不受侧栏筛选、折叠和排序影响。
pub fn open(w: *W) void {
    const s = &w.overview;
    s.* = .{};
    coverage(w);
    if (w.review.marks.len == 0) {
        s.review.set(.unreviewed, w.functions().len);
    } else {
        for (0..w.review.marks.len) |i| s.review.getPtr(w.review.at(i)).* += 1;
    }
    for (w.colors.marks) |mark| s.colored += @intFromBool(mark != '0');
    for (w.book.rows.items) |n| {
        s.aliases += @intFromBool(n.alias.len != 0);
        s.comments += @intFromBool(n.comment.len != 0);
        s.bookmarks += @intFromBool(n.marked);
    }
}

fn run(w: *W, c: *C, action: commands.Action) void {
    w.dismiss(c);
    commands.execute(w, c, action);
}

fn heading(c: *C, text: []const u8) void {
    ui.text(c, text, .{ .size = 14, .color = v.ink, .weight = .semibold, .truncate = .ellipsis });
}

fn link(c: *C, label: []const u8) bool {
    ui.key(c, label);
    const button = ui.div(c).row().px(6).h(26).itemsCenter().gap(4).rounded(6).hover(v.hover).control();
    defer button.end();
    v.text(c, label, 12, v.mint);
    ui.icon(c, "chevron.right", .{ .size = 11, .color = v.mint });
    return button.clicked();
}

fn field(w: *W, c: *C, id: Field, label: []const u8, value: []const u8) void {
    ui.key(c, label);
    const row = ui.div(c).row().wFull().h(24).px(5).itemsCenter().gap(8).rounded(5);
    const button = if (value.len == 0) row else row.hover(v.hover).control().tooltip(c.print("点击复制 · {s}", .{value}), .{});
    defer button.end();
    const key = ui.div(c).row().w(53);
    v.text(c, label, 12, v.faint);
    key.end();
    if (value.len == 0) {
        v.text(c, if (id == .database) "尚未保存数据库" else "没有原文件指纹", 12, v.muted);
        return;
    }
    const text = ui.div(c).row().w(0).grow().clip();
    ui.text(c, value, .{ .size = 12, .mono = true, .color = if (id == .digest) v.blue else v.ink, .truncate = .ellipsis });
    text.end();
    const copied = w.overview.copied == id;
    ui.icon(c, if (copied) "checkmark" else "doc.on.doc", .{ .size = 13, .color = if (copied) v.mint else v.faint });
    if (button.clicked()) {
        c.clipboard.write(c.clipboard.ctx, value);
        w.overview.copied = id;
        c.changed = true;
    }
}

fn sourceInfo(w: *W, c: *C, compact: bool) void {
    const inv = w.inventory.?;
    const path = inv.request.path;
    const source = ui.div(c).column().wFull().rounded(10).bg(v.bg).border(v.border).p(10).gap(3);
    defer source.end();
    const title = ui.div(c).row().wFull().h(26).itemsCenter().px(5).gap(9);
    const name = ui.div(c).row().w(0).grow().clip().tooltip(path, .{});
    heading(c, std.fs.path.basename(path));
    name.end();
    if (compact) {
        connection(c, w.offline);
        title.end();
    }
    const info = ui.div(c).row().itemsCenter().gap(9).clip();
    if (w.cached(.object)) |page| {
        const obj = page.object.?;
        v.text(c, c.print("{s} · {s}", .{ obj.format, obj.arch }), 12, v.blue);
    } else v.text(c, "文件结构未缓存", 12, v.faint);
    if (inv.request.stamp) |stamp| v.mono(c, c.print("{d} B", .{stamp.size}), 12, v.muted);
    info.end();
    if (!compact) {
        connection(c, w.offline);
        title.end();
    }
    field(w, c, .source, "原文件", path);
    field(w, c, .database, "数据库", w.database_path.text());
    field(w, c, .digest, "BLAKE3", if (inv.digest) |digest| c.print("{x}", .{&digest}) else "");
}

fn connection(c: *C, offline: bool) void {
    const color = if (offline) v.gold else v.mint;
    const pill = ui.div(c).row().itemsCenter().h(23).px(8).gap(6).roundedFull().bg(color.alpha(0.12));
    defer pill.end();
    ui.div(c).size(6, 6).roundedFull().bg(color).end();
    v.text(c, if (offline) "离线缓存" else "原文件已关联", 12, color);
}

fn fraction(n: usize, total: usize) f32 {
    return @as(f32, @floatFromInt(n)) / @as(f32, @floatFromInt(total));
}

fn meters(w: *W, c: *C, compact: bool) void {
    const total = w.functions().len;
    const row = ui.div(c).row().wFull().gap(if (compact) 6 else 15);
    defer row.end();
    const colors = [_]ui.Color{ v.mint, v.blue, v.purple, v.gold, v.muted };
    for (w.overview.coverage, labels, colors) |n, label, color| {
        ui.key(c, label);
        const ratio = c.print("{d} / {d}", .{ n, total });
        const cell = ui.div(c).column().w(0).grow().gap(5).clip().tooltip(c.print("{s} · 已缓存 {s} 个函数", .{ label, ratio }), .{});
        defer cell.end();
        v.text(c, label, if (compact) 11 else 12, v.muted);
        ui.text(c, if (compact) c.print("{d}", .{n}) else ratio, .{ .size = if (compact) 13 else 14, .weight = .semibold, .color = color, .mono = true, .truncate = .ellipsis });
        const cv = ui.canvas(c, .{ .width = .fill, .height = .{ .px = 5 } });
        cv.rect(.{ .x = 0, .y = 0, .w = cv.size.w, .h = 5 }, v.border, 2.5);
        if (n > 0) {
            const width = cv.size.w * fraction(n, total);
            cv.rect(.{ .x = 0, .y = 0, .w = width, .h = 5 }, color, @min(2.5, width / 2));
        }
    }
}

fn indexes(w: *W, c: *C, compact: bool) void {
    const row = ui.div(c).row().wFull().gap(7);
    defer row.end();
    const actions = [_]commands.Action{ .sections, .strings, .calls, .switches, .vtables };
    const names = [_][]const u8{ "文件节区", "字符串索引", "调用点", "跳转表", "虚表" };
    for ([_]kuna.Kind{ .object, .strings, .calls, .calls, .object }, names, actions) |kind, name, action| {
        if (action == .switches) {
            const tables = (w.cached(.calls) orelse continue).switches orelse continue;
            if (tables.len == 0) continue;
        }
        if (action == .vtables) {
            const p = w.cached(.object) orelse continue;
            const tables = p.object.?.vtables orelse continue;
            if (tables.len == 0) continue;
        }
        const page = w.cached(kind);
        const enabled = !w.busy() and (page != null or !w.offline);
        const count = if (page) |p| c.print("{d}", .{switch (action) {
            .sections => p.object.?.sections.len,
            .vtables => p.object.?.vtables.?.len,
            .switches => p.switches.?.len,
            else => p.count(),
        }}) else if (w.loading == kind) "分析中" else "未缓存";
        ui.key(c, name);
        const cell = ui.div(c).w(0).grow().center().gap(5).rounded(6).bg(v.elevated).clip();
        const box = if (compact) cell.column().h(46) else cell.row().h(32);
        const tip = if (page) |p| switch (kind) {
            .object => blk: {
                const o = p.object.?;
                if (action == .vtables) break :blk "查看 C++ 虚函数表";
                break :blk c.print("节区 {d} · 导入 {d} · 导出 {d} · 符号 {d}", .{ o.sections.len, o.imports.len, o.exports.len, o.symbols.len });
            },
            else => c.print("{s} · {s}", .{ name, count }),
        } else if (w.offline) "重新关联原文件后可分析" else "打开并分析";
        const button = if (enabled) box.hover(v.hover).control().tooltip(tip, .{}) else box.tooltip(tip, .{});
        defer button.end();
        v.text(c, name, 12, if (enabled) v.ink else v.faint);
        v.text(c, count, 12, if (page != null) v.blue else v.faint);
        if (!compact and enabled) ui.icon(c, "chevron.right", .{ .size = 11, .color = v.faint });
        if (enabled and button.clicked()) return run(w, c, action);
    }
}

fn analysis(w: *W, c: *C, compact: bool) void {
    const section = ui.div(c).column().wFull().gap(9).px(12).py(10).bg(v.bg).border(v.border).rounded(10);
    defer section.end();
    {
        const row = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer row.end();
        heading(c, "分析缓存");
        const info = ui.div(c).row().w(0).grow().gap(8).clip();
        v.text(c, c.print("{d} 个函数", .{w.functions().len}), 12, v.muted);
        if (!compact) {
            v.text(c, c.print("{d} 个视图", .{w.overview.pages}), 12, v.muted);
            if (w.overview.partial > 0) v.text(c, c.print("已加载中 {d} 个不完整", .{w.overview.partial}), 12, v.gold);
            if (w.auto.running) v.text(c, w.auto.progress(c), 12, v.blue) else if (w.auto.paused) v.text(c, "已暂停", 12, v.gold) else if (w.auto.failed() > 0) v.text(c, c.print("{d} 项失败", .{w.auto.failed()}), 12, v.red);
        }
        info.end();
        if (link(c, "管理任务")) {
            run(w, c, .tasks);
            w.tasks.details = true;
            return;
        }
    }
    meters(w, c, compact);
    indexes(w, c, compact);
}

fn progress(w: *W, c: *C, compact: bool) void {
    const s = &w.overview;
    const total = w.functions().len;
    const section = ui.div(c).column().wFull().gap(7).px(12).py(9).bg(v.bg).border(v.border).rounded(10);
    defer section.end();
    {
        const row = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer row.end();
        heading(c, "审阅与标注");
        v.mono(c, c.print("{d}%", .{s.review.get(.reviewed) * 100 / total}), 14, v.mint);
        v.space(c);
        if (link(c, "管理进度")) return run(w, c, .review);
    }
    const cv = ui.canvas(c, .{ .width = .fill, .height = .{ .px = 6 } });
    var x: f32 = 0;
    {
        const row = ui.div(c).row().wFull().gap(4);
        defer row.end();
        const statuses = [_]Status{ .reviewed, .in_progress, .revisit, .unreviewed };
        for (statuses, [_]ui.Color{ v.mint, v.blue, v.gold, v.faint }) |status, color| {
            const n = s.review.get(status);
            const width = cv.size.w * fraction(n, total);
            if (n > 0) cv.rect(.{ .x = x, .y = 0, .w = width, .h = 6 }, if (status == .unreviewed) v.border else color, @min(3, width / 2));
            x += width;
            ui.key(c, status.label());
            const cell = ui.div(c).row().w(0).grow().clip();
            defer cell.end();
            v.text(c, c.print("{s} {d}", .{ status.label(), n }), if (compact) 11 else 12, color);
        }
    }
    v.rule(c);
    const row = ui.div(c).row().wFull().itemsCenter().gap(if (compact) 5 else 17);
    defer row.end();
    const counts = ui.div(c).row().w(0).grow().itemsCenter().gap(if (compact) 9 else 22).clip();
    v.text(c, c.print("别名 {d}", .{s.aliases}), 12, v.muted);
    v.text(c, c.print("注释 {d}", .{s.comments}), 12, v.muted);
    v.text(c, c.print("书签 {d}", .{s.bookmarks}), 12, v.muted);
    if (!compact) {
        v.text(c, c.print("颜色标签 {d}", .{s.colored}), 12, v.muted);
        v.text(c, c.print("共 {d} 个标注地址", .{w.book.rows.items.len}), 12, v.faint);
    }
    counts.end();
    if (link(c, "管理书签")) return run(w, c, .bookmarks);
}

fn footer(w: *W, c: *C, compact: bool) void {
    const row = ui.div(c).row().wFull().h(38).itemsCenter().gap(8);
    defer row.end();
    const db = w.database_path.text().len > 0;
    const dirty = w.book.dirty;
    const saved = db and w.saved and !dirty;
    const status: []const u8 = if (w.recovered) "已恢复副本" else if (dirty and w.recovery.saved) "已保存草稿" else if (dirty) "修改未保存" else if (saved) "已保存" else if (db) "新结果未保存" else "尚未建库";
    const note = ui.div(c).row().w(0).grow().clip();
    v.text(c, status, 12, if (saved) v.mint else v.gold);
    note.end();
    if (w.busy()) return v.text(c, "请等待当前分析完成", 12, v.muted);
    if (db or w.offline) {
        const label = if (w.inventory.?.digest == null) "关联说明" else if (compact) "重新关联" else "重新关联原文件";
        if (v.button(c, "", label, "", false)) return run(w, c, .relink);
    }
    if (!compact and !w.recovered and !saved and v.button(c, "", "另存为…", "", false)) return run(w, c, .save_as);
    const action: commands.Action = if (saved or w.recovered) .save_as else .save;
    if (v.button(c, "", if (action == .save_as) "另存为…" else "保存数据库", if (compact) "" else w.keys.hint(action), true)) return run(w, c, action);
}

/// 沿用外层对话框的高度限制，窄屏保留底部操作。
pub fn view(w: *W, c: *C) void {
    if (w.pages.count() != w.overview.pages) coverage(w);
    const compact = c.size.w < 620;
    {
        const content = ui.div(c).column().wFull().gap(10);
        const body = if (c.size.h < 424) content else content.grow().scrollY();
        defer body.end();
        sourceInfo(w, c, compact);
        analysis(w, c, compact);
        if (w.dialog != .overview) return;
        progress(w, c, compact);
        if (w.dialog != .overview) return;
    }
    footer(w, c, compact);
}
