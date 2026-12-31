const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const scan = @import("byte_scan.zig");
const v = @import("style.zig");
const C = ui.Context;

pub const State = struct {
    job: ?*scan.Job = null,
    index: ?scan.Index = null,
    scope: scan.Scope = .mapped,
    query: ui.TextBuffer = .{},
    cursor: usize = 0,
    reveal: bool = true,
    address: ?u64 = null,
    length: usize = 0,

    pub fn deinit(s: *State, _: std.mem.Allocator) void {
        s.reset();
        s.query.deinit();
        if (s.index) |index| index.deinit();
        s.* = .{};
    }

    fn reset(s: *State) void {
        if (s.job) |job| job.destroy();
        s.job = null;
        s.cursor = 0;
        s.reveal = true;
    }

    pub fn cancel(s: *State) void {
        if (s.job) |job| {
            if (job.task != null) s.reset();
        }
    }

    pub fn contains(s: *const State, address: u64, selected: u64) bool {
        const base = s.address orelse return false;
        return selected == base and address >= base and address - base < s.length;
    }

    fn sync(s: *State, w: *W, c: *C) void {
        const job = s.job orelse return;
        if (job.task == null) return;
        if (!job.ready.load(.acquire)) return c.frameIn(0.03);
        job.finish() catch |err| {
            w.dialog_error = switch (err) {
                error.NoCachedBytes => "暂无缓存，请先在十六进制视图查看一段字节。",
                error.SourceChanged => "原文件已变化，请重新打开文件或搜索缓存。",
                error.FileNotFound => "找不到原文件，请搜索缓存或重新关联文件。",
                error.NoMappedRanges => "没有可读取的映射节，请改用缓存。",
                else => @errorName(err),
            };
            s.reset();
            return;
        };
        if (job.index) |index| {
            s.index = index;
            job.index = null;
        }
        c.changed = true;
    }

    fn start(s: *State, w: *W, c: *C) void {
        s.reset();
        w.dialog_error = null;
        const pattern = scan.Pattern.parse(w.input.text()) catch |err| {
            w.dialog_error = switch (err) {
                error.OnlyWildcards => "至少指定一个十六进制数字。",
                error.EmptyPattern => "请输入要查找的字节。",
                error.PatternTooLong => "一次最多查找 64 字节。",
                error.IncompleteByte => "每个字节需要两位，例如 0F。",
                error.InvalidDigit => "请输入十六进制数字或 ? 通配符。",
            };
            return;
        };
        s.query.set(w.input.text());
        s.job = scan.Job.start(w, s.scope, pattern) catch |err| {
            w.dialog_error = @errorName(err);
            return;
        };
        w.input.focus();
        c.frameIn(0.03);
    }

    fn visit(s: *State, w: *W, index: usize) void {
        const job = s.job.?;
        const hit = job.hits.items[index];
        const r = job.ranges[hit.range];
        const addr = hit.address;
        w.show_list = false;
        s.cursor = index;
        s.address = addr;
        s.length = job.pattern.len;
        s.reveal = true;
        // 离线时复用原缓存页，不能从命中地址重新请求数据。
        if (r.owner) |base| {
            for (w.functions(), 0..) |f, i| {
                if (f.address == base) return w.navigate(.{ .kind = .hex, .address = base, .symbol = i, .byte = addr, .focus = addr });
            }
            return w.navigate(.{ .kind = .hex, .address = base, .focus = addr, .byte = addr, .data_only = true });
        }
        for (w.functions(), 0..) |f, i| {
            if (addr < f.address or addr - f.address +| s.length > f.size) continue;
            if (w.pages.get(.{ .kind = .hex, .address = f.address })) |p| {
                if (addr < p.start or addr - p.start +| s.length > p.count()) break;
            }
            return w.navigate(.{ .kind = .hex, .address = f.address, .symbol = i, .byte = addr, .focus = addr });
        }
        w.navigate(.{ .kind = .hex, .address = addr, .byte = addr, .data_only = true });
    }
};

pub fn open(w: *W) void {
    const s = &w.bytes;
    if (w.offline) s.scope = .cached;
    if (s.scope == .cached or (s.job != null and s.job.?.scope != s.scope)) s.reset();
    w.input.set(s.query.text());
    w.input.want_selection = .{ 0, w.input.text().len };
    s.reveal = true;
}

pub fn repeat(w: *W) void {
    const s = &w.bytes;
    const job = s.job orelse return w.openDialog(.byte_search);
    if (job.task != null or job.hits.items.len == 0 or (w.offline and job.scope == .mapped)) return w.openDialog(.byte_search);
    const selected = w.panels.byte orelse w.selected_address;
    for (job.hits.items, 0..) |hit, i| {
        if (hit.address > selected) return s.visit(w, i);
    }
    s.visit(w, 0);
}

fn scopeButton(c: *C, label: []const u8, active: bool) bool {
    ui.key(c, label);
    const button = ui.div(c).row().h(29).px(10).itemsCenter().rounded(6).bg(if (active) v.selected else v.bg).hover(v.hover).control();
    defer button.end();
    v.text(c, label, 12, if (active) v.mint else v.muted);
    return button.clicked();
}

fn row(c: *C, job: *const scan.Job, hit: scan.Hit, active: bool) bool {
    const r = job.ranges[hit.range];
    const el = ui.div(c).row().wFull().h(46).itemsCenter().gap(12).px(10).bg(if (active) v.selected else v.bg).hover(v.hover).control();
    defer el.end();
    const info = ui.div(c).column().w(if (hit.address > 0xffffffff) 143 else 102).gap(3).clip();
    v.mono(c, c.print("0x{x}", .{hit.address}), 13, if (active) v.mint else v.ink);
    v.text(c, r.name, 11, v.faint);
    info.end();
    const hex = ui.div(c).row().w(0).grow().clip().gap(7);
    const n = @min(job.pattern.len, hit.bytes.len);
    var text: [16]u8 = undefined;
    for (hit.bytes[0..n], 0..) |b, i| {
        v.mono(c, c.print("{X:0>2}", .{b}), 13, if (b == 0) v.muted else v.ink);
        text[i] = if (std.ascii.isPrint(b)) b else '.';
    }
    if (n < job.pattern.len) v.text(c, "…", 12, v.faint);
    hex.end();
    if (c.size.w >= 720) {
        const ascii = ui.div(c).row().w(133).clip();
        v.mono(c, c.print("{s}", .{text[0..n]}), 12, v.gold);
        ascii.end();
    }
    return el.clicked();
}

pub fn view(w: *W, c: *C) void {
    const s = &w.bytes;
    s.sync(w, c);
    const up = c.shortcut(.{ .key = ui.Shortcut.up }) or c.input.key == .up;
    const key = w.keys.get(.byte_next);
    const advance = s.job != null and s.job.?.task == null and @import("commands.zig").whileEditing(key) and @import("commands.zig").pressed(c, key);
    const down = c.shortcut(.{ .key = ui.Shortcut.down }) or c.input.key == .down;
    if (up or down) c.input.key = null;
    const narrow = c.size.w < 560;
    {
        const bar = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer bar.end();
        const field = ui.div(c).row().w(0).grow();
        const e = ui.textField(c, &w.input, .{ .width = .fill, .mono = true, .placeholder = "48 8B ?? 4? ?F" });
        field.end();
        if (e.changed) {
            s.reset();
            w.dialog_error = null;
        }
        if (s.job != null and s.job.?.task != null) {
            if (v.button(c, "", "停止", "", false)) s.cancel();
        } else if (v.button(c, "magnifyingglass", "搜索", "", true)) {
            s.start(w, c);
        } else if (e.submitted or (c.focus == 0 and c.input.key == .enter)) {
            c.input.key = null;
            if (s.job != null and s.job.?.hits.items.len > 0) {
                w.dismiss(c);
                return s.visit(w, s.cursor);
            }
            s.start(w, c);
        }
    }
    {
        const opts = ui.div(c).row().wFull().gap(7).itemsCenter();
        defer opts.end();
        const mapped = !w.offline and scopeButton(c, "文件映射节", s.scope == .mapped);
        const cached = scopeButton(c, "十六进制缓存", s.scope == .cached);
        if (mapped or cached) {
            s.scope = if (mapped) .mapped else .cached;
            s.reset();
            w.dialog_error = null;
            w.input.focus();
        }
        if (w.offline) v.text(c, "离线", 12, v.gold);
        if (!narrow) {
            v.space(c);
            v.text(c, "4? 或 ?F 匹配一位，?? 匹配整个字节", 12, v.muted);
        }
    }
    const body = ui.div(c).column().wFull().grow().rounded(8).clip().bg(v.bg);
    const job = s.job;
    if (job == null or job.?.task != null or job.?.hits.items.len == 0) {
        const center = ui.div(c).column().grow().wFull().center().p(16).gap(9);
        const running = job != null and job.?.task != null;
        const title = w.dialog_error orelse if (running) "正在搜索字节…" else if (job != null) "没有匹配的字节" else "输入字节序列，按 Enter 搜索";
        ui.text(c, title, .{ .size = 14, .color = if (w.dialog_error != null) v.gold else v.ink, .wrap = true });
        if (!running) v.text(c, "例如 48 8B ?? 或 4? ?F", 12, v.muted);
        center.end();
    } else {
        const hits = job.?.hits.items;
        if (advance or up or down) {
            s.cursor = if (advance) (s.cursor + 1) % hits.len else if (up) s.cursor -| 1 else @min(s.cursor + 1, hits.len - 1);
            s.reveal = true;
            c.changed = true;
        }
        var scroll: ?f32 = null;
        if (s.reveal) {
            if (body.interaction().rect) |rect| {
                const y = @as(f32, @floatFromInt(s.cursor)) * 46;
                const top = ui.scrollOffset(c, c.peekId(null), .y);
                if (y < top or y + 46 > top + rect.h) scroll = @max(0, y - (rect.h - 46) * 0.4);
                s.reveal = false;
            } else c.frameIn(0);
        }
        var rows = ui.list(c, .{ .count = hits.len, .row_height = 46, .scroll_to = scroll });
        defer rows.end();
        while (rows.next()) |i| {
            ui.keyInt(c, hits[i].address);
            if (row(c, job.?, hits[i], i == s.cursor)) {
                w.dismiss(c);
                s.visit(w, i);
                break;
            }
        }
    }
    body.end();
    const footer = ui.div(c).row().wFull().gap(9).itemsCenter();
    defer footer.end();
    if (job != null and job.?.task == null) {
        const j = job.?;
        v.text(c, c.print("{s}{d} 处匹配", .{ if (j.truncated) "仅显示前 " else "", j.hits.items.len }), 12, v.mint);
        v.space(c);
        if (j.hits.items.len > 0) {
            if (!narrow and @import("commands.zig").whileEditing(key)) {
                v.keycap(c, w.keys.hint(.byte_next));
                v.text(c, "下一个匹配    ↑ ↓ 选择", 12, v.muted);
            }
            v.keycap(c, "Enter");
            v.text(c, "跳转", 12, v.muted);
        }
    } else v.text(c, if (s.scope == .mapped) "按节搜索文件中的实际字节，最多 64 字节" else "仅查找已加载的十六进制页面", 12, v.muted);
}
