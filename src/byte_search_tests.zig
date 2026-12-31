const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const scan = @import("byte_scan.zig");
const support = @import("test_support.zig");
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";

fn settle(s: *State, t: *ui.Tester) !*scan.Job {
    for (0..500) |_| {
        const job = s.workspace.bytes.job orelse {
            std.debug.print("搜索失败 {s}\n", .{s.workspace.dialog_error orelse "未启动"});
            return error.SearchFailed;
        };
        if (job.task == null) {
            t.settle(0.1);
            return job;
        }
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
        t.frame();
    }
    return error.Timeout;
}

fn search(s: *State, t: *ui.Tester, text: []const u8) !*scan.Job {
    try expect(t.shortcut(.{ .key = 'b', .alt = true }));
    t.settle(0.1);
    try expect(s.workspace.dialog == .byte_search);
    t.typeText(text);
    t.key(.enter);
    return settle(s, t);
}

test "字节搜索可跨指令、选择重叠匹配和数据节，离线只跳到缓存页准确偏移" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "input.so", io, .{});
    const path = try tmp.dir.realPathFileAlloc(io, "input.so", a);
    defer a.free(path);
    const db = try std.mem.concat(a, u8, &.{ path, ".kdb" });
    defer a.free(db);
    var s = State.init(a, io);
    defer s.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&s, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &s.workspace;
    w.open(path);
    try support.finish(&s, &t);
    const bytes = try search(&s, &t, "0xEC ?8 8? ?? 31ff");
    try expect(bytes.hits.items[0].address == 0x1002 and t.hasText(".text"));
    t.key(.enter);
    try support.finish(&s, &t);
    try expect(w.dialog == null and w.current.kind == .hex and w.panels.byte == 0x1002);
    try expect(w.bytes.contains(0x1007, 0x1002) and !w.bytes.contains(0x1008, 0x1002));
    const xor = try search(&s, &t, "31 ??");
    try expect(xor.hits.items.len >= 2);
    try expect(t.shortcut(.{ .key = 'b', .ctrl = true }));
    try expect(w.bytes.cursor == 1);
    t.key(.up);
    t.settle(0.1);
    try expect(w.bytes.cursor == 0);
    try t.clickText("0x1006");
    try support.finish(&s, &t);
    try expect(w.panels.byte == 0x1006);
    try expect(t.shortcut(.{ .key = 'b', .ctrl = true }));
    try support.finish(&s, &t);
    try expect(w.panels.byte == 0x1011);
    t.resize(390, 680);
    const data = try search(&s, &t, "73 74 ? 74 75 73");
    try expect(data.hits.items.len == 3 and t.hasText(".rodata") and t.hasText(".dynstr"));
    for (data.hits.items, [_]u64{ 761, 806, 0x2000 }) |hit, address| try expect(hit.address == address);
    t.key(.down);
    t.key(.down);
    t.key(.enter);
    try support.finish(&s, &t);
    try expect(w.page().?.start == 0x2000 and std.mem.startsWith(u8, w.page().?.hex, "737461747573"));
    w.save(db);
    try support.finish(&s, &t);
    try tmp.dir.deleteFile(io, "input.so");
    w.open(db);
    try support.finish(&s, &t);
    try expect(w.offline);
    const cached = try search(&s, &t, "74 61 74");
    try expect(cached.scope == .cached and cached.hits.items[0].address == 0x2001 and !t.hasText("文件映射节"));
    t.key(.enter);
    try support.finish(&s, &t);
    try expect(w.current.address == 0x2000 and w.panels.byte == 0x2001 and w.page().?.count() >= 4);
    t.key(.escape);
    try expect(w.panels.byte == 0x2000);
}

test "字节搜索拒绝空模式、全通配符、非十六进制、奇数位和超长模式" {
    const bad = std.testing.expectError;
    try bad(error.EmptyPattern, scan.Pattern.parse("   "));
    try bad(error.OnlyWildcards, scan.Pattern.parse("? ??"));
    try bad(error.InvalidDigit, scan.Pattern.parse("00 zz"));
    try bad(error.IncompleteByte, scan.Pattern.parse("123"));
    const too_long: [130]u8 = @splat('0');
    try bad(error.PatternTooLong, scan.Pattern.parse(&too_long));
}
