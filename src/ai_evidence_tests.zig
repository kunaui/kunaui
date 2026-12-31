const std = @import("std");
const evidence = @import("ai_evidence.zig");
const agent = @import("chat_agent.zig");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const kuna = @import("kuna.zig");
const a = std.testing.allocator;

const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const equalText = std.testing.expectEqualStrings;

test "ingest completed trace steps and explicit addresses" {
    var trace: agent.Trace = .{ .owner = 0x1000 };
    trace.count = 2;
    trace.steps[0] = .{ .label = "反汇编", .kind = .assembly, .address = 0x1000, .query = "入口", .count = 3 };
    trace.steps[1] = .{ .label = "失败", .kind = .pseudocode, .address = 0x1004, .failure = "离线缺页" };

    var state: evidence.State = .{};
    defer state.deinit(std.testing.allocator);
    try state.ingestTrace(std.testing.allocator, &trace);
    try state.addAddress(std.testing.allocator, .pseudocode, 0x1008, "调用点", "返回值", 2);

    try equal(@as(usize, 2), state.len);
    try equal(@as(u64, 0x1000), state.records[0].address);
    try equalText("入口", state.records[0].detail);
    try equal(@as(usize, 1), state.records[0].source_round);
    try equal(@as(u64, 0x1008), state.records[1].address);
}

test "snapshot restores bounded evidence and query" {
    var state: evidence.State = .{};
    defer state.deinit(std.testing.allocator);
    try state.addAddress(std.testing.allocator, .assembly, 0x2000, "入口", "读取", 3);
    state.selected = 1;
    state.query.set("读取");
    state.loading = true;
    state.offline = true;

    var saved = try state.snapshot(std.testing.allocator);
    defer saved.deinit(std.testing.allocator);
    var restored: evidence.State = .{};
    defer restored.deinit(std.testing.allocator);
    try restored.restore(std.testing.allocator, saved);

    try equal(@as(usize, 1), restored.len);
    try equalText("读取", restored.query.text());
    try equal(@as(usize, 0), restored.selected);
    try expect(restored.loading);
    try expect(restored.offline);
    try equalText("入口", restored.records[0].title);
}

test "evidence keeps the newest bounded records" {
    var state: evidence.State = .{};
    defer state.deinit(std.testing.allocator);
    for (0..evidence.max_records + 1) |i| {
        try state.addAddress(std.testing.allocator, .assembly, 0x3000 + @as(u64, @intCast(i)), "工具", "", i);
    }
    try equal(evidence.max_records, state.len);
    try equal(@as(u64, 0x3001), state.records[0].address);
    try equal(@as(u64, 0x3040), state.records[state.len - 1].address);
}

test "证据滚动淘汰未命中的记录时保留筛选选项" {
    var state: evidence.State = .{};
    defer state.deinit(a);
    try state.addAddress(a, .assembly, 0x1000, "入口", "", 1);
    try state.addAddress(a, .assembly, 0x1004, "目标一", "", 1);
    try state.addAddress(a, .assembly, 0x1008, "目标二", "", 1);
    state.setQuery("目标");
    state.selected = 1;
    for (3..evidence.max_records + 2) |i| try state.addAddress(a, .assembly, 0x2000 + i, "其他", "", 2);
    try equal(@as(u64, 0x1008), state.selectedRecord().?.address);
}

fn cache(state: *State, address: u64, text: []const u8) !void {
    const page = try kuna.Snapshot.restore(a, .{ .path = "offline.so", .kind = .assembly, .address = address }, text);
    errdefer page.destroy();
    try state.workspace.pages.putNoClobber(a, .{ .kind = .assembly, .address = address }, page);
}

fn mount(state: *State, t: *ui.Tester) !void {
    const w = &state.workspace;
    w.inventory = try kuna.Snapshot.restore(a, .{ .path = "offline.so", .kind = .functions },
        \\{"functions":[{"name":"origin","address":8192,"size":8},{"name":"decode","address":4096,"size":8},
        \\{"name":"outer","address":12288,"size":16},{"name":"inner","address":12292,"size":4},
        \\{"name":"first","address":16384},{"name":"second","address":16384}]}
    );
    try cache(state, 0x2000,
        \\{"instructions":[{"address":8192,"mnemonic":"ret","bytes":"c3","operands":""}]}
    );
    try cache(state, 0x1000,
        \\{"instructions":[{"address":4096,"mnemonic":"nop","bytes":"90","operands":""},
        \\{"address":4100,"mnemonic":"ret","bytes":"c3","operands":""}]}
    );
    w.offline = true;
    w.auto.paused = true;
    w.filter();
    w.navigate(.{ .address = 0x2000, .symbol = 0 });
    try w.evidence.addAddress(a, .pseudocode, 0x1000, "其他", "", 1);
    var trace: agent.Trace = .{ .owner = 0x2000, .count = 2 };
    trace.steps[0] = .{ .label = "工具入口", .kind = .assembly, .address = 0x2000 };
    trace.steps[1] = .{ .label = "工具指令", .kind = .assembly, .address = 0x1004, .query = "返回值" };
    try w.evidence.ingestTrace(a, &trace);
    w.evidence.setQuery("工具");
    w.openDialog(.evidence);
    try t.init(a, .init(state, State.view), .{ .width = 900, .height = 680, .scale = 1 });
    t.settle(0.15);
}

fn click(t: *ui.Tester, text: []const u8) !void {
    try t.clickText(text);
    t.settle(0.15);
}

test "AI 证据 · 筛选后按指令加书签，复用手动进度并保留原位置" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try mount(&state, &t);
    defer t.deinit();
    const w = &state.workspace;
    const position = w.current;
    const length = w.length;
    w.book.put(a, .{ .address = 0x1004, .owner = 0x1000, .alias = "done", .comment = "保留注释" });
    w.book.dirty = false;
    w.saved = true;
    try click(&t, "工具指令");
    try expect(w.dialog == .evidence and w.evidence.selectedRecord().?.address == 0x1004);
    try click(&t, "添加书签");
    const n = w.book.at(0x1004);
    try expect(n.marked and n.owner == 0x1000 and !w.book.at(0x1000).marked and !w.book.at(0x2000).marked);
    try equalText("done", n.alias);
    try equalText("保留注释", n.comment);
    try expect(w.book.dirty and !w.saved and w.recovery.pending and t.hasText("移除书签"));
    @import("edit_history.zig").run(w, false);
    t.frame();
    try expect(!w.book.at(0x1004).marked and t.hasText("添加书签"));
    @import("bookmarks.zig").set(w, w.book.at(0x1004), "检查出口");
    w.book.put(a, .{ .address = 0x1000, .owner = 0x1000, .alias = "renamed" });
    t.frame();
    try expect(t.hasText("移除书签") and t.containsText("检查出口") and t.hasText("renamed"));
    try click(&t, "函数进度");
    try expect(w.dialog == .review and w.review.target == 1 and !w.review.batch and w.review.pending == null);
    try click(&t, "设为待复查");
    try click(&t, "应用进度");
    try expect(w.dialog == null and w.review.at(1) == .revisit and w.review.at(0) == .unreviewed);
    try equal(position, w.current);
    try equal(length, w.length);
    try expect(w.selected_address == 0x2000);
    w.openDialog(.evidence);
    t.settle(0.15);
    try equalText("工具", w.evidence.query.text());
    try expect(w.evidence.selected == 1 and t.hasText("待复查"));
    try click(&t, "移除书签");
    try expect(!w.book.at(0x1004).marked);
    try equalText("保留注释", w.book.at(0x1004).comment);
    try equalText("done", w.book.at(0x1004).alias);
    t.key(.enter);
    t.settle(0.15);
    try expect(w.dialog == null and w.current.symbol == 1 and w.selected_address == 0x1004);
}

test "AI 证据 · 手动进度同步到证据，从无符号页面审阅单个函数" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try mount(&state, &t);
    defer t.deinit();
    const w = &state.workspace;
    w.openDialog(.review);
    t.settle(0.15);
    try click(&t, "设为进行中");
    try click(&t, "应用进度");
    w.navigate(.{ .address = 0x2000 });
    w.openDialog(.evidence);
    t.settle(0.15);
    try expect(w.current.symbol == null and t.hasText("进行中"));
    t.key(.down);
    try click(&t, "添加书签");
    try expect(w.book.at(0x1004).marked and w.book.at(0x1004).owner == 0x1000);
    try click(&t, "函数进度");
    try expect(w.review.target == 1 and !w.review.batch and t.hasText("单个函数"));
    try click(&t, "设为已审阅");
    try click(&t, "应用进度");
    try expect(w.review.at(0) == .in_progress and w.review.at(1) == .reviewed and w.current.symbol == null);
}

test "AI 证据 · 窄窗键盘选取，忙碌、冲突和未知地址禁止写入" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try mount(&state, &t);
    defer t.deinit();
    const w = &state.workspace;
    t.resize(320, 620);
    t.key(.down);
    t.settle(0.15);
    const add = t.findText("添加书签") orelse return error.MissingBookmark;
    const progress = t.findText("函数进度") orelse return error.MissingReview;
    try expect(add.x >= 0 and add.x + add.w < progress.x and progress.x + progress.w <= t.size.w);
    try expect(progress.y + progress.h <= t.size.h and w.evidence.selectedRecord().?.address == 0x1004);
    w.loading = .assembly;
    t.frame();
    try expect(t.hasText("工作区忙，请稍后再试"));
    try click(&t, "添加书签");
    try click(&t, "函数进度");
    t.key(.enter);
    try expect(w.dialog == .evidence and w.current.symbol == 0 and w.book.rows.items.len == 0);
    w.loading = null;
    w.book.put(a, .{ .address = 0x1004, .owner = 0x2000, .comment = "旧归属" });
    t.frame();
    try expect(t.hasText("地址归属冲突"));
    try click(&t, "添加书签");
    try expect(w.book.at(0x1004).owner == 0x2000 and !w.book.at(0x1004).marked);
    const revision = w.book.revision;
    for ([_]u64{ 0x3004, 0x4000, 0x1008 }) |addr| {
        try w.evidence.addAddress(a, .assembly, addr, "工具异常", "", 3);
        t.key(.down);
        t.settle(0.15);
        try expect(w.evidence.selectedRecord().?.address == addr);
        try expect(t.hasText(if (addr == 0x1008) "未找到所属函数" else "地址对应多个函数"));
        try click(&t, "添加书签");
        try click(&t, "函数进度");
        try expect(w.dialog == .evidence and w.book.revision == revision and w.review.marks.len == 0);
    }
    w.evidence.setQuery("无匹配项");
    t.frame();
    try expect(t.hasText("没有匹配的证据") and !t.hasText("添加书签") and !t.hasText("函数进度"));
}
