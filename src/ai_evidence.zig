const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const agent = @import("chat_agent.zig");
const W = @import("workspace.zig").Workspace;
const v = @import("style.zig");
const review = @import("review.zig");

const A = std.mem.Allocator;
const C = ui.Context;
pub const max_records = 64;
pub const Kind = kuna.Kind;

/// 一条可以回到反汇编或伪代码的 AI 证据。
pub const Record = struct {
    kind: kuna.Kind,
    address: u64,
    title: []const u8,
    detail: []const u8,
    source_round: usize = 0,
};

/// 可直接交给项目会话层的值类型。所有字符串均由调用方拥有。
pub const SavedRecord = struct {
    kind: kuna.Kind,
    address: u64,
    title: []const u8,
    detail: []const u8,
    source_round: usize = 0,
};

pub const Saved = struct {
    records: []SavedRecord = &.{},
    query: []const u8 = "",
    selected: usize = 0,
    loading: bool = false,
    offline: bool = false,

    pub fn deinit(saved: *Saved, a: A) void {
        for (saved.records) |record| {
            if (record.title.len != 0) a.free(record.title);
            if (record.detail.len != 0) a.free(record.detail);
        }
        if (saved.records.len != 0) a.free(saved.records);
        if (saved.query.len != 0) a.free(saved.query);
        saved.* = .{};
    }
};

pub const State = struct {
    records: [max_records]Record = undefined,
    len: usize = 0,
    selected: usize = 0,
    query: ui.TextBuffer = .{},
    loading: bool = false,
    offline: bool = false,
    copied: bool = false,

    pub fn deinit(s: *State, a: A) void {
        s.clear(a);
        s.query.deinit();
        s.* = .{};
    }

    pub fn clear(s: *State, a: A) void {
        for (s.records[0..s.len]) |record| {
            if (record.title.len != 0) a.free(record.title);
            if (record.detail.len != 0) a.free(record.detail);
        }
        s.len = 0;
        s.selected = 0;
        s.copied = false;
    }

    /// 从已完成的工具步骤提取可定位的地址证据。无地址或失败步骤会跳过。
    pub fn ingestTrace(s: *State, a: A, trace: *const agent.Trace) A.Error!void {
        for (trace.steps[0..trace.count], 0..) |step, i| {
            const kind = step.kind orelse continue;
            const address = step.address orelse continue;
            if (step.failure != null) continue;
            var detail: []const u8 = "";
            var detail_owned = false;
            if (step.query.len != 0) {
                detail = step.query;
            } else if (step.count) |count| {
                detail = try std.fmt.allocPrint(a, "命中 {d} 项", .{count});
                detail_owned = true;
            }
            if (step.more) {
                const suffix = "，结果已截断";
                const joined = if (detail.len == 0) try a.dupe(u8, suffix) else std.mem.concat(a, u8, &.{ detail, suffix }) catch |err| {
                    if (detail_owned) a.free(detail);
                    return err;
                };
                if (detail_owned) a.free(detail);
                detail = joined;
                detail_owned = true;
            }
            defer if (detail_owned) a.free(detail);
            const round = i / 4 + 1;
            try s.addOwned(a, kind, address, step.label, detail, round);
        }
    }

    /// 添加一条显式地址证据，字符串会复制到状态的长期存储中。
    pub fn addAddress(s: *State, a: A, kind: kuna.Kind, address: u64, title: []const u8, detail: []const u8, source_round: usize) A.Error!void {
        try s.addOwned(a, kind, address, title, detail, source_round);
    }

    pub fn ingestAddress(s: *State, a: A, kind: kuna.Kind, address: u64, title: []const u8, detail: []const u8, source_round: usize) A.Error!void {
        return s.addAddress(a, kind, address, title, detail, source_round);
    }

    pub fn add(s: *State, a: A, kind: kuna.Kind, address: u64, title: []const u8, detail: []const u8, source_round: usize) A.Error!void {
        return s.addAddress(a, kind, address, title, detail, source_round);
    }

    pub fn setQuery(s: *State, text: []const u8) void {
        s.query.set(text);
        s.selected = 0;
        s.copied = false;
    }

    pub fn filteredCount(s: *const State) usize {
        return s.visibleCount(s.query.text());
    }

    pub fn selectedRecord(s: *const State) ?Record {
        const index = s.visible(s.query.text(), s.selected) orelse return null;
        return s.records[index];
    }

    fn addOwned(s: *State, a: A, kind: kuna.Kind, address: u64, title: []const u8, detail: []const u8, source_round: usize) A.Error!void {
        for (s.records[0..s.len]) |record| {
            if (record.kind == kind and record.address == address and std.mem.eql(u8, record.title, title)) return;
        }
        const owned_title = try a.dupe(u8, title);
        errdefer a.free(owned_title);
        const owned_detail = try a.dupe(u8, detail);
        errdefer a.free(owned_detail);
        if (s.len == max_records) {
            if (matches(s.records[0], s.query.text())) {
                if (s.selected == 0) s.copied = false else s.selected -= 1;
            }
            a.free(s.records[0].title);
            a.free(s.records[0].detail);
            std.mem.copyForwards(Record, s.records[0 .. max_records - 1], s.records[1..max_records]);
            s.len -= 1;
        }
        s.records[s.len] = .{
            .kind = kind,
            .address = address,
            .title = owned_title,
            .detail = owned_detail,
            .source_round = source_round,
        };
        s.len += 1;
    }

    pub fn snapshot(s: *const State, a: A) A.Error!Saved {
        const records = try a.alloc(SavedRecord, s.len);
        var made: usize = 0;
        errdefer {
            for (records[0..made]) |record| {
                if (record.title.len != 0) a.free(record.title);
                if (record.detail.len != 0) a.free(record.detail);
            }
            a.free(records);
        }
        for (s.records[0..s.len], records) |record, *saved| {
            const title = try a.dupe(u8, record.title);
            const detail = a.dupe(u8, record.detail) catch |err| {
                if (title.len != 0) a.free(title);
                return err;
            };
            saved.* = .{
                .kind = record.kind,
                .address = record.address,
                .title = title,
                .detail = detail,
                .source_round = record.source_round,
            };
            made += 1;
        }
        const query = try a.dupe(u8, s.query.text());
        errdefer a.free(query);
        return .{
            .records = records,
            .query = query,
            .selected = s.selected,
            .loading = s.loading,
            .offline = s.offline,
        };
    }

    pub fn save(s: *const State, a: A) A.Error!Saved {
        return s.snapshot(a);
    }

    pub fn restore(s: *State, a: A, saved: Saved) A.Error!void {
        s.clear(a);
        s.query.set(saved.query);
        s.loading = saved.loading;
        s.offline = saved.offline;
        for (saved.records[0..@min(saved.records.len, max_records)]) |record| {
            try s.addOwned(a, record.kind, record.address, record.title, record.detail, record.source_round);
        }
        const count = s.filteredCount();
        s.selected = if (count == 0) 0 else @min(saved.selected, count - 1);
    }

    fn matches(record: Record, query: []const u8) bool {
        if (query.len == 0) return true;
        return containsIgnoreCase(record.title, query) or containsIgnoreCase(record.detail, query) or containsIgnoreCase(@tagName(record.kind), query) or containsIgnoreCaseHex(record.address, query);
    }

    fn visible(s: *const State, query: []const u8, index: usize) ?usize {
        var seen: usize = 0;
        for (s.records[0..s.len], 0..) |record, i| {
            if (!matches(record, query)) continue;
            if (seen == index) return i;
            seen += 1;
        }
        return null;
    }

    fn visibleCount(s: *const State, query: []const u8) usize {
        var count: usize = 0;
        for (s.records[0..s.len]) |record| {
            if (matches(record, query)) count += 1;
        }
        return count;
    }

    fn copySelected(s: *const State, c: *C, query: []const u8) bool {
        const record = s.visible(query, s.selected) orelse return false;
        const item = s.records[record];
        const text = c.print("0x{x}\t{s}\t{s}", .{ item.address, item.title, item.detail });
        c.clipboard.write(c.clipboard.ctx, text);
        return true;
    }

    pub fn copy(s: *const State, c: *C) bool {
        return s.copySelected(c, s.query.text());
    }

    pub fn view(s: *State, w: *W, c: *C) void {
        const compact = c.size.w < 560;
        const up = c.shortcut(.{ .key = ui.Shortcut.up }) or c.input.key == .up;
        const down = c.shortcut(.{ .key = ui.Shortcut.down }) or c.input.key == .down;
        const enter = c.shortcut(.{ .key = ui.Shortcut.enter }) or c.input.key == .enter;
        if (up or down or enter) c.input.key = null;
        const head = ui.div(c).row().wFull().itemsCenter().gap(7);
        const field = ui.div(c).row().w(0).grow();
        const input = ui.textField(c, &s.query, .{ .width = .fill, .placeholder = "搜索证据、地址或工具" });
        field.end();
        if (input.changed) {
            s.selected = 0;
            s.copied = false;
        }
        const query = s.query.text();
        var indices: [max_records]usize = undefined;
        var count: usize = 0;
        for (s.records[0..s.len], 0..) |record, i| {
            if (!matches(record, query)) continue;
            indices[count] = i;
            count += 1;
        }
        s.selected = @min(s.selected, count -| 1);
        const loading = s.loading or w.loading == .functions;
        if (action(c, if (s.copied) "已复制" else "复制", count != 0 and !loading)) s.copied = s.copySelected(c, query);
        head.end();

        const body = ui.div(c).column().wFull().h(54).grow().gap(6).clip();
        if (loading or count == 0) {
            defer body.end();
            const center = ui.div(c).column().grow().wFull().center().p(16).gap(7);
            defer center.end();
            if (loading) {
                v.text(c, "正在整理 AI 证据…", 14, v.ink);
            } else if (s.len != 0) {
                v.text(c, "没有匹配的证据", 14, v.ink);
                v.text(c, "换一个搜索词，或清空搜索框。", 12, v.muted);
            } else if (s.offline or w.offline) {
                v.text(c, "离线，暂不能补充证据", 14, v.gold);
            } else {
                v.text(c, "暂无 AI 证据", 14, v.ink);
                v.text(c, "完成代码分析后可查看地址证据。", 12, v.muted);
            }
            return;
        }

        const height: f32 = if (compact) 44 else 63;
        var scroll: ?f32 = null;
        if (up or down) {
            s.selected = if (up) (s.selected + count - 1) % count else (s.selected + 1) % count;
            s.copied = false;
            c.changed = true;
            if (body.interaction().rect) |r| {
                const y = @as(f32, @floatFromInt(s.selected)) * height;
                const top = ui.scrollOffset(c, c.peekId(null), .y);
                if (y < top or y + height > top + r.h) scroll = @max(0, y - r.h * 0.4);
            }
        }
        var jump = enter;
        var list = ui.list(c, .{ .count = count, .row_height = height, .scroll_to = scroll });
        while (list.next()) |i| {
            const record = s.records[indices[i]];
            ui.keyInt(c, indices[i]);
            const chosen = i == s.selected;
            const row = ui.div(c).column().wFull().px(10).py(if (compact) 6 else 8).gap(3).rounded(7).bg(if (chosen) v.selected else v.bg).hover(v.hover).control();
            const top = ui.div(c).row().wFull().itemsCenter().gap(7);
            v.mono(c, c.print("0x{x}", .{record.address}), 12, if (chosen) v.accent else v.muted);
            const title = ui.div(c).row().w(0).grow().clip();
            v.text(c, record.title, 13, v.ink);
            title.end();
            v.text(c, c.print("第 {d} 轮", .{record.source_round}), 11, v.faint);
            top.end();
            if (!compact and record.detail.len != 0) v.text(c, record.detail, 12, v.muted);
            if (row.clicked()) {
                s.selected = i;
                s.copied = false;
                jump = chosen and c.input.click_count == 2;
                c.changed = true;
            }
            row.end();
        }
        list.end();
        body.end();
        actions(w, c, s.records[indices[s.selected]], count, jump, s.offline or w.offline);
    }
};

const Owner = union(enum) {
    found: usize,
    missing,
    ambiguous,

    // 函数可能嵌套、同址或不按地址排序。不能只取最近的入口。
    fn resolve(w: *W, address: u64) Owner {
        const functions = w.functions();
        var found: ?usize = null;
        for (w.map.indices, 0..) |idx, pos| {
            const f = functions[idx];
            if (f.address > address) break;
            if (address - f.address >= @max(1, f.size)) continue;
            if (found != null or (pos > 0 and functions[w.map.indices[pos - 1]].address == f.address)) return .ambiguous;
            if (pos + 1 < functions.len and functions[w.map.indices[pos + 1]].address == f.address) return .ambiguous;
            found = idx;
        }
        return if (found) |idx| .{ .found = idx } else .missing;
    }
};

// 面板连续显示时只缓存函数索引。书签、别名和进度每帧取自工作区。
const Lookup = struct {
    frame: u64 = 0,
    generation: usize = 0,
    count: usize = 0,
    address: u64 = 0,
    owner: Owner = .missing,

    fn get(w: *W, c: *C, address: u64) Owner {
        const inv = w.inventory orelse return .missing;
        const cache = c.state(Lookup, "evidence-owner");
        const invalidated = w.map.indices.len != inv.functions.len;
        w.map.prepare(w);
        if (invalidated or cache.frame + 1 < c.frame or cache.generation != inv.generation or cache.count != inv.functions.len or cache.address != address) {
            cache.generation = inv.generation;
            cache.count = inv.functions.len;
            cache.address = address;
            cache.owner = Owner.resolve(w, address);
        }
        cache.frame = c.frame;
        return cache.owner;
    }
};

fn action(c: *C, label: []const u8, enabled: bool) bool {
    ui.key(c, label);
    const box = ui.div(c).row().h(32).px(if (c.size.w < 380) 6 else 10).itemsCenter().rounded(6).bg(v.elevated);
    defer box.end();
    if (enabled) _ = box.hover(v.hover).control();
    v.text(c, label, 13, if (enabled) v.ink else v.faint);
    c.addA11y(box.index, .button, label, "", false, enabled);
    return enabled and box.clicked();
}

fn actions(w: *W, c: *C, record: Record, count: usize, jump: bool, offline: bool) void {
    const address = record.address;
    const owner = Lookup.get(w, c, address);
    const base = if (owner == .found) w.functions()[owner.found].address else address;
    var note = w.book.at(address);
    const busy = w.database != null or w.loading != null or w.types.batch != null or w.bounds.running or
        w.chat.job != null or w.chat.rewinding or w.mcp.editing();
    const conflict = note.data or ((note.marked or note.alias.len != 0 or note.comment.len != 0) and note.owner != base) or
        w.map.imports.contains(address) or w.map.imports.contains(base) or w.explorer.by_address.contains(address) or
        (base != address and w.book.managed.name(address) != null);
    const problem: ?[]const u8 = if (busy)
        "工作区忙，请稍后再试"
    else if (w.inventory == null)
        "请先打开文件"
    else if (owner == .ambiguous)
        "地址对应多个函数"
    else if (conflict)
        "地址归属冲突"
    else if (owner == .missing)
        "未找到所属函数"
    else
        null;
    const page_address = if (record.kind.global()) 0 else if (record.kind == .references) address else base;
    const cached = !offline or w.pages.contains(.{ .kind = record.kind, .address = page_address });
    const can_jump = !busy and w.inventory != null and owner == .found and (!conflict or record.kind == .references) and cached;
    {
        const line = ui.div(c).row().wFull().itemsCenter().gap(7).clip();
        defer line.end();
        v.mono(c, c.print("0x{x}", .{address}), 12, v.accent);
        if (problem) |text| {
            v.text(c, text, 12, v.gold);
        } else {
            const f = w.functions()[owner.found];
            const title = ui.div(c).row().w(0).grow().clip();
            v.text(c, w.book.name(f), 13, v.ink);
            if (note.label.len != 0) v.text(c, c.print(" · {s}", .{note.label}), 12, v.muted);
            title.end();
            review.indicator(c, w.review.at(owner.found));
        }
    }
    const bar = ui.div(c).row().wFull().itemsCenter().gap(6);
    defer bar.end();
    if (c.size.w >= 560) {
        v.text(c, c.print("{d} 条证据", .{count}), 12, v.muted);
        if (!cached) v.text(c, "离线 · 页面未缓存", 12, v.gold) else v.text(c, "↑↓ 选择 · Enter 跳转", 12, v.muted);
        v.space(c);
    }
    if (action(c, if (!cached and c.size.w < 560) "未缓存" else "跳转", can_jump) or (jump and can_jump)) {
        w.dismiss(c);
        return w.openAt(address, record.kind);
    }
    if (action(c, if (note.marked) "移除书签" else "添加书签", problem == null)) {
        note.owner = base;
        @import("bookmarks.zig").set(w, note, if (note.marked) null else "");
        c.changed = true;
    }
    if (action(c, "函数进度", problem == null)) {
        // 沿用进度对话框的统计和提交逻辑，保留当前代码位置与证据筛选。
        w.openDialog(.review);
        if (w.dialog == .review) {
            w.review.target = owner.found;
            w.review.batch = false;
            c.focusId(0);
            c.changed = true;
        }
    }
}

fn containsIgnoreCase(text: []const u8, query: []const u8) bool {
    if (query.len > text.len) return false;
    for (0..text.len - query.len + 1) |i| if (std.ascii.eqlIgnoreCase(text[i .. i + query.len], query)) return true;
    return false;
}

fn containsIgnoreCaseHex(address: u64, query: []const u8) bool {
    var buf: [18]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "0x{x}", .{address}) catch return false;
    return containsIgnoreCase(text, query);
}
