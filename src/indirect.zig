const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const W = @import("workspace.zig").Workspace;
const Target = @import("convention.zig").Target;
const scan = @import("indirect_scan.zig");
const virtual = @import("virtual_call.zig");
const v = @import("style.zig");
const A = std.mem.Allocator;
const C = ui.Context;
const Page = kuna.Snapshot;

const Data = struct {
    page: *const Page,
    object: *const Page,
    revision: usize,
    assembly_id: usize,
    object_id: usize,
    functions: usize,
    size: u64,

    fn current(w: *W) ?Data {
        const page = w.cached(.assembly) orelse return null;
        const object = w.cached(.object) orelse return null;
        w.map.prepare(w);
        const owner = w.map.function(w, w.current.address);
        return .{
            .page = page,
            .object = object,
            .revision = w.data_defs.revision,
            .assembly_id = page.generation,
            .object_id = object.generation,
            .functions = w.functions().len,
            .size = if (owner) |f| if (f.address == w.current.address) f.size else 0 else 0,
        };
    }

    fn target(d: Data) ?Target {
        const obj = d.object.object.?;
        const arch = Target.detect(obj.format, obj.arch);
        return switch (arch) {
            .sysv64, .win64, .sysv32, .win32, .arm64, .win_arm64 => arch,
            else => null,
        };
    }

    fn slot(d: Data, pos: kuna.VPosition) kuna.VSlot {
        return d.object.object.?.vtables.?[pos.table].slots[pos.slot];
    }
};

const Evidence = union(enum) {
    unknown,
    ambiguous,
    overwritten,
    entry,
    binding: usize,
    method: kuna.VPosition,

    fn label(e: Evidence) []const u8 {
        return switch (e) {
            .entry => "函数入口",
            .binding => "导入槽",
            .method => "虚表槽",
            .unknown => "未知",
            .ambiguous => "未知 · 冲突",
            .overwritten => "未知 · 槽已写入",
        };
    }
};

const Row = struct {
    index: usize,
    source: usize,
    slot: ?u64 = null,
    target: ?u64 = null,
    evidence: Evidence = .unknown,

    fn byIndex(i: usize, row: Row) std.math.Order {
        return std.math.order(i, row.index);
    }

    fn known(row: Row) bool {
        return row.target != null or row.evidence == .binding;
    }

    fn label(row: Row, w: *const W, d: Data) []const u8 {
        return switch (row.evidence) {
            .entry => w.book.name(w.map.function(w, row.target.?).?),
            .binding => |idx| d.object.object.?.imports[idx].name,
            .method => |pos| @import("vtables.zig").label(w, d.slot(pos)),
            else => "目标未知",
        };
    }

    fn matches(row: Row, w: *const W, d: Data, q: []const u8, addr: ?u64) bool {
        if (q.len == 0) return true;
        const ins = d.page.instructions[row.index];
        if (addr) |n| if (n == ins.address or n == row.slot or n == row.target) return true;
        return std.ascii.findIgnoreCase(row.label(w, d), q) != null or std.ascii.findIgnoreCase(ins.operands, q) != null or
            std.ascii.findIgnoreCase(row.evidence.label(), q) != null;
    }

    fn detail(row: Row, w: *const W, c: *C, d: Data) []const u8 {
        return switch (row.evidence) {
            .binding => |idx| blk: {
                const item = d.object.object.?.imports[idx];
                break :blk c.print("导入槽 0x{x} · {s} · 运行时地址未知", .{ row.slot.?, item.detail });
            },
            .method => |pos| blk: {
                const table = d.object.object.?.vtables.?[pos.table];
                break :blk c.print("{s} · #{d} · 0x{x} → 0x{x}", .{ w.vtables.aliases.name(table), pos.slot, row.slot.?, row.target.? });
            },
            .entry => c.print("寄存器值 0x{x} 与函数入口一致", .{row.target.?}),
            .ambiguous => "同一槽位存在冲突的绑定，无法确定目标",
            .overwritten => "调用前有指令写入该槽，不能沿用原绑定",
            .unknown => if (row.slot) |addr| c.print("槽位 0x{x} 没有可验证的绑定", .{addr}) else "没有可验证的函数入口或指针来源",
        };
    }
};

fn callLine(code: *const Page, line_index: usize, site: u64) bool {
    const tokens = code.index.row(line_index);
    for (tokens, 0..) |t, i| {
        if (t.address != site or !(t.is("variable") or t.is("parameter") or t.is("function") or t.is("field"))) continue;
        for (tokens[i + 1 ..]) |next| {
            if (next.is("whitespace") or std.mem.eql(u8, next.text, ")")) continue;
            if (std.mem.eql(u8, next.text, "(")) return true;
            break;
        }
    }
    return false;
}

const Filter = enum { all, known, unknown };

pub const State = struct {
    data: ?Data = null,
    rows: std.ArrayList(Row) = .empty,
    hits: std.ArrayList(usize) = .empty,
    known: usize = 0,
    methods: usize = 0,
    source_id: ?usize = null,
    by_line: std.AutoHashMapUnmanaged(usize, ?usize) = .empty,
    refresh: bool = true,
    filter: Filter = .all,
    cursor: usize = 0,
    reveal: bool = false,

    pub fn deinit(s: *State, a: A) void {
        s.rows.deinit(a);
        s.hits.deinit(a);
        s.by_line.deinit(a);
        s.* = .{};
    }

    // 导入表允许多个名字共用地址。只对本函数用到的槽建立索引，保留冲突。
    fn collect(s: *State, w: *W, d: Data, target: Target) !void {
        if (s.data) |old| if (std.meta.eql(old, d)) return;
        const a = w.engine.gpa;
        errdefer s.deinit(a);
        const obj = d.object.object.?;
        const width: u64 = if (target == .win32 or target == .sysv32) 4 else 8;
        var slots: std.AutoHashMapUnmanaged(u64, Evidence) = .empty;
        defer slots.deinit(a);
        s.rows.clearRetainingCapacity();
        s.known = 0;
        s.methods = 0;
        s.source_id = null;
        s.refresh = true;
        var first: usize = 0;
        for (d.page.instructions, 0..) |ins, i| {
            if (ins.address < w.current.address or (d.size != 0 and ins.address - w.current.address >= d.size) or
                w.data_defs.overlaps(ins.address, ins.address +| ins.bytes.len / 2))
            {
                first = i + 1;
                continue;
            }
            const call = scan.trace(d.page, target, i, first);
            var row: Row = .{ .index = i, .source = i };
            if (call != null and call.?.value != null) {
                const value = call.?.value.?;
                row.source = value.source;
                if (value.loaded) {
                    row.slot = value.address;
                    if (call.?.overwritten) {
                        row.evidence = .overwritten;
                    } else if (virtual.slotAt(obj, value.address)) |pos| row.evidence = .{ .method = pos };
                } else if (w.map.function(w, value.address)) |f| {
                    if (f.address == value.address and w.data_defs.at(f.address) == null) {
                        row.target = f.address;
                        row.evidence = .entry;
                    }
                }
            } else if (first == 0 and i <= 12) {
                // 只有能验证 this 链的尾跳才是虚调用，普通跳转不进列表。
                if (virtual.receiverSlot(d.object, d.page, target, i)) |pos| {
                    row.source = 0;
                    row.slot = d.slot(pos).address;
                    row.evidence = .{ .method = pos };
                }
            }
            if (call == null and row.evidence != .method) continue;
            if (row.slot) |addr| {
                if (row.evidence != .overwritten and w.map.imports.contains(addr)) try slots.put(a, addr, .unknown);
            }
            try s.rows.append(a, row);
            first = i + 1;
        }
        if (slots.count() != 0) for (obj.imports, 0..) |item, i| {
            const match = slots.getPtr(item.address orelse continue) orelse continue;
            if (item.code or (item.size != 0 and item.size != width) or item.name.len == 0) continue;
            switch (match.*) {
                .unknown => match.* = .{ .binding = i },
                .binding => |prev| {
                    const old = obj.imports[prev];
                    if (!std.mem.eql(u8, old.name, item.name) or !std.mem.eql(u8, old.detail, item.detail)) match.* = .ambiguous;
                },
                else => {},
            }
        };
        for (s.rows.items) |*row| {
            if (row.slot) |addr| {
                if (slots.get(addr)) |binding| {
                    if (binding != .unknown and row.evidence != .overwritten) row.evidence = if (row.evidence == .method) .ambiguous else binding;
                }
            }
            if (row.evidence == .method) {
                row.target = d.slot(row.evidence.method).target;
                s.methods += 1;
            }
            if (row.known()) s.known += 1;
        }
        s.data = d;
    }

    // 只索引引擎精确映射的调用地址。一行有多个间接调用时不替用户选槽。
    fn mapLines(s: *State, a: A, page: *const Page, code: *const Page) !void {
        if (s.source_id == code.generation) return;
        s.source_id = null;
        s.by_line.clearRetainingCapacity();
        for (s.rows.items, 0..) |row, j| {
            for (code.sourceLinks(page.instructions[row.index].address)) |link| {
                const entry = try s.by_line.getOrPut(a, link.line);
                entry.value_ptr.* = if (entry.found_existing or row.evidence != .method) null else j;
            }
        }
        // 取函数指针和调用可能共用地址，只保留唯一可辨的调用行。
        for (s.rows.items, 0..) |row, j| {
            if (row.evidence != .method) continue;
            const site = page.instructions[row.index].address;
            const links = code.sourceLinks(site);
            if (links.len < 2) continue;
            var lone: ?usize = null;
            var callee: ?usize = null;
            var candidates: usize = 0;
            var calls: usize = 0;
            for (links) |link| {
                const value = s.by_line.getPtr(link.line).?;
                if (value.* != j) continue;
                value.* = null;
                candidates += 1;
                lone = link.line;
                if (callLine(code, link.line, site)) {
                    callee = link.line;
                    calls += 1;
                }
            }
            if (candidates == 1 or calls == 1) s.by_line.getPtr(callee orelse lone.?).?.* = j;
        }
        s.source_id = code.generation;
    }

    /// 列表和对话框共用已排除覆盖与绑定冲突的结果。
    pub fn annotations(s: *State, w: *W, page: *const Page) ?Annotations {
        const source = page.request.kind == .pseudocode;
        if ((!source and page.request.kind != .assembly) or w.current.data_only or w.cached(page.request.kind) != page) return null;
        if (source and page.links.len == 0) return null;
        const object = w.cached(.object) orelse return null;
        if (object.virtual_methods.count() == 0) return null;
        const d = Data.current(w) orelse return null;
        s.collect(w, d, d.target() orelse return null) catch return null;
        if (s.methods == 0) return null;
        if (source) s.mapLines(w.engine.gpa, d.page, page) catch return null;
        return .{ .state = s, .page = d.page, .source = source };
    }

    fn select(s: *State, w: *const W, d: Data) void {
        s.refresh = false;
        const q = std.mem.trim(u8, w.input.text(), " \t");
        const digits = if (std.ascii.startsWithIgnoreCase(q, "0x")) q[2..] else q;
        const addr = std.fmt.parseInt(u64, digits, 16) catch null;
        s.hits.clearRetainingCapacity();
        s.cursor = 0;
        s.reveal = true;
        for (s.rows.items, 0..) |row, i| {
            if (s.filter != .all and row.known() != (s.filter == .known)) continue;
            if (!row.matches(w, d, q, addr)) continue;
            if (d.page.instructions[row.index].address == (addr orelse w.selected_address)) s.cursor = s.hits.items.len;
            s.hits.appendAssumeCapacity(i);
        }
    }
};

pub const Annotations = struct {
    state: *const State,
    page: *const Page,
    source: bool,

    pub fn at(notes: Annotations, w: *const W, i: usize) ?virtual.Note {
        const rows = notes.state.rows.items;
        const idx = if (notes.source)
            (notes.state.by_line.get(i) orelse return null) orelse return null
        else
            std.sort.binarySearch(Row, rows, i, Row.byIndex) orelse return null;
        const row = rows[idx];
        if (row.evidence != .method) return null;
        const patches = &w.arm_edit.patches;
        if (patches.rows.items.len != 0) {
            for (notes.page.instructions[row.source .. row.index + 1]) |ins| {
                if (patches.find(ins.address) != null) return null;
            }
        }
        return .{ .site = notes.page.instructions[row.index].address, .pos = row.evidence.method };
    }
};

pub fn available(w: *const W) bool {
    if (w.inventory == null or w.database != null or w.busy() or w.current.data_only) return false;
    return switch (w.current.kind) {
        .assembly, .pseudocode, .graph, .hex => true,
        else => false,
    };
}

pub fn open(w: *W) void {
    w.indirect.refresh = true;
    w.indirect.filter = .all;
    w.input.clear();
    w.input.focus();
}

fn jump(w: *W, c: *C, addr: u64, kind: enum { site, slot, target }) void {
    const owner = w.map.function(w, addr);
    const start = switch (kind) {
        .site => w.current.address,
        .slot => addr,
        .target => if (owner) |f| f.address else addr,
    };
    if (w.offline and !w.pages.contains(.{ .kind = if (kind == .slot) .hex else .assembly, .address = start })) {
        w.error_message.set("离线数据库未缓存这一页，请重新关联原文件。");
        c.changed = true;
        return;
    }
    w.dismiss(c);
    switch (kind) {
        .site => w.navigate(.{ .kind = .assembly, .address = start, .symbol = w.current.symbol, .focus = addr, .byte = addr }),
        .slot => w.navigate(.{ .kind = .hex, .address = addr, .data_only = true }),
        .target => w.openAt(addr, .assembly),
    }
}

fn line(c: *C, text: []const u8, color: ui.Color) void {
    const area = ui.div(c).row().grow().w(0).clip().tooltip(text, .{});
    defer area.end();
    ui.text(c, text, .{ .size = 13, .mono = true, .color = color, .truncate = .ellipsis });
}

fn listing(w: *W, c: *C, d: Data, compact: bool) void {
    const s = &w.indirect;
    const height: f32 = 54;
    ui.key(c, "indirect-sites");
    const body = ui.div(c).column().wFull().grow().h(0).clip().rounded(6).border(v.border).bg(v.bg);
    defer body.end();
    var scroll: ?f32 = null;
    if (s.reveal) {
        if (body.interaction().rect) |r| {
            scroll = @max(0, @as(f32, @floatFromInt(s.cursor)) * height - r.h * 0.4);
            s.reveal = false;
        } else c.frameIn(0);
    }
    var list = ui.list(c, .{ .count = s.hits.items.len, .row_height = height, .scroll_to = scroll });
    defer list.end();
    while (list.next()) |i| {
        const row = s.rows.items[s.hits.items[i]];
        const ins = d.page.instructions[row.index];
        ui.keyInt(c, row.index);
        const chosen = i == s.cursor;
        const box = ui.div(c).column().wFull().h(height).px(10).py(6).gap(4).clip().bg(if (chosen) v.selected else v.bg).hover(v.hover).control();
        defer box.end();
        const top = ui.div(c).row().wFull().itemsCenter().gap(10);
        v.mono(c, c.print("0x{x}", .{ins.address}), 13, if (chosen) v.accent else v.ink);
        line(c, c.print("{s} {s}", .{ ins.mnemonic, ins.operands }), v.muted);
        top.end();
        const bottom = ui.div(c).row().wFull().itemsCenter().gap(10);
        v.text(c, row.evidence.label(), 12, if (row.known()) v.mint else v.gold);
        const name = row.label(w, d);
        line(c, name, if (row.known()) v.ink else v.muted);
        if (!compact) {
            if (row.slot) |slot| v.mono(c, c.print("[0x{x}]", .{slot}), 12, v.muted);
            if (row.target) |target| v.mono(c, c.print("→ 0x{x}", .{target}), 13, v.accent);
        }
        bottom.end();
        c.addA11y(box.index, .button, c.print("0x{x} {s} {s}", .{ ins.address, row.evidence.label(), name }), ins.operands, chosen, true);
        if (box.clicked()) {
            s.cursor = i;
            w.error_message.clear();
            c.changed = true;
        }
    }
}

fn missing(w: *W, c: *C) void {
    if (w.loading != null) return v.text(c, "正在读取反汇编和文件信息…", 14, v.muted);
    if (w.offline) return v.text(c, "离线数据库缺少反汇编或文件信息，请重新关联原文件。", 13, v.muted);
    v.text(c, w.error_message.text(), 13, v.gold);
    if (v.button(c, "", "重新加载", "", false)) w.openDialog(.indirect);
}

pub fn view(w: *W, c: *C) void {
    const s = &w.indirect;
    const d = Data.current(w) orelse return missing(w, c);
    const obj = d.object.object.?;
    const target = d.target() orelse return v.text(c, c.print("暂不支持 {s} 的间接调用分析", .{obj.arch}), 14, v.muted);
    s.collect(w, d, target) catch return v.text(c, "内存不足，无法分析间接调用。", 13, v.gold);
    var refresh = s.refresh;
    const compact = c.size.w < 620;
    const header = ui.div(c).row().wFull().gap(8).itemsCenter().clip();
    const func = w.map.function(w, w.current.address);
    line(c, c.print("0x{x}  {s}", .{ w.current.address, if (func) |f| w.book.name(f) else "" }), v.ink);
    if (d.page.truncated) v.text(c, "反汇编已截断", 12, v.gold);
    v.text(c, obj.arch, 12, v.muted);
    header.end();
    if (s.rows.items.len == 0) return v.text(c, "当前反汇编中没有间接调用", 14, v.muted);
    const up = c.shortcut(.{ .key = ui.Shortcut.up }) or c.input.key == .up;
    const down = c.shortcut(.{ .key = ui.Shortcut.down }) or c.input.key == .down;
    if (up or down) c.input.key = null;
    const input = ui.textField(c, &w.input, .{ .width = .fill, .placeholder = "搜索目标名称、操作数、调用点或槽地址" });
    const tabs = ui.div(c).row().wFull().gap(4).p(3).rounded(6).bg(v.elevated);
    inline for (.{ Filter.all, Filter.known, Filter.unknown }, .{ "全部", "有候选", "未知" }, .{ s.rows.items.len, s.known, s.rows.items.len - s.known }) |filter, label, n| {
        if (v.segment(c, c.print("{s} {d}", .{ label, n }), s.filter == filter)) {
            s.filter = filter;
            refresh = true;
            c.changed = true;
        }
    }
    tabs.end();
    if (refresh or input.changed) {
        s.hits.ensureTotalCapacity(w.engine.gpa, s.rows.items.len) catch return v.text(c, "内存不足，无法筛选间接调用。", 13, v.gold);
        s.select(w, d);
        w.error_message.clear();
    }
    if (s.hits.items.len == 0) return v.text(c, "没有匹配的调用点", 14, v.muted);
    if (up or down) {
        s.cursor = if (up) s.cursor -| 1 else @min(s.cursor + 1, s.hits.items.len - 1);
        s.reveal = true;
        w.error_message.clear();
        c.changed = true;
    }
    listing(w, c, d, compact);
    const row = s.rows.items[s.hits.items[s.cursor]];
    const ins = d.page.instructions[row.index];
    const start = d.page.instructions[row.source];
    const detail = ui.div(c).column().wFull().gap(4).clip();
    const origin = ui.div(c).row().wFull().itemsCenter().gap(8);
    v.text(c, if (row.source == row.index) "调用点" else "追踪起点", 12, v.muted);
    line(c, c.print("0x{x}  {s} {s}", .{ start.address, start.mnemonic, start.operands }), v.ink);
    origin.end();
    const info = row.detail(w, c, d);
    const tip = ui.div(c).row().wFull().clip().tooltip(info, .{});
    v.text(c, info, 13, if (row.known()) v.mint else v.gold);
    tip.end();
    detail.end();
    if (w.error_message.text().len > 0) v.text(c, w.error_message.text(), 12, v.gold);
    const foot = ui.div(c).row().wFull().gap(6).itemsCenter().clip();
    defer foot.end();
    if (!compact) v.text(c, c.print("{d}/{d}    ↑ ↓ 选择    静态候选，运行时可能不同", .{ s.cursor + 1, s.hits.items.len }), 12, v.muted);
    v.space(c);
    if (row.slot) |addr| if (v.button(c, "", "查看槽位", "", false)) return jump(w, c, addr, .slot);
    if (row.target) |addr| if (v.button(c, "", "跳转目标", "", false)) return jump(w, c, addr, .target);
    if (v.button(c, "", "跳转调用点", if (compact) "" else "Enter", true) or input.submitted or c.input.key == .enter) return jump(w, c, ins.address, .site);
}
