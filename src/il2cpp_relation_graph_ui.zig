const std = @import("std");
const ui = @import("nanoui").ui;
const C = ui.Context;
const v = @import("style.zig");
const meta = @import("il2cpp_metadata.zig");
const graph = @import("il2cpp_relation_graph.zig");
const types = @import("il2cpp_types.zig");
const dispatch = @import("il2cpp_interfaces.zig");
const generic = @import("il2cpp_generics.zig");

pub const Action = union(enum) { focus: usize, members: usize, api: u32, method: dispatch.Match, slots, back };

fn name(c: *C, item: meta.Class) []const u8 {
    return if (item.namespace.len == 0) item.name else c.print("{s}.{s}", .{ item.namespace, item.name });
}

fn label(c: *C, text: []const u8, color: ui.Color) void {
    ui.text(c, text, .{ .size = 13, .mono = true, .color = color, .truncate = .ellipsis });
}

fn edgeName(c: *C, data: meta.Metadata, ctx: ?types.Context, edge: graph.Edge, reverse: bool) []const u8 {
    if (!reverse and ctx != null and edge.type_index != null) {
        var buf: types.Buffer = undefined;
        const text = generic.typeName(ctx.?, edge.type_index.?, &buf);
        if (text.len > 0) return c.alloc().dupe(u8, text) catch @panic("OOM");
    }
    if (edge.owner) |idx| return name(c, data.classes[idx]);
    return c.print("type#{d}", .{edge.type_index.?});
}

fn lines(c: *C, count: usize, reverse: bool) void {
    const row = ui.div(c).row().wFull().h(22).clip();
    defer row.end();
    const rect = row.interaction().rect orelse return;
    const cv = ui.canvas(c, .{ .width = .fill, .height = .fill });
    const pitch = (rect.w + 6) / @as(f32, @floatFromInt(count));
    const stroke: ui.Stroke = .{ .width = 1.4, .color = v.faint };
    const center = rect.w / 2;
    cv.line(.{ .x = center, .y = if (reverse) 0 else 22 }, .{ .x = center, .y = 11 }, stroke);
    if (count > 1) cv.line(.{ .x = pitch / 2 - 3, .y = 11 }, .{ .x = rect.w - pitch / 2 + 3, .y = 11 }, stroke);
    for (0..count) |i| {
        const x = pitch * (@as(f32, @floatFromInt(i)) + 0.5) - 3;
        cv.line(.{ .x = x, .y = 11 }, .{ .x = x, .y = if (reverse) 22 else 0 }, stroke);
        if (!reverse or i == 0) {
            const tip = if (reverse) center else x;
            cv.triangle(.{ .x = tip, .y = 0 }, .{ .x = tip - 4, .y = 6 }, .{ .x = tip + 4, .y = 6 }, v.faint, 0);
        }
    }
}

fn relatives(c: *C, data: meta.Metadata, ctx: ?types.Context, edges: []const graph.Edge, offset: *usize, step: usize, reverse: bool) ?Action {
    ui.key(c, if (reverse) "derived" else "bases");
    const head = ui.div(c).row().wFull().h(30).gap(6).itemsCenter();
    const title = if (reverse) "派生类与实现类" else "基类与接口";
    v.text(c, c.print("{s} · {d}", .{ title, edges.len }), 12, v.muted);
    offset.* = @min(offset.*, edges.len -| 1) / step * step;
    v.space(c);
    if (edges.len > step) {
        v.mono(c, c.print("{d}–{d}", .{ offset.* + 1, @min(offset.* + step, edges.len) }), 11, v.faint);
        if (v.tool(c, "chevron.left", "上一页", offset.* > 0)) offset.* -|= step;
        if (v.tool(c, "chevron.right", "下一页", offset.* + step < edges.len)) offset.* += step;
    }
    head.end();
    if (edges.len == 0) return null;
    const page = edges[offset.*..@min(edges.len, offset.* + step)];
    if (reverse) lines(c, page.len, true);
    var action: ?Action = null;
    const row = ui.div(c).row().wFull().h(67).gap(6);
    for (page, 0..) |edge, i| {
        ui.keyInt(c, offset.* + i);
        const text = edgeName(c, data, ctx, edge, reverse);
        const card = ui.div(c).column().w(0).grow().h(67).px(8).justifyCenter().rounded(8).bg(v.panel).border(v.border).clip().tooltip(text, .{});
        defer card.end();
        const button = ui.div(c).row().wFull().h(26).itemsCenter().clip();
        if (edge.owner) |id| if (button.hover(v.hover).control().clicked()) {
            action = .{ .focus = id };
        };
        label(c, text, if (edge.owner == null) v.faint else v.ink);
        button.end();
        const foot = ui.div(c).row().wFull().h(28).gap(4).itemsCenter();
        if (edge.interface) {
            v.text(c, if (reverse) "实现类" else "接口", 11, v.gold);
            if (!reverse and ctx != null and edge.owner != null) {
                v.space(c);
                if (v.button(c, "", "映射", "", false)) action = .{ .api = edge.type_index.? };
            }
        } else v.text(c, if (reverse) "派生类" else "基类", 11, v.accent);
        foot.end();
    }
    row.end();
    if (!reverse) lines(c, page.len, false);
    return action;
}

pub fn prepare(index: *graph.Index, gpa: std.mem.Allocator, data: meta.Metadata, ctx: ?types.Context, generation: usize, c: *C, selected: usize) ?Action {
    index.prepare(gpa, data, ctx, generation) catch return null;
    index.select(selected);
    if (index.slots) {
        if (v.button(c, "chevron.left", "返回关系图", "", false)) {
            index.slots = false;
            return .back;
        }
        return slotsView(index, c, data, ctx, selected);
    }
    return view(index, c, data, ctx, selected);
}

pub fn view(index: *graph.Index, c: *C, data: meta.Metadata, ctx: ?types.Context, selected: usize) ?Action {
    const root = ui.div(c).column().wFull().grow().p(8).rounded(8).bg(v.bg).scrollY();
    defer root.end();
    const width = if (root.interaction().rect) |r| r.w else 0;
    const step: usize = if (width >= 530) 3 else if (width >= 310) 2 else 1;
    const upper = relatives(c, data, ctx, index.neighbors(selected, false), &index.above, step, false);
    const class = data.classes[selected];
    const text = name(c, class);
    const center = ui.div(c).row().wFull().h(62).px(10).gap(6).itemsCenter().rounded(9).bg(v.selected).border(v.accent);
    const title = ui.div(c).column().grow().w(0).gap(4).clip().control().tooltip(text, .{});
    label(c, text, v.mint);
    v.text(c, c.print("#{d} · {d} 方法 · {d} 字段", .{ selected, class.methods.len, class.fields.len }), 11, v.muted);
    const members = title.clicked();
    title.end();
    const slots = v.button(c, "", c.print("虚槽 {d}", .{class.slots.len}), "", false);
    center.end();
    const lower = relatives(c, data, ctx, index.neighbors(selected, true), &index.below, step, true);
    if (members) return .{ .members = selected };
    if (slots) return .slots;
    return upper orelse lower;
}

pub fn slotsView(index: *graph.Index, c: *C, data: meta.Metadata, ctx: ?types.Context, owner: usize) ?Action {
    const class = data.classes[owner];
    const head = ui.div(c).row().wFull().itemsCenter().h(32).gap(6).clip();
    const api = index.api;
    const methods = if (api != null and ctx != null) dispatch.map(ctx.?, owner, api.?) else &.{};
    const n = graph.slotCount(api, methods.len, class.slots.len);
    if (api) |id| {
        if (v.button(c, "", "全部虚槽", "", false)) index.api = null;
        label(c, edgeName(c, data, ctx, .{ .interface = true, .owner = null, .type_index = id }, false), v.gold);
    } else label(c, c.print("{s} · {d} 个虚槽", .{ class.name, n }), v.mint);
    head.end();
    if (n == 0) {
        v.text(c, if (api != null) "没有接口方法" else "此类型没有虚槽记录", 13, v.faint);
        return null;
    }
    ui.keyInt(c, if (api) |id| @as(usize, id) + 1 else 0);
    var list = ui.list(c, .{ .count = n, .row_height = 54 });
    defer list.end();
    var action: ?Action = null;
    while (list.next()) |i| {
        ui.keyInt(c, i);
        const offline: dispatch.Match = .{ .status = .missing, .slot = @intCast(methods[i].slot) };
        const hit: dispatch.Match = if (api) |id| if (ctx) |typed| dispatch.resolve(typed, owner, id, methods[i]) else offline else dispatch.at(data, owner, i);
        const dest = if (hit.owner) |id| data.classes[id].methods[hit.method.?] else null;
        const text = if (dest) |m| c.print("{s}::{s}", .{ data.classes[m.owner].name, m.name }) else switch (hit.status) {
            .generic => "泛型 MethodSpec · 无确定入口",
            .conflict => "映射冲突",
            else => "未解析",
        };
        const row = ui.div(c).column().wFull().h(54).px(8).justifyCenter().gap(4).bg(v.bg).rounded(6).clip().tooltip(text, .{});
        defer row.end();
        if (hit.status == .matched and row.hover(v.hover).control().clicked()) action = .{ .method = hit };
        const top = ui.div(c).row().wFull().itemsCenter().gap(7);
        if (hit.slot) |slot| v.mono(c, c.print("#{d}", .{slot}), 12, v.accent);
        const title = ui.div(c).row().w(0).grow().clip();
        label(c, text, if (hit.status == .matched) v.ink else v.gold);
        title.end();
        if (dest) |m| if (hit.status == .matched) {
            if (m.address) |va| v.mono(c, c.print("0x{x}", .{va}), 12, v.mint);
        };
        top.end();
        const detail = if (hit.status == .candidate) "仅签名候选" else if (api != null) c.print("接口槽 {d} · {s}", .{ methods[i].slot, methods[i].name }) else c.print("0x{x:0>8} · {s}", .{ class.slots[i], if (hit.owner == null) "无可验证目标" else if (hit.owner == owner) "本类" else "继承" });
        v.text(c, detail, 11, v.muted);
    }
    return action;
}
