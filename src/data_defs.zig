const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const Cache = @import("project.zig").Cache;
const Page = @import("kuna.zig").Snapshot;
const hex = @import("hex.zig");
const inspector = @import("hex_inspector.zig");
const v = @import("style.zig");
const Allocator = std.mem.Allocator;
const max_count = 4096;

const Kind = enum {
    u8,
    u16,
    u32,
    u64,
    i8,
    i16,
    i32,
    i64,
    f32,
    f64,
    char,

    pub fn size(k: Kind) usize {
        return switch (k) {
            .u8, .i8, .char => 1,
            .u16, .i16 => 2,
            .u32, .i32, .f32 => 4,
            .u64, .i64, .f64 => 8,
        };
    }
};

// 只保存地址和解释方式。page 是原缓存键，页首可能不同于请求地址。
pub const Saved = struct {
    page: u64,
    address: u64,
    kind: Kind,
    count: usize,
    endian: std.builtin.Endian,

    fn len(d: Saved) usize {
        return d.kind.size() * d.count;
    }

    pub fn last(d: Saved) u64 {
        return d.address + (d.len() - 1);
    }

    fn valid(d: Saved, page: *const Page) bool {
        if (d.count == 0 or d.count > max_count or d.address < page.start) return false;
        const offset = d.address - page.start;
        return offset < page.count() and d.len() <= page.count() - offset;
    }

    pub fn label(d: Saved, c: *ui.Context) []const u8 {
        const name = if (d.count == 1) @tagName(d.kind) else c.print("{s}[{d}]", .{ @tagName(d.kind), d.count });
        if (d.kind.size() == 1) return name;
        return c.print("{s} · {s}", .{ name, if (d.endian == .little) "小端" else "大端" });
    }

    pub fn value(d: Saved, c: *ui.Context, raw: []const u8) []const u8 {
        var buf: [8]u8 = undefined;
        const bytes = std.fmt.hexToBytes(&buf, raw) catch unreachable;
        if (d.kind == .char) return inspector.character(c, bytes[0]);
        inline for (inspector.numeric_types) |T| {
            if (d.kind == @field(Kind, @typeName(T))) return inspector.number(c, T, bytes, d.endian).value.?;
        }
        unreachable;
    }
};

pub const State = struct {
    entries: std.ArrayList(Saved) = .empty,
    revision: usize = 0,
    draft: Saved = undefined,
    selection: usize = 0,
    pending: bool = false,

    pub fn deinit(s: *State, a: Allocator) void {
        s.entries.deinit(a);
        s.* = .{};
    }

    pub fn snapshot(s: *const State, a: Allocator) ![]const Saved {
        return a.dupe(Saved, s.entries.items);
    }

    pub fn restore(s: *State, a: Allocator, rows: []const Saved, cache: *const Cache) !void {
        var prev: ?u64 = null;
        for (rows) |d| {
            const page = cache.get(.{ .kind = .hex, .address = d.page }) orelse return error.InvalidDatabase;
            if (!d.valid(page) or (prev != null and d.address <= prev.?)) return error.InvalidDatabase;
            prev = d.last();
        }
        try s.entries.ensureTotalCapacity(a, rows.len);
        s.entries.clearRetainingCapacity();
        s.entries.appendSliceAssumeCapacity(rows);
        s.revision +%= 1;
    }

    // 定义按地址排序且互不重叠。找出包含此地址或紧随其后的第一项。
    fn index(s: *const State, address: u64) usize {
        var lo: usize = 0;
        var hi = s.entries.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (s.entries.items[mid].last() < address) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    pub fn from(s: *const State, address: u64) []const Saved {
        return s.entries.items[s.index(address)..];
    }

    pub fn at(s: *const State, address: u64) ?*const Saved {
        const i = s.index(address);
        if (i == s.entries.items.len or s.entries.items[i].address > address) return null;
        return &s.entries.items[i];
    }

    pub fn overlaps(s: *const State, start: u64, end: u64) bool {
        const i = s.index(start);
        return i < s.entries.items.len and s.entries.items[i].address < end;
    }

    pub fn remove(s: *State, address: u64) void {
        _ = s.entries.orderedRemove(s.index(address));
        s.revision +%= 1;
    }

    pub fn fits(s: *const State, start: u64, end: u64, old_end: u64) bool {
        if (end >= old_end) return true;
        for (s.entries.items[s.index(end)..]) |d| {
            if (d.page == start) return false;
        }
        return true;
    }

    // 每行只查找一次，十六进制与 ASCII 两栏共用结果。
    pub fn cover(s: *const State, start: u64, out: []?*const Saved) void {
        @memset(out, null);
        for (s.entries.items[s.index(start)..]) |*d| {
            const offset = d.address -| start;
            if (offset >= out.len) break;
            const end = @min(out.len - 1, d.last() - start) + 1;
            @memset(out[offset..end], d);
        }
    }

    fn problem(s: *const State, page: *const Page) ?[]const u8 {
        const d = s.draft;
        if (d.count == 0 or d.count > max_count) return "元素个数须为 1 至 4096";
        if (!d.valid(page)) return "数据超出缓存页";
        if (s.selection > 0 and d.len() > s.selection) return "数据超出选区";
        var i = s.index(d.address);
        const rows = s.entries.items;
        if (i < rows.len and rows[i].address == d.address) i += 1;
        if (i < rows.len and rows[i].address <= d.last()) return "与已有数据重叠";
        return null;
    }

    fn commit(s: *State, w: *W, c: *ui.Context, clear: bool) void {
        if (w.database != null) return;
        const i = s.index(s.draft.address);
        if (clear) {
            _ = s.entries.orderedRemove(i);
        } else if (i < s.entries.items.len and s.entries.items[i].address == s.draft.address) {
            if (std.meta.eql(s.entries.items[i], s.draft)) return w.dismiss(c);
            s.entries.items[i] = s.draft;
        } else s.entries.insert(w.engine.gpa, i, s.draft) catch @panic("OOM");
        s.revision +%= 1;
        w.listing.clear();
        w.operand = null;
        w.register_name = "";
        if (w.current.kind == .assembly) w.reveal_instruction = true;
        w.book.dirty = true;
        @import("notes.zig").changed(w, false);
        w.dismiss(c);
    }
};

pub fn canOpen(w: *const W) bool {
    if (w.inventory == null or w.show_list or w.database != null or w.loading == .functions) return false;
    const page = w.cached(.hex) orelse return !w.offline and !w.busy() and (w.current.kind == .assembly or w.current.kind == .graph);
    return hex.dataTarget(w, page) != null;
}

fn setCount(w: *W, n: usize) void {
    var buf: [20]u8 = undefined;
    w.input.set(std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable);
    w.input.want_selection = .{ 0, w.input.text().len };
}

pub fn open(w: *W) void {
    const s = &w.data_defs;
    s.pending = true;
    const page = w.cached(.hex) orelse return;
    var target = hex.dataTarget(w, page) orelse return;
    if (w.current.kind == .assembly) {
        const selection = @import("listing_selection.zig");
        if (w.cached(.assembly)) |code| {
            if (selection.range(w, code)) |r| {
                const first = code.instructions[r.first].address;
                const last = code.instructions[r.end - 1];
                if (selection.partial(w, code) == null and first >= page.start and last.address >= first) {
                    target = .{ .address = first, .selected = (last.address - first) +| (last.bytes.len / 2) };
                }
            }
        }
    }
    s.pending = false;
    if (s.at(target.address)) |old| {
        s.draft = old.*;
        s.selection = 0;
    } else {
        s.selection = target.selected;
        s.draft = .{
            .page = page.request.address,
            .address = target.address,
            .kind = .u8,
            .count = @max(1, target.selected),
            .endian = w.hex_selection.endian,
        };
    }
    setCount(w, s.draft.count);
    w.input.focus();
}

fn choices(w: *W, c: *ui.Context, kinds: []const Kind) void {
    const s = &w.data_defs;
    const row = ui.div(c).row().wFull().itemsCenter().gap(5);
    defer row.end();
    for (kinds) |k| {
        if (!v.segment(c, @tagName(k), s.draft.kind == k)) continue;
        const old_size = s.draft.kind.size();
        if (s.selection != 0 and s.selection % old_size == 0 and s.draft.count == s.selection / old_size) {
            setCount(w, @max(1, s.selection / k.size()));
        }
        s.draft.kind = k;
    }
}

fn preview(c: *ui.Context, page: *const Page, d: Saved) void {
    const line = ui.div(c).row().wFull().itemsCenter().gap(7);
    v.text(c, "预览", 12, v.muted);
    v.text(c, d.label(c), 13, v.purple);
    v.space(c);
    v.mono(c, c.print("{d} B", .{d.len()}), 12, v.mint);
    line.end();
    const box = ui.div(c).column().wFull().grow().clip().bg(v.bg).rounded(6).px(8);
    defer box.end();
    const width = d.kind.size();
    ui.key(c, c.print("data-{x}-{s}-{d}", .{ d.address, @tagName(d.kind), d.count }));
    var rows = ui.list(c, .{ .count = d.count, .row_height = 26 });
    defer rows.end();
    while (rows.next()) |i| {
        const address = d.address + i * width;
        const raw = page.hex[(address - page.start) * 2 ..][0 .. width * 2];
        const row = ui.div(c).row().wFull().h(26).itemsCenter().gap(8).clip();
        defer row.end();
        v.mono(c, c.print("[{d}]", .{i}), 12, v.faint);
        if (c.size.w >= 550) v.mono(c, c.print("0x{x}", .{address}), 12, v.muted);
        if (c.size.w >= 490 or width <= 4) v.mono(c, raw, 12, v.blue);
        v.space(c);
        v.mono(c, d.value(c, raw), 13, v.ink);
    }
}

pub fn view(w: *W, c: *ui.Context) void {
    const s = &w.data_defs;
    if (s.pending and w.cached(.hex) != null) open(w);
    if (s.pending) {
        v.text(c, if (w.loading != null) "正在读取字节…" else "无法读取选中地址的字节。", 13, v.muted);
        if (v.button(c, "", "关闭", "Esc", false)) w.dismiss(c);
        return;
    }
    const d = &s.draft;
    const page = w.pages.get(.{ .kind = .hex, .address = d.page }) orelse return w.dismiss(c);
    const editing = s.at(d.address) != null;
    const addr = ui.div(c).row().wFull().itemsCenter().gap(8);
    v.mono(c, c.print("0x{x}", .{d.address}), 14, v.mint);
    v.space(c);
    if (s.selection > 0) v.text(c, c.print("选区 {d} B", .{s.selection}), 12, v.muted) else v.text(c, "仅保存到数据库", 12, v.muted);
    addr.end();
    choices(w, c, &.{ .u8, .u16, .u32, .u64 });
    choices(w, c, &.{ .i8, .i16, .i32, .i64 });
    choices(w, c, &.{ .f32, .f64, .char });
    const controls = ui.div(c).row().wFull().itemsCenter().gap(8);
    v.text(c, "个数", 13, v.muted);
    const field = ui.div(c).row().w(0).grow();
    const input = ui.textField(c, &w.input, .{ .width = .fill, .mono = true, .placeholder = "1–4096" });
    field.end();
    d.count = std.fmt.parseInt(usize, std.mem.trim(u8, w.input.text(), " \t"), 10) catch 0;
    if (d.kind.size() > 1) {
        if (v.segment(c, "小端", d.endian == .little)) d.endian = .little;
        if (v.segment(c, "大端", d.endian == .big)) d.endian = .big;
    } else v.text(c, "每项 1 B", 12, v.muted);
    controls.end();
    const issue = s.problem(page) orelse if (w.definitions.overlap(d.address, d.last() +| 1) != null) @as(?[]const u8, "与代码定义重叠，请先取消定义。") else null;
    if (issue) |msg| {
        const error_box = ui.div(c).column().wFull().grow().center().bg(v.bg).rounded(6);
        v.text(c, msg, 13, v.red);
        error_box.end();
    } else preview(c, page, d.*);
    const footer = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer footer.end();
    if (editing and v.discardButton(c, "清除定义")) return s.commit(w, c, true);
    v.space(c);
    if (v.button(c, "", "取消", "", false)) return w.dismiss(c);
    if (issue == null and (v.button(c, "checkmark", "应用", "", true) or input.submitted or (c.focus == 0 and c.input.key == .enter))) {
        c.input.key = null;
        s.commit(w, c, false);
    }
}
