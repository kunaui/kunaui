const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const layout = @import("tab_layout.zig");
const strip = @import("tab_strip.zig");
const v = @import("style.zig");
const C = ui.Context;
const pseudo = @import("pseudocode.zig");
const assembly = @import("assembly.zig");
const adrl = @import("adrl.zig");
const sync = @import("tab_sync.zig");
const variables = @import("variables.zig");

pub const Preview = struct {
    cursor: variables.Cursor = .{},
    viewport: ?sync.Viewport = null,
    diagram: @import("graph.zig").State = .{},
    reveal: bool = true,
    visible: usize = 0,
    first: usize = 0,
};

pub const Resize = struct { node: usize, mouse: f32, extent: f32, stacked: bool };
const gutter = 6;
const min_width = 246;

// 先测量整棵树，保证拖动分隔条时也给子窗格留出空间。
const Box = struct {
    rect: ui.Rect = .{},
    right: usize = 0,
    stacked: bool = false,
    width: f32 = min_width,
    height: f32 = 0,
    available: f32 = 0,
};
const Boxes = [layout.capacity]Box;

fn measure(w: *const W, boxes: *Boxes, i: usize, width: f32, small: bool) usize {
    const n = w.tabs.tree.nodes[i];
    const b = &boxes[i];
    b.* = .{ .available = width };
    if (n.mask != 0) {
        b.height = if (small) 104 else 206;
        return i + 1;
    }
    b.stacked = n.stacked or width < 2 * min_width + gutter;
    const child_w = if (b.stacked) width else width - min_width - gutter;
    b.right = measure(w, boxes, i + 1, child_w, small);
    const end = measure(w, boxes, b.right, child_w, small);
    const a = boxes[i + 1];
    const z = boxes[b.right];
    if (a.width + gutter + z.width > width) b.stacked = true;
    b.width = if (b.stacked) @max(a.width, z.width) else a.width + gutter + z.width;
    b.height = if (b.stacked) a.height + gutter + z.height else @max(a.height, z.height);
    return end;
}

fn divide(w: *W, c: *C, boxes: *Boxes, i: usize) void {
    const t = &w.tabs;
    const n = &t.tree.nodes[i];
    const b = boxes[i];
    const r = b.rect;
    const first = &boxes[i + 1];
    const second = &boxes[b.right];
    const vertical = b.stacked;
    const span = (if (vertical) r.h else r.w) - gutter;
    const lo = if (vertical) first.height else first.width;
    const hi = @max(lo, span - (if (vertical) second.height else second.width));
    const size = std.math.clamp(@round(span * n.ratio), lo, hi);
    var line = r;
    first.rect = r;
    second.rect = r;
    if (vertical) {
        first.rect.h = size;
        second.rect.y += size + gutter;
        second.rect.h = span - size;
        line.y += size;
        line.h = gutter;
    } else {
        first.rect.w = size;
        second.rect.x += size + gutter;
        second.rect.w = span - size;
        line.x += size;
        line.w = gutter;
    }
    ui.keyInt(c, i);
    const bar = ui.div(c).absolute().offset(line.x, line.y).size(line.w, line.h).center().bg(v.panel).hover(v.selected).control().tooltip("拖动调节分屏比例 · 双击均分", .{});
    defer bar.end();
    const hit = bar.interaction();
    const hot = hit.hovered or (t.resize != null and t.resize.?.node == i);
    const thickness: f32 = if (hot) 3 else 1;
    (if (vertical) ui.div(c).h(thickness).wFull() else ui.div(c).w(thickness).hFull()).bg(if (hot) v.blue else v.border).end();
    if (hot) c.cursor = if (vertical) .resize_up_down else .resize_left_right;
    if (strip.disabled(w, c)) return;
    const mouse = if (vertical) c.input.mouse.y else c.input.mouse.x;
    if (hit.pressed and c.input.pressed) t.resize = .{ .node = i, .mouse = mouse, .extent = size, .stacked = vertical };
    const start = t.resize orelse return;
    if (start.node != i or start.stacked != vertical) return;
    const delta = mouse - start.mouse;
    if (!hit.double_clicked and @abs(delta) < 0.5 and size == start.extent) return;
    const ratio: f32 = if (hit.double_clicked) 0.5 else std.math.clamp(std.math.clamp(start.extent + delta, lo, hi) / span, 0.05, 0.95);
    if (n.ratio == ratio) return;
    n.ratio = ratio;
    w.saved = false;
    c.changed = true;
}

fn drop(w: *W, c: *C, r: ui.Rect, group: layout.Node, width: f32) strip.Action {
    const mouse = c.input.mouse;
    if (!strip.moving(w) or r.w <= 0 or r.h <= 0 or !r.contains(mouse)) return .none;
    const drag = w.tabs.drag.?;
    if (drag.kind == null and group.mask == layout.bit(drag.tab)) return .none;
    const x = (mouse.x - r.x) / r.w - 0.5;
    const y = (mouse.y - r.y) / r.h - 0.5;
    const stacked = width < 2 * min_width + gutter or @abs(y) > @abs(x);
    const center = if (stacked) @abs(y) < 0.22 else @abs(x) < 0.22;
    const first = if (stacked) y < 0 else x < 0;
    const zone: layout.Zone = if (center) .center else if (stacked) (if (first) .top else .bottom) else if (first) .left else .right;
    if (center and drag.kind == null and group.contains(drag.tab)) return .none;
    c.cursor = .closed_hand;
    if (c.input.down) {
        var guide = r;
        if (!center) {
            if (stacked) {
                guide.h /= 2;
                if (!first) guide.y += guide.h;
            } else {
                guide.w /= 2;
                if (!first) guide.x += guide.w;
            }
        }
        const preview = ui.div(c).fixed().offset(guide.x, guide.y).size(guide.w, guide.h).layer(8).center().bg(v.blue.alpha(0.13)).border(v.blue);
        defer preview.end();
        const chip = ui.div(c).column().py(8).px(12).itemsCenter().gap(4).bg(v.elevated).rounded(7).border(v.blue);
        defer chip.end();
        v.text(c, switch (zone) {
            .top => "松开在上方分屏",
            .bottom => "松开在下方分屏",
            .left => "松开在左侧分屏",
            .right => "松开在右侧分屏",
            .center => if (drag.kind != null) "松开新建标签" else "松开合入此窗格",
        }, 13, v.ink);
        if (!center) v.text(c, if (c.input.shift) "松开后选择同步窗格" else "Shift  选择同步窗格", 12, if (c.input.shift) v.accent else v.muted);
    }
    if (c.input.released) return .{ .drop = .{ .target = group.front, .zone = zone } };
    return .none;
}

pub fn view(w: *W, c: *C, width: f32, comptime primary: anytype) void {
    const t = &w.tabs;
    strip.update(w, c);
    defer if (!c.input.down) {
        t.drag = null;
        t.resize = null;
    };
    ui.key(c, "tab-area");
    const area = ui.div(c).row().wFull().grow().clip();
    defer area.end();
    const bounds = area.interaction().rect orelse ui.Rect{ .w = width, .h = @max(1, c.size.h - 160) };
    if (t.tree.count == 1) {
        primary(w, c, width);
        return t.apply(w, c, drop(w, c, bounds, t.tree.nodes[0], width));
    }
    sync.begin(w, c);
    defer sync.sync(w, c);
    var boxes: Boxes = undefined;
    _ = measure(w, &boxes, 0, width, false);
    if (boxes[0].height > bounds.h) _ = measure(w, &boxes, 0, width, true);
    // 极小窗口临时折叠为标签栏，原有分隔和比例保持不变。
    if (boxes[0].height > bounds.h or width < min_width) {
        const column = ui.div(c).column().sizeFull();
        defer column.end();
        const action = strip.view(w, c, .{ .mask = layout.all(t.len), .front = t.active }, width);
        const body = ui.div(c).row().wFull().grow().clip();
        defer body.end();
        primary(w, c, width);
        return t.apply(w, c, action);
    }
    boxes[0].rect = .{ .w = width, .h = bounds.h };
    var action: strip.Action = .none;
    for (t.tree.nodes[0..t.tree.count], 0..) |n, i| {
        if (n.mask == 0) {
            divide(w, c, &boxes, i);
            continue;
        }
        const r = boxes[i].rect;
        ui.keyInt(c, layout.capacity + n.front);
        const tile = ui.div(c).absolute().offset(r.x, r.y).size(r.w, r.h).column().clip().bg(v.bg);
        defer tile.end();
        const selected = strip.view(w, c, n, r.w);
        if (selected != .none) action = selected;
        v.rule(c);
        const body = ui.div(c).row().wFull().grow().clip();
        defer body.end();
        if (n.front == t.active) {
            primary(w, c, r.w);
        } else if (r.h > 66) {
            if (body.control().clicked()) action = .{ .activate = n.front };
            const preview = ui.div(c).column().sizeFull().clip();
            defer preview.end();
            const a = pane(w, c, n.front, r.w);
            switch (a) {
                .none => {},
                .activate => action = .{ .activate = n.front },
                .jump => |address| action = .{ .jump = .{ .id = n.front, .address = address } },
            }
        }
        if (body.interaction().rect) |rect| {
            const target = drop(w, c, rect, n, boxes[i].available);
            if (target != .none) action = target;
        }
    }
    t.apply(w, c, action);
}

const Action = union(enum) { none, activate, jump: u64 };

fn pane(w: *W, c: *C, index: usize, width: f32) Action {
    const tab = &w.tabs.entries[index];
    const loc = &tab.history[tab.cursor];
    const kind = loc.kind;
    const indexed = if (kind == .references) @import("strings.zig").indexed(w, loc.address, .peer) else null;
    const raw_page = indexed orelse w.pages.get(.{ .kind = kind, .address = if (kind.global()) 0 else loc.address }) orelse {
        const box = ui.div(c).column().grow().wFull().center().gap(8);
        defer box.end();
        if (w.loading != null and sync.waiting(w, index)) {
            v.text(c, if (w.loading == kind) "正在分析…" else "等待分析…", 13, v.muted);
            return .none;
        }
        v.text(c, "此标签尚无缓存", 13, v.muted);
        if (v.button(c, "", "切换到此标签", "", false)) return .activate;
        return .none;
    };
    const page = @import("patch_view.zig").page(w, raw_page);
    const preview = &w.tabs.previews[index];
    const focus = loc.focus orelse loc.address;
    const source = if (kind == .assembly or kind == .graph) if (w.pages.get(.{ .kind = .pseudocode, .address = loc.address })) |raw| @import("patch_view.zig").page(w, raw) else null else null;
    const highlight = variables.Highlight.init(source, preview.cursor);
    if (kind == .graph) {
        if (preview.diagram.renderWithHighlight(c, page.blocks, w, focus, highlight)) |address| {
            loc.focus = address;
            loc.byte = null;
            preview.cursor = .{};
            return .activate;
        }
        return .none;
    }
    const columns: usize = if (width >= 568) 16 else if (width >= 340) 8 else 4;
    const calls = &w.calls;
    if (kind == .calls) calls.prepare(w.engine.gpa, page.calls, w.functions()) catch @panic("OOM");
    const node = if (kind == .calls) calls.nodes.get(loc.address) else null;
    const count = switch (kind) {
        .assembly => page.count() - adrl.index(w, page).pairs.len,
        .hex => (page.count() + columns - 1) / columns,
        .object => w.explorer.matches.items.len,
        .strings => w.results.items.len,
        .calls => if (node) |n| n.callees.len + n.callers.len + @as(usize, @intFromBool(n.recursive.len != 0)) else 0,
        else => page.count(),
    };
    if (count == 0) {
        const box = ui.div(c).column().grow().wFull().center();
        defer box.end();
        v.text(c, "暂无匹配的条目", 13, v.muted);
        return .none;
    }
    const byte = loc.byte orelse focus;
    const pairs = adrl.index(w, page);
    const selected: ?usize = switch (kind) {
        .assembly => blk: {
            const i = page.instructionAt(focus) orelse break :blk null;
            if (highlight.line != null and page.instructions[i].address != focus) break :blk null;
            break :blk pairs.visual(i);
        },
        .pseudocode => blk: {
            if (preview.cursor.page_id == null or preview.cursor.page_id == page.generation) {
                if (tab.source_line) |i| {
                    if (i < count and (page.sourceAddresses(i).len == 0 or page.sourceSlot(i, focus) != null)) break :blk i;
                }
            }
            break :blk page.sourceLine(focus);
        },
        .hex => if (byte >= page.start and byte - page.start < page.count()) @intCast((byte - page.start) / columns) else null,
        .object => w.explorer.cursor,
        .strings => w.string_cursor,
        else => null,
    };
    const h = w.fonts.active.height(kind);
    const pitch = @max(26, h);
    const target = @as(f32, @floatFromInt(selected orelse 0)) * pitch;
    const wide = kind == .pseudocode or kind == .assembly;
    const data_columns: usize = if (kind == .assembly and w.data_defs.entries.items.len > 0) 96 else 0;
    const line_width = if (wide) @max(width, 192 + @as(f32, @floatFromInt(@max(data_columns, pseudo.columns(w, page)))) * pitch * 0.45) else width;
    ui.key(c, c.print("{s}-{x}", .{ @tagName(kind), loc.address }));
    const id = c.peekId(null);
    const rect = c.rects.get(id);
    const top = ui.scrollOffset(c, id, .y);
    const reveal = preview.reveal and selected != null and (rect == null or target < top or target + pitch > top + rect.?.h);
    var list = @import("scrollbars.zig").wideList(c, line_width, .{ .count = count, .row_height = pitch, .scroll_to = if (reveal) @max(0, target - pitch * 2) else null });
    defer list.end();
    sync.remember(w, c, index, kind, id, pitch, columns);
    preview.reveal = reveal and rect == null;
    while (list.next()) |i| {
        const active = selected == i;
        const raw = if (kind == .assembly) pairs.original(i) else i;
        const pair = if (kind == .assembly) pairs.pair(raw) else null;
        const occurrence = kind == .assembly and (highlight.occurrence(page.instructions[raw].address) or (pair != null and highlight.occurrence(page.instructions[raw + 1].address)));
        const related = !active and !occurrence and switch (kind) {
            .assembly => highlight.related(page.instructions[raw].address) or (pair != null and highlight.related(page.instructions[raw + 1].address)),
            .pseudocode => selected != null and page.sourceSlot(i, focus) != null,
            else => false,
        };
        const bg = if (active) v.selected else if (occurrence) v.gold.alpha(0.10) else if (related) v.elevated else v.bg;
        ui.keyInt(c, i);
        const row = ui.div(c).row().w(line_width).h(pitch).px(10).gap(12).itemsCenter().bg(bg).hover(v.hover).control().clip();
        defer row.end();
        const clicked = row.clicked() and w.database == null and w.loading != .functions;
        switch (kind) {
            .assembly => {
                const displayed = @import("data_listing.zig").row(w, c, if (pair) |p| p.ins else page.instructions[raw]);
                const ins = displayed.ins;
                v.mono(c, c.print("{x:0>8}", .{ins.address}), 12, if (occurrence) v.gold else if (active) v.mint else if (related) v.blue else v.muted);
                var style = w.fonts.active.assembly.style();
                style.color = assembly.opcode(ins.mnemonic);
                ui.text(c, ins.mnemonic, style);
                if (displayed.data) displayed.operands(c, style, null) else assembly.operands(c, ins.operands, style.size, "");
                displayed.caption(c);
                if (pair) |p| adrl.caption(w, c, p);
                if (clicked) {
                    loc.focus = ins.address;
                    loc.byte = null;
                    preview.cursor = .{};
                }
            },
            .pseudocode => {
                v.mono(c, c.print("{d: >4}", .{i + 1}), 12, if (active) v.mint else v.muted);
                if (pseudo.previewLine(w, c, page, i, preview.cursor, focus, clicked)) |cursor| {
                    preview.cursor = cursor;
                    tab.source_line = i;
                    loc.focus = cursor.address;
                    loc.byte = null;
                }
            },
            .hex => {
                const start = i * columns;
                addressLabel(c, page.start + start, active);
                for (start..@min(page.count(), start + columns)) |j| {
                    const here = page.start + j;
                    const cell = ui.div(c).row().center().w(18).h(23).rounded(3).bg(if (here == byte) v.blue.alpha(0.25) else v.bg.alpha(0)).hover(v.elevated).control();
                    defer cell.end();
                    v.mono(c, page.hex[j * 2 ..][0..2], 12, if (here == byte) v.mint else v.ink);
                    if (cell.clicked()) {
                        loc.byte = here;
                        loc.focus = here;
                        preview.cursor = .{};
                        return .activate;
                    }
                }
            },
            .object => {
                const item = w.explorer.group.rows(page.object.?)[w.explorer.matches.items[i]];
                if (item.address) |addr| addressLabel(c, addr, active);
                v.text(c, w.explorer.label(w, item), 13, v.ink);
                if (clicked) {
                    w.explorer.cursor = i;
                    w.explorer.reveal = true;
                }
            },
            .strings => {
                const item = page.strings[w.results.items[i]];
                addressLabel(c, item.address, active);
                ui.text(c, item.text, .{ .mono = true, .size = 13, .color = v.ink, .truncate = .ellipsis });
                if (clicked) {
                    w.string_cursor = i;
                    w.reveal_string = true;
                }
            },
            .references => {
                const ref = page.references[i];
                addressLabel(c, ref.address, false);
                v.mono(c, ref.instruction, 13, v.ink);
                if (clicked) return .{ .jump = ref.address };
            },
            .calls => {
                const n = node.?;
                const incoming = i < n.callers.len;
                const sites = if (incoming) calls.links[n.callers.start + i] else if (i < n.callers.len + n.callees.len) calls.links[n.callees.start + i - n.callers.len] else n.recursive;
                const call = page.calls[sites.start];
                const addr = if (incoming) call.from else call.to;
                const other = calls.nodes.get(addr).?;
                v.text(c, if (incoming) "调用者" else if (addr == loc.address) "递归" else "被调用", 12, if (incoming) v.blue else v.mint);
                addressLabel(c, call.site, false);
                v.text(c, if (other.symbol) |idx| w.book.name(w.functions()[idx]) else c.print("0x{x}", .{addr}), 13, v.ink);
                if (clicked) return .{ .jump = call.site };
            },
            .functions, .graph => unreachable,
        }
        if (clicked) return .activate;
    }
    return .none;
}

fn addressLabel(c: *C, address: u64, active: bool) void {
    v.mono(c, c.print("{x:0>8}", .{address}), 12, if (active) v.mint else v.muted);
}
