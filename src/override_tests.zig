const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const State = @import("app.zig").State;
const a = std.testing.allocator;
const expect = std.testing.expect;
const header =
    \\{"format":"Elf","arch":"X86_64","imports":[],"exports":[],"sections":[],"symbols":[],"vtable_revision":2,"vtables":[
;

fn open(state: *State, t: *ui.Tester, width: u16, data: []const u8) !void {
    const w = &state.workspace;
    const path = "override.so";
    w.inventory = try kuna.Snapshot.restore(a, .{ .path = path, .kind = .functions },
        \\{"functions":[{"name":"f","address":4096,"size":8}]}
    );
    try w.pages.put(a, .{ .kind = .object, .address = 0 }, try kuna.Snapshot.restore(a, .{ .path = path, .kind = .object }, data));
    w.offline = true;
    w.auto.paused = true;
    w.navigate(.{ .kind = .object, .address = 0 });
    try t.init(a, .init(state, State.view), .{ .width = width, .height = 680, .scale = 1 });
    errdefer t.deinit();
    t.settle(0.2);
    try expect(t.shortcut(.{ .key = ui.Shortcut.f(8), .shift = true }));
    t.settle(0.2);
}

const multiple = header ++
    \\ {"name":"Left","address":8192,"abi":"Itanium","offset":0,"type_id":100,"rtti":100,"slots":[{"address":8192,"target":4096,"name":"f"}]},
    \\ {"name":"Right","address":8448,"abi":"Itanium","offset":0,"type_id":200,"rtti":200,"slots":[{"address":8448,"target":4112,"name":""},{"address":8456,"target":4128,"name":""}]},
    \\ {"name":"Both","address":8704,"abi":"Itanium","offset":0,"type_id":300,"rtti":300,"slots":[{"address":8704,"target":4096,"name":"f"},{"address":8712,"target":4128,"name":""}],
    \\ "bases":[{"name":"Left","rtti":100,"offset":0,"virtual":false},{"name":"Right","rtti":200,"offset":16,"virtual":false}]},
    \\ {"name":"Both","address":8960,"abi":"Itanium","offset":-16,"type_id":300,"rtti":300,"slots":[{"address":8960,"target":4112,"name":""},{"address":8968,"target":4208,"name":""}],
    \\ "bases":[{"name":"Left","rtti":100,"offset":0,"virtual":false},{"name":"Right","rtti":200,"offset":16,"virtual":false}]},
    \\ {"name":"Leaf","address":9216,"abi":"Itanium","offset":-24,"type_id":400,"rtti":400,"slots":[{"address":9216,"target":4112,"name":""},{"address":9224,"target":4208,"name":""}],
    \\ "bases":[{"name":"Both","rtti":300,"offset":8,"virtual":false}]},
    \\ {"name":"Right","address":9472,"abi":"Itanium","offset":0,"type_id":500,"rtti":500,"slots":[{"address":9472,"target":4128,"name":""}]}]}
;

test "C++ 重写 · 窄屏按槽地址筛选，去符号的多继承次表双向跳转" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&state, &t, 390, multiple);
    defer t.deinit();
    const w = &state.workspace;
    const s = &w.vtables;
    try t.clickText("筛选类名、方法或地址");
    t.typeText("0x2108");
    t.settle(0.15);
    try t.clickText("重写");
    t.settle(0.2);
    try expect(t.hasText("重写?") and t.hasText("0x1070") and t.hasText("共享 3 槽"));
    try expect(t.hasText("共享 2 槽") and s.overrides.rows.items.len == 1);
    try t.clickText("重写?");
    t.settle(0.2);
    try expect(w.input.text().len == 0 and !s.show_overrides and s.cursor == 3 and s.slot == 1);
    try expect(t.hasText("top -16"));
    try t.clickText("重写");
    t.settle(0.2);
    try expect(t.hasText("其他子对象") and t.hasText("未变") and t.hasText("重写?"));
    try t.clickText("未变");
    t.settle(0.2);
    try expect(s.cursor == 4 and s.slot == 1 and t.hasText("top -24"));
    try t.clickText("重写");
    t.settle(0.2);
    t.key(.enter);
    t.settle(0.2);
    try expect(s.cursor == 3 and s.slot == 1);
    try t.clickText("重写");
    t.settle(0.2);
    try t.clickText("重写?");
    t.settle(0.2);
    try expect(s.cursor == 1 and s.slot == 1 and w.loading == null);
}

test "C++ 重写 · 不按重名或共享入口猜派生类，跨表缺槽保留原位" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&state, &t, 1180, multiple);
    defer t.deinit();
    const s = &state.workspace.vtables;
    try t.clickText("重写");
    t.key(.right);
    t.key(.right);
    t.settle(0.2);
    try expect(t.hasText("未变") and t.hasText("其他子对象"));
    try t.clickText("方法");
    t.settle(0.15);
    t.key(.down);
    try t.clickText("重写");
    t.settle(0.2);
    try expect(t.hasText("无对应槽位"));
    t.key(.enter);
    try expect(s.show_overrides and s.cursor == 2 and s.slot == 1);
    t.key(.right);
    t.key(.right);
    t.key(.right);
    t.settle(0.2);
    try expect(t.hasText("未识别到直接基类或派生类") and t.hasText("共享 3 槽"));
}

test "C++ 重写 · 重复偏移、虚继承、缺表与未解析目标均不误报" {
    const data = header ++
        \\ {"name":"Base","address":8192,"abi":"MSVC","rtti":600,"type_id":100,"offset":0,"slots":[{"address":8192,"target":null,"name":"_purecall"}]},
        \\ {"name":"Twice","address":8224,"abi":"MSVC","rtti":601,"type_id":200,"offset":0,"slots":[{"address":8224,"target":4096,"name":"f"}],
        \\ "bases":[{"name":"Base","rtti":100,"offset":0,"virtual":false}]},
        \\ {"name":"Twice","address":8256,"abi":"MSVC","rtti":602,"type_id":200,"offset":0,"slots":[{"address":8256,"target":4160,"name":"g"}]},
        \\ {"name":"Overlap","address":8288,"abi":"MSVC","rtti":603,"type_id":300,"offset":0,"slots":[{"address":8288,"target":4096,"name":"f"}],
        \\ "bases":[{"name":"Base","rtti":100,"offset":0,"virtual":false},{"name":"Other","rtti":400,"offset":0,"virtual":false}]},
        \\ {"name":"Child","address":8320,"abi":"MSVC","rtti":604,"type_id":500,"offset":0,"slots":[{"address":8320,"target":4096,"name":"f"}],
        \\ "bases":[{"name":"Base","rtti":100,"offset":0,"virtual":false},{"name":"Remote","rtti":900,"offset":null,"virtual":true},{"name":"Missing","rtti":800,"offset":null,"virtual":false}]},
        \\ {"name":"Stripped","address":8352,"abi":"MSVC","rtti":null,"offset":null,"slots":[{"address":8352,"target":4096,"name":"f"}]},
        \\ {"name":"Outer","address":8384,"abi":"MSVC","rtti":607,"type_id":700,"offset":0,"slots":[{"address":8384,"target":4096,"name":"f"}],
        \\ "bases":[{"name":"Base","rtti":999,"offset":0,"virtual":false},{"name":"Foreign","rtti":null,"offset":8,"virtual":false}]}]}
    ;
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&state, &t, 1180, data);
    defer t.deinit();
    const s = &state.workspace.vtables;
    try t.clickText("重写");
    t.settle(0.2);
    try expect(t.hasText("目标表偏移重复") and t.hasText("基类偏移重复") and t.hasText("待确认"));
    try expect(!t.hasText("重写?") and !t.hasText("未变"));
    try t.clickText("目标表偏移重复");
    t.key(.enter);
    try expect(s.show_overrides and s.cursor == 0);
    t.key(.end);
    t.key(.enter);
    t.settle(0.2);
    try expect(s.cursor == 4 and !s.show_overrides);
    try t.clickText("重写");
    t.settle(0.2);
    try expect(t.hasText("虚继承 · 偏移不定") and t.hasText("基类偏移未知"));
    t.key(.right);
    t.settle(0.2);
    try expect(t.containsText("缺少类型标识"));
    t.key(.right);
    t.settle(0.2);
    try expect(t.hasText("无本地虚表") and t.hasText("缺少基类 RTTI"));
}

test "C++ 重写 · 大量派生类按表序翻到末尾并跳回方法" {
    var data: std.Io.Writer.Allocating = .init(a);
    defer data.deinit();
    try data.writer.writeAll(header ++
        \\ {"name":"Root","address":8192,"abi":"Itanium","rtti":100,"type_id":100,"offset":0,"slots":[{"address":8192,"target":4096,"name":"f"}]}
    );
    const count = 1024;
    for (1..count + 1) |i| {
        const address = 8192 + i * 32;
        try data.writer.print(
            \\,{{"name":"Child{d}","address":{d},"abi":"Itanium","rtti":{d},"type_id":{d},"offset":0,"slots":[{{"address":{d},"target":4096,"name":"f"}}],"bases":[{{"name":"Root","rtti":100,"offset":0,"virtual":false}}]}}
        , .{ i, address, 100 + i, 100 + i, address });
    }
    try data.writer.writeAll("]}");
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try open(&state, &t, 1100, data.written());
    defer t.deinit();
    try t.clickText("筛选类名、方法或地址");
    t.typeText("Root");
    t.settle(0.15);
    try t.clickText("重写");
    t.settle(0.2);
    try expect(t.hasText("Child1") and !t.hasText("Child1024"));
    t.key(.end);
    t.settle(0.2);
    try expect(t.hasText("Child1024") and !t.hasText("Child1"));
    try t.clickText("Child1024");
    t.moveTo(1, 1);
    t.settle(0.5);
    try expect(state.workspace.vtables.cursor == count and t.hasText("表引用"));
    try expect(!t.ctx.animating and t.ctx.frame_in == null);
}
