const std = @import("std");
const ui = @import("nanoui").ui;
const bars = @import("scrollbars.zig");
const wheel = @import("scroll_input.zig");
const State = @import("app.zig").State;
const kuna = @import("kuna.zig");
const a = std.testing.allocator;
const expect = std.testing.expect;

const List = struct {
    id: u64,
    rect: ui.Rect,

    fn containing(t: *ui.Tester, label: []const u8) !List {
        const text = t.findText(label) orelse return error.MissingRow;
        const point: ui.Point = .{ .x = text.x + 1, .y = text.y + text.h / 2 };
        var i = t.ctx.hits.items.len;
        while (i > 0) {
            i -= 1;
            const hit = t.ctx.hits.items[i];
            if (hit.scroll and hit.rect.contains(point) and ui.scrollMax(&t.ctx, hit.id) > 0)
                return .{ .id = hit.id, .rect = hit.rect };
        }
        return error.MissingList;
    }

    fn dragEnd(list: List, t: *ui.Tester) !void {
        const r = list.rect;
        t.drag(r.x + r.w - 5, r.y + 9, r.x + r.w - 45, r.y + r.h - 2);
        const limit = ui.scrollMax(&t.ctx, list.id);
        try expect(limit > 0);
        try std.testing.expectApproxEqAbs(limit, ui.scrollOffset(&t.ctx, list.id, .y), 0.5);
    }
};

fn snapshot(kind: kuna.Kind, address: u64, data: anytype) !*kuna.Snapshot {
    const json = try std.json.Stringify.valueAlloc(a, data, .{});
    defer a.free(json);
    return kuna.Snapshot.restore(a, .{ .path = "bars.bin", .kind = kind, .address = address }, json);
}

test "函数和字符串列表可拖到底，长指令横向平移后仍能拖动右侧滑块" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();

    const w = &state.workspace;
    var functions: [128]kuna.Function = undefined;
    var instructions: [128]kuna.Instruction = undefined;
    var strings: [128]kuna.StringEntry = undefined;
    var names: [128][16]u8 = undefined;
    const operand: [240]u8 = @splat('x');
    for (0..128) |i| {
        const name = try std.fmt.bufPrint(&names[i], "function_{d}", .{i});
        functions[i] = .{ .name = name, .address = 4096 + i * 512, .size = 512 };
        instructions[i] = .{ .address = 4096 + i * 4, .bytes = "90909090", .mnemonic = "NOP", .operands = if (i == 0) &operand else "" };
        strings[i] = .{ .address = 0x40000 + i * 16, .text = if (i == 1) "second_string" else if (i == 127) "last_string" else "text", .encoding = "UTF-8" };
    }
    w.inventory = try snapshot(.functions, 0, .{ .functions = &functions });
    try w.pages.ensureUnusedCapacity(a, 2);
    w.pages.putAssumeCapacity(.{ .kind = .assembly, .address = 4096 }, try snapshot(.assembly, 4096, .{ .instructions = &instructions }));
    w.pages.putAssumeCapacity(.{ .kind = .strings, .address = 0 }, try snapshot(.strings, 0, .{ .strings = &strings }));
    w.offline = true;
    w.panels.enabled = false;
    w.filter();
    w.select(0);
    t.frame();
    t.settle(0.3);

    const side = try List.containing(&t, "function_1");
    try side.dragEnd(&t);
    try expect(t.hasText("function_127") and w.current.address == 4096);
    const code = try List.containing(&t, "00001004");
    const r = code.rect;
    const y = r.y + r.h - 5;
    const before = t.findText("00001004").?.x;
    t.drag(r.x + 10, y, r.x + 80, y);
    const left = ui.scrollOffset(&t.ctx, code.id, .x);
    try expect(left > 0 and t.findText("00001004").?.x < before);
    try code.dragEnd(&t);
    try expect(t.hasText("000011fc") and w.selected_line == 0);
    try std.testing.expectEqual(left, ui.scrollOffset(&t.ctx, code.id, .x));

    w.switchTo(.strings);
    @import("strings.zig").filter(w);
    t.frame();
    t.settle(0.3);
    const items = try List.containing(&t, "second_string");
    try items.dragEnd(&t);
    try expect(t.hasText("last_string") and w.string_cursor == 0);
    try t.clickText("last_string");
    try std.testing.expectEqual(@as(usize, 127), w.string_cursor);
}

const Sheet = struct {
    id: u64 = 0,
    clicks: usize = 0,
    covered: bool = false,

    fn view(s: *Sheet, c: *ui.Context) void {
        bars.begin(c);
        const box = ui.div(c).column().size(200, 100);
        s.id = c.peekId(null);
        var rows = bars.wideList(c, 400, .{ .count = 10, .row_height = 20 });
        while (rows.next()) |_| {
            const row = ui.div(c).row().size(400, 20).control();
            if (row.clicked()) s.clicks += 1;
            row.end();
        }
        rows.end();
        box.end();
        if (s.covered) ui.div(c).fixed().offset(0, 0).sizeFull().layer(1).occlude().end();
    }
};

test "触摸板横滚只移动指针下的宽列表，斜滚同时更新两轴，遮罩阻止穿透" {
    var sheet: Sheet = .{};
    var t: ui.Tester = undefined;
    try t.init(a, .init(&sheet, Sheet.view), .{ .width = 250, .height = 150, .scale = 1 });
    defer t.deinit();
    t.hscroll(40, 25, -12.5);
    try std.testing.expectEqual(@as(f32, 12.5), ui.scrollOffset(&t.ctx, sheet.id, .x));
    t.moveTo(225, 25);
    wheel.smooth(&t, 1, 0);
    try std.testing.expectEqual(@as(f32, 12.5), ui.scrollOffset(&t.ctx, sheet.id, .x));
    t.moveTo(40, 25);
    wheel.smooth(&t, 0.125, 0.75);
    try std.testing.expectEqual(@as(f32, 17.5), ui.scrollOffset(&t.ctx, sheet.id, .x));
    try std.testing.expectEqual(@as(f32, 30), ui.scrollOffset(&t.ctx, sheet.id, .y));
    wheel.smooth(&t, -0.25, 0);
    try std.testing.expectEqual(@as(f32, 7.5), ui.scrollOffset(&t.ctx, sheet.id, .x));
    t.setMods(.{ .shift = true });
    wheel.discrete(&t, 1);
    try std.testing.expectEqual(@as(f32, 55.5), ui.scrollOffset(&t.ctx, sheet.id, .x));
    try std.testing.expectEqual(@as(f32, 30), ui.scrollOffset(&t.ctx, sheet.id, .y));
    t.setMods(.{});
    wheel.discrete(&t, 2);
    try std.testing.expectEqual(@as(f32, 7.5), ui.scrollOffset(&t.ctx, sheet.id, .x));
    sheet.covered = true;
    t.frame();
    wheel.smooth(&t, 1, 1);
    try std.testing.expectEqual(@as(f32, 7.5), ui.scrollOffset(&t.ctx, sheet.id, .x));
    try std.testing.expectEqual(@as(f32, 30), ui.scrollOffset(&t.ctx, sheet.id, .y));
}

test "触摸板在控制流图上平移两轴，Shift 横移，Ctrl 缩放" {
    const Graph = struct {
        const blocks = [_]kuna.Block{.{ .start = 4096, .successors = &.{}, .instructions = &.{
            .{ .address = 4096, .bytes = "90", .mnemonic = "NOP", .operands = "" },
        } }};

        fn view(s: *State, c: *ui.Context) void {
            _ = s.workspace.diagram.view(c, &blocks, &s.workspace);
        }
    };
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, Graph.view), .{ .width = 800, .height = 500, .scale = 1 });
    defer t.deinit();
    t.settle(0.2);
    const camera = &state.workspace.diagram.camera;
    const origin = camera.offset;
    t.moveTo(400, 250);
    wheel.smooth(&t, 0.25, -0.5);
    try std.testing.expectApproxEqAbs(origin.x - 10, camera.offset.x, 0.01);
    try std.testing.expectApproxEqAbs(origin.y + 20, camera.offset.y, 0.01);
    t.setMods(.{ .shift = true });
    wheel.smooth(&t, 0, 0.5);
    try std.testing.expectApproxEqAbs(origin.x - 30, camera.offset.x, 0.01);
    try std.testing.expectApproxEqAbs(origin.y + 20, camera.offset.y, 0.01);
    const scale = camera.scale;
    t.setMods(.{ .ctrl = true });
    wheel.smooth(&t, 0, -1);
    try expect(camera.scale > scale);
}

test "轨道定位后可继续拖动，同一行内松手不触发点击，遮罩阻止穿透" {
    var sheet: Sheet = .{};
    var t: ui.Tester = undefined;
    try t.init(a, .init(&sheet, Sheet.view), .{ .width = 250, .height = 150, .scale = 1 });
    defer t.deinit();
    t.drag(195, 6, 195, 11);
    try std.testing.expectApproxEqAbs(@as(f32, 10), ui.scrollOffset(&t.ctx, sheet.id, .y), 0.01);
    t.down(195, 65);
    try std.testing.expectApproxEqAbs(@as(f32, 80), ui.scrollOffset(&t.ctx, sheet.id, .y), 0.01);
    t.move(215, 75);
    t.up();
    try std.testing.expectApproxEqAbs(@as(f32, 100), ui.scrollOffset(&t.ctx, sheet.id, .y), 0.01);
    t.drag(75, 95, 100, 95);
    try std.testing.expectApproxEqAbs(@as(f32, 50), ui.scrollOffset(&t.ctx, sheet.id, .x), 0.01);
    try std.testing.expectEqual(@as(usize, 0), sheet.clicks);
    sheet.covered = true;
    t.frame();
    t.drag(195, 80, 195, 20);
    t.drag(50, 95, 120, 95);
    try std.testing.expectApproxEqAbs(@as(f32, 100), ui.scrollOffset(&t.ctx, sheet.id, .y), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 50), ui.scrollOffset(&t.ctx, sheet.id, .x), 0.01);
}
