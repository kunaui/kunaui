const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const v = @import("style.zig");
const Group = @import("explorer.zig").Group;
const Kind = @import("kuna.zig").Kind;
const Scope = enum { all, functions, code, strings, object, notes, vtables };
const Hit = struct {
    scope: Scope,
    label: []const u8,
    address: ?u64,
    index: usize,
    group: Group = .imports,
    owner: u64 = 0,
    kind: Kind = .assembly,
    extra: []const u8 = "",

    fn visit(h: Hit, w: *W, c: *ui.Context) void {
        w.dismiss(c);
        switch (h.scope) {
            .functions => w.select(h.index),
            .vtables => {
                w.openDialog(.vtables);
                w.vtables.pending = .{ .table = @intCast(h.owner), .slot = @intCast(h.index) };
            },
            .notes => w.seekNote(w.book.rows.items[h.index]),
            .object => {
                w.explorer.choose(w, h.group);
                w.explorer.query.clear();
                w.explorer.filter(w);
                w.explorer.cursor = h.index;
            },
            .strings => {
                w.switchTo(.strings);
                w.search.clear();
                @import("strings.zig").filter(w);
                w.string_cursor = h.index;
            },
            .code => {
                var symbol: ?usize = null;
                for (w.functions(), 0..) |f, i| {
                    if (f.address == h.owner) {
                        symbol = i;
                        break;
                    }
                }
                w.navigate(.{ .address = h.owner, .focus = h.address, .symbol = symbol, .kind = h.kind });
                if (h.kind == .pseudocode) {
                    w.panels.last_code = w.selected_address;
                    w.panels.code_line = h.index;
                    w.source = .{ .reveal = h.index };
                } else w.reveal_instruction = true;
            },
            .all => unreachable,
        }
    }

    fn title(h: Hit) []const u8 {
        return switch (h.scope) {
            .functions => "函数",
            .vtables => "虚表",
            .code => if (h.kind == .assembly) "汇编" else "伪代码",
            .notes => "标注",
            .strings => "字符串",
            .object => switch (h.group) {
                .imports => "导入",
                .exports => "导出",
                .sections => "节区",
                .symbols => "符号",
                .globals => "全局变量",
            },
            .all => unreachable,
        };
    }
};
const limit = 4096;
pub const State = struct {
    hits: std.ArrayList(Hit) = .empty,
    scope: Scope = .all,
    pages: ?usize = null,
    cursor: usize = 0,
    reveal: bool = true,

    pub fn deinit(s: *State, a: std.mem.Allocator) void {
        s.hits.deinit(a);
    }

    fn include(s: *const State, scope: Scope) bool {
        return s.scope == .all or s.scope == scope;
    }

    fn add(s: *State, w: *W, h: Hit) bool {
        s.hits.append(w.engine.gpa, h) catch @panic("OOM");
        return s.hits.items.len >= limit;
    }

    // 结果借用快照，只在搜索窗口内使用。
    fn rebuild(s: *State, w: *W) void {
        s.pages = w.pages.count();
        s.hits.clearRetainingCapacity();
        s.cursor = 0;
        s.reveal = true;
        const q = std.mem.trim(u8, w.input.text(), " \t");
        if (q.len == 0) return;
        const addr = std.fmt.parseInt(u64, if (std.ascii.startsWithIgnoreCase(q, "0x")) q[2..] else q, 16) catch null;
        if (s.include(.functions)) for (w.functions(), 0..) |f, i| {
            const name = w.book.name(f);
            const alt = w.book.managed.matching(f.address, q);
            if (addr != f.address and !matches(name, q) and !matches(f.name, q) and alt == null) continue;
            const extra = if (alt != null and !std.mem.eql(u8, name, alt.?)) alt.? else if (!std.mem.eql(u8, name, f.name)) f.name else "";
            if (s.add(w, .{ .scope = .functions, .label = name, .address = f.address, .index = i, .extra = extra })) return;
        };
        if (s.include(.notes)) for (w.book.rows.items, 0..) |n, i| {
            if (addr != n.address and !matches(n.comment, q) and !matches(n.alias, q) and !matches(n.label, q) and !(n.marked and matches("书签", q))) continue;
            const label = if (n.label.len > 0 and matches(n.label, q)) n.label else if (matches(n.alias, q)) n.alias else if (n.comment.len > 0) n.comment else if (n.label.len > 0) n.label else if (n.marked) "书签" else n.alias;
            if (s.add(w, .{ .scope = .notes, .label = label, .address = n.address, .index = i })) return;
        };
        if (s.include(.code)) {
            var it = w.pages.code();
            while (it.next()) |page| {
                const p = page.*;
                const owner = p.request.address;
                for (p.instructions, 0..) |ins, i| {
                    if (addr != ins.address and !matches(ins.mnemonic, q) and !matches(ins.operands, q) and !matches(ins.bytes, q) and !matchesInstruction(ins.mnemonic, ins.operands, q)) continue;
                    if (s.add(w, .{ .scope = .code, .label = ins.mnemonic, .extra = ins.operands, .address = ins.address, .owner = owner, .index = i })) return;
                }
                const mapped = if (addr) |address| p.sourceLine(address) else null;
                for (p.lines, 0..) |line, i| {
                    if (mapped != i and !matches(line, q)) continue;
                    const list = p.sourceAddresses(i);
                    const target = if (mapped == i) addr.? else if (list.len > 0) list[0] else owner;
                    if (s.add(w, .{ .scope = .code, .label = std.mem.trim(u8, line, " \t"), .address = target, .owner = owner, .kind = .pseudocode, .index = i })) return;
                }
            }
        }
        if (s.include(.strings)) {
            if (w.cached(.strings)) |page| for (page.strings, 0..) |str, i| {
                if (addr != str.address and !matches(str.text, q)) continue;
                if (s.add(w, .{ .scope = .strings, .label = str.text, .address = str.address, .index = i })) return;
            };
        }
        if (s.include(.vtables)) {
            if (w.cached(.object)) |page| for (page.object.?.vtables orelse &.{}, 0..) |table, i| {
                const name = w.vtables.aliases.name(table);
                if (addr == table.address or (addr != null and addr == table.rtti) or matches(table.name, q) or matches(name, q)) {
                    if (s.add(w, .{ .scope = .vtables, .label = name, .address = table.address, .owner = i, .index = 0, .extra = table.abi })) return;
                    continue;
                }
                for (table.slots, 0..) |slot, j| {
                    const method = @import("vtables.zig").label(w, slot);
                    if (addr != slot.address and (addr == null or addr != slot.target) and !matches(slot.name, q) and !matches(method, q)) continue;
                    if (s.add(w, .{ .scope = .vtables, .label = name, .address = slot.address, .owner = i, .index = j, .extra = method })) return;
                }
            };
        }
        if (s.include(.object)) {
            if (w.cached(.object)) |page| for ([_]Group{ .imports, .exports, .sections, .symbols }) |group| {
                for (group.rows(page.object.?), 0..) |item, i| {
                    if ((addr == null or addr != item.address) and !matches(item.name, q) and !matches(item.detail, q)) continue;
                    if (s.add(w, .{ .scope = .object, .label = item.name, .extra = item.detail, .address = item.address, .index = i, .group = group })) return;
                }
            };
        }
    }
};

fn matches(text: []const u8, q: []const u8) bool {
    return std.ascii.findIgnoreCase(text, q) != null;
}

fn matchesInstruction(op: []const u8, args: []const u8, q: []const u8) bool {
    const space = std.mem.findScalar(u8, q, ' ') orelse return false;
    return std.ascii.endsWithIgnoreCase(op, q[0..space]) and std.ascii.startsWithIgnoreCase(args, q[space + 1 ..]);
}

pub fn start(w: *W) void {
    w.find.scope = .all;
    w.find.rebuild(w);
}

pub fn view(w: *W, c: *ui.Context) void {
    const s = &w.find;
    const small = c.size.w < 570;
    const up = c.shortcut(.{ .key = ui.Shortcut.up }) or c.input.key == .up;
    const down = c.shortcut(.{ .key = ui.Shortcut.down }) or c.input.key == .down;
    if (up or down) {
        c.input.key = null;
        s.reveal = true;
        s.cursor = if (up) s.cursor -| 1 else @min(s.cursor + 1, s.hits.items.len -| 1);
        c.changed = true;
    }
    const field = ui.textField(c, &w.input, .{ .width = .fill, .placeholder = "名称、文本或十六进制地址" });
    const previous = if (s.pages != null and s.cursor < s.hits.items.len) s.hits.items[s.cursor] else null;
    var changed = field.changed;
    {
        const tabs = ui.div(c).row().wFull().h(30).gap(if (small) 2 else 7);
        defer tabs.end();
        for ([_]Scope{ .all, .functions, .code, .strings, .object, .notes, .vtables }, [_][]const u8{ "全部", "函数", "代码", "字符串", "结构", "标注", "虚表" }) |scope, label| {
            const active = s.scope == scope;
            ui.key(c, label);
            const tab = ui.div(c).row().w(0).grow().hFull().rounded(6).center().bg(if (active) v.selected else v.elevated).hover(v.hover).control();
            defer tab.end();
            v.text(c, label, if (small) 12 else 13, if (active) v.mint else v.muted);
            if (tab.clicked()) {
                s.scope = scope;
                w.input.focus();
                changed = true;
            }
        }
    }
    if (changed or s.pages != w.pages.count()) {
        s.rebuild(w);
        if (!changed) {
            if (previous) |hit| for (s.hits.items, 0..) |item, i| {
                if (item.scope == hit.scope and item.kind == hit.kind and item.owner == hit.owner and item.group == hit.group and item.index == hit.index) {
                    s.cursor = i;
                    break;
                }
            };
        }
    }
    const hits = s.hits.items;
    if (field.submitted and hits.len > 0) return hits[s.cursor].visit(w, c);
    const body = ui.div(c).column().wFull().h(110).grow().bg(v.bg).rounded(8).clip();
    if (hits.len == 0) {
        const empty = ui.div(c).column().grow().wFull().center().gap(12);
        ui.icon(c, "magnifyingglass", .{ .size = 24, .color = v.mint });
        v.text(c, if (w.input.text().len == 0) "输入关键词搜索工作区" else if (w.busy()) "正在建立索引…" else "没有匹配项", 14, v.muted);
        empty.end();
    } else {
        const height = if (body.interaction().rect) |r| r.h else 0;
        const scroll = @as(f32, @floatFromInt(s.cursor)) * 40 - height * 0.4;
        var rows = ui.list(c, .{ .count = hits.len, .row_height = 40, .scroll_to = if (s.reveal) @max(0, scroll) else null });
        defer rows.end();
        s.reveal = false;
        while (rows.next()) |i| {
            const h = hits[i];
            ui.keyInt(c, i);
            const row = ui.div(c).row().wFull().h(40).px(10).itemsCenter().gap(8).bg(if (i == s.cursor) v.selected else v.bg).hover(v.hover).control().tooltip(h.label, .{});
            defer row.end();
            const badge = ui.div(c).row().w(40);
            v.text(c, h.title(), 12, switch (h.scope) {
                .functions, .strings => v.mint,
                .code => v.blue,
                .notes => v.gold,
                else => v.purple,
            });
            badge.end();
            const text = ui.div(c).row().w(0).grow().clip();
            const label = if (h.extra.len == 0) h.label else c.print("{s}  {s}", .{ h.label, h.extra });
            const query = std.mem.trim(u8, w.input.text(), " \t");
            var spans: [1]ui.Span = undefined;
            const highlight: []const ui.Span = if (std.ascii.findIgnoreCase(label, query)) |offset| blk: {
                spans[0] = .{ .start = @intCast(offset), .end = @intCast(offset + query.len), .color = v.gold, .background = v.gold.alpha(0.12) };
                break :blk &spans;
            } else &.{};
            ui.richText(c, label, highlight, .{ .size = 13, .color = v.ink, .mono = true, .truncate = .ellipsis });
            text.end();
            if (h.address) |addr| v.mono(c, c.print("0x{x}", .{addr}), 12, v.muted);
            if (row.clicked()) {
                h.visit(w, c);
                break;
            }
        }
    }
    body.end();
    const footer = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer footer.end();
    v.mono(c, c.print("{d}{s}", .{ hits.len, if (hits.len == limit) "+" else "" }), 12, v.mint);
    v.text(c, if (w.busy()) "正在加载索引…" else if (w.cached(.object) == null or w.cached(.strings) == null) "部分索引不可用" else "代码仅含已分析的函数", 12, v.muted);
    v.space(c);
    if (!small) v.text(c, "上下键选择", 12, v.faint);
    v.keycap(c, "Enter");
}
