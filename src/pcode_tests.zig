const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const kuna = @import("kuna.zig");
const support = @import("test_support.zig");
const finish = support.finish;
const expect = std.testing.expect;
const a = std.testing.allocator;
const io = std.testing.io;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";
const legacy =
    \\{"blocks":[{"start":4096,"successors":[],"instructions":[{"address":4096,"mnemonic":"SUB","bytes":"4883ec08","operands":"RSP,8"}]}],"complete":true}
;

test "P-code · 旧图按需补全，搜索间接调用并逐条复制，离线保留输入与跳转" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "caller.so", io, .{});
    const path = try tmp.dir.realPathFileAlloc(io, "caller.so", a);
    defer a.free(path);
    const db = try std.mem.concat(a, u8, &.{ path, ".kdb" });
    defer a.free(db);
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    w.open(path);
    try finish(&state, &t);
    w.openAt(0x1000, .assembly);
    try finish(&state, &t);
    const key = @import("project.zig").Key{ .kind = .graph, .address = 0x1000 };
    const old = try kuna.Snapshot.restore(a, .{ .path = path, .kind = .graph, .address = key.address }, legacy);
    if (try w.pages.fetchPut(a, key, old)) |prior| prior.value.destroy();
    t.key(.f6);
    try finish(&state, &t);
    try expect(w.dialog == .pcode and t.hasText("INT_SBORROW"));
    const generation = w.cached(.graph).?.generation;
    t.typeText("callind");
    t.settle(0.12);
    try expect(w.pcode.hits.items.len == 1 and t.hasText("STORE") and t.hasText("CALLIND"));
    try support.clickTop(&t, "复制整条");
    try expect(std.mem.startsWith(u8, t.clipboard.items, "0x101c  CALL"));
    try expect(std.mem.find(u8, t.clipboard.items, "00  unique[0x7e300]:8 = COPY ram[0x3fe0]:8") != null);
    try expect(std.mem.find(u8, t.clipboard.items, "03  CALLIND unique[0x7e300]:8") != null);
    try support.clickTop(&t, "反汇编");
    try finish(&state, &t);
    try expect(w.dialog == null and w.selected_address == 0x101c);
    t.key(.f6);
    try finish(&state, &t);
    try expect(w.cached(.graph).?.generation == generation and t.hasText("CALLIND"));
    try support.clickTop(&t, "访存");
    try expect(w.pcode.hits.items.len == 2);
    t.key(.down);
    t.settle(0.12);
    try expect(t.hasText("LOAD") and t.hasText("RETURN"));
    t.key(.escape);
    w.save(db);
    try finish(&state, &t);
    try tmp.dir.deleteFile(io, "caller.so");
    w.open(db);
    try finish(&state, &t);
    try expect(w.offline);
    t.resize(390, 680);
    t.key(.f6);
    try finish(&state, &t);
    try expect(t.hasText("CALLIND") and t.hasText("unique[0x7e300]:8"));
    try expect(t.containsText("const[0x1022]:8"));
    try support.clickTop(&t, "控制流");
    t.key(.up);
    t.settle(0.12);
    try expect(t.hasText("CBRANCH"));
    try support.clickTop(&t, "控制流图");
    try finish(&state, &t);
    try expect(w.dialog == null and w.current.kind == .graph and w.selected_address == 0x100a);
}

test "P-code · 离线旧库和零操作指令有不同提示，缺少汇编时返回控制流图" {
    const empty =
        \\{"blocks":[{"start":4096,"successors":[],"instructions":[{"address":4096,"mnemonic":"NOP","bytes":"90","operands":"","ops":[]}]}],"complete":false}
    ;
    for ([_][]const u8{ legacy, empty }, 0..) |payload, i| {
        var state = State.init(a, io);
        defer state.deinit();
        const w = &state.workspace;
        w.inventory = try kuna.Snapshot.restore(a, .{ .path = "offline", .kind = .functions },
            \\{"functions":[{"address":4096,"name":"f","size":4}]}
        );
        const page = try kuna.Snapshot.restore(a, .{ .path = "offline", .address = 4096, .kind = .graph }, payload);
        try w.pages.put(a, .{ .address = 4096, .kind = .graph }, page);
        w.offline = true;
        w.auto.paused = true;
        w.openAt(4096, .graph);
        var t: ui.Tester = undefined;
        try t.init(a, .init(&state, State.view), .{ .width = 390, .height = 680, .scale = 1 });
        defer t.deinit();
        t.key(.f6);
        try finish(&state, &t);
        if (i == 0) {
            try expect(t.containsText("离线库没有 P-code") and w.loading == null);
        } else {
            try expect(t.hasText("该指令没有 P-code 操作") and t.hasText("不完整"));
            t.typeText("missing");
            t.settle(0.12);
            try expect(t.hasText("没有匹配的指令"));
            t.key(.escape);
            t.key(.f6);
            t.key(.enter);
            try finish(&state, &t);
            try expect(w.dialog == null and w.current.kind == .graph and w.selected_address == 4096);
        }
    }
}
