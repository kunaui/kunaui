const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const W = @import("workspace.zig").Workspace;
const project = @import("project.zig");
const gaps = @import("gaps.zig");
const v = @import("style.zig");
const Allocator = std.mem.Allocator;
const limit = 1024 * 1024;

pub const Code = struct {
    address: u64,
    size: u64,

    fn end(row: Code) u64 {
        return row.address +| row.size;
    }

    fn valid(row: Code) bool {
        return row.size > 0 and row.size <= limit and row.size <= std.math.maxInt(u64) - row.address;
    }
};

// 只接受无间断、首尾均落在完整指令上的解码。
pub fn complete(page: *const kuna.Snapshot, size: u64) bool {
    if (page.truncated or page.instructions.len == 0) return false;
    var cursor = page.request.address;
    for (page.instructions) |ins| {
        if (ins.address != cursor or ins.bytes.len == 0 or ins.bytes.len % 2 != 0) return false;
        cursor = std.math.add(u64, cursor, ins.bytes.len / 2) catch return false;
    }
    return cursor - page.request.address == size;
}

pub const State = struct {
    rows: std.ArrayList(Code) = .empty,
    entry: ui.TextBuffer = .{},
    selected: Code = .{ .address = 0, .size = 0 },
    upper: u64 = 0,
    waiting: bool = false,

    pub fn deinit(s: *State, a: Allocator) void {
        s.rows.deinit(a);
        s.entry.deinit();
    }

    fn index(s: *const State, address: u64) usize {
        var lo: usize = 0;
        var hi = s.rows.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (s.rows.items[mid].end() <= address) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    pub fn at(s: *const State, address: u64) ?Code {
        return s.overlap(address, address +| 1);
    }

    pub fn overlap(s: *const State, start: u64, end: u64) ?Code {
        const i = s.index(start);
        if (i == s.rows.items.len or s.rows.items[i].address >= end) return null;
        return s.rows.items[i];
    }

    pub fn restore(s: *State, a: Allocator, rows: []const Code, r: *const project.Result) !void {
        const funcs = r.inventory.?.functions;
        var last: u64 = 0;
        for (rows) |row| {
            if (!row.valid() or row.address < last or r.data_defs.overlaps(row.address, row.end())) return error.InvalidDatabase;
            const page = r.cache.get(.{ .kind = .assembly, .address = row.address }) orelse return error.InvalidDatabase;
            if (!complete(page, row.size)) return error.InvalidDatabase;
            last = row.end();
        }
        try s.rows.appendSlice(a, rows);
        // 引擎可能有同址符号，只有追加的入口必须独占范围。
        var manual: State = .{};
        defer manual.deinit(a);
        for (funcs) |f| {
            const row: Code = .{ .address = f.address, .size = f.size };
            if ((f.manual or f.original_size != null) and !row.valid()) return error.InvalidDatabase;
            if (s.overlap(f.address, f.address +| @max(1, f.size)) != null) return error.InvalidDatabase;
            if (!f.manual) continue;
            const page = r.cache.get(.{ .kind = .assembly, .address = f.address }) orelse return error.InvalidDatabase;
            if (!complete(page, f.size)) return error.InvalidDatabase;
            try manual.rows.append(a, row);
        }
        if (manual.rows.items.len == 0) return;
        std.mem.sortUnstable(Code, manual.rows.items, {}, struct {
            fn less(_: void, l: Code, h: Code) bool {
                return l.address < h.address;
            }
        }.less);
        last = 0;
        for (manual.rows.items) |row| {
            if (row.address < last) return error.InvalidDatabase;
            last = row.end();
        }
        for (funcs) |f| if (!f.manual and manual.overlap(f.address, f.address +| @max(1, f.size)) != null) return error.InvalidDatabase;
    }
};

pub fn span(w: *W, kind: kuna.Kind) u64 {
    if (w.symbol()) |f| return f.size;
    if (kind != .hex) return 0;
    return @min(gaps.span(w, w.current.address) orelse 0, gaps.page_size);
}

fn target(w: *const W) Code {
    if (w.page()) |p| switch (w.current.kind) {
        .hex => if (@import("hex.zig").dataTarget(w, p)) |t| return .{ .address = t.address, .size = t.selected },
        .assembly => if (@import("listing_selection.zig").range(w, p)) |r| {
            const first = p.instructions[r.first].address;
            const last = p.instructions[r.end - 1];
            return .{ .address = first, .size = (last.address +| last.bytes.len / 2) -| first };
        },
        else => {},
    };
    return .{ .address = w.selected_address, .size = 0 };
}

fn ready(w: *const W) bool {
    return w.inventory != null and !w.show_list and !w.busy() and w.database == null and switch (w.current.kind) {
        .assembly, .graph, .hex => true,
        else => false,
    };
}

pub fn available(w: *const W) bool {
    return ready(w) and !w.offline and w.db_diff.job == null;
}

pub fn canClear(w: *const W) bool {
    if (!ready(w)) return false;
    const addr = target(w).address;
    return w.definitions.at(addr) != null or w.data_defs.at(addr) != null;
}

fn parse(raw: []const u8) ?u64 {
    const text = std.mem.trim(u8, raw, " \t");
    return std.fmt.parseInt(u64, if (std.ascii.startsWithIgnoreCase(text, "0x")) text[2..] else text, 16) catch null;
}

fn set(field: *ui.TextBuffer, address: u64) void {
    var buf: [20]u8 = undefined;
    field.set(std.fmt.bufPrint(&buf, "0x{x}", .{address}) catch unreachable);
    field.want_selection = .{ 0, field.text().len };
}

fn suggest(w: *W, t: Code) void {
    const s = &w.definitions;
    const remaining = gaps.span(w, t.address) orelse 0;
    s.upper = t.address +| @min(limit, remaining);
    set(&w.input, if (t.size == 0) @min(s.upper, t.address +| 64) else t.end());
}

pub fn open(w: *W) void {
    const s = &w.definitions;
    s.selected = target(w);
    if (w.dialog == .undefine) return;
    if (w.dialog == .make_code and s.selected.size == 0 and w.current.symbol != null and w.data_defs.at(s.selected.address) == null) {
        w.dialog = null;
        w.openAt(s.selected.address, .assembly);
        return;
    }
    if (s.at(s.selected.address)) |old| s.selected = old;
    w.bounds.problem.clear();
    s.waiting = w.cached(.object) == null;
    set(&s.entry, s.selected.address);
    suggest(w, s.selected);
    if (s.upper == s.selected.address) s.entry.focus() else w.input.focus();
}

fn issue(w: *const W, address: u64, end: u64, function: bool) ?[]const u8 {
    if (w.definitions.upper <= address) return "请选择可执行节中尚未归属函数的地址。";
    if (end <= address) return "结束地址必须大于起始地址。";
    if (end > w.definitions.upper) return "范围超过空隙末尾或 1 MiB 上限。";
    if (w.data_defs.overlaps(address, end)) return "与数据定义重叠，请先取消定义。";
    if (w.definitions.overlap(address, end)) |row| {
        if (!function or row.address != address or row.end() != end) return "与已有代码重叠，可按原范围创建函数。";
    }
    if (function and !w.data_defs.fits(address, end, std.math.maxInt(u64))) return "新边界将截断同页数据定义。";
    return null;
}

pub fn commit(w: *W, f: kuna.Function) void {
    const s = &w.definitions;
    const i = s.index(f.address);
    const idx = if (f.manual) blk: {
        if (s.at(f.address) != null) _ = s.rows.orderedRemove(i);
        var buf: [24]u8 = undefined;
        var named = f;
        named.name = std.fmt.bufPrint(&buf, "sub_{x}", .{f.address}) catch unreachable;
        break :blk @import("function_append.zig").append(w, named);
    } else blk: {
        s.rows.insert(w.engine.gpa, i, .{ .address = f.address, .size = f.size }) catch @panic("OOM");
        break :blk null;
    };
    w.output.add(w, false, "{s} 0x{x} · {d} B", .{ if (f.manual) "创建函数" else "定义代码", f.address, f.size });
    const loc: @import("workspace.zig").Location = .{ .address = f.address, .symbol = idx };
    if (w.current.address == f.address and w.current.kind == .assembly) {
        w.history[w.cursor] = loc;
        w.visit(loc);
    } else w.navigate(loc);
}

fn clearView(w: *W, c: *ui.Context) void {
    const s = &w.definitions;
    const address = s.selected.address;
    const code = s.at(address);
    const data = w.data_defs.at(address);
    if (code == null and data == null) return w.dismiss(c);
    const addr = if (code) |r| r.address else data.?.address;
    v.mono(c, c.print("0x{x}    {s}", .{ addr, if (code) |r| c.print("代码 · {d} B", .{r.size}) else data.?.label(c) }), 14, v.accent);
    ui.text(c, "清除整项定义，保留原始字节、分析缓存和注释。", .{ .size = 13, .color = v.muted, .wrap = true });
    v.space(c);
    const actions = ui.div(c).row().wFull().gap(10).itemsCenter();
    defer actions.end();
    v.space(c);
    if (v.button(c, "", "取消", "", false)) return w.dismiss(c);
    if (v.discardButton(c, "确认清除")) {
        if (code != null) _ = s.rows.orderedRemove(s.index(addr)) else w.data_defs.remove(addr);
        w.book.dirty = true;
        w.saved = false;
        w.recovery.changed();
        w.dismiss(c);
    }
}

pub fn view(w: *W, c: *ui.Context) void {
    if (w.dialog == .undefine) return clearView(w, c);
    const s = &w.definitions;
    const function = w.dialog == .make_function;
    if (w.bounds.running) {
        v.text(c, "正在校验指令与缓存视图…", 14, v.muted);
        v.space(c);
        if (v.button(c, "", "取消分析", "Esc", false)) w.dismiss(c);
        return;
    }
    v.text(c, if (function) "函数入口" else "代码起点", 13, v.ink);
    const first = ui.textField(c, &s.entry, .{ .mono = true, .width = .fill, .placeholder = "十六进制地址" });
    const address = parse(s.entry.text());
    if (first.changed or (s.waiting and w.cached(.object) != null)) {
        if (address) |addr| suggest(w, if (addr == s.selected.address) s.selected else .{ .address = addr, .size = 0 });
        s.waiting = w.cached(.object) == null;
        w.bounds.problem.clear();
    }
    if (first.submitted) w.input.focus();
    v.text(c, "结束地址（不含）", 13, v.ink);
    const field = ui.textField(c, &w.input, .{ .mono = true, .width = .fill, .placeholder = "十六进制地址" });
    if (field.changed) w.bounds.problem.clear();
    const end = parse(w.input.text());
    const problem = if (address != null and end != null) issue(w, address.?, end.?, function) else "请输入有效的十六进制地址。";
    const size = (end orelse 0) -| (address orelse 0);
    const name = c.print("sub_{x}", .{address orelse 0});
    const detail = ui.div(c).row().wFull().itemsCenter().gap(10).clip();
    v.mono(c, if (function) name else "CODE", 13, v.accent);
    v.mono(c, c.print("{d} B", .{size}), 12, v.muted);
    v.space(c);
    if (address != null and s.upper > address.? and v.button(c, "", "至空隙末尾", "", false)) set(&w.input, s.upper);
    detail.end();
    const msg = if (w.bounds.problem.text().len > 0) w.bounds.problem.text() else problem;
    ui.text(c, msg orelse if (function) "所有指令校验通过后加入函数列表，按 N 可改名。" else "校验并标记独立代码，随后可按 P 创建函数。", .{ .size = 13, .color = if (msg != null) v.gold else v.muted, .wrap = true });
    v.space(c);
    const actions = ui.div(c).row().wFull().gap(10).itemsCenter();
    defer actions.end();
    v.space(c);
    if (v.button(c, "", "取消", "", false)) return w.dismiss(c);
    if (problem == null and available(w) and (v.button(c, "", if (function) "加入函数列表" else "应用代码", "Enter", true) or field.submitted)) {
        w.bounds.create(w, .{ .address = address.?, .size = size, .manual = function, .name = "" });
    }
}
