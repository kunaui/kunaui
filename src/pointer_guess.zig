const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const Snapshot = @import("kuna.zig").Snapshot;
const source = @import("source.zig");
const layout = @import("type_layout.zig");
const inference = @import("structure_inference.zig");
const access = @import("pointer_access.zig");
const v = @import("style.zig");
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;

pub const State = struct {
    arena: ?std.heap.ArenaAllocator = null,
    generation: usize = 0,
    revision: u64 = 0,
    token: usize = 0,
    abi: ?layout.Abi = null,
    current: []const u8 = "",
    review: inference.Review = .{},
    query: ui.TextBuffer = .{},
    hits: std.ArrayList(usize) = .empty,
    selected: ?usize = null,
    reveal: bool = false,
    problem: ?[]const u8 = null,

    pub fn deinit(s: *State, _: Allocator) void {
        s.query.deinit();
        if (s.arena) |arena| arena.deinit();
        s.* = .{};
    }

    fn preview(s: *State, w: *const W, page: *const Snapshot) !?[]const u8 {
        s.arena = .init(w.engine.gpa);
        const a = s.arena.?.allocator();
        const index = &page.index;
        const t = index.tokens[s.token];
        const ambiguous = "无法唯一确定变量声明。请检查同名变量或缺失的标记。";
        const id = index.localId(t) orelse return ambiguous;
        const local = index.locals[id];
        const decl = index.tokens[local.token];
        if (index.localId(decl) != id or !eq(u8, t.text, decl.text) or !eq(u8, t.kind, decl.kind)) return ambiguous;
        // 引擎按名称接收断言，编号不同也不能改重名变量。
        for (index.locals, 0..) |other, i| {
            if (i != id and eq(u8, index.tokens[other.token].text, decl.text)) return ambiguous;
        }
        s.current = access.declared(page, local) orelse return "无法读取完整的变量类型，数组或复杂声明请用 Y 手动修改。";
        s.abi = @import("field_link.zig").targetAbi(w);
        const abi = s.abi orelse return "目标 ABI 未知，无法核对字段偏移和宽度。";
        var observed: access.Observations = .{ .w = w, .id = id };
        if (try s.review.find(a, page, &observed, abi)) |problem| return problem;
        if (s.review.choices.len > 1) {
            try s.hits.ensureTotalCapacity(a, s.review.choices.len);
            s.filter();
            s.query.focus();
        }
        return null;
    }

    fn filter(s: *State) void {
        s.hits.clearRetainingCapacity();
        s.selected = null;
        s.reveal = true;
        const q = std.mem.trim(u8, s.query.text(), " \t");
        choices: for (s.review.choices, 0..) |item, index| {
            if (q.len != 0 and std.ascii.findIgnoreCase(item.model.name, q) == null) {
                for (s.review.rows) |row| {
                    if (std.ascii.findIgnoreCase(item.model.at(row.offset).?.name, q) != null) break;
                } else continue :choices;
            }
            s.hits.appendAssumeCapacity(index);
        }
    }

    fn picker(s: *State, c: *ui.Context) void {
        const up = c.shortcut(.{ .key = ui.Shortcut.up }) or c.input.key == .up;
        const down = c.shortcut(.{ .key = ui.Shortcut.down }) or c.input.key == .down;
        if ((up or down) and s.hits.items.len > 0) {
            c.input.key = null;
            const last = s.hits.items.len - 1;
            s.selected = if (s.selected) |i| (if (up) i -| 1 else @min(i + 1, last)) else if (up) last else 0;
            s.reveal = true;
            c.changed = true;
        }
        const bar = ui.div(c).row().wFull().itemsCenter().gap(8);
        const input = ui.div(c).row().w(0).grow();
        const field = ui.textField(c, &s.query, .{ .width = .fill, .size = 13, .placeholder = "筛选结构体名或匹配字段" });
        input.end();
        const clear = s.query.text().len > 0 and v.tool(c, "xmark", "清除筛选", true);
        if (clear) {
            s.query.clear();
            s.query.focus();
        }
        if (clear or field.changed) s.filter();
        v.mono(c, c.print("{d}/{d}", .{ s.hits.items.len, s.review.choices.len }), 13, v.muted);
        bar.end();

        const step = 32;
        const count = @min(s.review.choices.len, if (c.size.h < 540) @as(usize, 2) else 4);
        const height: f32 = @floatFromInt(count * step);
        const body = ui.div(c).column().wFull().h(height).rounded(7).bg(v.bg).clip();
        defer body.end();
        if (s.hits.items.len == 0) {
            v.text(c, "没有匹配的候选结构体", 14, v.muted);
            return;
        }
        var scroll: ?f32 = null;
        if (s.reveal) {
            const top = ui.scrollOffset(c, c.peekId(null), .y);
            const y: f32 = @floatFromInt((s.selected orelse 0) * step);
            if (s.selected == null or y < top) scroll = y else if (y + step > top + height) scroll = y + step - height;
            s.reveal = false;
        }
        var items = ui.list(c, .{ .count = s.hits.items.len, .row_height = step, .scroll_to = scroll });
        defer items.end();
        while (items.next()) |i| {
            const index = s.hits.items[i];
            const item = s.review.choices[index];
            const active = i == s.selected;
            const origin: []const u8 = if (item.managed) "IL2CPP" else "本地";
            const name = item.model.name;
            ui.keyInt(c, index);
            const row = ui.div(c).row().wFull().h(step).px(10).gap(8).itemsCenter().bg(if (active) v.selected else v.bg).hover(v.hover).control().tooltip(name, .{});
            defer row.end();
            c.addA11y(row.index, .button, name, origin, active, true);
            const cell = ui.div(c).row().w(0).grow().clip();
            ui.text(c, name, .{ .size = 14, .mono = true, .color = if (active) v.accent else v.ink, .truncate = .ellipsis });
            cell.end();
            if (c.size.w >= 680) {
                const rows = s.review.rows;
                const first = item.model.at(rows[0].offset).?.name;
                const fields = if (rows.len == 1) first else c.print("{s}, {s}{s}", .{ first, item.model.at(rows[1].offset).?.name, if (rows.len > 2) ", …" else "" });
                const preview_cell = ui.div(c).row().w(0).grow().clip();
                ui.text(c, fields, .{ .size = 13, .mono = true, .color = v.muted, .truncate = .ellipsis });
                preview_cell.end();
            }
            v.text(c, origin, 12, if (item.managed) v.blue else v.mint);
            if (row.clicked()) {
                s.selected = i;
                c.changed = true;
            }
        }
    }
};

pub fn available(w: *const W) bool {
    if (w.current.kind != .pseudocode or w.show_list or !w.canAnnotate()) return false;
    const t = w.source.selected(w.page().?) orelse return false;
    return t.local();
}

pub fn open(w: *W) void {
    const s = &w.pointer_guess;
    s.deinit(w.engine.gpa);
    s.generation = w.page().?.generation;
    s.token = w.source.token.?;
    s.revision = w.types.committed;
}

fn blocked(w: *const W, page: *const Snapshot) ?[]const u8 {
    if (w.offline) return "离线只读，请先重新关联原文件。";
    if (page.request.edits.len >= source.limit) return "本函数已有 64 条修改，请先撤销或恢复。";
    if (!w.canAnnotate()) return "正在分析或保存，请稍候。";
    return null;
}

fn apply(w: *W, c: *ui.Context, page: *const Snapshot, edit: source.Edit) void {
    const edits = page.request.edits;
    const next = c.alloc().alloc(source.Edit, edits.len + 1) catch @panic("OOM");
    @memcpy(next[0..edits.len], edits);
    next[edits.len] = edit;
    w.recompile(next);
    w.dismiss(c);
}

fn list(c: *ui.Context, page: *const Snapshot, rows: []const access.Access, choice: ?inference.Candidate) void {
    const box = ui.div(c).column().wFull().h(0).grow().clip().rounded(7).bg(v.bg);
    defer box.end();
    const step = 60;
    var items = ui.list(c, .{ .count = rows.len, .row_height = step });
    defer items.end();
    while (items.next()) |i| {
        const item = rows[i];
        const line = std.mem.trim(u8, page.lines[item.line], " \t");
        const label = item.label orelse if (choice) |it| c.print("{s}.{s}", .{ it.model.name, it.model.at(item.offset).?.name }) else "";
        const width = if (item.width) |n| c.print("{d} B", .{n}) else "宽度未知";
        const location = if (item.address) |addr| c.print("操作数 0x{x}", .{addr}) else c.print("第 {d} 行", .{item.line + 1});
        const tip = c.print("{s} · {s} · {d} 处\n{s}", .{ label, location, item.uses, line });
        ui.keyInt(c, i);
        const row = ui.div(c).column().wFull().h(step).px(10).py(7).gap(5).clip().hover(v.hover).tooltip(tip, .{});
        defer row.end();
        const info = ui.div(c).row().wFull().itemsCenter().gap(10);
        v.mono(c, c.print("+0x{x}", .{item.offset}), 14, if (item.conflict) v.red else v.blue);
        v.mono(c, width, 13, v.ink);
        const field = ui.div(c).row().grow().w(0).clip();
        ui.text(c, label, .{ .size = 14, .mono = true, .color = if (item.label != null) v.gold else v.mint, .truncate = .ellipsis });
        field.end();
        if (c.size.w >= 620) {
            v.text(c, location, 12, if (item.label != null) v.gold else v.muted);
            v.text(c, c.print("{d} 处", .{item.uses}), 12, v.muted);
        }
        info.end();
        ui.text(c, line, .{ .size = 12, .mono = true, .color = v.muted, .truncate = .ellipsis });
    }
}

pub fn view(w: *W, c: *ui.Context) void {
    const s = &w.pointer_guess;
    const page = w.cached(.pseudocode) orelse return w.dismiss(c);
    if (w.current.kind != .pseudocode or page.generation != s.generation or w.source.token != s.token or w.types.committed != s.revision) return w.dismiss(c);
    if (s.arena == null) {
        if (w.busy()) {
            v.text(c, if (w.loading == .object) "正在读取目标 ABI…" else "正在核对指令和操作数…", 14, v.muted);
            return;
        }
        s.problem = s.preview(w, page) catch |err| switch (err) {
            error.OutOfMemory => @panic("OOM"),
            else => "无法读取本地类型，请检查 C 声明。",
        };
    }
    const t = page.index.tokens[s.token];
    const target = c.print("{s}  {s}  ·  {s}", .{ if (t.is("parameter")) "参数" else "局部变量", t.text, s.current });
    const heading = ui.div(c).row().wFull().gap(8).itemsCenter().clip().tooltip(target, .{});
    const name = ui.div(c).row().w(0).grow().clip();
    ui.text(c, target, .{ .size = 15, .mono = true, .color = v.ink, .truncate = .ellipsis });
    name.end();
    if (s.abi) |abi| v.text(c, c.print("{s} 估算", .{abi.label()}), 12, v.muted);
    heading.end();
    var choice: ?inference.Candidate = null;
    var proposal: ?source.Edit = null;
    const confirm = c.shortcut(.{ .key = ui.Shortcut.enter, .ctrl = true }) and !c.input.repeat;
    if (s.problem) |msg| {
        ui.text(c, msg, .{ .size = 14, .color = v.gold, .wrap = true });
    } else {
        const choices = s.review.choices;
        if (choices.len > 1) s.picker(c);
        choice = if (choices.len == 1) choices[0] else if (s.selected) |i| choices[s.hits.items[i]] else null;
        if (choice) |item| {
            const edit: source.Edit = .{ .kind = .type, .target = t.text, .parameter = t.is("parameter"), .value = c.print("{s} *", .{item.model.name}), .related = item.related };
            const line = ui.div(c).row().wFull().gap(10).itemsCenter().clip().tooltip(edit.value, .{});
            v.text(c, if (choices.len == 1) "建议类型" else "已选类型", 14, v.muted);
            const name_cell = ui.div(c).row().w(0).grow().clip();
            ui.text(c, edit.value, .{ .size = 15, .mono = true, .color = v.mint, .truncate = .ellipsis });
            name_cell.end();
            if (c.size.w >= 620) v.text(c, "应用后重新反编译，可撤销", 12, v.muted);
            line.end();
            if (edit.valid()) proposal = edit else v.text(c, "变量名或结构体名称不适用于类型断言。", 13, v.gold);
        } else {
            ui.text(c, "多个结构体符合这些访问。点击候选或按 ↑ ↓ 选择，核对下方字段后应用。", .{ .size = 13, .color = v.gold, .wrap = true });
        }
    }
    if (s.review.rows.len > 0) list(c, page, s.review.rows, choice) else v.space(c);
    const reason = blocked(w, page);
    if (reason) |text| ui.text(c, text, .{ .size = 13, .color = v.gold, .wrap = true });
    const footer = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer footer.end();
    v.space(c);
    if (v.button(c, "", "关闭", "Esc", false)) return w.dismiss(c);
    if (reason == null) {
        if (proposal) |edit| {
            if (v.button(c, "", "应用指针类型", if (c.size.w >= 520) "Ctrl+Enter" else "", true) or confirm) {
                apply(w, c, page, edit);
            }
        }
    }
}
