const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const Instruction = @import("kuna.zig").Instruction;
const diff = @import("instruction_diff.zig");
const finish = @import("test_support.zig").finish;
const a = std.testing.allocator;
const expect = std.testing.expect;
const sample = @import("config").root ++ "/tests/fixtures/field-offset-pointers/fields_x86_64.so";

fn ins(mnemonic: []const u8, operands: []const u8) Instruction {
    return .{ .address = 0, .bytes = "90", .mnemonic = mnemonic, .operands = operands };
}

test "比较函数按助记符和操作数对齐，区分修改与插入删除并计算相似度" {
    var left = [_]Instruction{ ins("PUSH", "RBP"), ins("MOV", "RAX,1"), ins("ADD", "RAX,1"), ins("NOP", ""), ins("RET", "") };
    left[0].address = 0x1000;
    left[0].bytes = "55";
    const right = [_]Instruction{ ins("PUSH", "RBP"), ins("MOV", "RAX,2"), ins("ADD", "RAX,1"), ins("RET", ""), ins("INT3", "") };
    var r = try diff.compare(a, &left, &right);
    defer r.deinit(a);
    const kinds = [_]diff.Kind{ .equal, .changed, .equal, .removed, .equal, .added };
    try expect(r.rows.items.len == kinds.len and r.tenths() == 600);
    for (r.rows.items, kinds) |row, k| try expect(row.kind == k);
    try expect(r.rows.items[4].left == 4 and r.rows.items[4].right == 3);
    r.swap();
    try expect(r.rows.items[3].kind == .added and r.rows.items[5].kind == .removed);
    try expect(r.rows.items[4].left == 3 and r.rows.items[4].right == 4);
}

test "比较函数空侧、重复指令及超大差异保留两侧顺序" {
    const nop = ins("NOP", "");
    const ret = ins("RET", "");
    var one = try diff.compare(a, &.{}, &.{ nop, nop, ret });
    defer one.deinit(a);
    try expect(one.counts.get(.added) == 3 and one.tenths() == 0);
    one.swap();
    try expect(one.counts.get(.removed) == 3 and one.counts.get(.added) == 0);
    var repeated = try diff.compare(a, &.{ nop, ret, nop, ret }, &.{ ret, nop, ret, nop });
    defer repeated.deinit(a);
    try expect(repeated.counts.get(.equal) == 3 and repeated.tenths() == 750);
    var left: [1025]Instruction = @splat(nop);
    var right: [1026]Instruction = @splat(ins("INT3", ""));
    left[1024] = ret;
    right[1024] = nop;
    right[1025] = ret;
    var large = try diff.compare(a, &left, &right);
    defer large.deinit(a);
    try expect(large.approximate and large.counts.get(.equal) == 2);
    try expect(large.counts.get(.changed) == 1023 and large.counts.get(.added) == 1);
    const last = large.rows.items[large.rows.items.len - 1];
    try expect(last.kind == .equal and last.left == 1024 and last.right == 1025);
}

fn show(t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .key = 'c', .ctrl = true, .alt = true }));
    t.settle(0.15);
    try expect(t.hasText("比较函数") and t.hasText("选择目标函数"));
}

fn choose(t: *ui.Tester, name: []const u8) void {
    t.typeText(name);
    t.key(.enter);
    t.settle(0.15);
}

fn click(t: *ui.Tester, label: []const u8) !void {
    try t.clickText(label);
    t.settle(0.15);
}

test "比较函数独立反汇编不写入工作区，地址跳转后可离线交换和筛选" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    w.open(sample);
    try finish(&state, &t);
    try expect(w.jump("near_leaf"));
    try finish(&state, &t);
    const base = w.cached(.assembly).?;
    const pages = w.pages.count();
    const history = w.length;
    try show(&t);
    choose(&t, "0X00001020");
    for (0..500) |_| {
        if (w.compare.loading == null) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake);
        t.frame();
    }
    t.settle(0.1);
    try expect(t.hasText("相似度 = 2 × 相同行数 ÷ 两侧指令总数") and t.hasText("0x00001020"));
    try expect(w.pages.count() == pages and w.page() == base and w.length == history);
    try expect(w.pages.get(.{ .kind = .assembly, .address = 0x1020 }) == null);
    const target = w.compare.slots[1].owned orelse return error.MissingComparison;
    const site = target.instructions[1].address;
    var buf: [18]u8 = undefined;
    try click(&t, try std.fmt.bufPrint(&buf, "0x{x:0>8}", .{site}));
    try finish(&state, &t);
    try expect(w.dialog == null and w.current.address == 0x1020 and w.current.kind == .assembly);
    try expect(w.selected_address == site and w.panels.byte == site);
    w.offline = true;
    w.book.put(a, .{ .address = 0x1000, .owner = 0x1000, .alias = "ReadNear" });
    t.resize(390, 680);
    try show(&t);
    choose(&t, "conn_leaf");
    try expect(t.hasText("目标函数没有缓存的反汇编") and w.compare.loading == null);
    try click(&t, "目标");
    choose(&t, "readnear");
    try expect(t.hasText("0x00001000") and w.compare.slots[1].owned == null);
    try click(&t, "仅看差异");
    try expect(t.hasText("全部指令") and !t.hasText("="));
    try click(&t, "交换");
    try click(&t, "全部指令");
    const label = t.findText("0x00001000") orelse return error.MissingAddress;
    try expect(label.x >= 0 and label.x + label.w <= 390);
    try click(&t, "目标");
    choose(&t, "NEAR_LEAF");
    try expect(t.hasText("相似度 100.0%"));
    t.key(.escape);
    try expect(w.dialog == null and w.current.address == 0x1020 and w.selected_address == site);
}
