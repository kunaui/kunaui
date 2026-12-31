const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const State = @import("app.zig").State;
const finish = @import("test_support.zig").finish;
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const sample = @import("config").root ++ "/decompiler/crates/kuna-analysis/tests/fixtures/itaniumrtti_x86_64.so";

fn contains(text: []const u8, part: []const u8) bool {
    return std.mem.find(u8, text, part) != null;
}

test "虚函数签名 · Shape 和 Circle 预览可编辑，第二条失败整批回滚，成功后一起撤销" {
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(sample);
    try finish(&state, &t);
    // 去符号样本的 area 在两张表中均为第 2 槽。
    const shape = @import("project.zig").Key{ .kind = .pseudocode, .address = 0x14b8 };
    const circle = @import("project.zig").Key{ .kind = .pseudocode, .address = 0x158a };
    for ([_]u64{ circle.address, shape.address }) |addr| {
        w.navigate(.{ .kind = .pseudocode, .address = addr });
        try finish(&state, &t);
    }
    const base = w.pages.get(shape).?;
    w.openDialog(.vtables);
    try finish(&state, &t);
    try t.clickText("传播签名");
    t.settle(0.2);
    try expect(t.containsText("传播签名 · #2 · shapes::Shape") and t.hasText("shapes::Circle"));
    try expect(contains(base.code, "shapes::Shape::vfunc_2"));
    try equal("int vfunc_2(void *self,int a1);", w.input.text());
    try t.clickText("生成预览");
    t.settle(0.15);
    try expect(t.containsText("待更新 2") and w.types.batch == null and !w.book.dirty);
    try t.clickText("应用签名");
    try finish(&state, &t);
    try expect(w.types.success and w.pages.get(circle).?.request.edits.len == 1);
    t.key(.escape);
    try expect(t.shortcut(.{ .key = 'z', .ctrl = true }));
    try finish(&state, &t);
    const prior_shape = w.pages.get(shape).?;
    const prior_circle = w.pages.get(circle).?;
    try expect(prior_shape.request.edits.len == 0 and prior_circle.request.edits.len == 0);
    w.openDialog(.vtables);
    try finish(&state, &t);
    try t.clickText("传播签名");
    t.settle(0.15);
    w.input.set("unsigned int area(void *self, int scale);");
    t.settle(0.1);
    try t.clickText("生成预览");
    t.settle(0.2);
    const first = "0x14b8: unsigned int area(void *self, int scale);\n";
    const expected = first ++ "0x158a: unsigned int area(void *self, int scale);";
    try equal(expected, w.input.text());
    try expect(t.containsText("待更新 2") and w.types.batch == null);
    w.input.set(first ++ "0x158a: short long invalid(void);");
    t.settle(0.1);
    try t.clickText("应用签名");
    try finish(&state, &t);
    try expect(!w.types.success and contains(w.types.message.text(), "0x158a"));
    try expect(w.pages.get(shape).? == prior_shape and w.pages.get(circle).? == prior_circle);
    w.input.set(expected);
    t.settle(0.1);
    try t.clickText("应用签名");
    try finish(&state, &t);
    try expect(w.types.success and w.book.dirty);
    for ([_]@TypeOf(shape){ shape, circle }) |key| {
        const page = w.pages.get(key).?;
        try expect(contains(page.code, "unsigned int ") and contains(page.code, "scale"));
        try equal("unsigned int area(void *self, int scale)", page.request.edits[0].value);
    }
    t.key(.escape);
    t.settle(0.1);
    try expect(t.shortcut(.{ .key = 'z', .ctrl = true }));
    try finish(&state, &t);
    try expect(w.pages.get(shape).?.request.edits.len == 0 and w.pages.get(circle).?.request.edits.len == 0);
}

const header_json =
    \\{"format":"Elf","arch":"X86_64","imports":[],"exports":[],"sections":[],"symbols":[],"vtable_revision":2,"vtables":[
;

fn open(state: *State, t: *ui.Tester, data: []const u8) !void {
    const w = &state.workspace;
    const path = "methods.so";
    w.inventory = try kuna.Snapshot.restore(a, .{ .path = path, .kind = .functions },
        \\{"functions":[{"name":"run","address":4096,"size":16},{"name":"run","address":4128,"size":16},{"name":"run","address":4144,"size":16}]}
    );
    try w.pages.put(a, .{ .kind = .object, .address = 0 }, try kuna.Snapshot.restore(a, .{ .path = path, .kind = .object }, data));
    w.offline = true;
    w.auto.paused = true;
    w.navigate(.{ .kind = .object, .address = 0 });
    try t.init(a, state.content(), .{ .width = 390, .height = 680, .scale = 1 });
    errdefer t.deinit();
    t.settle(0.2);
    w.openDialog(.vtables);
    t.settle(0.2);
}

test "虚函数签名 · 窄屏纯虚槽手填声明，跳过不可用入口、虚继承和间接派生类，合并共享实现" {
    const data = header_json ++
        \\ {"name":"Base","address":8192,"abi":"Itanium","offset":0,"rtti":10,"type_id":10,"slots":[{"address":8192,"target":null,"name":"run"}]},
        \\ {"name":"First","address":8224,"abi":"Itanium","offset":0,"rtti":20,"type_id":20,"slots":[{"address":8224,"target":4096,"name":"run"}],"bases":[{"name":"Base","rtti":10,"offset":0,"virtual":false}]},
        \\ {"name":"Shared","address":8256,"abi":"Itanium","offset":0,"rtti":30,"type_id":30,"slots":[{"address":8256,"target":4096,"name":"run"}],"bases":[{"name":"Base","rtti":10,"offset":0,"virtual":false}]},
        \\ {"name":"Second","address":8288,"abi":"Itanium","offset":0,"rtti":40,"type_id":40,"slots":[{"address":8288,"target":4128,"name":"run"}],"bases":[{"name":"Base","rtti":10,"offset":0,"virtual":false}]},
        \\ {"name":"Leaf","address":8320,"abi":"Itanium","offset":0,"rtti":50,"type_id":50,"slots":[{"address":8320,"target":4144,"name":"run"}],"bases":[{"name":"First","rtti":20,"offset":0,"virtual":false}]},
        \\ {"name":"Other","address":8352,"abi":"Itanium","offset":0,"rtti":60,"type_id":60,"slots":[{"address":8352,"target":4144,"name":"run"}],"bases":[{"name":"Base","rtti":10,"offset":0,"virtual":true}]},
        \\ {"name":"Middle","address":8384,"abi":"Itanium","offset":0,"rtti":70,"type_id":70,"slots":[{"address":8384,"target":4100,"name":"run"}],"bases":[{"name":"Base","rtti":10,"offset":0,"virtual":false}]},
        \\ {"name":"Unknown","address":8416,"abi":"Itanium","offset":0,"rtti":80,"type_id":80,"slots":[{"address":8416,"target":null,"name":"run"}],"bases":[{"name":"Base","rtti":10,"offset":0,"virtual":false}]}]}
    ;
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&state, &t, data);
    defer t.deinit();
    const w = &state.workspace;
    try t.clickText("传播");
    t.settle(0.2);
    try expect(t.hasText("已选 2/2 个实现") and t.hasText("合并同址 1 · 跳过 4"));
    try expect(w.input.text().len == 0 and t.hasText("First") and t.hasText("Second"));
    try t.clickText("全不选");
    t.settle(0.1);
    try t.clickText("生成预览");
    t.settle(0.1);
    try expect(t.containsText("至少选择一个实现"));
    try t.clickText("Second");
    t.settle(0.1);
    w.input.set("0x1030: int run(void *self);");
    try t.clickText("生成预览");
    t.settle(0.1);
    try expect(t.containsText("入口地址由所选实现确定"));
    w.input.set("int run(void *self)");
    try expect(t.shortcut(.{ .key = ui.Shortcut.enter, .ctrl = true }));
    t.settle(0.2);
    try equal("0x1020: int run(void *self);", w.input.text());
    try expect(t.containsText("待更新 1") and t.containsText("离线 · 请先关联原文件"));
    try expect(w.types.batch == null and w.loading == null and !w.book.dirty);
}

test "虚函数签名 · 不按相同符号名或未知入口猜测重写目标" {
    const data = header_json ++
        \\ {"name":"Base","address":8192,"abi":"Itanium","offset":0,"rtti":10,"type_id":10,"slots":[{"address":8192,"target":4096,"name":"run"}]},
        \\ {"name":"Child","address":8224,"abi":"Itanium","offset":0,"rtti":20,"type_id":20,"slots":[{"address":8224,"target":8190,"name":"run"}],"bases":[{"name":"Base","rtti":10,"offset":0,"virtual":false}]},
        \\ {"name":"Child","address":8256,"abi":"Itanium","offset":0,"rtti":30,"type_id":30,"slots":[{"address":8256,"target":4128,"name":"run"}]}]}
    ;
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&state, &t, data);
    defer t.deinit();
    const w = &state.workspace;
    t.typeText("y");
    t.settle(0.2);
    try expect(t.containsText("没有可传播的同槽实现") and w.dialog == .vtables);
    t.key(.right);
    t.key(.right);
    t.settle(0.2);
    try t.clickText("传播");
    t.settle(0.2);
    try expect(t.containsText("没有可匹配的直接 RTTI") and w.dialog == .vtables);
    try expect(w.loading == null and w.types.batch == null and !w.book.dirty);
}
