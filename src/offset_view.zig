const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const Instruction = @import("kuna.zig").Instruction;
const assembly = @import("assembly.zig");
const layout = @import("type_layout.zig");
const identifier = @import("source.zig").identifier;
const v = @import("style.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

// 同一地址在折叠指令和原始指令中可能有不同的操作数。
pub const Saved = struct {
    address: u64,
    operands: []const u8,
    start: usize,
    label: []const u8,

    fn less(lhs: Saved, rhs: Saved) bool {
        if (lhs.address != rhs.address) return lhs.address < rhs.address;
        return switch (std.mem.order(u8, lhs.operands, rhs.operands)) {
            .lt => true,
            .gt => false,
            .eq => lhs.start < rhs.start,
        };
    }

    fn clone(row: Saved, a: Allocator) !Saved {
        var result = row;
        result.operands = try a.dupe(u8, row.operands);
        errdefer a.free(result.operands);
        result.label = try a.dupe(u8, row.label);
        return result;
    }

    fn free(row: Saved, a: Allocator) void {
        a.free(row.operands);
        a.free(row.label);
    }
};

pub const Row = struct {
    saved: Saved,
    number: assembly.Operand,
    active: bool = false,
};

const Choice = struct {
    label: []const u8,
    size: u64,

    fn less(_: void, lhs: Choice, rhs: Choice) bool {
        return std.mem.lessThan(u8, lhs.label, rhs.label);
    }
};

// 只在 ABI 或已提交的类型改变时重建索引。原字段消失或移动后保留记录供清除。
const Cache = struct {
    arena: std.heap.ArenaAllocator,
    scratch: std.heap.ArenaAllocator,
    offset: ?u64 = null,
    revision: ?u64 = null,
    abi: ?layout.Abi = null,
    records: layout.Records = .empty,
    choices: std.ArrayList(Choice) = .empty,
    hits: std.ArrayList(usize) = .empty,
    cursor: ?usize = null,
    reveal: bool = false,

    fn sync(cache: *Cache, w: *const W) void {
        const abi = @import("field_link.zig").targetAbi(w);
        if (cache.revision == w.types.committed and cache.abi == abi) return;
        _ = cache.arena.reset(.retain_capacity);
        cache.revision = w.types.committed;
        cache.abi = abi;
        cache.offset = null;
        cache.records = if (abi) |target| layout.indexLibrary(cache.arena.allocator(), target, &w.types) catch |err| switch (err) {
            error.OutOfMemory => @panic("OOM"),
            else => .empty,
        } else .empty;
        for (w.offset_view.entries.items) |*row| {
            row.active = false;
            const label = row.saved.label;
            const dot = std.mem.findScalar(u8, label, '.').?;
            const record = cache.records.getPtr(label[0..dot]) orelse continue;
            const slot = record.slots.get(label[dot + 1 ..]) orelse continue;
            row.active = slot.offset == row.number.value;
        }
    }

    fn collect(cache: *Cache, n: assembly.Operand, previous: ?Row, query: []const u8) void {
        if (cache.offset == n.value) return cache.filter(previous, query);
        cache.offset = n.value;
        _ = cache.scratch.reset(.retain_capacity);
        const a = cache.scratch.allocator();
        cache.choices = .empty;
        cache.hits = .empty;
        var records = cache.records.iterator();
        while (records.next()) |record| {
            const offsets = record.value_ptr;
            const field = switch (offsets.at(n.value)) {
                .field => |f| f,
                else => continue,
            };
            if (field.start != n.value) continue;
            cache.choices.append(a, .{
                .label = std.fmt.allocPrint(a, "{s}.{s}", .{ record.key_ptr.*, field.name }) catch @panic("OOM"),
                .size = offsets.slots.get(field.name).?.size.bytes,
            }) catch @panic("OOM");
        }
        std.mem.sort(Choice, cache.choices.items, {}, Choice.less);
        cache.hits.ensureTotalCapacity(a, cache.choices.items.len) catch @panic("OOM");
        cache.filter(previous, query);
    }

    fn filter(cache: *Cache, previous: ?Row, query: []const u8) void {
        cache.cursor = null;
        cache.reveal = true;
        cache.hits.clearRetainingCapacity();
        const q = std.mem.trim(u8, query, " \t");
        for (cache.choices.items, 0..) |choice, i| {
            if (std.ascii.findIgnoreCase(choice.label, q) == null) continue;
            if (previous) |old| {
                if (eql(u8, choice.label, old.saved.label)) cache.cursor = cache.hits.items.len;
            }
            cache.hits.appendAssumeCapacity(i);
        }
        if (cache.hits.items.len == 1 and (previous == null or q.len != 0)) cache.cursor = 0;
    }
};

pub const State = struct {
    entries: std.ArrayList(Row) = .empty,
    cache: ?*Cache = null,
    columns: usize = 0,

    pub fn deinit(s: *State, a: Allocator) void {
        for (s.entries.items) |row| row.saved.free(a);
        s.entries.deinit(a);
        if (s.cache) |cache| {
            cache.arena.deinit();
            cache.scratch.deinit();
            a.destroy(cache);
        }
        s.* = .{};
    }

    fn initCache(s: *State, a: Allocator) !*Cache {
        if (s.cache) |cache| return cache;
        const cache = try a.create(Cache);
        cache.* = .{ .arena = .init(a), .scratch = .init(a) };
        s.cache = cache;
        return cache;
    }

    pub fn snapshot(s: *const State, a: Allocator) ![]const Saved {
        const result = try a.alloc(Saved, s.entries.items.len);
        for (s.entries.items, result) |row, *out| out.* = try row.saved.clone(a);
        return result;
    }

    pub fn restore(s: *State, a: Allocator, saved: []const Saved) !void {
        var next: State = .{};
        errdefer next.deinit(a);
        if (saved.len > 0) _ = try next.initCache(a);
        try next.entries.ensureTotalCapacity(a, saved.len);
        for (saved, 0..) |row, i| {
            if (i != 0 and !saved[i - 1].less(row)) return error.InvalidDatabase;
            const dot = std.mem.findScalar(u8, row.label, '.') orelse return error.InvalidDatabase;
            if (!identifier(row.label[0..dot]) or !identifier(row.label[dot + 1 ..])) return error.InvalidDatabase;
            if (row.operands.len > 4096 or std.mem.findScalar(u8, row.operands, 0) != null or !std.unicode.utf8ValidateSlice(row.operands)) return error.InvalidDatabase;
            const n = assembly.numberAt(row.address, row.operands, row.start) orelse return error.InvalidDatabase;
            if (n.negative) return error.InvalidDatabase;
            next.entries.appendAssumeCapacity(.{ .saved = try row.clone(a), .number = n });
        }
        next.measure();
        s.deinit(a);
        s.* = next;
    }

    fn measure(s: *State) void {
        s.columns = 0;
        var width: usize = 0;
        for (s.entries.items, 0..) |row, i| {
            if (i == 0 or s.entries.items[i - 1].number.address != row.number.address) width = 0;
            width += row.saved.label.len + 9;
            s.columns = @max(s.columns, width);
        }
    }

    pub fn extraWidth(s: *const State, advance: f32) f32 {
        return @as(f32, @floatFromInt(s.columns)) * advance;
    }

    fn index(s: *const State, ins: Instruction, start: usize) usize {
        const key: Saved = .{ .address = ins.address, .operands = ins.operands, .start = start, .label = "" };
        var lo: usize = 0;
        var hi = s.entries.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (s.entries.items[mid].saved.less(key)) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    fn commit(s: *State, w: *W, c: *ui.Context, ins: Instruction, n: assembly.Operand, label: ?[]const u8) void {
        if (w.database != null) return;
        const a = w.engine.gpa;
        const i = s.index(ins, n.start);
        if (current(w, ins, n)) |old| {
            if (label) |name| {
                if (eql(u8, name, old.saved.label)) return w.dismiss(c);
                const copy = a.dupe(u8, name) catch @panic("OOM");
                a.free(old.saved.label);
                s.entries.items[i].saved.label = copy;
                s.entries.items[i].active = true;
            } else s.entries.orderedRemove(i).saved.free(a);
        } else {
            const saved: Saved = .{ .address = ins.address, .operands = ins.operands, .start = n.start, .label = label.? };
            s.entries.insert(a, i, .{ .saved = saved.clone(a) catch @panic("OOM"), .number = n, .active = true }) catch @panic("OOM");
        }
        s.measure();
        w.book.dirty = true;
        @import("notes.zig").changed(w, false);
        w.dismiss(c);
    }
};

pub fn rows(w: *const W, ins: Instruction) []const Row {
    const s = &w.offset_view;
    const start = s.index(ins, 0);
    var end = start;
    for (s.entries.items[start..]) |row| {
        if (row.saved.address != ins.address or !eql(u8, row.saved.operands, ins.operands)) break;
        end += 1;
    }
    if (end == start) return &.{};
    s.cache.?.sync(w);
    return s.entries.items[start..end];
}

pub fn current(w: *const W, ins: Instruction, n: assembly.Operand) ?Row {
    for (rows(w, ins)) |row| if (row.number.start == n.start) return row;
    return null;
}

pub fn available(w: *const W) bool {
    const n = assembly.selected(w) orelse return false;
    if (n.negative or w.show_list or !w.canAnnotate()) return false;
    const ins = assembly.instruction(w, n) orelse return false;
    if (ins.operands.len > 4096) return false;
    return std.meta.eql(n, assembly.numberAt(n.address, ins.operands, n.start) orelse return false);
}

pub fn open(w: *W) void {
    const n = assembly.selected(w).?;
    const ins = assembly.instruction(w, n).?;
    const cache = w.offset_view.initCache(w.engine.gpa) catch @panic("OOM");
    cache.sync(w);
    cache.collect(n, current(w, ins, n), w.input.text());
}

fn choose(cache: *Cache, c: *ui.Context) void {
    if (cache.hits.items.len == 0) return;
    const up = c.shortcut(.{ .key = ui.Shortcut.up }) or c.input.key == .up;
    const down = c.shortcut(.{ .key = ui.Shortcut.down }) or c.input.key == .down;
    if (!up and !down) return;
    const last = cache.hits.items.len - 1;
    cache.cursor = if (cache.cursor) |i| (if (up) i -| 1 else @min(i + 1, last)) else if (up) last else 0;
    cache.reveal = true;
    c.input.key = null;
    c.changed = true;
}

fn list(w: *W, c: *ui.Context, cache: *Cache) void {
    const body = ui.div(c).column().wFull().h(0).grow().bg(v.bg).rounded(7).clip();
    defer body.end();
    if (cache.hits.items.len == 0) {
        const empty = ui.div(c).column().sizeFull().center().gap(6);
        defer empty.end();
        const message: []const u8 = if (w.loading == .object) "正在读取目标 ABI…" else if (cache.abi == null) "目标 ABI 未知，无法确定字段偏移" else if (w.types.text.len == 0 and w.types.managed.text.len == 0) "请先在本地类型中声明结构体" else if (cache.choices.items.len == 0) "没有字段从此偏移开始" else "没有匹配的字段";
        v.text(c, message, 13, v.muted);
        return;
    }
    const step = 34;
    var scroll: ?f32 = null;
    if (cache.reveal) {
        const y = @as(f32, @floatFromInt(cache.cursor orelse 0)) * step;
        const height = if (body.interaction().rect) |rect| rect.h else 0;
        scroll = @max(0, y - @max(0, height - step) * 0.4);
        cache.reveal = false;
    }
    var items = ui.list(c, .{ .count = cache.hits.items.len, .row_height = step, .scroll_to = scroll });
    defer items.end();
    while (items.next()) |i| {
        const index = cache.hits.items[i];
        const choice = cache.choices.items[index];
        const active = cache.cursor == i;
        ui.keyInt(c, index);
        const row = ui.div(c).row().wFull().h(step).px(10).gap(8).itemsCenter().bg(if (active) v.selected else v.bg).hover(v.hover).control().tooltip(choice.label, .{});
        defer row.end();
        const size = c.print("{d} B", .{choice.size});
        c.addA11y(row.index, .button, choice.label, size, active, true);
        const cell = ui.div(c).row().w(0).grow().clip();
        ui.text(c, choice.label, .{ .mono = true, .size = 14, .color = if (active) v.mint else v.ink, .truncate = .ellipsis });
        cell.end();
        v.mono(c, size, 12, v.muted);
        if (row.clicked()) {
            cache.cursor = i;
            w.input.focus();
            c.changed = true;
        }
    }
}

pub fn view(w: *W, c: *ui.Context) void {
    const n = assembly.selected(w) orelse return w.dismiss(c);
    const ins = assembly.instruction(w, n) orelse return w.dismiss(c);
    const cache = w.offset_view.cache.?;
    if (!std.meta.eql(n, assembly.numberAt(n.address, ins.operands, n.start) orelse return w.dismiss(c))) return w.dismiss(c);
    cache.sync(w);
    const old = current(w, ins, n);
    if (cache.offset != n.value) cache.collect(n, old, w.input.text());
    const info = ui.div(c).row().wFull().itemsCenter().gap(10).clip();
    v.mono(c, c.print("0x{x}", .{n.address}), 13, v.muted);
    v.mono(c, c.print("+0x{x}", .{n.value}), 14, v.gold);
    v.space(c);
    if (cache.abi) |abi| v.text(c, c.print("{s} 估算", .{abi.label()}), 12, v.muted);
    info.end();
    if (old) |row| {
        const text = c.print("{s}  {s}", .{ if (row.active) "当前字段" else "已失效", row.saved.label });
        ui.text(c, text, .{ .size = 13, .color = if (row.active) v.mint else v.gold, .truncate = .ellipsis });
    }
    choose(cache, c);
    if (c.shortcut(.{ .key = 'f', .ctrl = true })) {
        w.input.focus();
        w.input.want_selection = .{ 0, w.input.text().len };
    }
    const bar = ui.div(c).row().wFull().itemsCenter().gap(6);
    const search = ui.div(c).row().w(0).grow();
    const input = ui.textField(c, &w.input, .{ .width = .fill, .placeholder = "筛选结构体或字段，如 Pair.y", .size = 14 });
    search.end();
    const clear = w.input.text().len > 0 and v.tool(c, "xmark", "清除字段筛选", true);
    if (clear) {
        w.input.clear();
        w.input.focus();
    }
    if (clear or input.changed) cache.filter(old, w.input.text());
    v.mono(c, c.print("{d}/{d}", .{ cache.hits.items.len, cache.choices.items.len }), 12, v.muted);
    bar.end();
    list(w, c, cache);
    const label = if (cache.cursor) |i| cache.choices.items[cache.hits.items[i]].label else null;
    const start = if (ins.operands[n.start] == '#' or ins.operands[n.start] == '$') n.start + 1 else n.start;
    const preview = if (label) |name| c.print("{s}  {s}{s}{s}", .{ ins.mnemonic, ins.operands[0..start], name, ins.operands[n.end..] }) else c.print("{s}  {s}", .{ ins.mnemonic, ins.operands });
    const sample = ui.div(c).row().wFull().itemsCenter().gap(8).clip().tooltip(preview, .{});
    v.text(c, "预览", 12, v.muted);
    ui.text(c, preview, .{ .size = 13, .mono = true, .color = if (label != null) v.mint else v.ink, .truncate = .ellipsis });
    sample.end();
    const footer = ui.div(c).row().wFull().itemsCenter().gap(6);
    defer footer.end();
    if (old != null and v.discardButton(c, "清除偏移")) return w.offset_view.commit(w, c, ins, n, null);
    if (old == null and label == null and cache.hits.items.len > 1) v.text(c, "请选择字段", 12, v.gold);
    v.space(c);
    if (v.button(c, "", "取消", "", false)) return w.dismiss(c);
    if (label != null and (v.button(c, "checkmark", "应用", "", true) or input.submitted or (c.focus == 0 and c.input.key == .enter))) {
        c.input.key = null;
        w.offset_view.commit(w, c, ins, n, label);
    }
}
