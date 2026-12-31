const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const C = ui.Context;
const W = @import("workspace.zig").Workspace;
const v = @import("style.zig");
const diff = @import("changes.zig");
const Allocator = std.mem.Allocator;

pub const State = struct {
    job: ?*diff.Job = null,
    closing: bool = false,
    hits: std.ArrayList(usize) = .empty,
    filter: ?diff.Change = null,
    cursor: usize = 0,
    reveal: bool = false,

    pub fn deinit(s: *State, a: Allocator) void {
        if (s.job) |job| job.destroy();
        s.hits.deinit(a);
        s.* = .{};
    }

    pub fn close(s: *State) void {
        s.closing = true;
    }

    // 退出对话框后也等待读库完成，界面不阻塞。
    pub fn sync(s: *State, w: *W, c: *C) void {
        const job = s.job orelse return;
        if (!job.done.load(.acquire)) return c.frameIn(0.04);
        if (s.closing) return s.deinit(w.engine.gpa);
        if (job.task == null) return;
        job.finish() catch |err| {
            w.dialog_error = switch (err) {
                error.FileNotFound => "没有找到参照库，请检查路径。",
                error.DatabaseTooLarge => "参照库过大，无法载入。",
                else => "无法读取参照库，请选择有效的 Kunaui 数据库或备份。",
            };
            s.deinit(w.engine.gpa);
            w.input.focus();
            return;
        };
        w.input.clear();
        w.input.focus();
        s.search(w);
    }

    fn search(s: *State, w: *W) void {
        const q = std.mem.trim(u8, w.input.text(), " \t");
        const addr = std.fmt.parseInt(u64, if (std.ascii.startsWithIgnoreCase(q, "0x")) q[2..] else q, 16) catch null;
        s.hits.clearRetainingCapacity();
        s.cursor = 0;
        s.reveal = true;
        for (s.job.?.rows.items, 0..) |r, i| {
            if (s.filter != null and s.filter != r.change()) continue;
            const basis = if (r.basis) |b| b.label() else "";
            if (q.len != 0 and !(addr != null and (r.address == addr or r.previous == addr)) and std.ascii.findIgnoreCase(basis, q) == null and std.ascii.findIgnoreCase(r.category, q) == null and std.ascii.findIgnoreCase(r.before, q) == null and std.ascii.findIgnoreCase(r.after, q) == null) continue;
            s.hits.append(w.engine.gpa, i) catch @panic("OOM");
        }
    }
};

pub fn open(w: *W) void {
    const path = w.database_path.text();
    if (path.len > 0) {
        w.input.set(path);
        w.input.want_selection = .{ 0, path.len };
    }
}

fn begin(w: *W, c: *C) void {
    const path = w.input.text();
    if (path.len == 0) {
        w.dialog_error = "请输入数据库路径，或使用浏览按钮选择文件。";
        return;
    }
    w.db_diff = .{ .job = diff.Job.start(w, path) catch {
        w.dialog_error = "无法启动对比任务。";
        return;
    } };
    w.dialog_error = null;
    c.focusId(0);
    c.changed = true;
}

fn selectPath(w: *W, c: *C) void {
    ui.text(c, "选择参照库，与当前工作区（含未保存修改）进行只读比较。", .{ .size = 13, .color = v.muted, .wrap = true });
    const input = ui.textField(c, &w.input, .{ .width = .fill, .placeholder = "输入 .kdb 或 .kdb.bak 路径", .mono = true });
    if (input.changed) w.dialog_error = null;
    if (w.dialog_error) |msg| ui.text(c, msg, .{ .size = 13, .color = v.red, .wrap = true });
    {
        const row = ui.div(c).row().wFull().gap(8).itemsCenter();
        defer row.end();
        if (v.button(c, "folder", "浏览…", "", false)) {
            const a = w.engine.gpa;
            const paths = nanoui.dialog.open(a, .{ .title = "选择参照库" }) catch {
                w.dialog_error = "无法打开文件选择器，请输入路径。";
                return;
            } orelse return;
            defer nanoui.dialog.freePaths(a, paths);
            if (paths.len > 0) {
                w.input.set(paths[0]);
                w.input.focus();
                w.dialog_error = null;
            }
        }
        if (w.database_path.text().len > 0 and v.button(c, "", "旧备份", "", false)) {
            var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const backup = @import("project.zig").existingBackup(w, &buf) orelse {
                w.dialog_error = "未找到同名旧备份，请选择其他参照库。";
                w.input.focus();
                return;
            };
            w.input.set(backup);
            w.input.focus();
            w.dialog_error = null;
        }
        v.space(c);
        if (v.button(c, "", "开始对比", if (c.size.w < 600) "" else "Enter", true) or input.submitted) return begin(w, c);
    }
    v.rule(c);
    const info = ui.div(c).column().wFull().grow().center().gap(12);
    defer info.end();
    ui.icon(c, "internaldrive", .{ .color = v.mint, .size = 28 });
    v.text(c, "参照库   →   当前工作区", 16, v.ink);
    v.text(c, "函数名与大小、别名、书签、注释、分组与审阅进度", 13, v.muted);
    v.text(c, "本地类型、函数签名、变量改名与类型修改", 13, v.muted);
    ui.text(c, "跨版本按唯一原始符号或完整缓存字节匹配，无法确认的项分开列出。", .{ .size = 12, .color = v.muted, .wrap = true });
}

fn jump(w: *W, c: *C, r: diff.Row) void {
    const target = r.target orelse return;
    const address = r.address.?;
    w.dismiss(c);
    if (target == .hex) return w.navigate(.{ .address = address, .kind = .hex, .data_only = true });
    w.openAt(address, target);
}

fn color(change: diff.Change) ui.Color {
    return switch (change) {
        .added => v.mint,
        .modified => v.gold,
        .removed => v.red,
    };
}

fn cell(c: *C, text: []const u8, fg: ui.Color) void {
    const area = ui.div(c).row().w(0).grow().clip();
    defer area.end();
    const end = std.mem.findAny(u8, text, "\r\n") orelse text.len;
    v.text(c, if (text.len == 0) "—" else text[0..end], 13, fg);
}

fn detail(c: *C, title: []const u8, value: []const u8, fg: ui.Color, narrow: bool) void {
    ui.key(c, title);
    const box = ui.div(c).column().p(9).rounded(8).bg(v.elevated).clip();
    if (narrow) _ = box.wFull().h(84) else _ = box.w(0).grow().h(118);
    defer box.end();
    const bar = ui.div(c).row().itemsCenter().wFull();
    v.text(c, title, 12, fg);
    v.space(c);
    if (v.tool(c, "doc.on.doc", title, value.len != 0)) c.clipboard.write(c.clipboard.ctx, value);
    bar.end();
    const body = ui.div(c).column().grow().wFull().scrollY();
    defer body.end();
    ui.text(c, if (value.len == 0) "—" else value, .{ .mono = true, .color = v.ink, .size = 13, .wrap = true });
}

pub fn view(w: *W, c: *C) void {
    const s = &w.db_diff;
    const job = s.job orelse return selectPath(w, c);
    if (s.closing or job.task != null) {
        const loading = ui.div(c).column().wFull().grow().center();
        defer loading.end();
        v.text(c, "正在读取参照库并比较分析结果…", 14, v.mint);
        return;
    }
    const narrow = c.size.w < 700;
    {
        const row = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer row.end();
        const path = ui.div(c).row().w(0).grow().clip().tooltip(job.db.path, .{});
        v.text(c, c.print("{s}  →  当前工作区", .{std.fs.path.basename(job.db.path)}), 13, v.ink);
        path.end();
        if (v.button(c, "", "更换参照库", "", false)) {
            w.input.set(job.db.path);
            w.input.want_selection = .{ 0, w.input.text().len };
            w.input.focus();
            s.close();
            return;
        }
    }
    if (job.same != true) {
        const label: []const u8 = if (job.same == false) "原文件指纹不同" else "缺少原文件指纹";
        ui.text(c, c.print("{s}  ·  唯一符号 {d}  ·  缓存字节 {d}  ·  移位 {d}", .{ label, job.symbols, job.bytes, job.moved }), .{ .size = 12, .color = v.gold, .wrap = true });
    }
    if (job.total > job.rows.items.len) v.text(c, "差异过多，筛选和浏览仅覆盖前 50000 项。", 12, v.gold);
    {
        const row = ui.div(c).row().wFull().gap(if (narrow) 4 else 8);
        defer row.end();
        for ([_]?diff.Change{ null, .added, .modified, .removed }, [_][]const u8{ "全部", "新增", "修改", "删除" }) |kind, title| {
            ui.key(c, title);
            const active = s.filter == kind;
            const item = ui.div(c).row().h(30).itemsCenter().gap(5).px(if (narrow) 5 else 11).rounded(6).bg(if (active) v.selected else v.elevated).hover(v.hover).control();
            defer item.end();
            v.text(c, title, 12, if (active) v.mint else v.muted);
            v.mono(c, c.print("{d}", .{if (kind) |k| job.counts.get(k) else job.total}), 12, if (kind) |k| color(k) else v.ink);
            if (item.clicked()) {
                s.filter = kind;
                s.search(w);
                w.input.focus();
            }
        }
    }
    const up = c.shortcut(.{ .key = ui.Shortcut.up }) or c.input.key == .up;
    const down = c.shortcut(.{ .key = ui.Shortcut.down }) or c.input.key == .down;
    if (up or down) {
        c.input.key = null;
        s.cursor = if (up) s.cursor -| 1 else @min(s.cursor + 1, s.hits.items.len -| 1);
        s.reveal = true;
        c.changed = true;
    }
    const field = ui.textField(c, &w.input, .{ .width = .fill, .placeholder = "筛选类别、新旧地址、匹配依据或内容" });
    if (field.changed) s.search(w);
    if (s.hits.items.len == 0) {
        const empty = ui.div(c).column().wFull().grow().center();
        defer empty.end();
        v.text(c, if (job.total == 0) "分析记录一致" else "没有匹配的差异", 14, v.muted);
        return;
    }
    {
        const body = ui.div(c).column().wFull().h(78).grow().rounded(8).bg(v.bg).clip();
        defer body.end();
        const height = if (body.interaction().rect) |r| r.h else 0;
        const top = @as(f32, @floatFromInt(s.cursor)) * 34 - height * 0.45;
        var rows = ui.list(c, .{ .count = s.hits.items.len, .row_height = 34, .scroll_to = if (s.reveal) @max(0, top) else null });
        defer rows.end();
        s.reveal = false;
        while (rows.next()) |i| {
            const idx = s.hits.items[i];
            const r = job.rows.items[idx];
            ui.keyInt(c, idx);
            const active = s.cursor == i;
            const line = ui.div(c).row().wFull().h(34).itemsCenter().gap(if (narrow) 5 else 12).px(9).bg(if (active) v.selected else v.bg).hover(v.hover).control();
            defer line.end();
            ui.div(c).size(3, 16).rounded(1).bg(color(r.change())).end();
            const category = ui.div(c).row().w(68).clip();
            v.text(c, r.category, 12, v.ink);
            category.end();
            const address = ui.div(c).row().w(if (narrow) 72 else 176).clip();
            const moved = r.previous != null and r.previous != r.address;
            if (moved and !narrow) v.mono(c, c.print("0x{x} → ", .{r.previous.?}), 12, v.muted);
            v.mono(c, if (r.address) |addr| c.print("0x{x}", .{addr}) else "—", 12, v.blue);
            address.end();
            cell(c, r.before, v.muted);
            v.text(c, "→", 12, v.faint);
            cell(c, r.after, v.ink);
            if (line.clicked()) {
                s.cursor = i;
                w.input.focus();
                if (c.input.click_count == 2) return jump(w, c, r);
            }
        }
    }
    const current = job.rows.items[s.hits.items[s.cursor]];
    {
        ui.keyInt(c, s.hits.items[s.cursor]);
        const columns = ui.div(c).wFull().gap(8);
        _ = if (narrow) columns.column() else columns.row();
        defer columns.end();
        detail(c, if (current.previous) |addr| c.print("参照库  ·  0x{x}", .{addr}) else "参照库", current.before, v.muted, narrow);
        detail(c, if (current.target != null) c.print("当前工作区  ·  0x{x}", .{current.address.?}) else "当前工作区", current.after, v.mint, narrow);
    }
    const bar = ui.div(c).row().wFull().itemsCenter().gap(10);
    defer bar.end();
    v.mono(c, c.print("{d} / {d}", .{ s.cursor + 1, s.hits.items.len }), 12, v.faint);
    if (current.basis) |b| v.text(c, b.label(), 12, v.blue) else if (current.address != null and job.same != true) v.text(c, "未配对", 12, v.muted);
    v.space(c);
    if (current.target != null and (v.button(c, "arrow.right", "定位", if (narrow) "" else "Enter", false) or field.submitted)) jump(w, c, current);
}
