const std = @import("std");
const ui = @import("nanoui").ui;
const App = @import("app.zig").State;
const kuna = @import("kuna.zig");
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const a = std.testing.allocator;
const io = std.testing.io;
const root = @import("config").root;
const fixture = root ++ "/decompiler/crates/kuna-analysis/tests/fixtures/dwarf_globals_x86_64";
const android = root ++ "/tests/fixtures/android-jni/aarch64-linux-android.so";

const Marker = struct {
    rect: ui.Rect,
    selected: bool,

    fn click(m: Marker, t: *ui.Tester) void {
        t.click(m.rect.x + m.rect.w / 2, m.rect.y + m.rect.h / 2);
    }
};

fn marker(t: *ui.Tester, comptime from: []const u8, comptime to: []const u8) ?Marker {
    for (t.ctx.a11y_items.items) |item| {
        if (item.role != .button or !std.mem.eql(u8, item.label, "查看数据 " ++ to)) continue;
        if (!std.mem.startsWith(u8, item.value, "来自 " ++ from ++ " ·")) continue;
        return .{ .rect = t.ctx.node(item.node_index).rect, .selected = item.selected };
    }
    return null;
}

// 检查实际画面中两行之间有连续的绿色线，避免只画端点或在行边界断开。
fn connected(t: *ui.Tester, top: Marker, bottom: Marker) !void {
    const r = top.rect;
    try expect(r.x == bottom.rect.x and r.x >= 0 and r.w > 0 and r.x + r.w <= t.size.w);
    const first: usize = @intFromFloat(@ceil(r.y + r.h / 2));
    const end: usize = @intFromFloat(bottom.rect.y + bottom.rect.h / 2);
    const pixels = try t.render(a);
    defer pixels.deinit(a);
    try expect(first < end and end <= pixels.height);
    const x0: usize = @intFromFloat(r.x);
    const x1: usize = @intFromFloat(r.x + r.w);
    for (x0..x1) |x| {
        for (first..end) |y| {
            const i = 4 * (y * pixels.width + x);
            if (pixels.bytes[i + 1] -| pixels.bytes[i + 2] < 30) break;
        } else return;
    }
    return error.BrokenDataLine;
}

test "数据引用线 · 同一全局地址连线、选择切换、隐藏后保留列位置、点击跟随与返回" {
    var app = App.init(a, io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, app.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &app.workspace;
    w.open(fixture);
    try finish(&app, &t);
    w.openAt(0x1160, .assembly);
    try finish(&app, &t);
    try t.clickText("00001160");
    t.settle(0.12);
    const first = marker(&t, "0x1160", "0x4028") orelse return error.NoRead;
    const last = marker(&t, "0x1172", "0x4028") orelse return error.NoWrite;
    try expect(first.selected and last.selected);
    try connected(&t, first, last);
    const address = t.findText("00001160").?;
    try expect(first.rect.x + first.rect.w <= address.x + 1);
    try t.clickText("0000116b");
    t.settle(0.12);
    try expect(w.selected_address == 0x116b and !marker(&t, "0x1160", "0x4028").?.selected);
    try expect(marker(&t, "0x116b", "0x4020").?.selected);
    try expect(t.shortcut(.{ .ctrl = true, .alt = true, .key = '3' }));
    t.settle(0.12);
    try expect(marker(&t, "0x1172", "0x4028") == null and t.findText("00001160").?.x == address.x);
    try expect(t.shortcut(.{ .ctrl = true, .alt = true, .key = '3' }));
    t.settle(0.12);
    marker(&t, "0x1172", "0x4028").?.click(&t);
    try finish(&app, &t);
    try expect(w.current.kind == .hex and w.current.address == 0x4028 and w.current.data_only);
    t.key(.escape);
    try finish(&app, &t);
    try expect(w.current.kind == .assembly and w.selected_address == 0x1172);
}

test "数据引用线 · 窄屏连续反汇编只跟随合并后的 ADRL，不跟随 ADD 立即数" {
    var app = App.init(a, io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, app.content(), .{ .width = 390, .height = 760, .scale = 1 });
    defer t.deinit();
    const w = &app.workspace;
    w.open(android);
    try finish(&app, &t);
    try expect(w.jump("ordinary_lookup"));
    try finish(&app, &t);
    try expect(t.shortcut(.{ .ctrl = true, .alt = true, .key = 'a' }));
    try finish(&app, &t);
    try expect(t.hasText("000048b4") and marker(&t, "0x48b4", "0x5d3") == null);
    try expect(t.shortcut(.{ .ctrl = true, .alt = true, .key = 'a' }));
    try finish(&app, &t);
    try expect(t.shortcut(.{ .ctrl = true, .alt = true, .key = '1' }));
    try finish(&app, &t);
    try expect(w.linear.enabled and t.hasText("ADRL") and !t.hasText("000048b4"));
    try t.clickText("000048b0");
    t.settle(0.12);
    const target = marker(&t, "0x48b0", "0x5d3") orelse return error.NoMergedReference;
    try expect(target.selected and target.rect.x >= 0 and target.rect.x + target.rect.w <= 390);
    target.click(&t);
    try finish(&app, &t);
    try expect(w.current.kind == .hex and w.current.address == 0x5d3);
}

fn put(app: *App, kind: kuna.Kind, address: u64, json: []const u8) !void {
    const page = try kuna.Snapshot.restore(a, .{ .path = "linear", .kind = kind, .address = address }, json);
    errdefer page.destroy();
    try app.workspace.pages.put(a, .{ .kind = kind, .address = address }, page);
}

test "数据引用线 · 相邻函数区分内存地址、位移、跳转和已定义数据，点击只产生一次导航" {
    var app = App.init(a, io);
    defer app.deinit();
    const w = &app.workspace;
    w.inventory = try kuna.Snapshot.restore(a, .{ .kind = .functions, .path = "linear" },
        \\{"functions":[{"name":"one","address":4096,"size":1},{"name":"two","address":4097,"size":26}]}
    );
    try put(&app, .object, 0,
        \\{"format":"ELF","arch":"x86_64","imports":[],"exports":[],"symbols":[],"sections":[{"name":".text","address":4096,"size":27,"code":true,"detail":"r-x"},{"name":".data","address":8192,"size":4,"code":false,"detail":"rw-"}]}
    );
    try put(&app, .assembly, 4096,
        \\{"instructions":[{"address":4096,"bytes":"c3","mnemonic":"RET","operands":""}]}
    );
    try put(&app, .assembly, 4097,
        \\{"instructions":[{"address":4097,"bytes":"b800200000","mnemonic":"MOV","operands":"EAX,0x2000"},
        \\{"address":4102,"bytes":"8b8700200000","mnemonic":"MOV","operands":"EAX,[RDI + 0x2000]"},
        \\{"address":4108,"bytes":"8b05ee0f0000","mnemonic":"MOV","operands":"EAX,[0x2000]"},
        \\{"address":4114,"bytes":"8905e80f0000","mnemonic":"MOV","operands":"[0x2000],EAX"},
        \\{"address":4120,"bytes":"75e7","mnemonic":"JNE","operands":"0x1001"},
        \\{"address":4122,"bytes":"c3","mnemonic":"RET","operands":""}]}
    );
    try put(&app, .hex, 8192,
        \\{"start":8192,"hex":"01000000"}
    );
    try put(&app, .hex, 4114,
        \\{"start":4114,"hex":"8905e80f0000"}
    );
    try w.data_defs.restore(a, &.{.{ .page = 4114, .address = 4114, .kind = .u8, .count = 6, .endian = .little }}, &w.pages);
    w.offline = true;
    w.auto.paused = true;
    w.linear.enabled = true;
    w.filter();
    w.navigate(.{ .address = 4096, .symbol = 0 });
    var t: ui.Tester = undefined;
    try t.init(a, app.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    t.settle(0.2);
    try expect(t.hasText("db") and t.hasText("JNE"));
    try expect(marker(&t, "0x1001", "0x2000") == null and marker(&t, "0x1006", "0x2000") == null);
    try expect(marker(&t, "0x1012", "0x2000") == null and marker(&t, "0x1018", "0x1001") == null);
    const target = marker(&t, "0x100c", "0x2000") orelse return error.NoNeighborReference;
    try expect(!target.selected);
    target.click(&t);
    t.settle(0.12);
    try expect(w.current.kind == .hex and w.current.address == 0x2000);
    t.key(.escape);
    t.settle(0.12);
    try expect(w.current.kind == .assembly and w.current.address == 0x1000);
}
