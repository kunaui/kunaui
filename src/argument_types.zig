const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const Snapshot = @import("kuna.zig").Snapshot;
const source = @import("source.zig");
const max_count = @import("signatures.zig").max_count;
const history = @import("mcp_history.zig");
const scan = @import("argument_scan.zig");
const v = @import("style.zig");
const A = std.mem.Allocator;
const C = ui.Context;

pub const State = struct {
    arena: ?std.heap.ArenaAllocator = null,
    callee: u64 = 0,
    header: []const u8 = "",
    rows: []scan.Row = &.{},
    selected: usize = 0,
    skipped: usize = 0,
    unchanged: usize = 0,
    conflicts: usize = 0,
    problem: ?[]const u8 = null,
    sequence: ?u64 = null,

    pub fn deinit(self: *State, _: A) void {
        if (self.arena) |arena| arena.deinit();
        self.* = .{};
    }

    fn preview(self: *State, w: *W) A.Error!void {
        const page = w.cached(.pseudocode) orelse {
            self.problem = "请先用 F5 查看当前函数的伪代码。";
            return;
        };
        self.arena = .init(w.engine.gpa);
        const a = self.arena.?.allocator();
        self.callee = page.request.address;
        var scanner = try scan.Scanner.init(a, page, &w.pages) orelse {
            self.problem = "无法确定形参或返回值类型，请先检查函数原型。";
            return;
        };
        self.header = try a.dupe(u8, source.Header.from(page).?.line);
        var rows: std.ArrayList(scan.Row) = .empty;
        var pages = w.pages.ofKind(.pseudocode);
        while (pages.next()) |p| {
            try scanner.collect(a, p.*, &rows);
        }
        // 重编译会替换整页，预览只保留独立副本。
        for (rows.items) |*row| {
            row.old = try a.dupe(u8, row.old);
            row.edit.target = try a.dupe(u8, row.edit.target);
            row.edit.value = try a.dupe(u8, row.edit.value);
            if (row.selected) self.selected += 1;
        }
        std.mem.sortUnstable(scan.Row, rows.items, {}, scan.Row.before);
        self.rows = rows.items;
        self.skipped = scanner.skipped;
        self.unchanged = scanner.unchanged;
        self.conflicts = scanner.conflicts;
    }

    fn select(self: *State, w: *W, c: *C, value: bool) void {
        for (self.rows) |*row| row.selected = value;
        self.selected = if (value) self.rows.len else 0;
        w.types.message.clear();
        c.changed = true;
    }

    // 只复核勾选的调用方，后台新缓存的函数不自动加入本批。
    fn plan(self: *const State, w: *W, a: A) !history.Transaction {
        const callee = w.cached(.pseudocode) orelse return error.StalePreview;
        const header = source.Header.from(callee) orelse return error.StalePreview;
        if (self.callee != callee.request.address or !std.mem.eql(u8, self.header, header.line)) return error.StalePreview;
        var scanner = try scan.Scanner.init(a, callee, &w.pages) orelse return error.StalePreview;
        var fresh: std.ArrayList(scan.Row) = .empty;
        var code: std.ArrayList(history.Code) = .empty;
        var i: usize = 0;
        while (i < self.rows.len) {
            const begin = i;
            const caller = self.rows[i].caller;
            var count: usize = 0;
            while (i < self.rows.len and self.rows[i].caller == caller) : (i += 1) {
                if (self.rows[i].selected) count += 1;
            }
            if (count == 0) continue;
            if (code.items.len >= max_count) return error.TooManyCallers;
            const page = w.pages.get(.{ .kind = .pseudocode, .address = caller }) orelse return error.StalePreview;
            const old = page.request.edits;
            if (old.len + count > source.limit) return error.TooManyEdits;
            fresh.clearRetainingCapacity();
            try scanner.collect(a, page, &fresh);
            std.mem.sortUnstable(scan.Row, fresh.items, {}, scan.Row.before);
            const edits = try a.alloc(source.Edit, old.len + count);
            @memcpy(edits[0..old.len], old);
            var n = old.len;
            var j: usize = 0;
            for (self.rows[begin..i]) |row| {
                if (!row.selected) continue;
                while (j < fresh.items.len and fresh.items[j].local < row.local) j += 1;
                if (j == fresh.items.len or !fresh.items[j].same(row)) return error.StalePreview;
                edits[n] = row.edit;
                n += 1;
            }
            try code.append(a, .{ .address = caller, .edits = .{ .before = old, .after = edits } });
        }
        var tx = (try history.Transaction.create(w, &.{}, code.items, w.types.text)).?;
        tx.origin = .arguments;
        return tx;
    }

    fn apply(self: *State, w: *W, c: *C) void {
        if (self.selected == 0) return w.types.message.set("请至少选择一个实参或返回值。");
        const tx = self.plan(w, c.alloc()) catch |err| return w.types.message.set(switch (err) {
            error.StalePreview => "原型或调用点已变化，请刷新预览。",
            error.TooManyCallers => std.fmt.comptimePrint("一次最多修改 {d} 个调用方，请分批选择。", .{max_count}),
            error.TooManyEdits => "单个函数最多保留 64 项修改，请减少所选项。",
            error.OutOfMemory => @panic("OOM"),
            else => "无法生成类型修改，请检查声明。",
        });
        w.error_message.clear();
        w.types.applyTransaction(w, tx, &.{});
        self.sequence = w.types.sequence;
        c.changed = true;
    }
};

pub fn open(w: *W) void {
    w.arguments.deinit(w.engine.gpa);
    w.types.message.clear();
    w.arguments.preview(w) catch {
        w.arguments.deinit(w.engine.gpa);
        w.arguments.problem = "内存不足，无法生成预览。";
    };
}

// 严格断言也可能让变量被优化掉，整批提交前核对每条新增声明。
pub fn matches(tx: history.Transaction, page: *const Snapshot) bool {
    for (tx.functions()) |item| {
        if (item.address != page.request.address) continue;
        for (item.edits.after[item.edits.before.len..]) |edit| {
            if (!scan.matches(page, edit)) return false;
        }
        return true;
    }
    return false;
}

fn list(w: *W, c: *C) void {
    const s = &w.arguments;
    const box = ui.div(c).column().wFull().grow().h(56).clip().rounded(8).bg(v.bg);
    defer box.end();
    const pitch = 56;
    var rows = ui.list(c, .{ .count = s.rows.len, .row_height = pitch });
    defer rows.end();
    while (rows.next()) |i| {
        const row = &s.rows[i];
        const label = c.print("{s} · {s} → {s}", .{ row.edit.target, row.old, row.edit.value });
        const origin = if (row.returns == 0) c.print("第 {d} 参", .{row.position.? + 1}) else if (row.returns == row.uses) "返回值" else "实参和返回值";
        const location = c.print("{s} · 0x{x} → 0x{x} · {d} 处", .{ origin, row.caller, row.site, row.uses });
        const tip = c.print("{s}\n{s}", .{ label, location });
        ui.keyInt(c, i);
        const line = ui.div(c).row().wFull().h(pitch).px(10).itemsCenter().gap(9).hover(v.hover).control().tooltip(tip, .{});
        defer line.end();
        const mark = ui.div(c).size(17, 17).center().rounded(4).border(if (row.selected) v.mint else v.muted);
        if (row.selected) ui.icon(c, "checkmark", .{ .size = 13, .color = v.mint });
        mark.end();
        const info = ui.div(c).column().grow().w(0).gap(4).clip();
        v.mono(c, label, 14, if (row.selected) v.ink else v.muted);
        v.mono(c, location, 12, v.muted);
        info.end();
        if (c.size.w >= 600) v.text(c, if (row.edit.parameter) "参数" else "局部变量", 12, v.blue);
        c.addA11y(line.index, .button, tip, if (row.selected) "已选择" else "未选择", false, true);
        if (line.clicked()) {
            row.selected = !row.selected;
            if (row.selected) s.selected += 1 else s.selected -= 1;
            w.types.message.clear();
            c.changed = true;
        }
    }
}

pub fn view(w: *W, c: *C) void {
    const s = &w.arguments;
    if (w.types.batch) |batch| {
        v.text(c, c.print("正在验证 {d}/{d} · 0x{x} · Esc 取消", .{ batch.done + 1, batch.requests.len, batch.requests[batch.done].address }), 13, v.mint);
        return;
    }
    const applied = s.sequence == w.types.committed and w.types.success;
    if (s.header.len > 0) {
        const text = c.print("{s}", .{s.header});
        const heading = ui.div(c).row().wFull().clip().tooltip(text, .{});
        v.mono(c, text, 14, v.blue);
        heading.end();
    }
    if (applied) {
        v.text(c, c.print("已应用 {d} 项类型修改，可一起撤销。", .{s.selected}), 14, v.mint);
    } else if (s.problem) |msg| {
        ui.text(c, msg, .{ .size = 14, .color = v.muted, .wrap = true });
    } else {
        ui.text(c, "仅检查已缓存的直接调用。接收返回值的局部变量需手动勾选。跳过复杂表达式、重名和手动类型。验证失败时整批保留原样。", .{ .size = 13, .color = v.muted, .wrap = true });
        const bar = ui.div(c).row().wFull().itemsCenter().gap(6);
        v.text(c, c.print("相同 {d} · 冲突 {d} · 跳过 {d}", .{ s.unchanged, s.conflicts, s.skipped }), 12, if (s.conflicts > 0) v.gold else v.muted);
        v.space(c);
        if (s.rows.len != 0) {
            if (v.button(c, "", "全选", "", false)) s.select(w, c, true);
            if (v.button(c, "", "全不选", "", false)) s.select(w, c, false);
        }
        bar.end();
        if (s.rows.len > 0) {
            list(w, c);
        } else {
            ui.text(c, "没有可更新的实参或返回值。可先打开调用方的伪代码，再回到此函数。", .{ .size = 13, .wrap = true, .color = v.muted });
        }
        if (w.types.message.text().len != 0) {
            const message = ui.div(c).column().wFull().maxH(56).scrollY();
            ui.text(c, w.types.message.text(), .{ .size = 13, .wrap = true, .color = v.red });
            message.end();
        }
    }
    const footer = ui.div(c).row().wFull().itemsCenter().gap(6);
    defer footer.end();
    if (!applied and s.rows.len > 0) v.text(c, c.print("已选 {d}/{d}", .{ s.selected, s.rows.len }), 12, v.muted);
    v.space(c);
    if (v.button(c, "", "刷新预览", "", false)) {
        open(w);
        c.changed = true;
        return;
    }
    if (applied or s.rows.len == 0) return;
    if (w.offline) {
        v.text(c, "离线 · 请先关联原文件", 12, v.gold);
    } else if (w.busy() or w.database != null) {
        v.text(c, "分析中…", 13, v.muted);
    } else if (v.button(c, "", "应用类型", if (c.size.w < 600) "" else "Ctrl+Enter", true) or
        (c.shortcut(.{ .key = ui.Shortcut.enter, .ctrl = true }) and !c.input.repeat))
    {
        s.apply(w, c);
    }
}
