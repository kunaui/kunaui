const std = @import("std");
const ui = @import("nanoui").ui;
const debug = @import("debug_session.zig");
const support = @import("test_support.zig");
const State = @import("app.zig").State;
const a = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const expectEqual = std.testing.expectEqual;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";

test {
    _ = @import("debug_workflow_tests.zig");
    _ = @import("debug_windows.zig");
}

test "远程 LLDB · 转发端点、IPv6 和非法端口" {
    var buf: [270]u8 = undefined;
    try equal("127.0.0.1:1234", try debug.endpoint(&buf, "127.0.0.1", "1234"));
    try equal("[::1]:65535", try debug.endpoint(&buf, "::1", "65535"));
    try equal("iphone.local:1", try debug.endpoint(&buf, "iphone.local", "1"));
    for ([_][]const u8{ "", "0", "65536", "-1", "123\n" }) |port| try std.testing.expectError(error.BadEndpoint, debug.endpoint(&buf, "localhost", port));
    for ([_][]const u8{ "", "name:1234", "a/b", "a\n", "connect://host" }) |host| try std.testing.expectError(error.BadEndpoint, debug.endpoint(&buf, host, "1234"));
}

test "调试生命周期 · 请求校验与安全参数" {
    try expectEqual(@as(u64, 42), try debug.parsePid("42"));
    try std.testing.expectError(error.BadPid, debug.parsePid("0"));
    try std.testing.expectError(error.BadPid, debug.parsePid("4x"));
    try debug.validateRequest(.{ .kind = .remote, .path = "/tmp/app", .endpoint = "127.0.0.1:1234" });
    try debug.validateRequest(.{ .kind = .launch, .path = "/tmp/app", .args = "--safe value", .cwd = "/tmp" });
    try debug.validateRequest(.{ .kind = .attach, .path = "/tmp/app", .pid = 7 });
    try std.testing.expectError(error.UnsafeArguments, debug.validateRequest(.{ .kind = .launch, .path = "/tmp/app", .args = "x;rm" }));
    try std.testing.expectError(error.BadPid, debug.validateRequest(.{ .kind = .attach, .path = "/tmp/app" }));
}

test "调试生命周期 · 有界状态转换" {
    try expectEqual(debug.Phase.connecting, try debug.transition(.idle, .begin));
    try expectEqual(debug.Phase.stopped, try debug.transition(.connecting, .stopped));
    try expectEqual(debug.Phase.running, try debug.transition(.stopped, .running));
    try expectEqual(debug.Phase.closed, try debug.transition(.running, .closed));
    try expectEqual(debug.Phase.connecting, try debug.transition(.closed, .reconnect));
    try std.testing.expectError(error.InvalidTransition, debug.transition(.idle, .running));
}

const stop =
    \\{"state":"stopped","pid":30,"tid":2,"reason":"step","frames":[{"name":"joined","module":"status","pc":1052684,"va":4108}],"threads":[{"id":2,"name":"main"}],"registers":[{"name":"x0","value":"0xabcdef"}],"breaks":[4108]}
;

test "远程 LLDB · 处理拆包、连续事件与其他模块的 PC" {
    var session: debug.Session = .{};
    defer session.deinit(a);
    try session.receive(a, stop[0..10]);
    try expect(session.pc() == null);
    try session.receive(a, stop[10..] ++ "\n");
    try expect(session.pc() == 0x100c and session.seek == 0x100c and session.marked(4108));
    try session.receive(
        a,
        "{\"state\":\"running\"}\n" ++
            "{\"state\":\"stopped\",\"frames\":[{\"pc\":1052700,\"va\":null,\"name\":\"f\",\"module\":\"other\"}]}\n",
    );
    try expect(session.pc() == null and session.seek == null and !session.marked(4108));
    try equal("other", session.data.frames[0].module);
    session.follow = false;
    try session.receive(a, stop ++ "\n");
    try expect(session.pc() == 0x100c and session.seek == null);
    try session.receive(a, "{\"state\":\"closed\",\"message\":\"detached\"}\n");
    try expect(session.pc() == null and !session.online());
    try equal("detached", session.status.text());
}

const observed =
    \\{"state":"stopped","frame":1,"frames":[{"pc":1048580,"va":4108,"name":"callee","module":"status"},{"pc":1048592,"va":4120,"name":"caller","module":"status"}],"registers":[{"name":"sp","value":"0x8000"}],"watch_revision":1,"memory":[{"address":32784,"value":"00 01 02 03 04 05 06 07 08 09 0a 0b 0c 0d 0e 0f"}],"breaks":[4108,4120],"disabled":[4120]}
;

test "远程 LLDB · 选帧不改变 PC，运行和分离清除观察值" {
    var s: debug.Session = .{};
    defer s.deinit(a);
    try s.watches.add("$sp+0x10");
    try s.receive(a, observed ++ "\n");
    try expect(s.data.frame == 1 and s.pc() == 4108 and s.reading(0).?.address == 0x8010);
    try expect(s.marked(4108) and !s.marked(4120) and s.hasBreakpoint(4120));
    try s.receive(a, "{\"state\":\"running\"}\n");
    try expect(s.reading(0) == null and s.data.memory.len == 0 and s.data.registers.len == 0);
    try s.receive(a, observed ++ "\n");
    try equal("00 01 02 03 04 05 06 07 08 09 0a 0b 0c 0d 0e 0f", s.reading(0).?.value);
    try s.receive(a, "{\"state\":\"stopped\",\"watch_revision\":1,\"memory\":[{\"message\":\"地址越界\"}]}\n");
    try equal("地址越界", s.reading(0).?.message);
    try expect(s.reading(0).?.value.len == 0);
    s.watches.remove(0);
    try s.watches.add("0x4000");
    try s.receive(a, observed ++ "\n");
    try expect(s.reading(0) == null);
    try s.receive(a, "{\"state\":\"stopped\",\"watch_revision\":3,\"memory\":[{\"address\":16384,\"message\":\"读取不完整\"}]}\n");
    try expect(s.reading(0).?.address == 0x4000);
    try s.receive(a, "{\"state\":\"closed\"}\n");
    try expect(s.reading(0) == null and s.data.memory.len == 0 and !s.hasBreakpoint(4108));
    try equal("0x4000", s.watches.expression(0));
}

test "远程 LLDB · 窄屏观察增删、刷新、断点和选帧" {
    if (!debug.supported) return error.SkipZigTest;
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    const s = &w.debugger;
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    w.open(sample);
    try support.finish(&state, &t);
    t.resize(390, 680);
    try s.receive(a, stop ++ "\n");
    w.openDialog(.debugger);
    t.settle(0.2);
    try expect(t.hasText("步出") and @import("debug_ui.zig").available(w, .debug_out));
    try support.clickTop(&t, "内存");
    w.saved = true;
    w.book.dirty = false;
    w.recovery.pending = false;
    s.watch_input.set("call()");
    try support.clickTop(&t, "添加观察");
    try expect(t.containsText("寄存器加减偏移") and w.saved and !w.book.dirty and !w.recovery.pending);
    s.watch_input.set("$sp+0x10");
    try support.clickTop(&t, "添加观察");
    try expect(t.hasText("$sp+0x10") and !w.saved and w.book.dirty and w.recovery.pending);
    try s.receive(a, observed ++ "\n");
    t.settle(0.1);
    try expect(t.hasText("栈帧 #1") and t.hasText("0x8010"));
    try support.clickTop(&t, "08 09 0a 0b 0c 0d 0e 0f");
    try equal(s.reading(0).?.value, t.clipboard.items);
    try s.receive(a, "{\"state\":\"running\"}\n");
    t.settle(0.1);
    try expect(t.hasText("等待暂停") and !t.hasText("0x8010") and !@import("debug_ui.zig").available(w, .debug_out));
    try s.receive(a, observed ++ "\n");
    t.settle(0.1);
    try expect(t.hasText("0x8010"));
    w.saved = true;
    w.book.dirty = false;
    w.recovery.pending = false;
    try support.clickTop(&t, "移除");
    try expect(s.watches.len == 0 and !w.saved and w.book.dirty and w.recovery.pending);
    try support.clickTop(&t, "断点列表");
    try expect(t.hasText("禁用") and t.hasText("启用") and t.hasText("删除"));
    try support.clickTop(&t, "调用栈");
    try support.clickTop(&t, "当前帧");
    try expect(t.hasText("栈帧 #1") and t.hasText("0x8000"));
}

test "远程 LLDB · 调试菜单、输入验证、窄屏寄存器与栈帧跳转" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    w.open(sample);
    try support.finish(&state, &t);
    try t.clickText("调试");
    t.settle(0.1);
    try t.clickText("远程 LLDB 调试");
    t.settle(0.1);
    if (!@import("debug_session.zig").supported) {
        try expect(w.dialog == .debugger and t.containsText("仅支持 Windows、Linux 和 macOS") and !t.hasText("连接设备"));
        return;
    }
    try expect(w.dialog == .debugger and t.hasText("连接设备"));
    w.debugger.port.set("70000");
    try t.clickText("连接设备");
    t.settle(0.1);
    try expect(w.debugger.link == null and t.containsText("端口范围"));
    try t.clickText("启动进程");
    t.settle(0.1);
    try expect(t.hasText("启动调试") and !t.hasText("主机地址") and !t.hasText("连接设备"));
    if (@import("builtin").os.tag == .windows) {
        try expect(t.hasText("Windows  /  LLDB") and t.containsText("含空格的参数请用双引号"));
        w.debugger.target_path.set("C:\\工作 目录\\测试.exe");
        w.debugger.working_directory.set("C:\\工作 目录");
        w.debugger.arguments.set("--file \"配置 文件.txt\"");
        try debug.validateRequest(w.debugger.request("", null));
        try std.testing.expectError(error.BadPid, debug.validateRequest(.{ .kind = .attach, .path = sample, .pid = 0x100000000 }));
    }
    w.debugger.arguments.set("bad;argument");
    try t.clickText("附加 PID");
    t.settle(0.1);
    try debug.validateRequest(w.debugger.request("", 42));
    try expect(t.hasText("进程 PID") and !t.hasText("端口"));
    try t.clickText("附加进程");
    t.settle(0.1);
    try expect(w.debugger.link == null and t.containsText("有效的 PID"));
    t.key(.escape);
    t.settle(0.1);
    try expect(t.shortcut(.{ .key = 'd', .ctrl = true, .shift = true }));
    t.resize(390, 680);
    try w.debugger.receive(a, stop ++ "\n");
    t.settle(0.2);
    try t.clickText("寄存器");
    t.settle(0.1);
    try t.clickText("0xabcdef");
    try equal("0xabcdef", t.clipboard.items);
    try t.clickText("线程");
    t.settle(0.1);
    try expect(t.hasText("main"));
    try t.clickText("调用栈");
    t.settle(0.1);
    try t.clickText("0x10100c  →  0x100c");
    try support.finish(&state, &t);
    try expect(w.dialog == null and w.selected_address == 0x100c and w.current.kind == .assembly);
}
